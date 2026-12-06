import AppKit

enum RewriteLayout {
    static let width: CGFloat = 440
    static let barHeight: CGFloat = 48
    static let pad: CGFloat = 14
    static let suggestionRowHeight: CGFloat = 30
    static let maxSuggestions = 7
    static let minResultHeight: CGFloat = 24
    static let maxResultHeight: CGFloat = 220
    static let dotSize: CGFloat = 22

    static func dotOrigin(near bounds: CGRect, visible: CGRect, size: CGFloat = dotSize) -> NSPoint {
        let inset = visible.insetBy(dx: 4, dy: 4)
        let x = min(max(bounds.minX - size / 2, inset.minX), max(inset.minX, inset.maxX - size))
        let y = min(max(bounds.maxY + 2 - size / 2, inset.minY), max(inset.minY, inset.maxY - size))
        return NSPoint(x: x.rounded(), y: y.rounded())
    }

    static func panelOrigin(near bounds: CGRect?, size: NSSize, visible: CGRect) -> NSPoint {
        let inset = visible.insetBy(dx: 8, dy: 8)
        guard let bounds else {
            let x = inset.minX + floor((inset.width - size.width) / 2)
            let y = max(inset.minY, inset.maxY - inset.height * 0.25 - size.height)
            return NSPoint(x: x.rounded(), y: y.rounded())
        }
        var y = bounds.maxY + 6
        if y + size.height > inset.maxY {
            y = bounds.minY - size.height - 6
        }
        let x = min(max(bounds.minX, inset.minX), max(inset.minX, inset.maxX - size.width))
        y = min(max(y, inset.minY), max(inset.minY, inset.maxY - size.height))
        return NSPoint(x: x.rounded(), y: y.rounded())
    }

    static func resizedFrame(current: NSRect, height: CGFloat, visible: CGRect) -> NSRect {
        let inset = visible.insetBy(dx: 8, dy: 8)
        var y = current.minY
        if y + height > inset.maxY {
            y = inset.maxY - height
        }
        y = max(inset.minY, y)
        let x = min(max(current.minX, inset.minX), max(inset.minX, inset.maxX - current.width))
        return NSRect(x: x.rounded(), y: y.rounded(), width: current.width, height: height.rounded())
    }
}

@MainActor
final class SuggestionRow: NSView {
    let index: Int
    private let highlight = NSBox()
    private let nameLabel = NSTextField(labelWithString: "")
    private let descLabel = NSTextField(labelWithString: "")
    private let onSelect: (Int) -> Void

    init(index: Int, command: RewriteCommand, onSelect: @escaping (Int) -> Void) {
        self.index = index
        self.onSelect = onSelect
        super.init(frame: .zero)
        highlight.boxType = .custom
        highlight.titlePosition = .noTitle
        highlight.borderWidth = 0
        highlight.cornerRadius = 7
        highlight.fillColor = .controlAccentColor.withAlphaComponent(0.18)
        highlight.isHidden = true
        nameLabel.stringValue = "/\(command.name)"
        nameLabel.font = .monospacedSystemFont(ofSize: 13, weight: .medium)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byClipping
        descLabel.stringValue = command.prompt
        descLabel.font = .systemFont(ofSize: 12)
        descLabel.textColor = .tertiaryLabelColor
        descLabel.lineBreakMode = .byTruncatingTail
        [highlight, nameLabel, descLabel].forEach(addSubview)
    }

    required init?(coder _: NSCoder) {
        nil
    }

    func setSelected(_ selected: Bool) {
        highlight.isHidden = !selected
    }

    func place(frame: NSRect) {
        self.frame = frame
        highlight.frame = NSRect(x: 0, y: 1, width: frame.width, height: frame.height - 2)
        let nameWidth: CGFloat = 96
        nameLabel.frame = NSRect(x: 10, y: (frame.height - 16) / 2, width: nameWidth, height: 16)
        let descX = 10 + nameWidth + 6
        descLabel.frame = NSRect(x: descX, y: (frame.height - 16) / 2, width: max(0, frame.width - descX - 10), height: 16)
    }

    override func mouseUp(with _: NSEvent) {
        onSelect(index)
    }
}

@MainActor
final class RewriteContent: NSView {
    let glass = GlassPanel(frame: .zero)
    let resultBox = NSBox()
    let resultScroll = NSScrollView()
    let resultView = NSTextView()
    let statusLabel = NSTextField(wrappingLabelWithString: "")
    let separator = NSBox()
    let inputField = NSTextField()
    let sendButton: NSButton
    let spinner = NSProgressIndicator()
    let cancelButton: NSButton
    let applyButton: NSButton
    let suggestionsView = NSView()
    let suggestionSeparator = NSBox()

    init() {
        let sendSymbol = NSImage(systemSymbolName: "arrow.up.circle.fill", accessibilityDescription: "Send")?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 18, weight: .semibold))
        sendButton = NSButton(image: sendSymbol ?? NSImage(), target: nil, action: nil)
        cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
        applyButton = NSButton(title: "Update", target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: RewriteLayout.width, height: RewriteLayout.barHeight))
        wantsLayer = true
        glass.cornerRadius = 18
        glass.frame = bounds
        addSubview(glass)

        resultBox.boxType = .custom
        resultBox.titlePosition = .noTitle
        resultBox.borderWidth = 0
        resultBox.cornerRadius = 12
        resultBox.contentViewMargins = .zero
        resultBox.fillColor = NSColor(name: nil) {
            $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.08) : NSColor(white: 0, alpha: 0.045)
        }
        resultBox.isHidden = true

        resultScroll.drawsBackground = false
        resultScroll.hasVerticalScroller = true
        resultScroll.scrollerStyle = .overlay
        resultScroll.autohidesScrollers = true
        resultScroll.documentView = resultView

        resultView.drawsBackground = false
        resultView.font = .systemFont(ofSize: 14)
        resultView.textColor = .labelColor
        resultView.textContainerInset = .zero
        resultView.textContainer?.lineFragmentPadding = 0
        resultView.isVerticallyResizable = true
        resultView.isSelectable = true
        resultView.isEditable = false
        resultBox.contentView?.addSubview(resultScroll)

        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.drawsBackground = false
        statusLabel.isHidden = true

        for line in [separator, suggestionSeparator] {
            line.boxType = .custom
            line.titlePosition = .noTitle
            line.borderWidth = 0
            line.fillColor = NSColor(name: nil) {
                $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.12) : NSColor(white: 0, alpha: 0.08)
            }
        }
        separator.isHidden = true

        inputField.placeholderString = "Describe your change or type /"
        inputField.font = .systemFont(ofSize: 14)
        inputField.isBordered = false
        inputField.drawsBackground = false
        inputField.focusRingType = .none
        inputField.cell?.wraps = false
        inputField.cell?.isScrollable = true

        sendButton.bezelStyle = .inline
        sendButton.isBordered = false
        sendButton.contentTintColor = .controlAccentColor
        sendButton.isHidden = true

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isHidden = true

        cancelButton.isBordered = false
        cancelButton.font = .systemFont(ofSize: 13)
        cancelButton.contentTintColor = .secondaryLabelColor
        cancelButton.isHidden = true

        applyButton.bezelStyle = .rounded
        applyButton.font = .systemFont(ofSize: 13, weight: .medium)
        applyButton.isHidden = true

        suggestionsView.isHidden = true
        suggestionsView.addSubview(suggestionSeparator)

        [resultBox, statusLabel, separator, inputField, sendButton, spinner, cancelButton, applyButton, suggestionsView]
            .forEach(addSubview)
    }

    required init?(coder _: NSCoder) {
        nil
    }

    func resultTextHeight(width: CGFloat) -> CGFloat {
        guard let font = resultView.font else { return RewriteLayout.minResultHeight }
        let text = resultView.string
        guard !text.isEmpty else { return RewriteLayout.minResultHeight }
        let measured = ceil(NSAttributedString(string: text, attributes: [.font: font])
            .boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                          options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
        return min(max(measured, RewriteLayout.minResultHeight), RewriteLayout.maxResultHeight)
    }

    func layoutAll(suggestionRows: [SuggestionRow], hasResult: Bool, hasStatus: Bool) -> CGFloat {
        let width = RewriteLayout.width
        let pad = RewriteLayout.pad
        let barHeight = RewriteLayout.barHeight
        let inner = width - pad * 2

        let hasSuggestions = !suggestionRows.isEmpty && !hasResult
        suggestionsView.isHidden = !hasSuggestions
        resultBox.isHidden = !hasResult
        statusLabel.isHidden = !hasStatus
        separator.isHidden = !hasResult && !hasStatus

        var topHeight: CGFloat = 0
        var statusHeight: CGFloat = 0
        var resultBoxHeight: CGFloat = 0

        if hasStatus {
            statusLabel.preferredMaxLayoutWidth = inner
            statusHeight = max(statusLabel.intrinsicContentSize.height, 16)
        }
        if hasResult {
            let textWidth = inner - 20
            let contentHeight = resultTextHeight(width: textWidth)
            resultBoxHeight = contentHeight + 20
        }

        var suggestionsHeight: CGFloat = 0
        if hasSuggestions {
            suggestionsHeight = 6 + 1 + 6 + CGFloat(suggestionRows.count) * RewriteLayout.suggestionRowHeight + 6
        }

        if hasResult || hasStatus {
            topHeight = 12
            if hasResult { topHeight += resultBoxHeight }
            if hasResult && hasStatus { topHeight += 8 }
            if hasStatus { topHeight += statusHeight }
            topHeight += 10
        }

        let totalHeight = barHeight + topHeight + suggestionsHeight
        frame = NSRect(x: 0, y: 0, width: width, height: totalHeight)
        glass.frame = bounds

        if hasResult || hasStatus {
            separator.frame = NSRect(x: pad, y: barHeight, width: inner, height: 1)
            var y = barHeight + 10
            if hasStatus {
                statusLabel.frame = NSRect(x: pad, y: y, width: inner, height: statusHeight)
                y += statusHeight + (hasResult ? 8 : 0)
            }
            if hasResult {
                resultBox.frame = NSRect(x: pad, y: y, width: inner, height: resultBoxHeight)
                let scrollFrame = NSRect(x: 10, y: 10, width: inner - 20, height: resultBoxHeight - 20)
                resultScroll.frame = scrollFrame
                let textWidth = resultScroll.contentSize.width
                resultView.minSize = NSSize(width: textWidth, height: 0)
                resultView.maxSize = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
                resultView.textContainer?.containerSize = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
                let fullHeight = ceil(NSAttributedString(string: resultView.string, attributes: [.font: resultView.font ?? .systemFont(ofSize: 14)])
                    .boundingRect(with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
                                  options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
                resultView.frame = NSRect(x: 0, y: 0, width: textWidth, height: max(scrollFrame.height, fullHeight))
            }
        }

        if hasSuggestions {
            suggestionsView.frame = NSRect(x: 0, y: barHeight + topHeight, width: width, height: suggestionsHeight)
            suggestionSeparator.frame = NSRect(x: pad, y: 6, width: inner, height: 1)
            for (index, row) in suggestionRows.enumerated() {
                let rowY = 13 + CGFloat(suggestionRows.count - 1 - index) * RewriteLayout.suggestionRowHeight
                row.place(frame: NSRect(x: 8, y: rowY, width: width - 16, height: RewriteLayout.suggestionRowHeight))
            }
        }

        let centerY = barHeight / 2
        if hasResult {
            let applyWidth = max(applyButton.intrinsicContentSize.width + 20, 74)
            let cancelWidth = cancelButton.intrinsicContentSize.width + 8
            applyButton.frame = NSRect(x: width - pad - applyWidth, y: centerY - 14, width: applyWidth, height: 28)
            cancelButton.frame = NSRect(x: applyButton.frame.minX - cancelWidth - 6, y: centerY - 14, width: cancelWidth, height: 28)
            let rightEdge = cancelButton.isHidden ? (width - pad - 24) : (cancelButton.frame.minX - 8)
            inputField.frame = NSRect(x: pad, y: centerY - 11, width: max(60, rightEdge - pad), height: 22)
            spinner.frame = NSRect(x: width - pad - 16, y: centerY - 8, width: 16, height: 16)
            sendButton.frame = NSRect(x: width - pad - 24, y: centerY - 12, width: 24, height: 24)
        } else {
            let rightWidth: CGFloat = !sendButton.isHidden ? 24 : (!spinner.isHidden ? 16 : 0)
            let gap: CGFloat = rightWidth > 0 ? 8 : 0
            inputField.frame = NSRect(x: pad, y: centerY - 11, width: inner - rightWidth - gap, height: 22)
            sendButton.frame = NSRect(x: width - pad - 24, y: centerY - 12, width: 24, height: 24)
            spinner.frame = NSRect(x: width - pad - 16, y: centerY - 8, width: 16, height: 16)
        }

        return totalHeight
    }
}

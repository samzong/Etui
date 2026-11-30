import AppKit

enum MenuBarPopupState: Equatable {
    case loading
    case ready(SurgeSnapshot)
    case unavailable
}

@MainActor
private func menuLabel(_ text: String = "", font: NSFont, color: NSColor, align: NSTextAlignment = .left) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = font
    label.textColor = color
    label.alignment = align
    label.lineBreakMode = .byTruncatingTail
    return label
}

@MainActor
final class MenuBarContent: NSView {
    static let width: CGFloat = 300
    private static let pad: CGFloat = 12
    private static let rowHeight: CGFloat = 24
    private static let clockRowHeight: CGFloat = 20
    private static let clockTimeWidth: CGFloat = 44

    let clockRows: [(root: NSView, label: NSTextField, time: NSTextField)] = (0 ..< MenuBarPolicy.popupClocks.count).map { _ in
        let root = NSView(frame: .zero)
        root.autoresizingMask = [.width, .minYMargin]
        let label = menuLabel(font: .monospacedDigitSystemFont(ofSize: 12, weight: .regular), color: .secondaryLabelColor)
        let time = menuLabel(font: .monospacedDigitSystemFont(ofSize: 13, weight: .medium), color: .labelColor, align: .right)
        root.addSubview(label)
        root.addSubview(time)
        return (root, label, time)
    }
    private let summaryTitle = menuLabel("Surge Connections", font: .systemFont(ofSize: 13, weight: .medium), color: .labelColor)
    private let summaryCount = menuLabel("—", font: .monospacedDigitSystemFont(ofSize: 15, weight: .semibold), color: .tertiaryLabelColor, align: .right)
    private let separator = NSBox()
    private let rows: [(root: NSView, name: NSTextField, count: NSTextField)] = (0 ..< MenuBarPolicy.maxProcessRows).map { _ in
        let root = NSView(frame: .zero)
        root.autoresizingMask = [.width, .minYMargin]
        let name = menuLabel(font: .systemFont(ofSize: 13), color: .labelColor)
        let count = menuLabel(font: .monospacedDigitSystemFont(ofSize: 13, weight: .regular), color: .secondaryLabelColor, align: .right)
        root.addSubview(name)
        root.addSubview(count)
        return (root, name, count)
    }

    static func height(rowCount: Int) -> CGFloat {
        pad * 2 + CGFloat(MenuBarPolicy.popupClocks.count) * clockRowHeight + 45 + CGFloat(max(1, rowCount)) * rowHeight
    }

    convenience init() {
        self.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: Self.height(rowCount: 1)))
        wantsLayer = true
        addSubview(GlassPanel(frame: bounds))
        [summaryTitle, separator].forEach { $0.autoresizingMask = [.width, .minYMargin] }
        summaryCount.autoresizingMask = [.minXMargin, .minYMargin]
        separator.boxType = .custom
        separator.titlePosition = .noTitle
        separator.borderWidth = 0
        separator.fillColor = NSColor(name: nil) {
            $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.12) : NSColor(white: 0, alpha: 0.08)
        }
        clockRows.forEach { addSubview($0.root) }
        [summaryTitle, summaryCount, separator].forEach(addSubview)
        rows.forEach { addSubview($0.root) }
        place(height: frame.height)
    }

    func render(clocks: [MenuBarPolicy.ClockRow], state: MenuBarPopupState) -> CGFloat {
        for (index, row) in clockRows.enumerated() {
            row.root.isHidden = index >= clocks.count
            guard index < clocks.count else { continue }
            row.label.stringValue = clocks[index].label
            row.time.stringValue = clocks[index].time
        }
        let items: [(String, String, NSColor)]
        switch state {
        case .loading:
            summaryCount.stringValue = "—"
            summaryCount.textColor = .tertiaryLabelColor
            items = [("Loading…", "", .tertiaryLabelColor)]
        case .unavailable:
            summaryCount.stringValue = "—"
            summaryCount.textColor = .tertiaryLabelColor
            items = [("Surge unavailable", "", .tertiaryLabelColor)]
        case .ready(let snapshot):
            summaryCount.stringValue = String(snapshot.total)
            summaryCount.textColor = MenuBarPolicy.color(for: snapshot.total) ?? .labelColor
            items = snapshot.processes.isEmpty
                ? [("No active connections", "", .tertiaryLabelColor)]
                : snapshot.processes.prefix(rows.count).map { ($0.name, String($0.count), .labelColor) }
        }
        for (index, row) in rows.enumerated() {
            row.root.isHidden = index >= items.count
            guard index < items.count else { continue }
            row.name.stringValue = items[index].0
            row.count.stringValue = items[index].1
            row.name.textColor = items[index].2
        }
        return Self.height(rowCount: items.count)
    }

    func place(height: CGFloat) {
        let inner = Self.width - Self.pad * 2
        var y = height - Self.pad
        for row in clockRows {
            y -= Self.clockRowHeight
            row.root.frame = NSRect(x: Self.pad, y: y, width: inner, height: Self.clockRowHeight)
            row.label.frame = NSRect(x: 0, y: 2, width: inner - Self.clockTimeWidth, height: 16)
            row.time.frame = NSRect(x: inner - Self.clockTimeWidth, y: 1, width: Self.clockTimeWidth, height: 18)
        }
        y -= 30
        summaryTitle.frame = NSRect(x: Self.pad, y: y + 3, width: inner - 64, height: 18)
        summaryCount.frame = NSRect(x: Self.width - Self.pad - 64, y: y + 2, width: 64, height: 20)
        y -= 9
        separator.frame = NSRect(x: Self.pad, y: y, width: inner, height: 1)
        y -= 6
        for (index, row) in rows.enumerated() {
            row.root.frame = NSRect(x: Self.pad, y: y - CGFloat(index + 1) * Self.rowHeight, width: inner, height: Self.rowHeight)
            row.name.frame = NSRect(x: 0, y: 3, width: inner - 48, height: 18)
            row.count.frame = NSRect(x: inner - 48, y: 3, width: 48, height: 18)
        }
    }
}

@MainActor
final class MenuBarPanel: NSPanel, NSWindowDelegate {
    let content = MenuBarContent()
    private(set) var renderedClocks: [MenuBarPolicy.ClockRow] = []
    private(set) var renderedState: MenuBarPopupState = .loading
    var onDismiss: ((Bool) -> Void)?

    override var canBecomeKey: Bool { true }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: MenuBarContent.width, height: MenuBarContent.height(rowCount: 1)),
                   styleMask: [.borderless, .fullSizeContentView], backing: .buffered, defer: false)
        delegate = self
        configureFloatingPanel()
        contentView = content
    }

    func render(clocks: [MenuBarPolicy.ClockRow], state: MenuBarPopupState) -> CGFloat {
        renderedClocks = clocks
        renderedState = state
        return content.render(clocks: clocks, state: state)
    }

    func place(below anchor: NSRect?, height: CGFloat) {
        let reference = anchor ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: MenuBarContent.width, height: height)
        let visible = (screenFor(point: NSPoint(x: reference.midX, y: reference.midY))?.visibleFrame ?? reference).insetBy(dx: 8, dy: 8)
        let width = MenuBarContent.width
        let x = anchor != nil ? min(max(reference.midX - width / 2, visible.minX), max(visible.minX, visible.maxX - width)) : max(visible.minX, visible.maxX - width)
        let y = anchor != nil ? min(max(reference.minY - 6 - height, visible.minY), max(visible.minY, visible.maxY - height)) : max(visible.minY, visible.maxY - height)
        setFrame(NSRect(x: x.rounded(), y: y.rounded(), width: width, height: height), display: true)
        content.place(height: height)
    }

    func resizeKeepingTop(height: CGFloat) {
        guard abs(frame.height - height) >= 0.5 else { return }
        let visible = (screen?.visibleFrame ?? screenFor(point: NSPoint(x: frame.midX, y: frame.midY))?.visibleFrame ?? frame).insetBy(dx: 8, dy: 8)
        let y = min(max(frame.maxY - height, visible.minY), max(visible.minY, visible.maxY - height))
        setFrame(NSRect(x: frame.minX, y: y.rounded(), width: MenuBarContent.width, height: height), display: true)
        content.place(height: height)
    }

    func windowDidResignKey(_: Notification) {
        if isVisible { onDismiss?(true) }
    }

    override func keyDown(with event: NSEvent) {
        if case .dismiss = keyAction(event) {
            onDismiss?(false)
            return
        }
        super.keyDown(with: event)
    }

    required init?(coder _: NSCoder) { nil }
}

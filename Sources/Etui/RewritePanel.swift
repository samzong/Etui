import AppKit
import Carbon

@MainActor
final class RewritePanel: NSPanel, NSWindowDelegate, NSTextFieldDelegate {
    private let clipboard: Clipboard
    private let content = RewriteContent()
    private var snapshot: SelectionSnapshot?
    private var currentResult: String?
    private var task: Task<Void, Never>?
    private var commands: [RewriteCommand] = []
    private var filtered: [RewriteCommand] = []
    private var suggestionRows: [SuggestionRow] = []
    private var selectedSuggestion = 0
    private var manualOnly = false
    private var ignoreResign = false
    private(set) var isApplying = false
    private var sessionGeneration: UInt64 = 0
    private var statusMessage = ""
    private var statusIsError = false
    var onDismiss: (() -> Void)?

    override var canBecomeKey: Bool { true }

    init(clipboard: Clipboard) {
        self.clipboard = clipboard
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: RewriteLayout.width, height: RewriteLayout.barHeight),
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        delegate = self
        configureFloatingPanel()
        isMovableByWindowBackground = true
        contentView = content
        content.inputField.delegate = self
        content.sendButton.target = self
        content.sendButton.action = #selector(submitClicked)
        content.cancelButton.target = self
        content.cancelButton.action = #selector(cancelClicked)
        content.applyButton.target = self
        content.applyButton.action = #selector(applyClicked)
    }

    required init?(coder _: NSCoder) {
        nil
    }

    var hasDisplayedResult: Bool { currentResult != nil }
    var isSendButtonHidden: Bool { content.sendButton.isHidden }
    var isApplyButtonHidden: Bool { content.applyButton.isHidden }
    var isCancelButtonHidden: Bool { content.cancelButton.isHidden }
    var isStatusLabelHidden: Bool { content.statusLabel.isHidden }
    var visibleStatusText: String { content.statusLabel.stringValue }
    var inputFieldFrame: NSRect { content.inputField.frame }
    var sendButtonFrame: NSRect { content.sendButton.frame }
    var applyButtonFrame: NSRect { content.applyButton.frame }
    var cancelButtonFrame: NSRect { content.cancelButton.frame }
    var suggestionsFrame: NSRect { content.suggestionsView.frame }
    var statusLabelFrame: NSRect { content.statusLabel.frame }
    var suggestionCount: Int { suggestionRows.count }

    func loadCommandsForTesting(_ list: [RewriteCommand]) {
        commands = list
    }

    func present(for selection: SelectionSnapshot) {
        sessionGeneration &+= 1
        task?.cancel()
        task = nil
        isApplying = false
        snapshot = selection
        currentResult = nil
        manualOnly = false
        statusMessage = ""
        statusIsError = false
        commands = RewriteCommands.load()
        clearSuggestions()

        content.inputField.stringValue = ""
        content.inputField.placeholderString = "Describe your change or type /"
        content.inputField.isEnabled = true
        content.resultView.string = ""
        content.statusLabel.stringValue = ""
        content.sendButton.isHidden = true
        content.spinner.stopAnimation(nil)
        content.spinner.isHidden = true
        content.cancelButton.isHidden = true
        content.applyButton.isHidden = true
        content.applyButton.title = "Update"

        let height = content.layoutAll(suggestionRows: [], hasResult: false, hasStatus: false)
        let anchorPoint = selection.bounds.map { NSPoint(x: $0.midX, y: $0.midY) } ?? NSEvent.mouseLocation
        let visible = screenFor(point: anchorPoint)?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = RewriteLayout.panelOrigin(near: selection.bounds, size: NSSize(width: RewriteLayout.width, height: height), visible: visible)
        setFrame(NSRect(origin: origin, size: NSSize(width: RewriteLayout.width, height: height)), display: true)

        ignoreResign = true
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(content.inputField)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.ignoreResign = false
        }
    }

    func dismiss(hiding: Bool = true) {
        sessionGeneration &+= 1
        task?.cancel()
        task = nil
        isApplying = false
        clearSuggestions()
        snapshot = nil
        currentResult = nil
        manualOnly = false
        statusMessage = ""
        statusIsError = false
        if isVisible {
            hiding ? dismissAndHide() : orderOut(nil)
        }
        onDismiss?()
    }

    func windowDidResignKey(_: Notification) {
        guard !ignoreResign, isVisible else { return }
        dismiss(hiding: false)
    }

    override func cancelOperation(_: Any?) {
        dismiss()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isVisible, isKeyWindow,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command),
              [kVK_Return, kVK_ANSI_KeypadEnter].contains(Int(event.keyCode))
        else { return super.performKeyEquivalent(with: event) }
        performPrimaryAction()
        return true
    }

    func controlTextDidChange(_: Notification) {
        updateForInputText(content.inputField.stringValue)
    }

    func updateForInputText(_ text: String) {
        if statusIsError {
            statusMessage = ""
            statusIsError = false
        }
        if currentResult == nil {
            updateSuggestions(for: text)
        }
        let empty = trim(text).isEmpty
        let busy = !content.spinner.isHidden
        content.sendButton.isHidden = empty || busy
        if currentResult != nil {
            content.cancelButton.isHidden = !empty || busy
            content.applyButton.isHidden = !empty || busy
        }
        relayout()
    }

    func control(_: NSControl, textView _: NSTextView, doCommandBy selector: Selector) -> Bool {
        if !suggestionRows.isEmpty {
            switch selector {
            case #selector(NSResponder.moveUp(_:)):
                moveSuggestion(-1)
                return true
            case #selector(NSResponder.moveDown(_:)):
                moveSuggestion(1)
                return true
            case #selector(NSResponder.insertTab(_:)),
                 #selector(NSResponder.insertNewline(_:)),
                 #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                acceptSuggestion(selectedSuggestion)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                clearSuggestions()
                relayout()
                return true
            default:
                break
            }
        }
        switch selector {
        case #selector(NSResponder.insertNewline(_:)),
             #selector(NSResponder.insertLineBreak(_:)),
             #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            performPrimaryAction()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            dismiss()
            return true
        default:
            return false
        }
    }

    @objc private func submitClicked() {
        submit()
    }

    @objc private func cancelClicked() {
        dismiss()
    }

    @objc private func applyClicked() {
        manualOnly ? copyResultAndDismiss() : applyReplacement()
    }

    private func performPrimaryAction() {
        let instruction = trim(content.inputField.stringValue)
        if !instruction.isEmpty {
            submit()
        } else if currentResult != nil {
            manualOnly ? copyResultAndDismiss() : applyReplacement()
        }
    }

    private func submit() {
        guard let snapshot else { return }
        let instruction = trim(content.inputField.stringValue)
        guard !instruction.isEmpty else { return }

        clearSuggestions()
        task?.cancel()
        statusMessage = ""
        statusIsError = false
        content.inputField.isEnabled = false
        content.sendButton.isHidden = true
        content.cancelButton.isHidden = true
        content.applyButton.isHidden = true
        content.spinner.isHidden = false
        content.spinner.startAnimation(nil)
        relayout()

        let sourceText = currentResult ?? snapshot.text
        let currentCommands = RewriteCommands.load()
        commands = currentCommands
        let urlRequest = Rewriter.request(
            instruction: instruction,
            text: sourceText,
            config: RewriteConfig.load(),
            commands: currentCommands
        )

        task = Task { [weak self] in
            let outcome = await Rewriter.execute(urlRequest)
            guard let self, !Task.isCancelled else { return }
            content.spinner.stopAnimation(nil)
            content.spinner.isHidden = true
            content.inputField.isEnabled = true
            switch outcome {
            case .done(let text):
                showResult(text)
            case .failed(let message):
                showError(message)
            case .pending:
                break
            }
        }
    }

    func showResult(_ text: String) {
        clearSuggestions()
        currentResult = text
        manualOnly = false
        content.resultView.string = text
        content.inputField.stringValue = ""
        content.inputField.placeholderString = "Ask for another edit"
        content.sendButton.isHidden = true
        content.cancelButton.isHidden = false
        content.applyButton.isHidden = false
        content.applyButton.title = "Update"
        if snapshot?.capability == .manualOnly {
            statusMessage = "Etui will verify the selection before applying."
            statusIsError = false
        } else {
            statusMessage = ""
            statusIsError = false
        }
        relayout()
        makeFirstResponder(content.inputField)
    }

    func showError(_ message: String) {
        statusMessage = message
        statusIsError = true
        let empty = trim(content.inputField.stringValue).isEmpty
        content.sendButton.isHidden = empty
        if currentResult != nil {
            content.cancelButton.isHidden = !empty
            content.applyButton.isHidden = !empty
        }
        relayout()
        makeFirstResponder(content.inputField)
    }

    private func applyReplacement() {
        guard !isApplying, let snapshot, let output = currentResult, !output.isEmpty else { return }
        sessionGeneration &+= 1
        let expected = sessionGeneration
        task?.cancel()
        isApplying = true
        ignoreResign = true
        orderOut(nil)
        task = Task { [weak self] in
            guard let self else { return }
            let writer = SelectionWriter.live(clipboard: clipboard)
            let outcome = await writer.apply(output, to: snapshot)
            guard !Task.isCancelled, sessionGeneration == expected else { return }
            isApplying = false
            switch outcome {
            case .appliedDirect, .appliedPaste:
                ignoreResign = false
                dismiss(hiding: false)
            case .needsManualApply:
                presentManualFallback(output, status: "Selection changed. Etui copied the text to the clipboard. Paste it with ⌘V.")
            case .failed:
                presentManualFallback(output, status: "Automatic replace failed. Etui copied the text to the clipboard. Paste it with ⌘V.")
            }
        }
    }

    private func presentManualFallback(_ output: String, status: String) {
        clipboard.place(output)
        currentResult = output
        manualOnly = true
        statusMessage = status
        statusIsError = false
        content.resultView.string = output
        content.inputField.isEnabled = true
        content.cancelButton.isHidden = false
        content.applyButton.isHidden = false
        content.applyButton.title = "Copy"
        content.sendButton.isHidden = true
        content.spinner.stopAnimation(nil)
        content.spinner.isHidden = true
        relayout()
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(content.inputField)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.ignoreResign = false
        }
    }

    private func copyResultAndDismiss() {
        guard let output = currentResult, !output.isEmpty else { return }
        clipboard.place(output)
        dismiss()
    }

    private func updateSuggestions(for text: String) {
        filtered = Array(RewriteCommands.filter(text, commands: commands).prefix(RewriteLayout.maxSuggestions))
        rebuildSuggestions()
    }

    private func rebuildSuggestions() {
        suggestionRows.forEach { $0.removeFromSuperview() }
        suggestionRows = filtered.enumerated().map { index, command in
            let row = SuggestionRow(index: index, command: command) { [weak self] picked in
                self?.acceptSuggestion(picked)
            }
            content.suggestionsView.addSubview(row)
            return row
        }
        selectedSuggestion = 0
        highlightSuggestion()
    }

    private func clearSuggestions() {
        filtered = []
        suggestionRows.forEach { $0.removeFromSuperview() }
        suggestionRows = []
        selectedSuggestion = 0
    }

    private func moveSuggestion(_ delta: Int) {
        guard !suggestionRows.isEmpty else { return }
        selectedSuggestion = (selectedSuggestion + delta + suggestionRows.count) % suggestionRows.count
        highlightSuggestion()
    }

    private func highlightSuggestion() {
        for row in suggestionRows {
            row.setSelected(row.index == selectedSuggestion)
        }
    }

    private func acceptSuggestion(_ index: Int) {
        guard filtered.indices.contains(index) else { return }
        let value = "/\(filtered[index].name) "
        content.inputField.stringValue = value
        content.inputField.currentEditor()?.selectedRange = NSRange(location: (value as NSString).length, length: 0)
        clearSuggestions()
        content.sendButton.isHidden = false
        relayout()
    }

    private func relayout() {
        content.statusLabel.stringValue = statusMessage
        content.statusLabel.textColor = statusIsError ? .systemRed : .secondaryLabelColor
        let height = content.layoutAll(
            suggestionRows: suggestionRows,
            hasResult: currentResult != nil,
            hasStatus: !statusMessage.isEmpty
        )
        let visible = (screen ?? screenFor(point: NSPoint(x: frame.midX, y: frame.midY)) ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let target = RewriteLayout.resizedFrame(current: frame, height: height, visible: visible)
        setFrame(target, display: true)
    }
}

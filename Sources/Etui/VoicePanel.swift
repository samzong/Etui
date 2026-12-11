import AppKit

@MainActor
final class VoiceIndicator {
    private static let size = NSSize(width: 360, height: 44)

    private let panel: NSPanel
    private let dot = NSView(frame: NSRect(x: 18, y: 18, width: 8, height: 8))
    private let label = NSTextField(labelWithString: "")
    private var generation = 0

    init() {
        panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        let root = NSView(frame: NSRect(origin: .zero, size: Self.size))
        let glass = GlassPanel(frame: root.bounds)
        glass.cornerRadius = Self.size.height / 2
        glass.layer?.cornerRadius = Self.size.height / 2
        root.addSubview(glass)

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        root.addSubview(dot)

        label.frame = NSRect(x: 36, y: 12, width: Self.size.width - 36 - 20, height: 20)
        label.font = .systemFont(ofSize: 13)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingHead
        label.cell?.usesSingleLineMode = true
        root.addSubview(label)
        panel.contentView = root
    }

    func showLive(_ text: String) {
        present(text.isEmpty ? "Listening…" : text.replacingOccurrences(of: "\n", with: " "), recording: true)
    }

    func showStatus(_ text: String) {
        present(text, recording: false)
    }

    func flash(_ text: String) {
        present(text, recording: false)
        let expected = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, generation == expected else { return }
            hide()
        }
    }

    func hide() {
        generation &+= 1
        panel.orderOut(nil)
    }

    private func present(_ text: String, recording: Bool) {
        generation &+= 1
        label.stringValue = text
        dot.layer?.backgroundColor = (recording ? NSColor.systemRed : NSColor.controlAccentColor).cgColor
        let visible = screenFor(point: NSEvent.mouseLocation)?.visibleFrame ?? .zero
        panel.setFrameOrigin(NSPoint(x: visible.midX - Self.size.width / 2, y: visible.minY + 48))
        panel.orderFrontRegardless()
    }
}

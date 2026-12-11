import AppKit

@MainActor
private final class BarView: NSView {
    var fillColor: NSColor = .labelColor {
        didSet { needsDisplay = true }
    }

    override var wantsUpdateLayer: Bool {
        true
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder _: NSCoder) {
        nil
    }

    override func updateLayer() {
        layer?.cornerRadius = bounds.width / 2
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = fillColor.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

@MainActor
final class VoiceIndicator {
    private static let barCount = 5
    private static let barWidth: CGFloat = 3
    private static let barGap: CGFloat = 4
    private static let height: CGFloat = 32
    private static let barWeights: [CGFloat] = [0.5, 0.8, 1, 0.8, 0.5]
    private static let minBar: CGFloat = 4
    private static let maxBar: CGFloat = 18

    private let panel: NSPanel
    private let root = NSView()
    private let glass = NSGlassEffectView(frame: .zero)
    private let bars: [BarView]
    private let label = NSTextField(labelWithString: "")
    private var generation = 0
    private var shown: CGFloat = 0
    private var timer: Timer?
    private var phase: CGFloat = 0

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 76, height: Self.height),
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

        glass.style = .regular
        glass.tintColor = nil
        glass.cornerRadius = Self.height / 2
        glass.wantsLayer = true
        glass.layer?.masksToBounds = true
        glass.layer?.cornerRadius = Self.height / 2
        glass.layer?.cornerCurve = .continuous
        root.addSubview(glass)

        bars = (0 ..< Self.barCount).map { _ in BarView() }
        bars.forEach(root.addSubview)

        label.font = .systemFont(ofSize: 12)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.cell?.usesSingleLineMode = true
        root.addSubview(label)
        panel.contentView = root
    }

    func showListening() {
        stopTimer()
        show(width: 76, bars: true, color: .controlAccentColor)
        shown = 0
        layoutBars { _, _ in Self.minBar }
    }

    func setLevel(_ level: Float) {
        guard timer == nil, !bars[0].isHidden else { return }
        shown = max(CGFloat(level), shown * 0.8)
        layoutBars { _, weight in Self.minBar + (Self.maxBar - Self.minBar) * min(1, shown) * weight }
    }

    func showProcessing() {
        stopTimer()
        show(width: 76, bars: true, color: .systemIndigo)
        phase = 0
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        tick()
    }

    func showStatus(_ text: String) {
        stopTimer()
        label.stringValue = text
        label.sizeToFit()
        let width = min(320, label.frame.width + 28)
        show(width: width, bars: false, color: .labelColor)
        label.frame = NSRect(x: 14, y: (Self.height - label.frame.height) / 2, width: width - 28, height: label.frame.height)
    }

    func flash(_ text: String) {
        showStatus(text)
        let expected = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, generation == expected else { return }
            hide()
        }
    }

    func hide() {
        generation &+= 1
        stopTimer()
        panel.orderOut(nil)
    }

    private func tick() {
        phase += 0.25
        layoutBars { index, weight in
            let wave = (sin(phase + CGFloat(index) * 0.9) + 1) / 2
            return Self.minBar + (Self.maxBar - Self.minBar) * (0.25 + 0.75 * wave) * weight
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func show(width: CGFloat, bars showBars: Bool, color: NSColor) {
        generation &+= 1
        let size = NSSize(width: width, height: Self.height)
        root.frame = NSRect(origin: .zero, size: size)
        glass.frame = root.bounds
        bars.forEach { $0.isHidden = !showBars }
        label.isHidden = showBars
        for bar in bars {
            bar.fillColor = color
        }
        let visible = screenFor(point: NSEvent.mouseLocation)?.visibleFrame ?? .zero
        panel.setFrame(
            NSRect(x: visible.midX - width / 2, y: visible.minY + 24, width: width, height: Self.height),
            display: true
        )
        panel.orderFrontRegardless()
    }

    private func layoutBars(_ height: (Int, CGFloat) -> CGFloat) {
        let total = CGFloat(Self.barCount) * Self.barWidth + CGFloat(Self.barCount - 1) * Self.barGap
        var x = (root.bounds.width - total) / 2
        for (index, bar) in bars.enumerated() {
            let h = height(index, Self.barWeights[index])
            bar.frame = NSRect(x: x, y: (Self.height - h) / 2, width: Self.barWidth, height: h)
            x += Self.barWidth + Self.barGap
        }
    }
}

import AppKit
import ApplicationServices

struct TextRange: Equatable, Sendable {
    var location: Int
    var length: Int

    var isValid: Bool {
        location >= 0 && length >= 0 && location <= Int.max - length
    }

    func nsRange(in text: NSString) -> NSRange? {
        guard isValid else { return nil }
        let range = NSRange(location: location, length: length)
        return NSMaxRange(range) <= text.length ? range : nil
    }
}

struct TextMarkerProof: Equatable, Sendable {
    var start: Data
    var end: Data
}

enum SelectionProof: Equatable, Sendable {
    case exactRange(TextRange)
    case textMarker(TextMarkerProof)
    case currentSelection(pid: Int32, text: String)
    case unproven

    var isProven: Bool {
        switch self {
        case .unproven: false
        case .exactRange, .textMarker, .currentSelection: true
        }
    }

    func capability(writable: Bool) -> WritebackCapability {
        switch self {
        case .exactRange: writable ? .directAX : .paste
        case .textMarker, .currentSelection: .paste
        case .unproven: .manualOnly
        }
    }
}

enum WritebackCapability: Equatable, Sendable {
    case directAX
    case paste
    case manualOnly
}

enum WritebackOutcome: Equatable, Sendable {
    case appliedDirect
    case appliedPaste
    case needsManualApply
    case failed
}

struct SelectionSnapshot: @unchecked Sendable {
    var element: AXUIElement?
    var pid: Int32
    var bundleID: String?
    var text: String
    var range: TextRange
    var bounds: CGRect?
    var isSecure: Bool
    var isWritable: Bool
    var proof: SelectionProof
    var capability: WritebackCapability
    var fieldText: String?

    var isValid: Bool {
        !text.isEmpty && !trim(text).isEmpty && range.length > 0 && range.isValid && !isSecure
    }
}

enum Selection {
    private static let maxCandidates = 64
    private static let maxChildrenPerNode = 32

    static func primaryScreenHeight() -> CGFloat {
        let screens = NSScreen.screens
        return (screens.first { $0.frame.origin == .zero } ?? screens.first)?.frame.maxY ?? 0
    }

    static func appKitRect(fromAX rect: CGRect, primaryHeight: CGFloat? = nil) -> CGRect {
        let height = primaryHeight ?? primaryScreenHeight()
        return CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
    }

    static func mouseBounds() -> CGRect {
        CGRect(origin: NSEvent.mouseLocation, size: .zero)
    }

    static func uniqueRange(of selected: String, in field: String?) -> TextRange? {
        guard let field, !field.isEmpty else { return nil }
        let nsField = field as NSString
        let nsSelected = selected as NSString
        guard nsSelected.length > 0 else { return nil }
        let first = nsField.range(of: selected)
        guard first.location != NSNotFound else { return nil }
        let nextStart = first.location + 1
        if nextStart < nsField.length {
            let tail = NSRange(location: nextStart, length: nsField.length - nextStart)
            if nsField.range(of: selected, options: [], range: tail).location != NSNotFound {
                return nil
            }
        }
        return TextRange(location: first.location, length: first.length)
    }

    static func readFocused(skippingSelf: Bool = true) -> SelectionSnapshot? {
        guard AXIsProcessTrusted() else { return nil }
        if skippingSelf,
           NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        {
            return nil
        }
        let systemWide = AXUIElementCreateSystemWide()
        guard let focused = axElement(systemWide, kAXFocusedUIElementAttribute) else { return nil }
        for element in candidates(from: focused) {
            if let snapshot = readSnapshot(element: element, fallback: focused, skippingSelf: skippingSelf) {
                return snapshot
            }
        }
        return nil
    }

    static func validateAX(_ snapshot: SelectionSnapshot) -> SelectionSnapshot? {
        guard snapshot.proof.isProven,
              let current = readFocused(skippingSelf: false),
              current.pid == snapshot.pid,
              current.text == snapshot.text
        else { return nil }
        switch (snapshot.proof, current.proof) {
        case let (.exactRange(lhs), .exactRange(rhs)) where lhs == rhs:
            return current
        case let (.textMarker(lhs), .textMarker(rhs)) where lhs == rhs:
            return current
        case let (.currentSelection(lPid, lText), .currentSelection(rPid, rText)) where lPid == rPid && lText == rText:
            return current
        default:
            return nil
        }
    }

    private static func readSnapshot(element: AXUIElement, fallback: AXUIElement, skippingSelf: Bool) -> SelectionSnapshot? {
        let range = axSelectedRange(element)
        let marker = axSelectedTextMarkerRange(element)
        let fieldText = axString(element, kAXValueAttribute)
        let text: String? = if let range, range.length > 0 {
            axSelectedText(element, range: range)
        } else if let marker {
            axSelectedText(element, marker: marker)
        } else {
            axString(element, kAXSelectedTextAttribute)
        }
        guard let text, !trim(text).isEmpty else { return nil }
        let pid = axPid(element) ?? axPid(fallback) ?? 0
        if skippingSelf, pid == ProcessInfo.processInfo.processIdentifier {
            return nil
        }
        let proof: SelectionProof
        let effectiveRange: TextRange
        if let range, range.length > 0 {
            proof = .exactRange(range)
            effectiveRange = range
        } else if let unique = uniqueRange(of: text, in: fieldText) {
            proof = .exactRange(unique)
            effectiveRange = unique
        } else if let marker {
            proof = .textMarker(marker)
            effectiveRange = TextRange(location: 0, length: (text as NSString).length)
        } else {
            proof = .unproven
            effectiveRange = TextRange(location: 0, length: (text as NSString).length)
        }
        let axBounds: CGRect? = switch proof {
        case let .exactRange(r):
            axRangeBounds(element, range: r) ?? axElementBounds(element) ?? axElementBounds(fallback)
        case let .textMarker(m):
            axMarkerBounds(element, marker: m) ?? axElementBounds(element) ?? axElementBounds(fallback)
        case .currentSelection, .unproven:
            axElementBounds(element) ?? axElementBounds(fallback)
        }
        let secure = axIsSecure(element) || axIsSecure(fallback)
        let writable = axIsWritable(element) || axIsWritable(fallback)
        let bundleID = pid != 0 ? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier : nil
        let snapshot = SelectionSnapshot(
            element: element,
            pid: pid,
            bundleID: bundleID,
            text: text,
            range: effectiveRange,
            bounds: axBounds.map { appKitRect(fromAX: $0) },
            isSecure: secure,
            isWritable: writable,
            proof: proof,
            capability: proof.capability(writable: writable),
            fieldText: fieldText
        )
        return snapshot.isValid ? snapshot : nil
    }

    private static func candidates(from focused: AXUIElement) -> [AXUIElement] {
        var ordered: [AXUIElement] = []
        var seen = Set<OpaquePointer>()
        func add(_ element: AXUIElement?) {
            guard ordered.count < maxCandidates, let element else { return }
            let ptr = OpaquePointer(Unmanaged.passUnretained(element).toOpaque())
            if seen.insert(ptr).inserted {
                ordered.append(element)
            }
        }
        add(focused)
        var parent = axElement(focused, kAXParentAttribute)
        for _ in 0 ..< 4 {
            add(parent)
            parent = parent.flatMap { axElement($0, kAXParentAttribute) }
        }
        let seeds = ordered
        for element in seeds {
            guard ordered.count < maxCandidates else { break }
            for child in descendants(of: element, depth: 3, budget: maxCandidates - ordered.count) {
                add(child)
                if ordered.count >= maxCandidates { break }
            }
        }
        return ordered
    }

    private static func descendants(of element: AXUIElement, depth: Int, budget: Int) -> [AXUIElement] {
        guard depth > 0, budget > 0 else { return [] }
        let children = Array(((attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []).prefix(min(maxChildrenPerNode, budget)))
        var result: [AXUIElement] = []
        result.reserveCapacity(min(budget, children.count))
        for child in children {
            guard result.count < budget else { break }
            result.append(child)
            let remaining = budget - result.count
            if remaining > 0 {
                result.append(contentsOf: descendants(of: child, depth: depth - 1, budget: remaining))
            }
        }
        return result
    }

    static func axElement(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        guard let raw = attribute(element, name), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(raw, to: AXUIElement.self)
    }

    static func axString(_ element: AXUIElement, _ name: String) -> String? {
        attribute(element, name) as? String
    }

    static func axPid(_ element: AXUIElement) -> Int32? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    static func axIsSettable(_ element: AXUIElement, _ name: String) -> Bool {
        var settable: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    static func axIsWritable(_ element: AXUIElement) -> Bool {
        axIsSettable(element, kAXSelectedTextAttribute) || axIsSettable(element, kAXValueAttribute)
    }

    static func axIsSecure(_ element: AXUIElement) -> Bool {
        axString(element, kAXSubroleAttribute) == kAXSecureTextFieldSubrole
            || (attribute(element, "AXValueProtected") as? Bool) == true
            || (attribute(element, "AXProtectedContent") as? Bool) == true
    }

    static func axSetRange(_ element: AXUIElement, _ name: String, _ range: CFRange) -> Bool {
        var copy = range
        guard let value = AXValueCreate(.cfRange, &copy) else { return false }
        return AXUIElementSetAttributeValue(element, name as CFString, value) == .success
    }

    static func makeTextMarkerRange(_ proof: TextMarkerProof) -> AXTextMarkerRange? {
        guard let start = makeTextMarker(proof.start), let end = makeTextMarker(proof.end) else { return nil }
        return AXTextMarkerRangeCreate(nil, start, end)
    }

    private static func axSelectedRange(_ element: AXUIElement) -> TextRange? {
        guard let raw = attribute(element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(raw) == AXValueGetTypeID()
        else { return nil }
        var range = CFRange()
        guard AXValueGetValue(unsafeDowncast(raw, to: AXValue.self), .cfRange, &range) else { return nil }
        let result = TextRange(location: range.location, length: range.length)
        return result.isValid ? result : nil
    }

    private static func axSelectedText(_ element: AXUIElement, range: TextRange) -> String? {
        if let text = axString(element, kAXSelectedTextAttribute), !text.isEmpty {
            return text
        }
        var cfRange = CFRange(location: range.location, length: range.length)
        if let param = AXValueCreate(.cfRange, &cfRange),
           let text: String = axParameterized(element, kAXStringForRangeParameterizedAttribute, param: param),
           !text.isEmpty
        {
            return text
        }
        guard let value = axString(element, kAXValueAttribute) else { return nil }
        let nsValue = value as NSString
        guard let nsRange = range.nsRange(in: nsValue) else { return nil }
        return nsValue.substring(with: nsRange)
    }

    private static func axSelectedText(_ element: AXUIElement, marker: TextMarkerProof) -> String? {
        if let markerRange = makeTextMarkerRange(marker),
           let text: String = axParameterized(element, "AXStringForTextMarkerRange", param: markerRange),
           !text.isEmpty
        {
            return text
        }
        if let text = axString(element, kAXSelectedTextAttribute), !text.isEmpty {
            return text
        }
        return nil
    }

    private static func axSelectedTextMarkerRange(_ element: AXUIElement) -> TextMarkerProof? {
        guard let raw = attribute(element, "AXSelectedTextMarkerRange"),
              CFGetTypeID(raw) == AXTextMarkerRangeGetTypeID()
        else { return nil }
        let range = raw as! AXTextMarkerRange
        let start = AXTextMarkerRangeCopyStartMarker(range)
        let end = AXTextMarkerRangeCopyEndMarker(range)
        let startLen = AXTextMarkerGetLength(start)
        let endLen = AXTextMarkerGetLength(end)
        guard startLen > 0, endLen > 0 else { return nil }
        return TextMarkerProof(
            start: Data(bytes: AXTextMarkerGetBytePtr(start), count: startLen),
            end: Data(bytes: AXTextMarkerGetBytePtr(end), count: endLen)
        )
    }

    private static func makeTextMarker(_ data: Data) -> AXTextMarker? {
        guard !data.isEmpty else { return nil }
        return data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return nil }
            return AXTextMarkerCreate(nil, base.assumingMemoryBound(to: UInt8.self), buffer.count)
        }
    }

    private static func axRangeBounds(_ element: AXUIElement, range: TextRange) -> CGRect? {
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let param = AXValueCreate(.cfRange, &cfRange),
              let rect = axParameterizedRect(element, kAXBoundsForRangeParameterizedAttribute, param: param),
              !rect.isNull, !rect.isEmpty
        else { return nil }
        return rect
    }

    private static func axMarkerBounds(_ element: AXUIElement, marker: TextMarkerProof) -> CGRect? {
        guard let param = makeTextMarkerRange(marker),
              let rect = axParameterizedRect(element, "AXBoundsForTextMarkerRange", param: param),
              !rect.isNull, !rect.isEmpty
        else { return nil }
        return rect
    }

    private static func axElementBounds(_ element: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let rawPos = attribute(element, kAXPositionAttribute),
              let rawSize = attribute(element, kAXSizeAttribute),
              CFGetTypeID(rawPos) == AXValueGetTypeID(),
              CFGetTypeID(rawSize) == AXValueGetTypeID(),
              AXValueGetValue(unsafeDowncast(rawPos, to: AXValue.self), .cgPoint, &origin),
              AXValueGetValue(unsafeDowncast(rawSize, to: AXValue.self), .cgSize, &size)
        else { return nil }
        let rect = CGRect(origin: origin, size: size)
        return rect.isEmpty ? nil : rect
    }

    private static func axParameterized<T>(_ element: AXUIElement, _ name: String, param: CFTypeRef) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, name as CFString, param, &value) == .success else {
            return nil
        }
        return value as? T
    }

    private static func axParameterizedRect(_ element: AXUIElement, _ name: String, param: CFTypeRef) -> CGRect? {
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, name as CFString, param, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID()
        else { return nil }
        var rect = CGRect.zero
        return AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cgRect, &rect) ? rect : nil
    }
}

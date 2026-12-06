import AppKit
import ApplicationServices

extension Selection {
    static func restoreAX(_ snapshot: SelectionSnapshot) -> Bool {
        guard let element = snapshot.element else { return false }
        switch snapshot.proof {
        case let .exactRange(range):
            guard axIsSettable(element, kAXSelectedTextRangeAttribute) else { return false }
            return axSetRange(element, kAXSelectedTextRangeAttribute, CFRange(location: range.location, length: range.length))
        case let .textMarker(proof):
            guard axIsSettable(element, "AXSelectedTextMarkerRange"),
                  let markerRange = makeTextMarkerRange(proof)
            else { return false }
            return AXUIElementSetAttributeValue(element, "AXSelectedTextMarkerRange" as CFString, markerRange) == .success
        case .currentSelection, .unproven:
            return false
        }
    }

    static func splicedField(_ field: String, range: TextRange, expected: String, replacement: String) -> String? {
        let nsField = field as NSString
        guard let nsRange = range.nsRange(in: nsField),
              nsField.substring(with: nsRange) == expected
        else { return nil }
        return nsField.replacingCharacters(in: nsRange, with: replacement)
    }

    static func writeDirect(_ replacement: String, to snapshot: SelectionSnapshot) -> Bool {
        guard let element = snapshot.element else { return false }
        if AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, replacement as CFTypeRef) == .success {
            return true
        }
        guard let currentValue = axString(element, kAXValueAttribute),
              let updated = splicedField(currentValue, range: snapshot.range, expected: snapshot.text, replacement: replacement)
        else { return false }
        guard AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, updated as CFTypeRef) == .success else {
            return false
        }
        _ = axSetRange(
            element,
            kAXSelectedTextRangeAttribute,
            CFRange(location: snapshot.range.location + (replacement as NSString).length, length: 0)
        )
        return true
    }

    @MainActor
    static func readClipboard(
        clipboard: Clipboard,
        expected: SelectionSnapshot? = nil,
        skippingSelf: Bool = true
    ) async -> SelectionSnapshot? {
        guard AXIsProcessTrusted(), !clipboard.isSuspended else { return nil }
        if skippingSelf,
           NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        {
            return nil
        }
        let systemWide = AXUIElementCreateSystemWide()
        let preFocused = axElement(systemWide, kAXFocusedUIElementAttribute)
        if preFocused.map(axIsSecure) == true {
            return nil
        }
        return await clipboard.withSuspended {
            let board = NSPasteboard.general
            let saved = clipboard.snapshotPasteboard(board)
            let before = board.changeCount
            Clipboard.synthesize(Clipboard.copyKey)
            var changed = false
            for _ in 0 ..< 12 {
                try? await Task.sleep(for: .milliseconds(20))
                if board.changeCount != before {
                    changed = true
                    break
                }
            }
            guard changed else { return nil }
            let copiedCount = board.changeCount
            let concealed = Clipboard.isConcealed(board)
            let text = concealed ? nil : board.string(forType: .string)
            if board.changeCount == copiedCount {
                clipboard.restorePasteboard(saved, to: board)
            }
            guard !concealed, let text, !trim(text).isEmpty else { return nil }
            let front = NSWorkspace.shared.frontmostApplication
            let pid = front?.processIdentifier ?? 0
            if let expected, expected.pid != 0, pid != expected.pid {
                return nil
            }
            let focused = axElement(systemWide, kAXFocusedUIElementAttribute) ?? preFocused
            let isSecure = focused.map(axIsSecure) ?? false
            let fieldText = focused.flatMap { axString($0, kAXValueAttribute) }
            let exact = uniqueRange(of: text, in: fieldText)
            let isWritable = focused.map(axIsWritable) ?? false
            let proof: SelectionProof
            let capability: WritebackCapability
            if let exact {
                proof = .exactRange(exact)
                capability = proof.capability(writable: isWritable)
            } else if expected != nil {
                proof = .currentSelection(pid: pid, text: text)
                capability = .paste
            } else {
                proof = .unproven
                capability = .manualOnly
            }
            let range = exact ?? TextRange(location: 0, length: (text as NSString).length)
            let snapshot = SelectionSnapshot(
                element: focused,
                pid: pid,
                bundleID: front?.bundleIdentifier,
                text: text,
                range: range,
                bounds: mouseBounds(),
                isSecure: isSecure,
                isWritable: isWritable,
                proof: proof,
                capability: capability,
                fieldText: fieldText
            )
            return snapshot.isValid ? snapshot : nil
        }
    }

    @MainActor
    static func validateClipboard(_ snapshot: SelectionSnapshot, clipboard: Clipboard) async -> SelectionSnapshot? {
        guard let current = await readClipboard(clipboard: clipboard, expected: snapshot, skippingSelf: false),
              current.pid == snapshot.pid,
              current.text == snapshot.text
        else { return nil }
        return current
    }

    @MainActor
    static func writePaste(_ replacement: String, to snapshot: SelectionSnapshot, clipboard: Clipboard) async -> Bool {
        guard !clipboard.isSuspended,
              snapshot.capability != .manualOnly,
              snapshot.pid != 0,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == snapshot.pid
        else { return false }
        return await clipboard.withSuspended {
            let board = NSPasteboard.general
            let saved = clipboard.snapshotPasteboard(board)
            board.clearContents()
            board.setString(replacement, forType: .string)
            let owned = board.changeCount
            Clipboard.synthesize(Clipboard.pasteKey)
            try? await Task.sleep(for: .milliseconds(200))
            if board.changeCount == owned {
                clipboard.restorePasteboard(saved, to: board)
            }
            return true
        }
    }

    @MainActor
    static func writeSafeField(_ replacement: String, to snapshot: SelectionSnapshot, clipboard: Clipboard) async -> Bool {
        guard !clipboard.isSuspended,
              let fieldText = snapshot.fieldText,
              case let .exactRange(range) = snapshot.proof,
              let updated = splicedField(fieldText, range: range, expected: snapshot.text, replacement: replacement),
              snapshot.pid != 0,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == snapshot.pid
        else { return false }
        return await clipboard.withSuspended {
            let board = NSPasteboard.general
            let saved = clipboard.snapshotPasteboard(board)
            Clipboard.synthesize(Clipboard.selectAllKey)
            try? await Task.sleep(for: .milliseconds(50))
            let before = board.changeCount
            Clipboard.synthesize(Clipboard.copyKey)
            try? await Task.sleep(for: .milliseconds(200))
            guard board.changeCount != before else { return false }
            let copiedCount = board.changeCount
            guard board.string(forType: .string) == fieldText,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == snapshot.pid
            else {
                if board.changeCount == copiedCount {
                    clipboard.restorePasteboard(saved, to: board)
                }
                return false
            }
            board.clearContents()
            board.setString(updated, forType: .string)
            let owned = board.changeCount
            Clipboard.synthesize(Clipboard.selectAllKey)
            try? await Task.sleep(for: .milliseconds(50))
            Clipboard.synthesize(Clipboard.pasteKey)
            try? await Task.sleep(for: .milliseconds(200))
            if board.changeCount == owned {
                clipboard.restorePasteboard(saved, to: board)
            }
            return true
        }
    }
}

struct SelectionWriter {
    var activate: @MainActor (Int32) async -> Void
    var validateAX: (SelectionSnapshot) -> SelectionSnapshot?
    var restoreAX: (SelectionSnapshot) -> Bool
    var validateClipboard: @MainActor (SelectionSnapshot) async -> SelectionSnapshot?
    var applyDirect: (String, SelectionSnapshot) -> Bool
    var applyPaste: @MainActor (String, SelectionSnapshot) async -> Bool
    var applySafeField: @MainActor (String, SelectionSnapshot) async -> Bool

    static func live(clipboard: Clipboard) -> SelectionWriter {
        SelectionWriter(
            activate: { pid in
                guard pid != 0, let app = NSRunningApplication(processIdentifier: pid) else { return }
                if app.isActive { return }
                app.activate()
                try? await Task.sleep(for: .milliseconds(80))
            },
            validateAX: { Selection.validateAX($0) },
            restoreAX: { Selection.restoreAX($0) },
            validateClipboard: { await Selection.validateClipboard($0, clipboard: clipboard) },
            applyDirect: { Selection.writeDirect($0, to: $1) },
            applyPaste: { await Selection.writePaste($0, to: $1, clipboard: clipboard) },
            applySafeField: { await Selection.writeSafeField($0, to: $1, clipboard: clipboard) }
        )
    }

    @MainActor
    func apply(_ output: String, to snapshot: SelectionSnapshot) async -> WritebackOutcome {
        await activate(snapshot.pid)
        let validated: SelectionSnapshot?
        if snapshot.proof.isProven, let direct = validateAX(snapshot) {
            validated = direct
        } else if needsRestore(snapshot.proof) {
            if restoreAX(snapshot) {
                try? await Task.sleep(for: .milliseconds(80))
                if let restored = validateAX(snapshot) {
                    validated = restored
                } else {
                    validated = await validateClipboard(snapshot)
                }
            } else {
                validated = await validateClipboard(snapshot)
            }
        } else {
            validated = await validateClipboard(snapshot)
        }
        guard let target = validated else {
            return await applySafeField(output, snapshot) ? .appliedPaste : .needsManualApply
        }
        if target.capability == .directAX, applyDirect(output, target) {
            return .appliedDirect
        }
        guard target.capability == .paste || target.capability == .directAX else {
            return .needsManualApply
        }
        return await applyPaste(output, target) ? .appliedPaste : .failed
    }

    private func needsRestore(_ proof: SelectionProof) -> Bool {
        switch proof {
        case .exactRange, .textMarker: true
        case .currentSelection, .unproven: false
        }
    }
}

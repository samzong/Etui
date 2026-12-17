import AppKit
import Foundation
import Testing

@testable import Etui

private func makeRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("etui-checks-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func writeBundle(_ root: URL, _ path: String, _ values: [String: Any]) throws {
    let info = root.appendingPathComponent(path).appendingPathComponent("Contents/Info.plist")
    try FileManager.default.createDirectory(at: info.deletingLastPathComponent(), withIntermediateDirectories: true)
    try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: info)
}

private func sent(_ request: URLRequest) throws -> [String: Any] {
    let body = try #require(request.httpBody)
    return try #require((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])
}

private func app(_ id: String, _ name: String) -> Entry {
    Entry(id: id, name: name, aliases: [], path: "/Applications/\(name).app", kind: .app)
}

private actor SleepBackend {
    enum Outcome { case apply, cancel, reject, ignore }
    var enabled = false
    var outcome: Outcome = .apply

    func configure(_ enabled: Bool, _ outcome: Outcome = .apply) {
        self.enabled = enabled
        self.outcome = outcome
    }

    func read() -> Bool { enabled }

    func write(_ value: Bool) throws -> Bool {
        switch outcome {
        case .apply: enabled = value; return true
        case .cancel: return false
        case .reject: throw SleepSettings.Failure.command("Authorization failed")
        case .ignore: return true
        }
    }
}

@Suite struct Checks {
    @Test func installWaitsForExitAndStartsOnlyTheReplacement() throws {
        let files = FileManager.default
        let root = try makeRoot().resolvingSymlinksInPath()
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let id = "local.etui.install.\(UUID().uuidString)"
        let target = root.appendingPathComponent("Etui.app")
        let installed = target.appendingPathComponent("Contents/MacOS/Etui")
        let events = root.appendingPathComponent("events")
        let hold = root.appendingPathComponent("hold")
        let earlyExit = root.appendingPathComponent("exit")

        func instances() -> [NSRunningApplication] {
            NSRunningApplication.runningApplications(withBundleIdentifier: id).filter {
                $0.executableURL?.resolvingSymlinksInPath() == installed && kill($0.processIdentifier, 0) == 0
            }
        }
        defer {
            for app in instances() { app.forceTerminate() }
            try? files.removeItem(at: root)
        }

        func run(_ tool: String, _ arguments: [String], expectFailure: Bool = false) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/\(tool)")
            process.arguments = arguments
            process.environment = ProcessInfo.processInfo.environment.filter {
                ["HOME", "USER", "TMPDIR", "PATH"].contains($0.key)
            }
            if expectFailure { process.standardError = FileHandle.nullDevice }
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationReason == .exit)
            return process.terminationStatus
        }

        func build(_ name: String) throws -> URL {
            let path = "\(name)/Etui.app"
            try writeBundle(root, path, [
                "CFBundleIdentifier": id, "CFBundleExecutable": "Etui", "CFBundlePackageType": "APPL", "LSUIElement": true,
            ])
            let bundle = root.appendingPathComponent(path)
            let binary = bundle.appendingPathComponent("Contents/MacOS/Etui")
            try files.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fixture = repo.appendingPathComponent("Tests/Install/Fixture.swift")
            try #require(try run("swiftc", ["-D", name, fixture.path, "-o", binary.path]) == 0)
            try #require(try run("codesign", ["-s", "-", bundle.path]) == 0)
            return bundle
        }

        let first = try build("FIRST")
        let second = try build("SECOND")
        let installer = repo.appendingPathComponent("Scripts/Install.swift")
        let stale = root.appendingPathComponent("Stale.swift")
        let source = try String(contentsOf: installer, encoding: .utf8)
        try (source + "\nextension NSRunningApplication { var isTerminated: Bool { false } }\n")
            .write(to: stale, atomically: true, encoding: .utf8)

        try Data().write(to: events)
        try #require(try run("swift", [installer.path, first.path, target.path]) == 0)
        let old = try #require(instances().first?.processIdentifier)
        let original = try files.attributesOfItem(atPath: installed.path)[.systemFileNumber] as? NSNumber
        try Data().write(to: hold)
        try #require(try run("swift", [installer.path, second.path, target.path], expectFailure: true) != 0)
        try #require(instances().map(\.processIdentifier) == [old])
        let current = try files.attributesOfItem(atPath: installed.path)[.systemFileNumber] as? NSNumber
        try #require(original != nil && current == original)
        try #require(files.contentsEqual(atPath: target.path, andPath: first.path))
        try files.removeItem(at: hold)

        try #require(try run("swift", [stale.path, second.path, target.path]) == 0)
        let new = try #require(instances().first?.processIdentifier)
        try #require(instances().map(\.processIdentifier) == [new])
        try #require(new != old && kill(old, 0) == -1 && errno == ESRCH)
        try #require(files.contentsEqual(atPath: target.path, andPath: second.path))
        let launches = try String(contentsOf: events, encoding: .utf8)
        #expect(launches == "launch A \(old)\nrefused A \(old)\nquit A \(old)\nlaunch B \(new)\n")

        try Data().write(to: earlyExit)
        #expect(try run("swift", [installer.path, first.path, target.path], expectFailure: true) != 0)
        let final = try String(contentsOf: events, encoding: .utf8)
        #expect(final.hasPrefix(launches + "quit B \(new)\nlaunch A "))
        #expect(final.split(separator: "\n").count == 6)
    }

    @Test func calculatorEvaluatesCompleteBinaryExpressions() {
        let cases: [(String, String)] = [
            ("2+3*4", "14"),
            ("(2+3)*4", "20"),
            ("-3+5", "2"),
            ("2*-3", "-6"),
            ("0.1+0.2", "0.3"),
            ("1/2", "0.5"),
            ("1.0+0", "1"),
            ("1.20+0", "1.2"),
            ("-0+0", "0"),
            (" 2 +\n 3 ", "5"),
            ("10-3-2", "5"),
            ("8/4/2", "1"),
            ("-((2+3)*4)", "-20"),
            ("2*(-(3+1))", "-8"),
        ]

        for (expression, expected) in cases {
            #expect(Calculator.result(expression) == expected, "\(expression)")
        }
    }

    @Test func calculatorPreservesExactIntegerDigits() {
        let cases: [(String, String)] = [
            ("1000000000000000+1", "1000000000000001"),
            ("1000000000000000+2", "1000000000000002"),
            ("-1000000000000000-1", "-1000000000000001"),
            ("-1000000000000000-2", "-1000000000000002"),
            ("9007199254740992-1", "9007199254740991"),
            ("9007199254740992+0", "9007199254740992"),
            ("-9007199254740992+0", "-9007199254740992"),
        ]

        for (expression, expected) in cases {
            #expect(Calculator.result(expression) == expected, "\(expression)")
        }
    }

    @Test func calculatorRejectsIncompleteOrUnsupportedExpressions() {
        let invalid = [
            "1/0",
            "1+",
            "(1+2",
            "1..2",
            "42",
            "1password",
            "1e2+1",
            "１+2",
            "2(3+4)",
            "(1+2)3",
            "-3",
        ]

        for expression in invalid {
            #expect(Calculator.result(expression) == nil, "\(expression)")
        }

        let overflowingLiteral = String(repeating: "9", count: 400) + "+0"
        #expect(Calculator.result(overflowingLiteral) == nil)
    }

    @Test func calculatorAcceptsExactly128NestedParentheses() {
        let accepted = String(repeating: "(", count: 128) + "1+2" + String(repeating: ")", count: 128)
        let rejected = String(repeating: "(", count: 129) + "1+2" + String(repeating: ")", count: 129)

        #expect(Calculator.result(accepted) == "3")
        #expect(Calculator.result(rejected) == nil)
    }

    @MainActor @Test func closedLidReadsSystemStateAndCancellation() async throws {
        let backend = SleepBackend()
        let lid = ClosedLid(read: { await backend.read() }, write: { try await backend.write($0) })
        try await lid.refresh()
        #expect(lid.state == .disabled)
        try await lid.set(true)
        #expect(lid.state == .enabled)
        await backend.configure(false)
        try await lid.refresh()
        #expect(lid.state == .disabled)
        await backend.configure(false, .cancel)
        try await lid.set(true)
        #expect(lid.state == .disabled)
        await backend.configure(true, .cancel)
        try await lid.set(false)
        #expect(lid.state == .enabled)
    }

    @MainActor @Test func closedLidRejectsUnappliedChanges() async {
        let backend = SleepBackend()
        let lid = ClosedLid(read: { await backend.read() }, write: { try await backend.write($0) })
        for outcome in [SleepBackend.Outcome.reject, .ignore] {
            await backend.configure(false, outcome)
            await #expect(throws: SleepSettings.Failure.self) { try await lid.set(true) }
            #expect(lid.state == .disabled)
        }
        let unreadable = ClosedLid(read: { throw SleepSettings.Failure.unreadable }, write: { _ in true })
        await #expect(throws: SleepSettings.Failure.self) { try await unreadable.set(true) }
        #expect(unreadable.state == .unknown)
    }

    @Test func systemSleepSettingCanBeRead() async throws {
        _ = try await SleepSettings.read()
    }

    @Test func externalDisplayPolicyClosesBuiltinOnlyForEligibleDisplay() {
        let builtin = DisplayState(id: 1, builtin: true, active: true, online: true, mirrored: false, physical: true)
        let external = DisplayState(id: 2, builtin: false, active: true, online: true, mirrored: false, physical: true)
        let cases: [(String, Bool, [DisplayState], Bool?)] = [
            ("eligible external display", true, [builtin, external], false),
            ("sleeping external display", true, [builtin, DisplayState(id: 2, builtin: false, active: false, online: true, mirrored: false, physical: true, asleep: true)], false),
            ("inactive builtin stays disabled with external", true, [DisplayState(id: 1, builtin: true, active: false, online: false, mirrored: false, physical: true), external], false),
            ("inactive builtin restores without external", true, [DisplayState(id: 1, builtin: true, active: false, online: false, mirrored: false, physical: true)], true),
            ("policy disabled", false, [builtin, external], true),
            ("no external display", true, [builtin], true),
            ("virtual display", true, [builtin, DisplayState(id: 3, builtin: false, active: true, online: true, mirrored: false, physical: false)], true),
            ("offline external display", true, [builtin, DisplayState(id: 4, builtin: false, active: true, online: false, mirrored: false, physical: true)], true),
            ("inactive external display", true, [builtin, DisplayState(id: 5, builtin: false, active: false, online: true, mirrored: false, physical: true)], true),
            ("mirrored external display", true, [builtin, DisplayState(id: 6, builtin: false, active: true, online: true, mirrored: true, physical: true)], true),
            ("mirrored builtin", true, [DisplayState(id: 1, builtin: true, active: true, online: true, mirrored: true, physical: true), external], true),
        ]

        for (name, enabled, displays, expected) in cases {
            #expect(DisplayPolicy.desired(enabled: enabled, lidClosed: false, displays: displays) == expected, "\(name)")
        }
    }

    @Test func externalDisplayPolicyDefersWhenLidOrBuiltinIsUnknown() {
        let builtin = DisplayState(id: 1, builtin: true, active: true, online: true, mirrored: false, physical: true)
        let external = DisplayState(id: 2, builtin: false, active: true, online: true, mirrored: false, physical: true)
        let cases: [(String, Bool?, [DisplayState])] = [
            ("closed lid", true, [builtin, external]),
            ("unknown lid state", nil, [builtin, external]),
            ("builtin display missing", false, [external]),
        ]

        for (name, lidClosed, displays) in cases {
            #expect(DisplayPolicy.desired(enabled: true, lidClosed: lidClosed, displays: displays) == nil, "\(name)")
        }
    }

    @Test func missingBuiltinRestoresOnlyWhenItsIdentityWasPreviouslyKnown() {
        let fallback = DisplayState(id: 7, builtin: false, active: true, online: true, mirrored: false, physical: false)
        let external = DisplayState(id: 2, builtin: false, active: true, online: true, mirrored: false, physical: true)
        let cases: [([DisplayState], Bool)] = [([], false), ([fallback], false), ([external], true)]
        for (displays, externalPresent) in cases {
            for enabled in [false, true] {
                for lidClosed: Bool? in [false, true, nil] {
                    #expect(DisplayPolicy.desired(enabled: enabled, lidClosed: lidClosed, displays: displays, builtinKnown: true) == (lidClosed == false && !externalPresent ? true : nil))
                    #expect(DisplayPolicy.desired(enabled: enabled, lidClosed: lidClosed, displays: displays, builtinKnown: false) == nil)
                }
            }
        }
    }

    @Test func builtinRestoreConfiguresOnlyIDsNotAlreadyInTargetState() throws {
        let builtin = DisplayState(id: 1, builtin: true, active: true, online: true, mirrored: false, physical: true)
        let second = DisplayState(id: 8, builtin: true, active: true, online: true, mirrored: false, physical: true)
        for before in [[], [builtin], [builtin, second]] {
            var calls: [CGDirectDisplayID] = []
            try DisplayConfiguration.apply([1, 8], on: true, before: before, configure: { id, enabled in
                #expect(enabled)
                calls.append(id)
                if id == 1 { throw DisplaySystem.Failure.configure("enable", 1001) }
            }, read: { [builtin, second] })
            #expect(calls == [1, 8].filter { id in !before.contains { $0.id == id } })
        }
    }

    @Test func builtinRestoreRequiresListedActiveAndOnlineID() {
        let fallback = DisplayState(id: 7, builtin: false, active: true, online: true, mirrored: false, physical: false)
        let builtin = DisplayState(id: 1, builtin: true, active: true, online: true, mirrored: false, physical: true)
        var offline = builtin
        offline.online = false
        var inactive = builtin
        inactive.active = false
        for after in [[], [fallback], [offline], [inactive]] {
            var called = false
            #expect(throws: DisplaySystem.Failure.self) {
                try DisplayConfiguration.apply([1], on: true, before: [], configure: { id, enabled in
                    #expect(id == 1 && enabled)
                    called = true
                }, read: { after })
            }
            #expect(called)
        }
        #expect(DisplayConfiguration.verified([1], on: true, displays: [builtin]))
        #expect(DisplayConfiguration.verified([1, 8], on: true, displays: [builtin]))
        offline.id = 8
        inactive.id = 8
        #expect(!DisplayConfiguration.verified([1, 8], on: true, displays: [builtin, offline]))
        #expect(!DisplayConfiguration.verified([1, 8], on: true, displays: [builtin, inactive]))
        #expect(!DisplayConfiguration.verified([8], on: true, displays: [builtin]))
        #expect(!DisplayConfiguration.verified([], on: true, displays: [builtin]))
    }

    @Test func builtinRestoreRetryBacksOffThenContinuesEveryFourSeconds() {
        var retry = DisplayRestoreRetry()
        for instant in [0.0, 0.25, 0.75, 1.75, 3.75, 7.75, 11.75, 15.75, 19.75] {
            let early = retry.takeAttempt(at: instant - 0.01)
            #expect(!early)
            let due = retry.takeAttempt(at: instant)
            #expect(due)
        }
        #expect(retry.attempts == 9)
        let delayed = retry.takeAttempt(at: 1000)
        #expect(delayed)
        let repeated = retry.takeAttempt(at: 1000)
        #expect(!repeated)
        let early = retry.takeAttempt(at: 1003.99)
        #expect(!early)
        let due = retry.takeAttempt(at: 1004)
        #expect(due)
    }

    @Test func transientDisplayListCannotPolluteBuiltinCacheOrDecide() {
        let builtin = DisplayState(id: 1, builtin: true, active: true, online: true, mirrored: false, physical: true)
        let external = DisplayState(id: 2, builtin: false, active: true, online: true, mirrored: false, physical: true)
        let transient = [2, 1, 3].map {
            DisplayState(id: CGDirectDisplayID($0), builtin: true, active: true, online: true, mirrored: true, physical: false, asleep: true)
        }
        var main = DisplayBuiltinCache(ids: [], learns: true)
        main.observe([builtin, external])
        var guardian = DisplayBuiltinCache(ids: [1], learns: false)
        for snapshot in [transient, [DisplayState(id: 8, builtin: true, active: true, online: true, mirrored: true, physical: true)],
                         [DisplayState(id: 9, builtin: true, active: true, online: true, mirrored: false, physical: false)]] {
            main.observe(snapshot)
            guardian.observe(snapshot)
            #expect(main.ids == [1])
            #expect(guardian.ids == [1])
        }
        guardian.observe([DisplayState(id: 10, builtin: true, active: true, online: true, mirrored: false, physical: true)])
        #expect(guardian.ids == [1])
        var physicalTransient = transient
        for index in physicalTransient.indices { physicalTransient[index].physical = true }
        for snapshot in [transient, physicalTransient] {
            for enabled in [false, true] {
                #expect(DisplayPolicy.desired(enabled: enabled, lidClosed: false, displays: snapshot, builtinKnown: true) == nil)
            }
            #expect(!DisplayConfiguration.verified([1], on: true, displays: snapshot))
        }
        var recovery = DisplayRecovery()
        recovery.observe([builtin, external], lidClosed: false)
        recovery.failed = true
        recovery.observe(transient, lidClosed: false)
        #expect(recovery.failed)
        recovery.observe([builtin, external], lidClosed: false)
        #expect(recovery.failed)
    }

    @Test func quitStopsGuardianOnlyAfterOpenLidRestoreIsVerified() {
        for lidClosed: Bool? in [false, true, nil] {
            #expect(!DisplayPolicy.canStopGuardian(lidClosed: lidClosed, restoreVerified: false))
            #expect(DisplayPolicy.canStopGuardian(lidClosed: lidClosed, restoreVerified: true) == (lidClosed == false))
        }
    }

    @Test func guardianReevaluatesRestorationWhileParentIsAlive() {
        let builtin = DisplayState(id: 1, builtin: true, active: false, online: false, mirrored: false, physical: true)
        let external = DisplayState(id: 2, builtin: false, active: true, online: true, mirrored: false, physical: true)
        let fallback = DisplayState(id: 7, builtin: false, active: true, online: true, mirrored: false, physical: false)
        for parentGone in [false, true] {
            for snapshot: [DisplayState]? in [nil, [fallback], [builtin], [builtin, external], [external]] {
                let expected = parentGone || snapshot == nil || snapshot == [fallback] || snapshot == [builtin]
                #expect(DisplayPolicy.guardianShouldRestore(parentGone: parentGone, lidClosed: false, displays: snapshot, builtinKnown: true) == expected)
                for lidClosed: Bool? in [true, nil] {
                    #expect(!DisplayPolicy.guardianShouldRestore(parentGone: parentGone, lidClosed: lidClosed, displays: snapshot, builtinKnown: true))
                }
            }
        }
        #expect(DisplayPolicy.guardianShouldRestore(parentGone: false, lidClosed: false, displays: [fallback], builtinKnown: true))
        #expect(!DisplayPolicy.guardianShouldRestore(parentGone: false, lidClosed: false, displays: [builtin, external], builtinKnown: true))
        #expect(DisplayPolicy.guardianShouldRestore(parentGone: true, lidClosed: false, displays: [builtin, external], builtinKnown: true))
    }

    @Test func builtinCacheReplacesStaleIDsOnlyWithSaneIdentities() {
        let builtin = DisplayState(id: 1, builtin: true, active: false, online: false, mirrored: false, physical: true)
        var main = DisplayBuiltinCache(ids: [1, 8], learns: true)
        let guardian = DisplayBuiltinCache(ids: [1, 8], learns: false)
        main.observe([])
        #expect(main.ids == [1, 8])
        main.observe([DisplayState(id: 7, builtin: false, active: true, online: true, mirrored: false, physical: false)])
        #expect(main.ids == [1, 8])
        main.observe([builtin])
        #expect(main.ids == [1])
        #expect(guardian.ids == [1, 8])
        var replacement = builtin
        replacement.id = 10
        main.observe([replacement])
        #expect(main.ids == [10])
    }

    @Test func guardianExplicitStopDoesNotBecomeParentDeath() {
        var control = DisplayGuardianInput.watching
        control.consume(Data([0]))
        #expect(control == .watching)
        control.consume(Data())
        #expect(control == .parentGone)
        control.consume(Data([DisplayGuardianInput.stopByte]))
        #expect(control == .stop)
        control.consume(Data())
        #expect(control == .stop)
        var intentional = DisplayGuardianInput.watching
        intentional.consume(Data([DisplayGuardianInput.stopByte]))
        intentional.consume(Data())
        #expect(intentional == .stop)
    }

    @Test func externalDisplayRecoveryRetriesOnlyWhenContextChanges() {
        var builtin = DisplayState(id: 1, builtin: true, active: false, online: false, mirrored: false, physical: true)
        var external = DisplayState(id: 2, builtin: false, active: true, online: true, mirrored: false, physical: true)
        var recovery = DisplayRecovery()
        recovery.observe([builtin, external], lidClosed: false)
        recovery.failed = true
        builtin.active = true
        builtin.online = true
        recovery.observe([external, builtin], lidClosed: false)
        #expect(recovery.failed)
        external.online = false
        recovery.observe([builtin, external], lidClosed: false)
        #expect(!recovery.failed)
        recovery.failed = true
        recovery.observe([builtin, external], lidClosed: false)
        #expect(recovery.failed)
        recovery.observe([builtin, external], lidClosed: true)
        recovery.failed = true
        recovery.observe([builtin, external], lidClosed: false)
        #expect(!recovery.failed)
    }

    @Test func searchableWindows() {
        let element = AXUIElementCreateApplication(getpid())
        func window(_ pid: pid_t, _ id: CGWindowID, _ title: String, tabs: [String] = []) -> OpenWindow {
            OpenWindow(pid: pid, id: id, element: element, title: title,
                       tabs: tabs.map { (element, $0) })
        }
        let telegram = window(1, 10, "Telegram @ samzong")
        let cursor = [window(2, 20, "launcher"), window(2, 21, "launcher")]
        let notes = [window(3, 30, "Notes"), window(3, 31, "Notes")]
        let combe = window(4, 40, "Combe", tabs: ["launcher"])
        let windows = [telegram] + cursor + notes + [combe]
        #expect(Switcher.searchableWindows(windows).map(\.id) == [20, 21, 30, 31, 40])
        #expect(Switcher.searchableWindows([cursor[0]]).isEmpty)
        #expect(Switcher.searchableWindows([]).isEmpty)
    }

    @Test func catalogDiscovery() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for (path, name, flag) in [
            ("Visible.app", "Visible", ""), ("Ghost.app", "Ghost", "LSUIElement"),
            ("Daemon.app", "Daemon", "LSBackgroundOnly"), ("Utilities/Nested.app", "Nested", ""),
            ("Visible.app/Contents/Helpers/Inner.app", "Inner", ""), ("Shout.APP", "Shout", ""),
        ] {
            var values: [String: Any] = ["CFBundleIdentifier": "dev.test.\(name)", "CFBundleName": name, "CFBundlePackageType": "APPL"]
            if !flag.isEmpty {
                values[flag] = true
            }
            try writeBundle(root, path, values)
        }
        #expect(Catalog.scan(roots: [root.path], panes: nil, extras: []).map(\.name) == ["Ghost", "Nested", "Shout", "Visible", "Quit Etui"])

        try writeBundle(root, "Pane.appex", ["CFBundleIdentifier": "dev.test.pane", "CFBundleName": "Pane",
                                             "EXAppExtensionAttributes": ["EXExtensionPointIdentifier": "com.apple.Settings.extension.ui"]])
        try writeBundle(root, "Widget.appex", ["CFBundleIdentifier": "dev.test.widget", "CFBundleName": "Widget",
                                               "EXAppExtensionAttributes": ["EXExtensionPointIdentifier": "com.apple.widgetkit-extension"]])
        let panes = Catalog.scan(roots: [], panes: root.path, extras: [])
        #expect(panes.map(\.name) == ["Pane", "Quit Etui"])
        #expect(panes.first?.kind == .settings)

        try writeBundle(root, "Fresh.app", ["CFBundleName": "Fresh"])
        #expect(Catalog.scan(roots: [root.path], panes: nil, extras: []).contains { $0.name == "Fresh" })
        try FileManager.default.removeItem(at: root.appendingPathComponent("Fresh.app"))
        #expect(!Catalog.scan(roots: [root.path], panes: nil, extras: []).contains { $0.name == "Fresh" })

        try writeBundle(root, "Core/Finder.app", ["CFBundleIdentifier": "com.apple.finder", "CFBundleName": "Finder"])
        let finder = root.appendingPathComponent("Core/Finder.app").path
        #expect(Catalog.scan(roots: [], panes: nil, extras: [finder]).map(\.id) == ["com.apple.finder", "internal.quit"])
        #expect(Catalog.scan(roots: [root.path], panes: nil, extras: [finder]).filter { $0.id == "com.apple.finder" }.count == 1)
    }

    @Test func chineseAppNamesMatchPinyin() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for (path, name) in [("抖音.app", "抖音"), ("微信.app", "微信"),
                             ("QQ音乐.app", "QQMusic"), ("Notes.app", "备忘录")] {
            try writeBundle(root, path, ["CFBundleIdentifier": path, "CFBundleName": name])
        }
        let apps = Catalog.applyDisplayNames(Catalog.scan(roots: [root.path], panes: nil, extras: []))
        let history = History()
        for (query, id) in [("douyin", "抖音.app"), ("DOUY", "抖音.app"), ("weixin", "微信.app"),
                            ("qqyinyue", "QQ音乐.app"), ("yinyue", "QQ音乐.app"), ("beiwanglu", "Notes.app"),
                            ("抖音", "抖音.app"), ("qqmusic", "QQ音乐.app"), ("notes", "Notes.app")] {
            #expect(Rank.query(query, apps: apps, history: history, now: 0).map(\.id) == [id], "\(query)")
        }
    }

    @Test func catalogMalformedPlists() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeBundle(root, "Legacy.app", [:])
        try Data(#"{ CFBundleName = "Legacy"; }"#.utf8)
            .write(to: root.appendingPathComponent("Legacy.app/Contents/Info.plist"))
        #expect(Catalog.parse(root.appendingPathComponent("Legacy.app").path)?.name == "Legacy")

        try writeBundle(root, "Broken.app", ["CFBundleName": "Broken"])
        let broken = root.appendingPathComponent("Broken.app/Contents/Info.plist")
        try (Data(contentsOf: broken) + Data("garbage".utf8)).write(to: broken)
        #expect(Catalog.parse(root.appendingPathComponent("Broken.app").path) == nil)
    }

    @Test func aliasesAndRecency() {
        let history = History()
        #expect(!history.remember("   ", id: "chrome"))
        #expect(history.aliasesFor("chrome").isEmpty)
        history.remember("chr", id: "chrome")
        history.remember("CHR", id: "safari")
        #expect(history.aliasesFor("safari") == ["chr"])
        #expect(history.aliasesFor("chrome").isEmpty)
        history.recordAt("old", now: 0)
        history.recordAt("old", now: 0)
        history.recordAt("new", now: 20 * 86400)
        #expect(history.score("new", now: 20 * 86400) > history.score("old", now: 20 * 86400))
    }

    @Test func matchingAndSelectionOrder() {
        let history = History()
        history.remember("chr", id: "chrome")
        let apps = [app("chrome", "Google Chrome"), app("screen", "Screen Sharing"), app("notes", "Notes"), Entry.quit]
        func hits(_ query: String) -> [String] {
            Rank.query(query, apps: apps, history: history, now: 0).map(\.id)
        }
        #expect(hits("").isEmpty)
        #expect(hits("chr") == ["chrome"])
        #expect(hits("ch") == ["chrome"])
        #expect(hits("gce").isEmpty)
        history.remember("gc", id: "chrome")
        #expect(hits("gc") == ["chrome"])

        let ties = (0 ..< 12).map { app(String($0), "Same") }
        #expect(Rank.query("same", apps: ties, history: history, now: 0).map(\.id) == (0 ..< 8).map(String.init))
    }

    @Test func unicodeMatching() {
        let history = History()
        let unicode = [app("one", "éclair"), app("two", "e\u{301}clair"), app("three", "👩‍💻 Tool"), app("four", "ΟΣ")]
        func hits(_ query: String, _ apps: [Entry]) -> [String] {
            Rank.query(query, apps: apps, history: history, now: 0).map(\.id)
        }
        #expect(hits("é", unicode) == ["one"])
        #expect(hits("e", unicode) == ["two"])
        #expect(hits("👩", unicode) == ["three"])
        #expect(hits("ος", unicode) == ["four"])

        let plain = [app("notes", "Notes")]
        #expect(hits("\u{200B}notes", plain).isEmpty)
        #expect(hits("\u{85}notes\u{85}", plain) == ["notes"])
        #expect(lowercase("A.Σ") == "a.ς")
        #expect(lowercase("\u{200B}Σ") == "\u{200B}σ")
    }

    @Test func persistenceRoundTrip() throws {
        let dir = try makeRoot()
        defer { try? FileManager.default.removeItem(at: dir) }
        let aliasFile = dir.appendingPathComponent("aliases.json")
        let usageFile = dir.appendingPathComponent("usage.json")
        try Data(#"{"gc":"chrome","é":"é","é":"é"}"#.utf8).write(to: aliasFile)
        try Data(#"{"apps":{"chrome":{"count":3,"last_unix":100}}}"#.utf8).write(to: usageFile)

        let loaded = History.load(dataDir: dir)
        #expect(loaded.aliasesFor("chrome") == ["gc"])
        #expect(loaded.aliasesFor("é").count == 1)
        #expect(loaded.aliasesFor("e\u{301}").count == 1)
        #expect(abs(loaded.score("chrome", now: 100) - log(4)) < 1e-12)

        loaded.record("alias", id: "id")
        loaded.record("gc", id: "notes")
        let reloaded = History.load(dataDir: dir)
        #expect(reloaded.aliasesFor("chrome").isEmpty)
        #expect(reloaded.aliasesFor("notes") == ["gc"])
        #expect(reloaded.aliasesFor("é").count == 1)
        #expect(reloaded.aliasesFor("e\u{301}").count == 1)
        #expect(reloaded.aliasesFor("id") == ["alias"])
        #expect(reloaded.score("notes", now: 0) > 0)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("usage.json.tmp").path))
    }

    @Test func bomPrefixedKeysSurviveReload() throws {
        let dir = try makeRoot()
        defer { try? FileManager.default.removeItem(at: dir) }
        let history = History.load(dataDir: dir)
        history.record("alias", id: "id")
        history.record("\u{FEFF}alias", id: "\u{FEFF}id")
        let reloaded = History.load(dataDir: dir)
        #expect(reloaded.aliasesFor("\u{FEFF}id").first?.utf8.elementsEqual("\u{FEFF}alias".utf8) == true)
        #expect(reloaded.aliasesFor("id") == ["alias"])
    }

    @Test func persistenceRejectsMalformed() throws {
        let dir = try makeRoot()
        defer { try? FileManager.default.removeItem(at: dir) }
        let usageFile = dir.appendingPathComponent("usage.json")
        for malformed in ["{", #"{"apps":{"a":{"count":true,"last_unix":0}}}"#, #"{"apps":{"a":{"count":1.5,"last_unix":0}}}"#] {
            try Data(malformed.utf8).write(to: usageFile)
            #expect(History.load(dataDir: dir).score("a", now: 0) == 0)
        }
        try Data(#"{"valid":"chrome","invalid":1}"#.utf8).write(to: dir.appendingPathComponent("aliases.json"))
        #expect(History.load(dataDir: dir).aliasesFor("chrome").isEmpty)
    }

    @Test func clipEvictionWindow() {
        func clip(_ id: String, uses: UInt64, ageDays: Double) -> Clip {
            Clip(digest: id, kind: .text, bytes: 512,
                 lastUnix: 30 * 86400 - Int64(ageDays * 86400), uses: uses, preview: id)
        }
        let now: Int64 = 30 * 86400
        func kept(_ clips: [Clip]) -> [String] {
            Clips.retained(clips, now: now).map(\.digest)
        }
        #expect(kept([clip("fresh", uses: 1, ageDays: 1)]) == ["fresh"])
        #expect(kept([clip("stale", uses: 1, ageDays: 3)]).isEmpty)
        #expect(kept([clip("reused", uses: 5, ageDays: 5)]) == ["reused"])
        #expect(kept([clip("faded", uses: 2, ageDays: 40)]).isEmpty)
    }

    @Test func clipBudgetBreaker() {
        let now: Int64 = 0
        let clips = (0 ..< 10).map {
            Clip(digest: "c\($0)", kind: .image, bytes: 12 << 20, lastUnix: 0,
                 uses: UInt64($0 + 1), preview: "image")
        }
        let kept = Clips.retained(clips, now: now)
        #expect(kept.reduce(0) { $0 + $1.bytes } <= Clips.budget)
        #expect(kept.contains { $0.digest == "c9" })
        #expect(!kept.contains { $0.digest == "c0" })
    }

    @Test func clipQueryAndPreview() {
        func clip(_ id: String, _ preview: String, _ last: Int64) -> Clip {
            Clip(digest: id, kind: .text, bytes: preview.utf8.count, lastUnix: last, uses: 1, preview: preview)
        }
        let clips = [clip("a", "let value = 1", 10), clip("b", "SELECT * FROM users", 30), clip("c", "Let it be", 20)]
        #expect(Clips.query("", clips: clips).map(\.digest) == ["b", "c", "a"])
        #expect(Clips.query("let", clips: clips).map(\.digest) == ["c", "a"])
        #expect(Clips.query("zzz", clips: clips).isEmpty)
        #expect(Clips.preview("  let x = 1\n\n\tlet y = 2  ") == "let x = 1 let y = 2")
    }

    @MainActor @Test func clipStoreDropsBlobsWithEntries() throws {
        let dir = try makeRoot()
        defer { try? FileManager.default.removeItem(at: dir) }
        let blobs = dir.appendingPathComponent("blobs")
        let clipboard = Clipboard(dir: dir)
        let later: Int64 = 5 * 86400
        clipboard.record(kind: .text, data: Data("stale".utf8), now: 0)
        clipboard.record(kind: .text, data: Data("reused".utf8), now: 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: blobs.path).count == 2)
        let stale = try #require(clipboard.recent("stale", now: 0).first)
        let reused = try #require(clipboard.recent("reused", now: 0).first)

        clipboard.record(kind: .text, data: Data("reused".utf8), now: later - 60)
        #expect(clipboard.recent("reused", now: later).map(\.uses) == [1])
        #expect(!FileManager.default.fileExists(atPath: blobs.appendingPathComponent(stale.file).path))
        #expect(FileManager.default.fileExists(atPath: blobs.appendingPathComponent(reused.file).path))
        #expect(clipboard.recent("", now: later).map(\.digest) == [reused.digest])

        let reloaded = Clipboard.load(dir: dir)
        #expect(reloaded.recent("reused", now: later).map(\.digest) == [reused.digest])
        Store.write(dir, "index.json", Data("{".utf8))
        #expect(Clipboard.load(dir: dir).recent("", now: later).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: blobs.appendingPathComponent(reused.file).path))
        try FileManager.default.removeItem(at: dir.appendingPathComponent("index.json"))
        try Data("orphan".utf8).write(to: blobs.appendingPathComponent("orphan.txt"))
        _ = Clipboard.load(dir: dir)
        #expect(!FileManager.default.fileExists(atPath: blobs.appendingPathComponent("orphan.txt").path))
    }

    @MainActor @Test func clipStoreRollsBackFailedIndexWrite() throws {
        let dir = try makeRoot()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("index.json"), withIntermediateDirectories: true)
        let clipboard = Clipboard(dir: dir)
        clipboard.record(kind: .text, data: Data("private text".utf8), now: 0)
        #expect(clipboard.recent("", now: 0).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("blobs").path).isEmpty)
    }

    @Test func translateConfigFallsBackWhenUnusable() throws {
        let root = try makeRoot()
        let missing = TranslateConfig.load(dir: root)
        #expect(missing.key.isEmpty)
        #expect(TranslateConfig.parse(Data("not json".utf8)) == nil)
        #expect(TranslateConfig.parse(Data(#"{"base": "https://my host/v1", "key": "sk-x"}"#.utf8)) == nil)
        #expect(Chat.request(missing, style: missing.styles[0], source: "hi") == nil)
    }

    @Test func translateConfigReadsAnyOpenAIEndpoint() throws {
        let root = try makeRoot()
        let body = """
        {"base": "https://api.openai.com/v1/", "key": "sk-x", "model": "gpt-4o-mini",
         "styles": [{"name": "Plain", "prompt": "Keep it plain."}, {"name": "", "prompt": "dropped"},
                    {"name": "NoPrompt"}, {"name": "Sharp", "prompt": "Be sharp.", "model": "gpt-4o", "extra": {"reasoning_effort": "max"}}]}
        """
        Store.write(root, TranslateConfig.file, Data(body.utf8))
        let config = TranslateConfig.load(dir: root)
        #expect(config.endpoint.absoluteString == "https://api.openai.com/v1/chat/completions")
        #expect(config.extra.isEmpty)
        #expect(config.styles == [Style(name: "Plain", prompt: "Keep it plain.", model: nil),
                                  Style(name: "Sharp", prompt: "Be sharp.", model: "gpt-4o",
                                        extra: ["reasoning_effort": "max"])])
        let plain = try #require(Chat.request(config, style: config.styles[0], source: "hello"))
        #expect(plain.value(forHTTPHeaderField: "Authorization") == "Bearer sk-x")
        #expect(try sent(plain)["model"] as? String == "gpt-4o-mini")
        #expect(try sent(plain)["thinking"] == nil)
        let sharp = try #require(Chat.request(config, style: config.styles[1], source: "hello"))
        #expect(try sent(sharp)["model"] as? String == "gpt-4o")
        #expect(try sent(sharp)["reasoning_effort"] as? String == "max")
    }

    @MainActor @Test func translatorDropsRepliesForEditedSource() async {
        let config = TranslateConfig(endpoint: TranslateConfig.endpoint("https://api.test")!, key: "sk-x",
                                     model: "m", extra: [:], styles: TranslateConfig.defaultStyles())
        let translator = Translator(config: config) { _ in .done("你好") }
        translator.retarget("hello")
        let stale = translator.start(0) {}
        translator.retarget("goodbye")
        await stale?.value
        #expect(translator.value(0) == nil)
        let fresh = translator.start(0) {}
        #expect(translator.value(0) == .pending)
        await fresh?.value
        #expect(translator.value(0) == .done("你好"))
        translator.retire(0)
        #expect(translator.value(0) == .done("你好"))

        let broken = Translator(config: config) { _ in .failed("HTTP 401") }
        broken.retarget("hello")
        let attempt = broken.start(0) {}
        await attempt?.value
        broken.retire(0)
        #expect(broken.value(0) == nil)
    }

    @Test func tilingStageCycle() throws {
        for screen in [CGRect(x: 0, y: 0, width: 1800, height: 900),
                       CGRect(x: -1440, y: 80, width: 1440, height: 2511)] {
            for edge in [Edge.left, .right, .top, .bottom] {
                let stages = Tile.stages(edge, screen: screen)
                let fractions = [(1, 2), (2, 3), (1, 3)]
                #expect(stages.count == 3)
                if edge == .left || edge == .right {
                    let expectedWidths = fractions.map { (screen.width * CGFloat($0.0) / CGFloat($0.1)).rounded() }
                    #expect(stages.map(\.width) == expectedWidths)
                    #expect(stages.allSatisfy {
                        $0.height == screen.height && $0.minY == screen.minY
                            && (edge == .left ? $0.minX == screen.minX : $0.maxX == screen.maxX)
                    })
                } else {
                    let expectedHeights = fractions.map { (screen.height * CGFloat($0.0) / CGFloat($0.1)).rounded() }
                    #expect(stages.map(\.height) == expectedHeights)
                    #expect(stages.allSatisfy {
                        $0.width == screen.width && $0.minX == screen.minX
                            && (edge == .top ? $0.maxY == screen.maxY : $0.minY == screen.minY)
                    })
                }
                let first = try #require(stages.first)
                #expect(Tile.next(edge, current: CGRect(x: screen.minX + 40, y: screen.minY + 40, width: 200, height: 200), screen: screen) == first)
                #expect(Tile.next(edge, current: screen, screen: screen) == first)
                for (index, stage) in stages.enumerated() {
                    #expect(Tile.next(edge, current: stage, screen: screen) == stages[(index + 1) % stages.count])
                    let nudged = stage.offsetBy(dx: 4, dy: -4)
                    #expect(Tile.next(edge, current: nudged, screen: screen) == stages[(index + 1) % stages.count])
                }
            }
            let left = Tile.stages(.left, screen: screen)
            let right = Tile.stages(.right, screen: screen)
            let top = Tile.stages(.top, screen: screen)
            let bottom = Tile.stages(.bottom, screen: screen)
            #expect(abs(left[1].maxX - right[2].minX) <= 1)
            #expect(abs(top[0].minY - bottom[0].maxY) <= 1)
            #expect(abs(top[1].minY - bottom[2].maxY) <= 1)
        }
    }

    @Test func screenShift() throws {
        let left = CGRect(x: 0, y: 0, width: 1800, height: 900)
        let right = CGRect(x: 1800, y: 100, width: 1200, height: 800)
        let top = CGRect(x: 1800, y: 900, width: 1200, height: 800)
        #expect(Tile.neighbor(.left, of: left, among: [left]) == nil)
        #expect(Tile.neighbor(.right, of: left, among: [right, left]) == right)
        #expect(Tile.neighbor(.left, of: left, among: [right, left]) == right)
        #expect(Tile.neighbor(.right, of: right, among: [right, left]) == left)
        #expect(Tile.neighbor(.right, of: right, among: [top, left, right]) == top)
        #expect(Tile.neighbor(.left, of: left, among: [top, left, right]) == top)
        #expect(Tile.neighbor(.right, of: CGRect(x: 9, y: 9, width: 1, height: 1), among: [right, left]) == nil)
        let half = CGRect(x: 0, y: 0, width: 900, height: 900)
        #expect(Tile.relocated(half, from: left, to: right) == CGRect(x: 1800, y: 100, width: 600, height: 800))
        let window = CGRect(x: 450, y: 225, width: 900, height: 450)
        let moved = Tile.relocated(window, from: left, to: right)
        #expect(moved == CGRect(x: 2100, y: 300, width: 600, height: 400))
        #expect(Tile.relocated(moved, from: right, to: left) == window)
    }

    @Test func launchEnvironmentStripsInheritedVariables() {
        var env = [
            "COMMAND_MODE": "unix2003",
            "HOME": "/Users/x",
            "LANG": "en_US.UTF-8",
            "LC_CTYPE": "UTF-8",
            "LOGNAME": "x",
            "SHELL": "/bin/zsh",
            "SSH_AUTH_SOCK": "/tmp/agent.sock",
            "TMPDIR": "/tmp",
            "USER": "x",
            "XPC_FLAGS": "0x0",
            "XPC_SERVICE_NAME": "0",
            "__CFBundleIdentifier": "me.samzong.etui",
            "__CF_USER_TEXT_ENCODING": "0x1F5:0x0:0x0",
            "PATH": "/custom/shim:/usr/bin",
            "ELECTRON_RUN_AS_NODE": "1",
            "NODE_OPTIONS": "--inspect",
            "DYLD_INSERT_LIBRARIES": "/tmp/hook.dylib",
            "TOKENER_DEV_KEY": "secret",
            "MAKEFLAGS": "w",
        ]
        LaunchEnvironment.sanitize(
            keys: Array(env.keys),
            unset: { env.removeValue(forKey: $0) },
            set: { env[$0] = $1 }
        )
        #expect(env["ELECTRON_RUN_AS_NODE"] == nil)
        #expect(env["NODE_OPTIONS"] == nil)
        #expect(env["DYLD_INSERT_LIBRARIES"] == nil)
        #expect(env["TOKENER_DEV_KEY"] == nil)
        #expect(env["MAKEFLAGS"] == nil)
        #expect(env["PATH"] == LaunchEnvironment.standardPath)
        #expect(env["HOME"] == "/Users/x")
        #expect(env["LC_CTYPE"] == "UTF-8")
        #expect(env["SSH_AUTH_SOCK"] == "/tmp/agent.sock")
    }
}

struct ScreenshotChecks {
    private func pattern(height: Int, period: Int? = nil, unique: Bool = false) throws -> CGImage {
        let width = 256
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                var value = UInt64((y % (period ?? height)) * 65537 + x * 257 + 1)
                value = (value ^ (value >> 16)) &* 0x45d9f3b
                value = (value ^ (value >> 16)) &* 0x45d9f3b
                let shade = unique && (100..<108).contains(x) ? UInt8(y / 4) : UInt8(truncatingIfNeeded: value ^ (value >> 16))
                let index = (y * width + x) * 4
                pixels.replaceSubrange(index..<index + 3, with: repeatElement(shade, count: 3))
            }
        }
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        return try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                   bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    private func slice(_ image: CGImage, _ y: Int, _ height: Int = 300) throws -> CGImage {
        try #require(image.cropping(to: CGRect(x: 0, y: y, width: image.width, height: height)))
    }

    private func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                                        windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    @Test func scrollingCapturePreservesPixelsAndRejectsGaps() throws {
        let original = try pattern(height: 1000)
        var shot = try #require(ScrollShot(slice(original, 0)))
        for (y, height) in [(0, 300), (130, 430), (280, 580)] {
            #expect(shot.append(try slice(original, y)) == nil)
            #expect(shot.height == height)
        }
        #expect(shot.append(try slice(original, 0)) != nil)
        #expect(shot.append(try slice(original, 700)) != nil)
        #expect(shot.height == 580)
        #expect(ScrollFrame(try #require(shot.image()))?.rows == ScrollFrame(try slice(original, 0, 580))?.rows)
    }

    @Test(arguments: [(false, 30, 300), (true, 130, 430)])
    func scrollingCaptureRejectsOnlyAmbiguousRepetition(unique: Bool, offset: Int, height: Int) throws {
        let original = try pattern(height: 700, period: 40, unique: unique)
        var shot = try #require(ScrollShot(slice(original, 0)))
        #expect((shot.append(try slice(original, offset)) == nil) == unique)
        #expect(shot.height == height)
    }

    @Test @MainActor func scrollingCaptureMatchesRenderedText() throws {
        for (width, height, offset, font, spacing) in [(700, 600, 210, 18, 30), (1480, 1400, 388, 36, 84)] {
            let context = try #require(CGContext(data: nil, width: width, height: 3600, bitsPerComponent: 8,
                                                 bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(NSColor.black.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: width, height: 3600))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: CGFloat(font), weight: .regular), .foregroundColor: NSColor.white,
            ]
            for i in 0..<80 {
                let y = 3600 - (i + 1) * spacing
                ("Line \(i): Native AppKit content / \(i * 7919)" as NSString).draw(at: NSPoint(x: 0, y: y), withAttributes: attributes)
                if spacing == 84 {
                    ("Every original line must appear exactly once." as NSString)
                        .draw(at: NSPoint(x: 0, y: y - spacing / 2), withAttributes: attributes)
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            let original = try #require(context.makeImage())
            var shot = try #require(ScrollShot(slice(original, offset, height)))
            #expect(shot.append(try slice(original, offset * 2, height)) == nil)
            #expect(shot.height == height + offset)
        }
    }

    @Test @MainActor func screenshotHighlightKeepsNonzeroAlpha() throws {
        let view = ShotSelection(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        view.mode = .window
        view.windows = [view.bounds]
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 320, pixelsHigh: 240,
                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        view.draw(view.bounds)
        #expect(try #require(bitmap.colorAt(x: 160, y: 120)).alphaComponent > 0.35)
        view.mouseMoved(with: try mouse(.mouseMoved, 160, 120))
        view.draw(view.bounds)
        let alpha = try #require(bitmap.colorAt(x: 160, y: 120)).alphaComponent
        #expect(view.area == view.bounds)
        #expect(alpha > 0 && alpha < 0.05)
    }

    @Test @MainActor func screenshotSelectionShowsFrozenPixels() throws {
        let view = ShotSelection(frame: NSRect(x: 0, y: 0, width: 80, height: 60))
        view.snapshot = try solid(80, 60) { _, _ in (255, 0, 0) }
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 80, pixelsHigh: 60,
                                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        view.draw(view.bounds)
        let dimmed = try #require(bitmap.colorAt(x: 40, y: 30))
        #expect(dimmed.alphaComponent > 0.9)
        #expect(dimmed.redComponent > 0.4 && dimmed.redComponent < 0.85)
        view.mode = .window
        view.windows = [view.bounds]
        view.mouseMoved(with: try mouse(.mouseMoved, 40, 30))
        view.draw(view.bounds)
        let hole = try #require(bitmap.colorAt(x: 40, y: 30))
        #expect(hole.redComponent > 0.9 && hole.greenComponent < 0.1 && hole.alphaComponent > 0.9)
        view.mode = .area
        view.clear()
        view.mouseDown(with: try mouse(.leftMouseDown, 20, 20))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 60, 40))
        view.mouseUp(with: try mouse(.leftMouseUp, 60, 40))
        view.draw(view.bounds)
        let handle = try #require(bitmap.colorAt(x: 20, y: 39))
        #expect(handle.redComponent > 0.9 && handle.greenComponent > 0.9 && handle.blueComponent > 0.9)
        let border = try #require(bitmap.colorAt(x: 40, y: 39))
        #expect(border.blueComponent > border.redComponent || border.blueComponent > 0.85)
    }

    @Test func frozenFrameCropsBottomLeftRect() throws {
        let image = try solid(8, 6) { x, y in
            (x == 2 && y == 4) ? (255, 0, 0) : (0, 0, 255)
        }
        let cropped = try #require(ShotFrame(image: image, scale: 2).crop(CGRect(x: 1, y: 0, width: 1, height: 1), screenHeight: 3))
        #expect(cropped.width == 2 && cropped.height == 2)
        let bitmap = NSBitmapImageRep(cgImage: cropped)
        let pixel = try #require(bitmap.colorAt(x: 0, y: 0))
        #expect(pixel.redComponent > 0.9 && pixel.blueComponent < 0.1)
        #expect(ShotFrame(image: image, scale: 2).crop(.zero, screenHeight: 3) == nil)
    }

    private func solid(_ width: Int, _ height: Int, _ fill: (Int, Int) -> (UInt8, UInt8, UInt8)) throws -> CGImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let (red, green, blue) = fill(x, y)
                let index = (y * width + x) * 4
                pixels[index] = red
                pixels[index + 1] = green
                pixels[index + 2] = blue
            }
        }
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        return try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                   bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    @Test @MainActor func screenshotSelectionMovesResizesAndClearsWindowIdentity() throws {
        let view = ShotSelection(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        view.mode = .window
        view.windows = [NSRect(x: 100, y: 100, width: 400, height: 300)]
        var index: Int?
        view.selected = { _, window in index = window }
        func drag(_ from: (CGFloat, CGFloat), _ to: (CGFloat, CGFloat)) throws {
            view.mouseDown(with: try mouse(.leftMouseDown, from.0, from.1))
            if from != to { view.mouseDragged(with: try mouse(.leftMouseDragged, to.0, to.1)) }
            view.mouseUp(with: try mouse(.leftMouseUp, to.0, to.1))
        }
        try drag((200, 200), (200, 200))
        #expect(index == 0)
        #expect(view.area == view.windows[0])
        try drag((300, 250), (900, 700))
        #expect(index == nil)
        #expect(view.area == NSRect(x: 400, y: 300, width: 400, height: 300))
        try drag((400, 300), (500, 400))
        #expect(view.area == NSRect(x: 500, y: 400, width: 300, height: 200))
        view.clear()
        #expect(view.area.isEmpty)
        view.mode = .area
        try drag((200, 200), (200, 200))
        #expect(view.area.isEmpty)
        try drag((200, 200), (500, 400))
        #expect(view.area == NSRect(x: 200, y: 200, width: 300, height: 200))
        #expect(view.windowIndex == nil)
    }

    @Test @MainActor func markupMapsPointsToPixelsAndExportsStrokes() throws {
        let white = try #require(CGContext(data: nil, width: 200, height: 160, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        white.setFillColor(.white)
        white.fill(CGRect(x: 0, y: 0, width: 200, height: 160))
        let image = try #require(white.makeImage())
        let canvas = MarkCanvas(image: image, unit: 0.5, lineWidth: 4)
        canvas.mouseDown(with: try mouse(.leftMouseDown, 10, 20))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, 60, 50))
        canvas.mouseUp(with: try mouse(.leftMouseUp, 60, 50))
        canvas.tool = .arrow
        canvas.mouseDown(with: try mouse(.leftMouseDown, 70, 10))
        canvas.mouseUp(with: try mouse(.leftMouseUp, 71, 10))
        #expect(canvas.frame.size == NSSize(width: 100, height: 80))
        #expect(canvas.marks == [.rect(NSRect(x: 20, y: 40, width: 100, height: 60))])
        canvas.mouseDown(with: try mouse(.leftMouseDown, 70, 10))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, 90, 10))
        canvas.mouseUp(with: try mouse(.leftMouseUp, 90, 10))
        #expect(canvas.marks.last == .arrow(NSPoint(x: 140, y: 20), NSPoint(x: 180, y: 20)))
        canvas.undo(nil)
        #expect(canvas.marks.count == 1)
        canvas.redo(nil)
        let exported = try #require(canvas.exported)
        let bitmap = NSBitmapImageRep(cgImage: exported)
        #expect(exported.width == 200 && exported.height == 160)
        func red(_ x: Int, _ y: Int) throws -> Bool {
            let color = try #require(bitmap.colorAt(x: x, y: 160 - y))
            return color.redComponent > 0.8 && color.greenComponent < 0.5
        }
        #expect(try red(20, 70) && red(160, 20) && !red(70, 70))
    }

    @Test @MainActor func markupTextCommitsCancelsUndoesAndExports() throws {
        let context = try #require(CGContext(data: nil, width: 400, height: 240, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 240))
        let image = try #require(context.makeImage())
        let canvas = MarkCanvas(image: image, unit: 0.5, lineWidth: 6)
        canvas.tool = .text
        canvas.mouseDown(with: try mouse(.leftMouseDown, 20, 90))
        let input = try #require(canvas.subviews.first as? MarkTextView)
        input.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(input.hasMarkedText())
        input.insertText("中文 English", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(!input.hasMarkedText())
        input.insertNewline(nil)
        #expect(canvas.marks == [.text("中文 English", NSPoint(x: 40, y: 180))])
        let exported = try #require(canvas.exported)
        let bitmap = NSBitmapImageRep(cgImage: exported)
        var red: [NSPoint] = []
        for y in 0..<exported.height {
            for x in 0..<exported.width {
                let color = try #require(bitmap.colorAt(x: x, y: y))
                if color.redComponent > 0.8 && color.greenComponent < 0.5 { red.append(NSPoint(x: x, y: y)) }
            }
        }
        #expect(exported.width == 400 && exported.height == 240)
        #expect(red.count > 200)
        #expect(red.allSatisfy { $0.x >= 40 && $0.y >= 60 && $0.y < 115 })
        canvas.undo(nil)
        #expect(canvas.marks.isEmpty)
        canvas.redo(nil)
        #expect(canvas.marks.count == 1)
        canvas.mouseDown(with: try mouse(.leftMouseDown, 30, 60))
        let cancelled = try #require(canvas.subviews.first as? MarkTextView)
        cancelled.insertText("discard", replacementRange: NSRange(location: NSNotFound, length: 0))
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                  context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        cancelled.keyDown(with: escape)
        #expect(canvas.marks.count == 1 && canvas.subviews.isEmpty)
        canvas.mouseDown(with: try mouse(.leftMouseDown, 30, 60))
        let empty = try #require(canvas.subviews.first as? MarkTextView)
        empty.insertNewline(nil)
        #expect(canvas.marks.count == 1)
    }

    @Test @MainActor func markupInPlaceKeepsScreenCoordinatesAndPlacesToolbar() throws {
        let context = try #require(CGContext(data: nil, width: 800, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        let visible = NSRect(x: -1440, y: 100, width: 1440, height: 875)
        let screen = NSRect(x: -1440, y: 68, width: 1440, height: 932)
        for y: CGFloat in [200, 670] {
            let region = NSRect(x: -1000, y: y, width: 400, height: 300)
            let editor = MarkEditor(image: image, scale: 2, screen: screen, visible: visible, region: region)
            #expect(editor.canvas.unit == 0.5)
            #expect(editor.canvas.frame.offsetBy(dx: editor.panel.frame.minX, dy: editor.panel.frame.minY) == region)
            #expect(visible.contains(editor.panel.frame))
            let toolbar = try #require(editor.panel.contentView?.subviews.last as? GlassPanel)
            let global = toolbar.frame.offsetBy(dx: editor.panel.frame.minX, dy: editor.panel.frame.minY)
            #expect(y == 200 ? global.minY > region.maxY : global.maxY < region.minY)
        }
        let tall = try #require(CGContext(data: nil, width: 800, height: 1730, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue).flatMap { $0.makeImage() })
        let region = NSRect(x: -1000, y: 105, width: 400, height: 865)
        let inside = MarkEditor(image: tall, scale: 2, screen: screen, visible: visible, region: region)
        let toolbar = try #require(inside.panel.contentView?.subviews.last as? GlassPanel)
        #expect(region.contains(toolbar.frame.offsetBy(dx: inside.panel.frame.minX, dy: inside.panel.frame.minY)))
        let edgeImage = try #require(CGContext(data: nil, width: 2880, height: 1750, bitsPerComponent: 8, bytesPerRow: 0,
                                               space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue).flatMap { $0.makeImage() })
        let edge = MarkEditor(image: edgeImage, scale: 2, screen: screen, visible: visible, region: visible)
        #expect(edge.canvas.unit == 0.5)
        #expect(edge.canvas.frame.offsetBy(dx: edge.panel.frame.minX, dy: edge.panel.frame.minY) == visible)
        let edgeToolbar = try #require(edge.panel.contentView?.subviews.last as? GlassPanel)
        #expect(visible.contains(edgeToolbar.frame.offsetBy(dx: edge.panel.frame.minX, dy: edge.panel.frame.minY)))
        let fallback = MarkEditor(image: tall, scale: 2, screen: screen, visible: visible, region: region.offsetBy(dx: 0, dy: -60))
        #expect(fallback.canvas.unit < 0.5)
        #expect(visible.contains(fallback.panel.frame))
    }

    @Test @MainActor func markupEditorFitsScreenAndRoutesKeys() throws {
        let context = try #require(CGContext(data: nil, width: 4000, height: 3000, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 875)
        let editor = MarkEditor(image: image, scale: 2, screen: visible, visible: visible)
        #expect(visible.contains(editor.panel.frame))
        #expect(editor.canvas.frame.height >= 766 && editor.canvas.frame.height <= 767)
        #expect(abs(editor.canvas.frame.width / editor.canvas.frame.height - 4 / 3) < 0.01)
        #expect(editor.canvas.lineWidth == 6)
        var events: [String] = []
        editor.panel.onSubmit = { events.append("submit") }
        editor.panel.onCancel = { events.append("cancel") }
        func press(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                          context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
        }
        editor.canvas.keyDown(with: try press(36))
        editor.canvas.keyDown(with: try press(53))
        editor.panel.keyDown(with: try press(36, .shift))
        #expect(events == ["submit", "cancel", "submit"])
        let overlay = ShotPanel(size: NSSize(width: 100, height: 100))
        let selection = ShotSelection(frame: overlay.frame)
        overlay.contentView = selection
        overlay.onSubmit = { events.append("copy") }
        overlay.onMarkup = { events.append("markup") }
        selection.keyDown(with: try press(36, .shift))
        selection.keyDown(with: try press(36))
        #expect(events.suffix(2) == ["markup", "copy"])
    }

    @Test @MainActor func markupMosaicAveragesBlocksClipsAndKeepsAnnotationsAbove() throws {
        let image = try solid(201, 161) { x, py in
            let y = 160 - py
            if (16..<80).contains(x), (16..<80).contains(y) {
                return (x / 2).isMultiple(of: 2) ? (0, 0, 0) : (0, 200, 0)
            }
            if x == 200, (100..<140).contains(y) {
                return (255, 0, 0)
            }
            return (255, 255, 255)
        }
        let editor = MarkEditor(image: image, scale: 2, screen: NSRect(x: 0, y: 0, width: 1440, height: 900),
                                visible: NSRect(x: 0, y: 0, width: 1440, height: 875))
        let toolbar = try #require(editor.panel.contentView?.subviews.last as? GlassPanel)
        let controls = toolbar.subviews.filter { $0 is Tap || $0 is NSBox }
        let tools = controls.compactMap { $0 as? Tap }.filter { $0.tag > 0 }
        #expect(controls.count == 8)
        #expect(tools.count == 4)
        for i in controls.indices {
            for j in (i + 1)..<controls.count {
                #expect(!controls[i].frame.intersects(controls[j].frame))
            }
        }
        let cmd4 = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                                 windowNumber: 0, context: nil, characters: "4",
                                                 charactersIgnoringModifiers: "4", isARepeat: false, keyCode: 21))
        #expect(editor.panel.performKeyEquivalent(with: cmd4))
        #expect(editor.canvas.tool == .mosaic)
        #expect(tools.first { $0.tag == 4 }?.state == .on)

        let canvas = MarkCanvas(image: image, unit: 0.5, lineWidth: 4)
        canvas.tool = .mosaic
        canvas.mouseDown(with: try mouse(.leftMouseDown, 10, 60))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, 50, 60))
        canvas.mouseUp(with: try mouse(.leftMouseUp, 50, 60))
        #expect(canvas.marks.isEmpty)

        canvas.tool = .rect
        canvas.mouseDown(with: try mouse(.leftMouseDown, 14, 14))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, 34, 34))
        canvas.mouseUp(with: try mouse(.leftMouseUp, 34, 34))
        canvas.tool = .mosaic
        canvas.mouseDown(with: try mouse(.leftMouseDown, 10, 10))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, 38, 38))
        canvas.mouseUp(with: try mouse(.leftMouseUp, 38, 38))
        #expect(canvas.marks == [.rect(NSRect(x: 28, y: 28, width: 40, height: 40)),
                                 .mosaic(NSRect(x: 20, y: 20, width: 56, height: 56))])

        func pixel(_ rep: NSBitmapImageRep, _ x: Int, _ y: Int) throws -> NSColor {
            try #require(rep.colorAt(x: x, y: 160 - y))
        }

        let exported = try #require(canvas.exported)
        let rep = NSBitmapImageRep(cgImage: exported)
        for y in stride(from: 32, to: 64, by: 4) {
            for x in stride(from: 32, to: 64, by: 4) {
                let color = try pixel(rep, x, y)
                #expect(color.greenComponent > 0.3 && color.greenComponent < 0.5)
                #expect(color.redComponent < 0.1)
            }
        }
        #expect(try pixel(rep, 16, 48).greenComponent < 0.1)
        #expect(try pixel(rep, 18, 48).greenComponent > 0.7)
        let border = try pixel(rep, 28, 48)
        #expect(border.redComponent > 0.8 && border.greenComponent < 0.35)

        canvas.undo(nil)
        let undone = NSBitmapImageRep(cgImage: try #require(canvas.exported))
        #expect(try pixel(undone, 32, 48).greenComponent < 0.1)
        #expect(try pixel(undone, 34, 48).greenComponent > 0.7)

        canvas.redo(nil)
        let redone = NSBitmapImageRep(cgImage: try #require(canvas.exported))
        #expect(try pixel(redone, 32, 48).greenComponent > 0.3 && pixel(redone, 32, 48).greenComponent < 0.5)
        canvas.mouseDown(with: try mouse(.leftMouseDown, 95, 50))
        canvas.mouseDragged(with: try mouse(.leftMouseDragged, 100.5, 70))
        canvas.mouseUp(with: try mouse(.leftMouseUp, 100.5, 70))
        let edge = NSBitmapImageRep(cgImage: try #require(canvas.exported))
        #expect(try pixel(edge, 200, 120).greenComponent > 0.8)
    }
}

private func tempHome() throws -> URL {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("etui-clean-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    return home
}

private func fill(_ url: URL, _ name: String = "blob") throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    try Data("x".utf8).write(to: url.appendingPathComponent(name))
}

private func present(_ url: URL) -> Bool {
    FileManager.default.fileExists(atPath: url.path)
}

@Suite struct CleanChecks {
    private func environment(_ home: URL, bundles: Set<String> = [], executables: [String] = []) -> CleanEnvironment {
        CleanEnvironment(home: home, runningBundles: bundles, runningExecutables: executables)
    }

    @Test func entryAnswersToItsAlias() {
        let history = History()
        let entries = [Entry.clean()]
        #expect(Rank.query("clean mac", apps: entries, history: history, now: 0).map(\.id) == ["internal.clean"])
        #expect(Rank.query("clean", apps: entries, history: history, now: 0).map(\.id) == ["internal.clean"])
    }

    @Test func summaryDescribesTheRun() {
        #expect(Clean.summary(for: CleanReport()).title == "Nothing to Clean")
        #expect(Clean.summary(for: CleanReport()).detail.isEmpty)

        var report = CleanReport()
        report.freed = 1_500_000_000
        report.removed = ["/tmp/a"]
        #expect(Clean.summary(for: report).title.hasPrefix("Freed "))
        #expect(Clean.summary(for: report).detail.isEmpty)

        report.failed = ["a: could not be removed"]
        #expect(Clean.summary(for: report).detail.contains("One item could not be removed"))

        var counted = CleanReport()
        counted.removed = ["/tmp/a", "/tmp/b"]
        #expect(Clean.summary(for: counted).title == "Cleaned 2 items")

        counted.failed = ["a", "b"]
        #expect(Clean.summary(for: counted).detail.contains("2 items could not be removed"))
    }

    @Test func sweepsCachesButKeepsExclusions() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let caches = home.appendingPathComponent("Library/Caches")
        try fill(caches.appendingPathComponent("com.example.app"))
        for name in ["go-build", "ms-playwright", "Mozilla.sccache", "com.apple.e5rt.e5bundlecache"] {
            try fill(caches.appendingPathComponent(name))
        }
        let report = Clean.execute(environment(home))
        #expect(!present(caches.appendingPathComponent("com.example.app")))
        #expect(present(caches.appendingPathComponent("go-build")))
        #expect(present(caches.appendingPathComponent("Mozilla.sccache")))
        #expect(present(caches.appendingPathComponent("com.apple.e5rt.e5bundlecache")))
        #expect(present(caches))
        #expect(report.removed.count == 1)
        #expect(report.removed.first?.hasSuffix("Library/Caches/com.example.app") == true)
        #expect(report.skipped.contains("Caches/go-build"))
    }

    @Test func refusesSymlinksThatEscapeTheRoot() throws {
        let home = try tempHome()
        let outside = try tempHome()
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: outside)
        }
        try Data("payload".utf8).write(to: outside.appendingPathComponent("payload"))
        let caches = home.appendingPathComponent("Library/Caches")
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: caches.appendingPathComponent("trap"), withDestinationURL: outside)
        let report = Clean.execute(environment(home))
        #expect(present(outside.appendingPathComponent("payload")))
        #expect(report.removed.isEmpty)
        #expect(report.skipped.contains { $0.hasPrefix("trap ") })
    }

    @Test func emptiesNpxCacheAndLeavesTheTrash() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try fill(home.appendingPathComponent(".Trash/old-report"))
        try fill(home.appendingPathComponent(".npm/_npx/abc123"))
        try fill(home.appendingPathComponent(".npm/cache-keep"))
        let report = Clean.execute(environment(home))
        #expect(!present(home.appendingPathComponent(".npm/_npx")))
        #expect(present(home.appendingPathComponent(".npm/cache-keep")))
        #expect(present(home.appendingPathComponent(".npm")))
        #expect(present(home.appendingPathComponent(".Trash/old-report")))
        #expect(report.removed.count == 1)
        #expect(report.removed.contains { $0.hasSuffix(".npm/_npx") })
    }

    @Test func reportsFreedSpaceAsPositive() throws {
        let home = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let cache = home.appendingPathComponent("Library/Caches/bulky")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data(count: 128 << 20).write(to: cache.appendingPathComponent("blob"))
        let report = Clean.execute(environment(home))
        #expect(report.removed.count == 1)
        #expect(report.freed > 64 << 20)
    }

    @Test func recordsUnreadableDirectoryInsteadOfSilence() throws {
        let home = try tempHome()
        let users = home.appendingPathComponent("Library/Application Support/LarkShell/aha/users")
        try fill(users.appendingPathComponent("u1/profile_explorer/Service Worker/CacheStorage/abc"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: users.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: users.path)
            try? FileManager.default.removeItem(at: home)
        }
        let report = Clean.execute(environment(home))
        #expect(report.failed.contains { $0.hasPrefix(users.path + ":") })
        #expect(present(users))
        #expect(report.removed.isEmpty)
    }

    private func claudeHome(_ versions: [String], pinned: String?, running: [String] = []) throws -> (URL, CleanEnvironment) {
        let home = try tempHome()
        let root = home.appendingPathComponent(".local/share/claude/versions")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for version in versions {
            try Data("x".utf8).write(to: root.appendingPathComponent(version))
        }
        try Data("x".utf8).write(to: root.appendingPathComponent(".tmp-2.1.100-999-1788244921820"))
        if let pinned {
            let bin = home.appendingPathComponent(".local/bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("claude"),
                                                       withDestinationURL: root.appendingPathComponent(pinned))
        }
        let executables = running.map { root.appendingPathComponent($0).path }
        return (home, environment(home, executables: executables))
    }

    @Test func keepsPinnedAndTwoNewestClaudeVersions() throws {
        let (home, environment) = try claudeHome(["2.1.100", "2.1.290", "2.1.295", "2.1.296"], pinned: "2.1.296")
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent(".local/share/claude/versions")
        let report = Clean.execute(environment)
        #expect(present(root.appendingPathComponent("2.1.296")))
        #expect(present(root.appendingPathComponent("2.1.295")))
        #expect(!present(root.appendingPathComponent("2.1.290")))
        #expect(!present(root.appendingPathComponent("2.1.100")))
        #expect(present(root.appendingPathComponent(".tmp-2.1.100-999-1788244921820")))
        #expect(report.removed.count == 2)
    }

    @Test func keepsTheRunningClaudeVersion() throws {
        let (home, environment) = try claudeHome(["2.1.200", "2.1.290", "2.1.295", "2.1.296"], pinned: "2.1.296", running: ["2.1.200"])
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent(".local/share/claude/versions")
        let report = Clean.execute(environment)
        #expect(!present(root.appendingPathComponent("2.1.290")))
        #expect(present(root.appendingPathComponent("2.1.200")))
        #expect(report.removed.count == 1)
    }

    @Test func skipsClaudeVersionsWhenLauncherIsMissing() throws {
        let (home, environment) = try claudeHome(["2.1.290", "2.1.296"], pinned: nil)
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.appendingPathComponent(".local/share/claude/versions")
        let report = Clean.execute(environment)
        #expect(present(root.appendingPathComponent("2.1.290")))
        #expect(present(root.appendingPathComponent("2.1.296")))
        #expect(report.removed.isEmpty)
        #expect(report.skipped.contains("Claude Code versions (launcher unresolved)"))
    }

    private func larkHome() throws -> URL {
        let home = try tempHome()
        let base = home.appendingPathComponent("Library/Application Support")
        try fill(base.appendingPathComponent("LarkShell/aha/users/u1/profile_explorer/Service Worker/CacheStorage/abc"))
        try fill(base.appendingPathComponent("LarkShell/aha/users/u1/profile_explorer/IndexedDB/store"))
        try fill(base.appendingPathComponent("LarkShell/iron/users/u1/profile_main/Service Worker/CacheStorage/def"))
        try fill(base.appendingPathComponent("LarkInternational/aha/users/u2/profile_explorer/Service Worker/CacheStorage/ghi"))
        try fill(base.appendingPathComponent("LarkInternational/update/update_downloading"))
        return home
    }

    @Test func removesOnlyLarkCacheStorage() throws {
        let home = try larkHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let base = home.appendingPathComponent("Library/Application Support")
        let report = Clean.execute(environment(home))
        #expect(!present(base.appendingPathComponent("LarkShell/aha/users/u1/profile_explorer/Service Worker/CacheStorage")))
        #expect(!present(base.appendingPathComponent("LarkShell/iron/users/u1/profile_main/Service Worker/CacheStorage")))
        #expect(!present(base.appendingPathComponent("LarkInternational/aha/users/u2/profile_explorer/Service Worker/CacheStorage")))
        #expect(!present(base.appendingPathComponent("LarkInternational/update")))
        #expect(present(base.appendingPathComponent("LarkShell/aha/users/u1/profile_explorer/IndexedDB/store")))
        #expect(present(base.appendingPathComponent("LarkShell/aha/users/u1/profile_explorer")))
        #expect(report.removed.count == 4)
    }

    @Test func keepsLarkDataWhileTheAppRuns() throws {
        let home = try larkHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let base = home.appendingPathComponent("Library/Application Support")
        let report = Clean.execute(environment(home, bundles: ["com.electron.lark"]))
        #expect(present(base.appendingPathComponent("LarkShell/aha/users/u1/profile_explorer/Service Worker/CacheStorage/abc")))
        #expect(present(base.appendingPathComponent("LarkInternational/update")))
        #expect(report.removed.isEmpty)
        #expect(report.skipped.contains("LarkShell (running)"))
        #expect(report.skipped.contains("LarkInternational (running)"))
    }
}

@Suite struct MenuBarChecks {
    @MainActor @Test func clockFormatsFixedBeijingTimeAndPersistsToggle() throws {
        _ = NSApplication.shared
        let firstDate = Date(timeIntervalSince1970: 1_795_771_500)
        let crossDayDate = Date(timeIntervalSince1970: 1_795_799_100)
        let summerDate = Date(timeIntervalSince1970: 1_782_839_100)
        #expect(MenuBarPolicy.clockText(at: firstDate) == "17:25")
        #expect(MenuBarPolicy.dateText(at: firstDate) == "Beijing (UTC+8) · 2026-11-27 Fri")
        #expect(MenuBarPolicy.clockText(at: crossDayDate) == "01:05")
        #expect(MenuBarPolicy.dateText(at: crossDayDate) == "Beijing (UTC+8) · 2026-11-28 Sat")
        #expect(MenuBarPolicy.clockRows(at: firstDate) == [
            MenuBarPolicy.ClockRow(label: "Beijing (UTC+8) · 2026-11-27 Fri", time: "17:25"),
            MenuBarPolicy.ClockRow(label: "Menlo Park (UTC-8) · 2026-11-27 Fri", time: "01:25"),
        ])
        #expect(MenuBarPolicy.clockRows(at: crossDayDate) == [
            MenuBarPolicy.ClockRow(label: "Beijing (UTC+8) · 2026-11-28 Sat", time: "01:05"),
            MenuBarPolicy.ClockRow(label: "Menlo Park (UTC-8) · 2026-11-27 Fri", time: "09:05"),
        ])
        #expect(MenuBarPolicy.clockRows(at: summerDate) == [
            MenuBarPolicy.ClockRow(label: "Beijing (UTC+8) · 2026-07-01 Wed", time: "01:05"),
            MenuBarPolicy.ClockRow(label: "Menlo Park (UTC-7) · 2026-06-30 Tue", time: "10:05"),
        ])

        let suite = "me.samzong.etui.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let snapshot = SurgeSnapshot(total: 12, processes: [SurgeSnapshot.ProcessCount(name: "Feishu", count: 12)])
        let menuBar = MenuBar(defaults: defaults, now: { firstDate }, source: { snapshot })
        defer { menuBar.stop() }
        #expect(menuBar.enabled)
        menuBar.start()
        #expect(menuBar.isShowingItem)
        #expect(menuBar.currentTitle == "17:25")

        menuBar.togglePopup()
        #expect(menuBar.panel.isVisible)
        #expect(menuBar.panel.renderedClocks == MenuBarPolicy.clockRows(at: firstDate))
        menuBar.applySample(snapshot)
        #expect(menuBar.panel.renderedState == .ready(snapshot))

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = MenuBarPolicy.menloPark
        let widestDate = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 23, minute: 59)))
        let widestClocks = MenuBarPolicy.clockRows(at: widestDate)
        #expect(widestClocks.last == MenuBarPolicy.ClockRow(label: "Menlo Park (UTC-8) · 2026-12-30 Wed", time: "23:59"))
        let layoutPanel = MenuBarPanel()
        let layoutHeight = layoutPanel.render(clocks: widestClocks, state: .ready(snapshot))
        layoutPanel.place(below: nil, height: layoutHeight)
        for row in layoutPanel.content.clockRows {
            #expect(!row.root.isHidden)
            let labelCell = try #require(row.label.cell)
            let timeCell = try #require(row.time.cell)
            #expect(labelCell.cellSize.width <= row.label.frame.width)
            #expect(timeCell.cellSize.width <= row.time.frame.width)
            #expect(!row.label.frame.intersects(row.time.frame))
            #expect(layoutPanel.content.bounds.contains(row.root.frame))
        }

        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                  context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        menuBar.panel.keyDown(with: escape)
        #expect(!menuBar.panel.isVisible)

        menuBar.set(false)
        #expect(!menuBar.enabled)
        #expect(!menuBar.isShowingItem)

        let reloaded = MenuBar(defaults: defaults, now: { crossDayDate }, source: { nil })
        defer { reloaded.stop() }
        #expect(!reloaded.enabled)
        reloaded.start()
        #expect(!reloaded.isShowingItem)
        reloaded.set(true)
        #expect(reloaded.isShowingItem)
        #expect(reloaded.currentTitle == "01:05")

        let history = History()
        let entries = [Entry.menuBarClock(true)]
        for query in ["beijing", "clock", "shijian", "lianjieshu"] {
            #expect(Rank.query(query, apps: entries, history: history, now: 0).map(\.id) == ["internal.menubar-clock"], "\(query)")
        }
    }

    @Test func surgeSourceRollsUpAppBundlesAndBoundsProcessRows() throws {
        let payload = """
        {"requests":[
          {"processPath":"/Applications/Feishu.app/Contents/Frameworks/Lark Framework.framework/Versions/147.0/Helpers/Lark Helper.app/Contents/MacOS/Lark Helper","completed":false},
          {"processPath":"/Applications/Feishu.app/Contents/MacOS/Feishu","completed":false},
          {"processPath":"/Applications/Feishu.app/Contents/MacOS/Feishu","completed":true},
          {"processPath":"/Applications/Antigravity.app/Contents/Resources/bin/language_server","completed":false},
          {"processPath":"/opt/homebrew/bin/limactl","completed":false},
          {"processPath":"/usr/bin/curl"},
          {"processPath":"/usr/bin/ssh"},
          {"processPath":"/usr/bin/git"},
          {"processPath":"/usr/bin/python3"},
          {"processPath":"/usr/bin/ruby"},
          {"processPath":"/usr/bin/swift"},
          {"processPath":""}
        ]}
        """
        let snapshot = try #require(SurgeSource.parse(Data(payload.utf8)))
        #expect(snapshot.total == 11)
        #expect(snapshot.processes.count == MenuBarPolicy.maxProcessRows)
        #expect(snapshot.processes.first == SurgeSnapshot.ProcessCount(name: "Feishu", count: 2))
        #expect(snapshot.processes.last == SurgeSnapshot.ProcessCount(name: "Other (3)", count: 3))
        #expect(snapshot.processes.reduce(0) { $0 + $1.count } == snapshot.total)

        #expect(MenuBarPolicy.color(for: nil) == nil)
        #expect(MenuBarPolicy.color(for: 500) == nil)
        #expect(MenuBarPolicy.color(for: 501) == .systemYellow)
        #expect(MenuBarPolicy.color(for: 800) == .systemYellow)
        #expect(MenuBarPolicy.color(for: 801) == .systemRed)

        #expect(SurgeSource.parse(Data("not json".utf8)) == nil)
        #expect(SurgeSource(executable: "/usr/bin/false", timeout: 1).read() == nil)
    }
}

@Suite struct RewriteChecks {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("etui-rewrite-checks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func sent(_ request: URLRequest) throws -> [String: Any] {
        let body = try #require(request.httpBody)
        return try #require((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])
    }

    @Test func rewriteConfigInheritsTranslateAndAppliesOverrides() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let translateJSON = """
        {
          "base": "https://api.example.com/v1/",
          "key": "sk-translate",
          "model": "gpt-4o-mini",
          "extra": { "reasoning_effort": "low" }
        }
        """
        Store.write(root, TranslateConfig.file, Data(translateJSON.utf8))

        let inherited = RewriteConfig.load(dir: root)
        #expect(inherited.endpoint.absoluteString == "https://api.example.com/v1/chat/completions")
        #expect(inherited.key == "sk-translate")
        #expect(inherited.model == "gpt-4o-mini")
        #expect(inherited.extra["reasoning_effort"] as? String == "low")

        let overrideModelJSON = """
        {
          "model": "gpt-4o",
          "temperature": 0.1,
          "max_tokens": 512,
          "extra": { "top_p": 0.9 }
        }
        """
        Store.write(root, RewriteConfig.file, Data(overrideModelJSON.utf8))

        let overridden = RewriteConfig.load(dir: root)
        #expect(overridden.endpoint.absoluteString == "https://api.example.com/v1/chat/completions")
        #expect(overridden.key == "sk-translate")
        #expect(overridden.model == "gpt-4o")
        #expect(overridden.extra["reasoning_effort"] as? String == "low")
        #expect(overridden.extra["temperature"] as? Double == 0.1)
        #expect(overridden.extra["max_tokens"] as? Int == 512)
        #expect(overridden.extra["top_p"] as? Double == 0.9)

        let localJSON = """
        {
          "base": "http://localhost:11434/v1",
          "model": "qwen2.5"
        }
        """
        Store.write(root, RewriteConfig.file, Data(localJSON.utf8))

        let local = RewriteConfig.load(dir: root)
        #expect(local.endpoint.absoluteString == "http://localhost:11434/v1/chat/completions")
        #expect(local.key.isEmpty)
        #expect(local.model == "qwen2.5")
        #expect(local.extra.isEmpty)
        #expect(!RewriteConfig.requiresKey(for: local.endpoint))
        #expect(RewriteConfig.requiresKey(for: inherited.endpoint))
    }

    @Test func rewriteCommandsSeedLoadFilterAndResolve() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        RewriteCommands.seedDefaults(base: root)
        let dir = RewriteCommands.directory(base: root)
        try "Custom fix prompt".write(to: dir.appendingPathComponent("fix.md"), atomically: true, encoding: .utf8)
        try "Ignored note".write(to: dir.appendingPathComponent("_draft.md"), atomically: true, encoding: .utf8)
        try "   \n ".write(to: dir.appendingPathComponent("empty.md"), atomically: true, encoding: .utf8)
        try "Pirate voice".write(to: dir.appendingPathComponent("pirate.md"), atomically: true, encoding: .utf8)
        RewriteCommands.seedDefaults(base: root)

        let loaded = RewriteCommands.load(base: root)
        #expect(loaded.contains(RewriteCommand(name: "fix", prompt: "Custom fix prompt")))
        #expect(loaded.contains(RewriteCommand(name: "pirate", prompt: "Pirate voice")))
        #expect(!loaded.contains { $0.name == "_draft" || $0.name == "empty" })

        #expect(RewriteCommands.filter("/p", commands: loaded).map(\.name) == ["pirate", "polish"])
        #expect(RewriteCommands.filter("/pirate ", commands: loaded).isEmpty)
        #expect(RewriteCommands.filter("plain", commands: loaded).isEmpty)

        #expect(RewriteCommands.resolve("/fix", commands: loaded) == "Custom fix prompt")
        #expect(RewriteCommands.resolve("/pirate keep names", commands: loaded) == "Pirate voice\nkeep names")
        #expect(RewriteCommands.resolve("/unknown text", commands: loaded) == "/unknown text")
    }

    @Test func rewriterBuildsRequestsAndHandlesMissingKey() async throws {
        let remote = RewriteConfig(
            endpoint: try #require(URL(string: "https://api.example.com/v1/chat/completions")),
            key: "",
            model: "gpt-4o",
            extra: [:]
        )
        let missing = await Rewriter.run(instruction: "Fix it", text: "helo", config: remote, commands: []) { _ in
            .done("should not run")
        }
        #expect(missing == .failed("Set \"key\" in translate.json or rewrite.json"))

        let local = RewriteConfig(
            endpoint: try #require(URL(string: "http://127.0.0.1:11434/v1/chat/completions")),
            key: "",
            model: "qwen2.5",
            extra: ["temperature": 0.2]
        )
        let commands = [RewriteCommand(name: "fix", prompt: "Fix grammar.")]
        let request = try #require(Rewriter.request(instruction: "/fix keep tone", text: "helo", config: local, commands: commands))
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let payload = try sent(request)
        #expect(payload["model"] as? String == "qwen2.5")
        #expect(payload["temperature"] as? Double == 0.2)
        let messages = try #require(payload["messages"] as? [[String: String]])
        #expect(messages.count == 2)
        #expect(messages[1]["content"] == "Instruction: Fix grammar.\nkeep tone\n\n<text>\nhelo\n</text>")
    }

    @Test func selectionCoordinatesRangeAndWriterStrategies() async throws {
        let flipped = Selection.appKitRect(fromAX: CGRect(x: 2000, y: 100, width: 120, height: 20), primaryHeight: 1080)
        #expect(flipped == CGRect(x: 2000, y: 960, width: 120, height: 20))

        #expect(Selection.uniqueRange(of: "world", in: "hello world") == TextRange(location: 6, length: 5))
        #expect(Selection.uniqueRange(of: "hi", in: "hi and hi") == nil)
        #expect(Selection.uniqueRange(of: "missing", in: "hello") == nil)

        #expect(SelectionProof.exactRange(TextRange(location: 0, length: 4)).capability(writable: true) == .directAX)
        #expect(SelectionProof.exactRange(TextRange(location: 0, length: 4)).capability(writable: false) == .paste)
        #expect(SelectionProof.unproven.capability(writable: true) == .manualOnly)

        let directSnap = SelectionSnapshot(
            element: nil, pid: 42, bundleID: "com.test.app", text: "helo",
            range: TextRange(location: 0, length: 4), bounds: nil, isSecure: false, isWritable: true,
            proof: .exactRange(TextRange(location: 0, length: 4)), capability: .directAX, fieldText: "helo"
        )
        let directWriter = SelectionWriter(
            activate: { _ in },
            validateAX: { $0 },
            restoreAX: { _ in false },
            validateClipboard: { _ in nil },
            applyDirect: { _, _ in true },
            applyPaste: { _, _ in false },
            applySafeField: { _, _ in false }
        )
        #expect(await directWriter.apply("hello", to: directSnap) == .appliedDirect)

        let fallbackPasteWriter = SelectionWriter(
            activate: { _ in },
            validateAX: { _ in nil },
            restoreAX: { _ in true },
            validateClipboard: { snap in
                var copy = snap
                copy.capability = .paste
                return copy
            },
            applyDirect: { _, _ in false },
            applyPaste: { _, _ in true },
            applySafeField: { _, _ in false }
        )
        #expect(await fallbackPasteWriter.apply("hello", to: directSnap) == .appliedPaste)

        let safeFieldWriter = SelectionWriter(
            activate: { _ in },
            validateAX: { _ in nil },
            restoreAX: { _ in false },
            validateClipboard: { _ in nil },
            applyDirect: { _, _ in false },
            applyPaste: { _, _ in false },
            applySafeField: { _, _ in true }
        )
        #expect(await safeFieldWriter.apply("hello", to: directSnap) == .appliedPaste)

        let manualWriter = SelectionWriter(
            activate: { _ in },
            validateAX: { _ in nil },
            restoreAX: { _ in false },
            validateClipboard: { _ in nil },
            applyDirect: { _, _ in false },
            applyPaste: { _, _ in false },
            applySafeField: { _, _ in false }
        )
        #expect(await manualWriter.apply("hello", to: directSnap) == .needsManualApply)
    }

    @Test func fnKeyStateDistinguishesTapAndHold() {
        var tap = FnKeyState()
        #expect(tap.flagsChanged(.maskSecondaryFn) == .armed)
        #expect(tap.flagsChanged([]) == .tap)
        #expect(tap.holdElapsed() == .none)

        var hold = FnKeyState()
        _ = hold.flagsChanged(.maskSecondaryFn)
        #expect(hold.holdElapsed() == .holdBegan)
        #expect(hold.flagsChanged([]) == .holdEnded)

        var typed = FnKeyState()
        _ = typed.flagsChanged(.maskSecondaryFn)
        _ = typed.holdElapsed()
        #expect(typed.keyDown() == .holdCancelled)
        #expect(typed.flagsChanged([]) == .none)

        var combo = FnKeyState()
        _ = combo.flagsChanged(.maskSecondaryFn)
        _ = combo.holdElapsed()
        #expect(combo.flagsChanged([.maskSecondaryFn, .maskCommand]) == .holdCancelled)
        #expect(combo.flagsChanged(.maskCommand) == .none)
        #expect(combo.flagsChanged([]) == .none)

        var key = FnKeyState()
        _ = key.flagsChanged(.maskSecondaryFn)
        #expect(key.keyDown() == .none)
        #expect(key.flagsChanged([]) == .none)

        var modifier = FnKeyState()
        #expect(modifier.flagsChanged([.maskAlternate, .maskSecondaryFn]) == .none)
        #expect(modifier.flagsChanged(.maskAlternate) == .none)
        #expect(modifier.flagsChanged([]) == .none)
    }

    @Test func rewriteLayoutClampsOnSecondaryDisplay() {
        let secondary = CGRect(x: 1920, y: -360, width: 2560, height: 1440)
        let bounds = CGRect(x: 1922, y: 1060, width: 80, height: 20)
        let dot = RewriteLayout.dotOrigin(near: bounds, visible: secondary)
        #expect(dot.x >= secondary.minX + 4)
        #expect(dot.y + RewriteLayout.dotSize <= secondary.maxY - 4)

        let panelOrigin = RewriteLayout.panelOrigin(near: bounds, size: NSSize(width: RewriteLayout.width, height: RewriteLayout.barHeight), visible: secondary)
        #expect(panelOrigin.x >= secondary.minX + 8)
        #expect(panelOrigin.y + RewriteLayout.barHeight <= bounds.minY)
    }

    @MainActor @Test func clipboardNestedSuspendAndRewriteDotPreference() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let clipboard = Clipboard(dir: root)
        #expect(!clipboard.isSuspended)
        await clipboard.withSuspended {
            #expect(clipboard.isSuspended)
            clipboard.suspend()
            #expect(clipboard.isSuspended)
            clipboard.resume()
            #expect(clipboard.isSuspended)
        }
        #expect(!clipboard.isSuspended)

        let suite = "etui-rewrite-dot-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let controller = RewriteController(clipboard: clipboard, voice: VoiceController(clipboard: clipboard), defaults: defaults)
        #expect(controller.dotEnabled)
        controller.setDotEnabled(false)
        #expect(!controller.dotEnabled)

        let reloaded = RewriteController(clipboard: clipboard, voice: VoiceController(clipboard: clipboard), defaults: defaults)
        #expect(!reloaded.dotEnabled)

        let history = History()
        let entries = [Entry.rewriteDot(true)]
        for query in ["rewrite", "dot", "mote", "gaixie"] {
            #expect(Rank.query(query, apps: entries, history: history, now: 0).map(\.id) == ["internal.rewrite-dot"], "\(query)")
        }
    }

    @MainActor @Test func rewritePanelRoutesErrorResultAndFollowUpWithoutOverlap() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let clipboard = Clipboard(dir: root)
        let panel = RewritePanel(clipboard: clipboard)
        defer { panel.dismiss(hiding: false) }

        panel.loadCommandsForTesting([
            RewriteCommand(name: "fix", prompt: "Fix grammar."),
            RewriteCommand(name: "formal", prompt: "Use formal tone."),
        ])
        panel.updateForInputText("/f")
        #expect(panel.suggestionCount == 2)
        #expect(!panel.isSendButtonHidden)

        panel.showError("HTTP 500")
        #expect(!panel.hasDisplayedResult)
        #expect(panel.isApplyButtonHidden)
        #expect(panel.visibleStatusText == "HTTP 500")

        panel.showResult("Rewritten text.")
        #expect(panel.hasDisplayedResult)
        #expect(panel.isSendButtonHidden)
        #expect(!panel.isApplyButtonHidden)
        #expect(!panel.isCancelButtonHidden)
        #expect(!panel.inputFieldFrame.intersects(panel.cancelButtonFrame))
        #expect(!panel.cancelButtonFrame.intersects(panel.applyButtonFrame))

        panel.updateForInputText("make it shorter")
        #expect(!panel.isSendButtonHidden)
        #expect(panel.isApplyButtonHidden)
        #expect(panel.isCancelButtonHidden)
        #expect(!panel.inputFieldFrame.intersects(panel.sendButtonFrame))

        panel.updateForInputText("")
        #expect(panel.isSendButtonHidden)
        #expect(!panel.isApplyButtonHidden)
        #expect(!panel.isCancelButtonHidden)

        panel.cancelOperation(nil)
        #expect(!panel.hasDisplayedResult)
        #expect(!panel.isVisible)

        panel.showError("HTTP 500")
        #expect(!panel.isStatusLabelHidden)
        panel.updateForInputText("/f")
        #expect(panel.visibleStatusText.isEmpty)
        #expect(panel.isStatusLabelHidden)
        #expect(panel.suggestionCount == 2)

        panel.showError("HTTP 503")
        #expect(!panel.isStatusLabelHidden)
        #expect(panel.suggestionCount == 2)
        #expect(!panel.suggestionsFrame.intersects(panel.statusLabelFrame))
    }

    @MainActor @Test func selectionGuardsConcealedPasteboardSuspendedReentryAndFieldSplice() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("secret", forType: .string)
        #expect(!Clipboard.isConcealed(board))
        board.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        #expect(Clipboard.isConcealed(board))

        #expect(Selection.splicedField("hello world", range: TextRange(location: 6, length: 5), expected: "world", replacement: "Etui") == "hello Etui")
        #expect(Selection.splicedField("hello world", range: TextRange(location: 6, length: 5), expected: "other", replacement: "Etui") == nil)

        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clipboard = Clipboard(dir: root)
        clipboard.suspend()
        defer { clipboard.resume() }
        #expect(await Selection.readClipboard(clipboard: clipboard, skippingSelf: false) == nil)
    }
}

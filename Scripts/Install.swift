import AppKit

func fail(_ message: String) -> Never {
    fputs("Etui: \(message)\n", stderr)
    exit(1)
}

@MainActor func waitUntil(_ condition: () -> Bool, failure: String) async {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition() {
        guard ContinuousClock.now < deadline else { fail(failure) }
        try? await Task.sleep(for: .milliseconds(50))
    }
}

let source = URL(fileURLWithPath: CommandLine.arguments[1])
let target = URL(fileURLWithPath: CommandLine.arguments[2])
let executable = target.appendingPathComponent("Contents/MacOS/Etui").resolvingSymlinksInPath()
guard let id = Bundle(url: source)?.bundleIdentifier, target.pathExtension == "app" else {
    fail("Invalid application path.")
}

func hasExited(_ pid: pid_t) -> Bool {
    pid > 0 && kill(pid, 0) == -1 && errno == ESRCH
}

@MainActor func instances() -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: id).filter {
        $0.executableURL?.lastPathComponent == "Etui" && !hasExited($0.processIdentifier)
    }
}

let launchID = UUID().uuidString
var ready = false
let notifications = DistributedNotificationCenter.default()
let observer = notifications.addObserver(forName: .init("me.samzong.etui.ready"), object: launchID, queue: .main) { _ in
    MainActor.assumeIsolated { ready = true }
}
defer { notifications.removeObserver(observer) }

let previous = instances()
guard previous.allSatisfy({ $0.executableURL?.resolvingSymlinksInPath() == executable }) else {
    fail("Another copy of Etui is running. Quit it and run make install again.")
}
let previousPIDs = previous.map(\.processIdentifier)
for app in previous { app.terminate() }
await waitUntil({ previousPIDs.allSatisfy(hasExited) }, failure: "Etui did not quit. Installation stopped.")

do {
    let files = FileManager.default
    if files.fileExists(atPath: target.path) { try files.removeItem(at: target) }
    try files.copyItem(at: source, to: target)
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.arguments = ["--install", launchID]
    configuration.promptsUserIfNeeded = false
    let app: NSRunningApplication = try await NSWorkspace.shared.openApplication(at: target, configuration: configuration)
    await waitUntil({ ready || hasExited(app.processIdentifier) }, failure: "Etui did not finish launching.")
    guard ready, !app.isTerminated,
          app.executableURL?.resolvingSymlinksInPath() == executable, instances() == [app] else {
        fail("The installed copy of Etui did not start as the only instance.")
    }
} catch {
    fail(error.localizedDescription)
}

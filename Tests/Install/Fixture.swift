import AppKit

#if FIRST
let build = "A"
#else
let build = "B"
#endif

let root = Bundle.main.bundleURL.deletingLastPathComponent()
let log = try FileHandle(forWritingTo: root.appendingPathComponent("events"))

func record(_ event: String) {
    log.seekToEndOfFile()
    log.write(Data("\(event) \(build) \(getpid())\n".utf8))
}

final class Fixture: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_: Notification) {
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("exit").path) {
            Thread.sleep(forTimeInterval: 0.3)
            exit(1)
        }
        let args = CommandLine.arguments
        guard args.count >= 3, args[1] == "--install" else { exit(2) }
        DistributedNotificationCenter.default().postNotificationName(
            .init("me.samzong.etui.ready"), object: args[2], userInfo: nil, deliverImmediately: true
        )
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("hold").path) {
            record("refused")
            return .terminateCancel
        }
        Thread.sleep(forTimeInterval: 0.35)
        record("quit")
        return .terminateNow
    }
}

record("launch")
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let fixture = Fixture()
app.delegate = fixture
app.run()

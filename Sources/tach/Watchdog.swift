import Foundation

/// Self-watchdog: if the main run loop stops beating (UI wedged), re-exec
/// ourselves. Worst-case failure mode is a ~2 second blank menu bar, never
/// a user force-quit.
final class Watchdog {
    private final class Lock { var raw = os_unfair_lock_s() }
    private let lock = Lock()
    private var lastBeat: Double = CFAbsoluteTimeGetCurrent()
    private let timeout: TimeInterval

    init(timeout: TimeInterval = 5.0) {
        self.timeout = timeout
    }

    /// Call from the main run loop heartbeat.
    func beat() {
        os_unfair_lock_lock(&lock.raw)
        lastBeat = CFAbsoluteTimeGetCurrent()
        os_unfair_lock_unlock(&lock.raw)
    }

    func start() {
        Thread.detachNewThread { [self] in
            while true {
                usleep(200_000)
                os_unfair_lock_lock(&lock.raw)
                let stale = CFAbsoluteTimeGetCurrent() - lastBeat
                os_unfair_lock_unlock(&lock.raw)
                if stale > timeout {
                    relaunch()
                    return
                }
            }
        }
    }

    /// Main loop is beating, but the status item has left the menu bar
    /// (FrontBoard scene-creation failure — usually right after a display
    /// change). The process is healthy; the UI is not. No in-place recovery
    /// exists, so restart immediately.
    func reportItemLost() {
        relaunch()
    }

    private func relaunch() {
        let arg0 = CommandLine.arguments.first ?? "tach"
        let path: String
        if arg0.hasPrefix("/") {
            path = arg0
        } else {
            path = "\(FileManager.default.currentDirectoryPath)/\(arg0)"
        }
        guard FileManager.default.isExecutableFile(atPath: path) else { exit(1) }

        var argv: [UnsafeMutablePointer<CChar>?] = [
            path.withCString { strdup($0) },
            nil
        ]
        execv(path, &argv)   // replaces this process; returns only on failure
        exit(1)
    }
}

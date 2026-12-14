// EngineController.swift — spawns and supervises the bundled `erengine`.
//
// The LaunchAgent keeps this app alive; this app keeps the USB engine alive. The
// engine binary ships inside the app bundle (Contents/Resources/erengine) and is
// run in its default bridge mode. If it exits — including the case where the
// Eleven Rack is unplugged, which makes erengine return immediately — it is
// respawned after a short backoff, so the device "just works" once reconnected.
//
// If streaming fails (exit 6/7 — sustained USB errors the engine could not ride
// out in-process; exit 7 means it also port-reset the device), relaunches back
// off exponentially (2 → 30 s) so a wedged device isn't reset in a tight loop,
// and the UI reports a device fault instead of "not connected".

import Foundation

final class EngineController {
    private var process: Process?
    private var shouldRun = false
    private var lastLaunch = Date.distantPast
    private let queue = DispatchQueue(label: "co.uk.matthousley.ElevenRack.engine")

    /// PID of the running engine, or nil.
    private(set) var pid: Int32?

    /// Engine exit codes (see erengine.c).
    private enum Exit {
        static let deviceAbsent: Int32 = 1
        static let streamFailed: Int32 = 6
        static let deviceReset: Int32 = 7
    }

    /// Consecutive engine runs that ended in a streaming failure (exit 6/7) without
    /// a healthy run in between. Non-zero means the device is present but faulted.
    /// Read from the UI thread for status; a benign race with the engine queue is fine.
    private(set) var consecutiveFailures = 0

    /// Launch the next engine with ER_USB_RESET=1 (port-reset the device, then exit).
    private var resetOnNextLaunch = false

    /// A run at least this long counts as healthy and clears the failure count.
    private static let healthyRunSeconds: TimeInterval = 10

    /// Whether supervision is active (start() called, stop() not yet). Read from
    /// the UI thread for status; a benign race with the engine queue is fine.
    private(set) var supervising = false

    /// Whether the bundled engine binary exists and is runnable.
    var isEngineAvailable: Bool {
        guard let u = engineURL else { return false }
        return FileManager.default.isExecutableFile(atPath: u.path)
    }

    /// Location of the bundled engine binary.
    private var engineURL: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("erengine")
    }

    /// Begin supervising: launch now and respawn on exit until `stop()`.
    func start() {
        queue.async {
            self.shouldRun = true
            self.supervising = true
            self.killStrayEngines()   // reclaim the USB device from any orphaned engine
            self.launch()
        }
    }

    /// Stop supervising and terminate the engine (no respawn).
    func stop() {
        queue.async {
            self.shouldRun = false
            self.supervising = false
            self.process?.terminationHandler = nil
            self.process?.terminate()
            self.process = nil
            self.pid = nil
        }
    }

    /// Kill the current engine; supervision respawns it immediately. If the device
    /// is faulted (recent streaming failures), the relaunch first port-resets it —
    /// the software equivalent of unplugging it — instead of reopening it as-is.
    func restart() {
        queue.async {
            guard self.shouldRun else { return }
            self.lastLaunch = .distantPast   // bypass backoff for a manual restart
            if self.consecutiveFailures > 0 { self.resetOnNextLaunch = true }
            if let p = self.process {
                p.terminate()                // terminationHandler relaunches
            } else {
                self.launch()                // between retries: don't wait out the backoff
            }
        }
    }

    // MARK: - Private

    private func launch() {
        guard shouldRun, process == nil, let url = engineURL,
              FileManager.default.isExecutableFile(atPath: url.path) else { return }

        let p = Process()
        p.executableURL = url
        p.arguments = []                     // default bridge mode
        // Assert the persisted hardware clock source at startup (ER_CLOCK; the engine reads it once).
        var env = ProcessInfo.processInfo.environment
        env["ER_CLOCK"] = String(UserDefaults.standard.object(forKey: ER.clockSourceKey) as? Int ?? ER.defaultClockSource)
        if resetOnNextLaunch {
            env["ER_USB_RESET"] = "1"
            resetOnNextLaunch = false
        }
        p.environment = env
        if let log = openLog() {
            p.standardOutput = log
            p.standardError = log
        }
        p.terminationHandler = { [weak self] proc in
            guard let self = self else { return }
            let status = proc.terminationReason == .exit ? proc.terminationStatus : -1
            self.queue.async {
                // A stale handler (a newer engine is already running) must not clobber state.
                guard self.process === proc else { return }
                self.process = nil
                self.pid = nil
                let alive = Date().timeIntervalSince(self.lastLaunch)
                if alive >= Self.healthyRunSeconds { self.consecutiveFailures = 0 }
                guard self.shouldRun else { return }
                let delay: TimeInterval
                switch status {
                case Exit.streamFailed, Exit.deviceReset:
                    // The device is there but streaming failed (and, for 7, was reset).
                    // Back off exponentially so a device that needs a power-cycle is
                    // not port-reset in a tight loop: 2, 4, 8, 16, 30, 30 … s.
                    self.consecutiveFailures += 1
                    delay = min(30.0, 2.0 * pow(2.0, Double(self.consecutiveFailures - 1)))
                    NSLog("ElevenRack: engine streaming failure (exit \(status)), retry \(self.consecutiveFailures) in \(delay) s")
                case Exit.deviceAbsent:
                    // Not found — e.g. unplugged, or still re-enumerating after a reset.
                    // Keep polling at the normal rate so a replug is picked up quickly.
                    delay = 2.0
                default:
                    // Backoff: if it died within 3 s of launching, wait before retrying
                    // so we don't spin; otherwise retry promptly.
                    delay = alive < 3.0 ? 2.0 : 0.5
                }
                self.queue.asyncAfter(deadline: .now() + delay) { self.launch() }
            }
        }
        do {
            try p.run()
            process = p
            pid = p.processIdentifier
            lastLaunch = Date()
        } catch {
            NSLog("ElevenRack: failed to launch engine: \(error)")
            queue.asyncAfter(deadline: .now() + 2.0) { self.launch() }
        }
    }

    /// Terminate any engine processes not owned by this app — e.g. one orphaned
    /// when a previous app instance was force-quit (a LaunchAgent reload, logout,
    /// crash). An orphan keeps the USB device claimed and would block our own
    /// engine. Uses SIGTERM (never -9) so the stray runs its teardown and releases
    /// the USB device, then waits (bounded) for it to actually exit before we
    /// launch a replacement.
    private func killStrayEngines() {
        guard let path = engineURL?.path else { return }
        run("/usr/bin/pkill", ["-f", path])
        // Wait up to ~2 s for strays to exit and release the device.
        for _ in 0..<20 {
            if run("/usr/bin/pgrep", ["-f", path]) != 0 { return }   // none left
            usleep(100_000)
        }
    }

    /// Run a tool synchronously; returns its exit status (or -1 on failure).
    @discardableResult
    private func run(_ tool: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    private func openLog() -> FileHandle? {
        let fm = FileManager.default
        guard let logs = fm.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Logs/ElevenRack", isDirectory: true) else { return nil }
        try? fm.createDirectory(at: logs, withIntermediateDirectories: true)
        let file = logs.appendingPathComponent("engine.log")
        if !fm.fileExists(atPath: file.path) { fm.createFile(atPath: file.path, contents: nil) }
        guard let h = try? FileHandle(forWritingTo: file) else { return nil }
        h.seekToEndOfFile()
        return h
    }
}

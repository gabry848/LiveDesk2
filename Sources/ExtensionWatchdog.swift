import AppKit
import Darwin
import os

/// Brings the wallpaper back when LiveDesk's wallpaper extension dies.
///
/// WallpaperAgent does not launch a wallpaper extension again once its
/// process has died (seen on macOS 27.2): every later request fails with
/// NSXPCConnectionInvalid (4099) and the desktop shows no LiveDesk wallpaper
/// until the agent restarts. While LiveDesk is the system wallpaper and the
/// desktop can be seen, the app watches the extension process and restarts
/// the agent when it is gone. Restarts back off (30 s, 2 min, 8 min) and stop
/// after three that did not help, until the screens wake again.
@MainActor
final class ExtensionWatchdog {
    static let shared = ExtensionWatchdog()

    static let executableSuffix = "/LiveDeskWallpaper.appex/Contents/MacOS/LiveDeskWallpaper"
    static let agentPath = "/System/Library/CoreServices/WallpaperAgent.app/Contents/MacOS/WallpaperAgent"

    private let log = Logger(subsystem: "local.livedesk2", category: "watchdog")
    private var started = false
    private var exitSource: DispatchSourceProcess?
    private var watchedPID: pid_t = 0
    private var checkWork: DispatchWorkItem?
    private var timer: Timer?
    private var screensAsleep = false
    private var sessionInactive = false
    private var lastRestart: Date?
    /// Agent restarts in a row after which the extension was still missing.
    private var failedRestarts = 0
    private let backoff: [TimeInterval] = [30, 120, 480]

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        let wnc = NSWorkspace.shared.notificationCenter
        wnc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ExtensionWatchdog.shared.screensAsleep = true }
        }
        wnc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let w = ExtensionWatchdog.shared
                w.screensAsleep = false
                w.failedRestarts = 0
                w.scheduleCheck(after: 8)
            }
        }
        wnc.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ExtensionWatchdog.shared.sessionInactive = true }
        }
        wnc.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                ExtensionWatchdog.shared.sessionInactive = false
                ExtensionWatchdog.shared.scheduleCheck(after: 8)
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            MainActor.assumeIsolated { ExtensionWatchdog.shared.check() }
        }
        // At login WallpaperAgent may still be starting the extension.
        scheduleCheck(after: 15)
    }

    /// Something changed on the desktop (a wallpaper was applied, screens
    /// changed): the extension has to be there to show it.
    func poke() {
        guard started else { return }
        scheduleCheck(after: 5)
    }

    private func scheduleCheck(after delay: TimeInterval) {
        checkWork?.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { ExtensionWatchdog.shared.check() } }
        checkWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func check() {
        guard SystemWallpaper.isActive, !screensAsleep, !sessionInactive,
              NativeWallpaper.currentProvider() == SystemWallpaper.providerID else { return }
        let processes = Self.processes()
        if let pid = processes.first(where: { $0.path.hasSuffix(Self.executableSuffix) })?.pid {
            failedRestarts = 0
            watch(pid)
            return
        }
        // A WallpaperAgent that just started launches the extension within a
        // second or two; give it time before calling it stuck.
        if let agent = processes.first(where: { $0.path == Self.agentPath }) {
            let age = Date().timeIntervalSince1970 - Double(Self.startTime(of: agent.pid) ?? 0)
            if age < 20 {
                scheduleCheck(after: 20 - age + 1)
                return
            }
        }
        restartAgent()
    }

    private func watch(_ pid: pid_t) {
        guard pid != watchedPID else { return }
        log.notice("watching the wallpaper extension (pid \(pid, privacy: .public))")
        exitSource?.cancel()
        watchedPID = pid
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated {
                let w = ExtensionWatchdog.shared
                guard w.watchedPID == pid else { return }
                w.log.notice("wallpaper extension exited (pid \(pid, privacy: .public))")
                w.exitSource?.cancel()
                w.exitSource = nil
                w.watchedPID = 0
                w.scheduleCheck(after: 6)
            }
        }
        source.resume()
        exitSource = source
    }

    private func restartAgent() {
        guard failedRestarts < backoff.count else { return }
        if let last = lastRestart {
            let wait = backoff[failedRestarts] - Date().timeIntervalSince(last)
            if wait > 0 {
                scheduleCheck(after: wait)
                return
            }
        }
        failedRestarts += 1
        lastRestart = Date()
        log.error("wallpaper extension not running: restarting WallpaperAgent (attempt \(self.failedRestarts, privacy: .public))")
        NativeWallpaper.restartAgent()
        scheduleCheck(after: 10)
    }

    // MARK: Processes

    private struct RunningProcess {
        let pid: pid_t
        let path: String
    }

    /// Every process of this user with its executable path.
    private static func processes() -> [RunningProcess] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 32)
        let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard filled > 0 else { return [] }
        var path = [CChar](repeating: 0, count: 4096)
        var out: [RunningProcess] = []
        for pid in pids.prefix(Int(filled)) where pid > 0 {
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
            out.append(RunningProcess(pid: pid, path: String(cString: path)))
        }
        return out
    }

    /// When the process started (seconds since 1970).
    private static func startTime(of pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec
    }
}

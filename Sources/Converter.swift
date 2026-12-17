import Foundation
import Observation

/// Runs install_aerials.py (the video pipeline) one command at a time and
/// turns its JSON progress lines into jobs the interface can show.
@MainActor
@Observable
final class Converter {
    struct Job: Identifiable, Equatable {
        enum State: Equatable { case queued, running, done, failed(String) }
        let id: String
        var title: String
        var fraction: Double = 0
        var state: State = .queued
    }

    var jobs: [Job] = []
    private(set) var isBusy = false
    @ObservationIgnored private var queue: [() -> Void] = []

    var activeJobs: [Job] { jobs.filter { $0.state == .queued || $0.state == .running } }
    func job(_ id: String) -> Job? { jobs.first { $0.id == id } }

    func importAll(completion: @escaping () -> Void) {
        enqueue(["--json"], onEvent: { _ in }, completion: { _ in completion() })
    }

    func makeVariant(key: String, title: String, filter: String, start: Double?, length: Double?,
                     speed: Double, label: String, completion: @escaping (String?) -> Void) {
        var args = ["variant", "--key", key, "--vf", filter, "--speed", String(format: "%.4f", speed), "--label", label, "--json"]
        if let start { args += ["--start", String(format: "%.3f", start)] }
        if let length { args += ["--length", String(format: "%.3f", length)] }
        let jobID = "variant-\(key)"
        upsert(Job(id: jobID, title: "\(title) · blocco schermo"))
        var result: String?
        enqueue(args, onEvent: { e in
            if e["event"] as? String == "variant" { result = e["id"] as? String }
        }, completion: { _ in completion(result) })
    }

    func makeDesktop30(key: String, title: String, completion: @escaping (String?) -> Void) {
        upsert(Job(id: "desk30-\(key)", title: "\(title) · 30 fps"))
        var result: String?
        enqueue(["desktop30", "--key", key, "--json"], onEvent: { e in
            if e["event"] as? String == "desktop30" { result = e["path"] as? String }
        }, completion: { _ in completion(result) })
    }

    func remove(key: String, completion: @escaping () -> Void) {
        enqueue(["remove", "--key", key, "--json"], onEvent: { _ in }, completion: { _ in completion() })
    }

    func clearFinished() {
        jobs.removeAll { $0.state == .done }
    }

    // MARK: Plumbing

    private func upsert(_ job: Job) {
        if let i = jobs.firstIndex(where: { $0.id == job.id }) { jobs[i] = job } else { jobs.append(job) }
    }

    private func enqueue(_ args: [String], onEvent: @escaping ([String: Any]) -> Void,
                         completion: @escaping (Int32) -> Void) {
        queue.append { [weak self] in self?.run(args, onEvent: onEvent, completion: completion) }
        if !isBusy { next() }
    }

    private func next() {
        guard !queue.isEmpty else { isBusy = false; return }
        isBusy = true
        queue.removeFirst()()
    }

    private func run(_ args: [String], onEvent: @escaping ([String: Any]) -> Void,
                     completion: @escaping (Int32) -> Void) {
        let p = Process()
        let brew = "/opt/homebrew/bin/python3"
        p.executableURL = URL(fileURLWithPath: FileManager.default.fileExists(atPath: brew) ? brew : "/usr/bin/python3")
        // The pipeline ships inside the app bundle; the library data stays in baseDir.
        let script = Bundle.main.url(forResource: "install_aerials", withExtension: "py")
            ?? baseDir.appendingPathComponent("install_aerials.py")
        p.arguments = ["-I", script.path] + args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["LIVEDESK_DATA"] = baseDir.path
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        var buffer = Data()
        out.fileHandleForReading.readabilityHandler = { h in
            let chunk = h.availableData
            guard !chunk.isEmpty else { return }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<nl)
                buffer.removeSubrange(buffer.startIndex...nl)
                guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.handle(obj)
                        onEvent(obj)
                    }
                }
            }
        }
        p.terminationHandler = { proc in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    out.fileHandleForReading.readabilityHandler = nil
                    completion(proc.terminationStatus)
                    self.next()
                }
            }
        }
        do { try p.run() } catch {
            completion(-1)
            next()
        }
    }

    private func handle(_ e: [String: Any]) {
        let job = e["job"] as? String ?? ""
        switch e["event"] as? String {
        case "plan":
            for j in e["jobs"] as? [[String: Any]] ?? [] {
                if let id = j["job"] as? String { upsert(Job(id: id, title: j["title"] as? String ?? id)) }
            }
        case "start":
            if var j = self.job(job) { j.state = .running; upsert(j) } else {
                upsert(Job(id: job, title: e["title"] as? String ?? job, state: .running))
            }
        case "progress":
            if var j = self.job(job) { j.state = .running; j.fraction = e["fraction"] as? Double ?? j.fraction; upsert(j) }
        case "done", "variant", "desktop30":
            if var j = self.job(job) { j.state = .done; j.fraction = 1; upsert(j) }
        case "error":
            if var j = self.job(job) { j.state = .failed(e["message"] as? String ?? "errore"); upsert(j) }
        default:
            break
        }
    }
}

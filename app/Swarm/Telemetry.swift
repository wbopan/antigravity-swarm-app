import Foundation
import UIKit

/// Timings and failures the app sees, sent to swarmd's `POST /v1/telemetry` in batches and kept
/// there 15 days (`~/.local/share/swarmd/telemetry.db`). Events that cannot be sent
/// wait in memory (at most 2000) and go with the next batch.
@MainActor
final class Telemetry {
    static let shared = Telemetry()

    private var buffer: [[String: Any]] = []
    private var flushing = false
    private var timer: Timer?
    var api: (@MainActor () -> API)?

    private let device: String = {
#if targetEnvironment(macCatalyst)
        "mac"
#else
        UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
#endif
    }()
    private let build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0

    private init() {
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { _ in
            Task { @MainActor in Telemetry.shared.flush() }
        }
        HangWatch.start()
    }

    /// One event. `ms` is the duration or latency it measures, when it has one.
    nonisolated static func log(_ kind: String, session: String? = nil, ms: Double? = nil, _ data: [String: Any] = [:]) {
        var e = data
        e["t"] = Date().timeIntervalSince1970
        e["kind"] = kind
        if let session { e["session"] = session }
        if let ms { e["ms"] = (ms * 10).rounded() / 10 }
        let event = e as [String: Any]
        let box = Box(event)
        Task { @MainActor in Telemetry.shared.add([box.value]) }
    }

    /// Events from the web view (already shaped, with `src: "web"`).
    func add(_ events: [[String: Any]]) {
        buffer.append(contentsOf: events)
        if buffer.count > 2000 { buffer.removeFirst(buffer.count - 2000) }
        if buffer.count >= 100 { flush() }
    }

    func flush() {
        guard !flushing, !buffer.isEmpty, let api = api?() else { return }
        let batch = buffer
        buffer.removeAll()
        flushing = true
        Task {
            do {
                try await api.post("/v1/telemetry", ["device": device, "build": build, "events": batch], timeout: 30)
            } catch {
                // Keep them for the next try; newer events win when the buffer is full.
                buffer.insert(contentsOf: batch, at: 0)
                if buffer.count > 2000 { buffer.removeFirst(buffer.count - 2000) }
            }
            flushing = false
        }
    }
}

/// Moves a non-Sendable dictionary across to the main actor; it is never touched again here.
private struct Box: @unchecked Sendable {
    let value: [String: Any]
    init(_ value: [String: Any]) { self.value = value }
}

/// Notices when the main thread stops answering: a background thread asks it to run a block every
/// half second and records how late the answer came when that is over 250 ms.
enum HangWatch {
    private static let queue = DispatchQueue(label: "swarm.hangwatch", qos: .utility)

    static func start() {
        queue.async { tick() }
    }

    private static func tick() {
        let sent = DispatchTime.now()
        let answered = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { answered.signal() }
        answered.wait()
        let ms = Double(DispatchTime.now().uptimeNanoseconds - sent.uptimeNanoseconds) / 1_000_000
        // Over 20 s is the app coming back from suspension, not a hang (iOS kills a real one sooner).
        if ms > 250 && ms < 20_000 {
            let active = DispatchQueue.main.sync { MainActor.assumeIsolated { UIApplication.shared.applicationState == .active } }
            if active { Telemetry.log("hang", ms: ms) }
        }
        queue.asyncAfter(deadline: .now() + 0.5) { tick() }
    }
}

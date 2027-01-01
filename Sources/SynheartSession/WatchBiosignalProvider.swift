import Foundation

/// Heart rate from a companion Apple Watch, as an ordinary ``BiosignalProvider``.
///
/// ```swift
/// let session = SynheartSession(provider: WatchBiosignalProvider(relay: WatchSessionRelay()))
/// let events = try session.startSession(config: config) // also starts the watch
/// try session.stopSession(sessionId: config.sessionId)  // also stops it
/// ```
///
/// ``SynheartSession`` keeps running on the phone and owns the session; the
/// watch is only its sensor. A watch that can't start, or drops out, therefore
/// does not end the session: the reason goes to `onWatchError` and the session
/// goes on without heart rate.
public final class WatchBiosignalProvider: BiosignalProvider, SessionBoundProvider {
    private let relay: WatchSessionRelay
    private let onWatchError: (SessionErrorCode, String) -> Void

    // Main queue only.
    private var onSample: ((BiosignalSample) -> Void)?
    private var hrTask: Task<Void, Never>?
    private var sessionTask: Task<Void, Never>?
    /// Newest sample passed on; a watch may repeat its buffer in every frame.
    private var lastTimestampMs = Int64.min
    private var hasRawSamples = false

    /// - Parameter onWatchError: Called on the main queue when the watch
    ///   reports or causes an error.
    public init(relay: WatchSessionRelay,
                onWatchError: @escaping (SessionErrorCode, String) -> Void = { _, _ in }) {
        self.relay = relay
        self.onWatchError = onWatchError
    }

    /// Optimistic: whether a watch answers is only known from ``status``.
    public var isAvailable: Bool { true }
    public var name: String { "watch" }

    /// Whether a watch is connected right now.
    public var status: WatchStatus { relay.status }

    public func startStreaming(onSample: @escaping (BiosignalSample) -> Void) throws {
        hrTask?.cancel()
        let samples = relay.hrSamples()
        onMain {
            self.onSample = onSample
            self.lastTimestampMs = .min
            self.hasRawSamples = false
        }
        hrTask = Task { @MainActor [weak self] in
            for await sample in samples {
                self?.raw(sample.timestampMs, sample.bpm, nil)
            }
        }
    }

    public func stopStreaming() {
        hrTask?.cancel()
        hrTask = nil
        sessionTask?.cancel()
        sessionTask = nil
        onMain { self.onSample = nil }
    }

    func sessionDidStart(_ config: SessionConfig) {
        sessionTask?.cancel()
        let events = relay.startSession(config: config)
        sessionTask = Task { @MainActor [weak self] in
            for await event in events { self?.handle(event) }
        }
    }

    func sessionDidStop(_ sessionId: String) { relay.stopSession(sessionId: sessionId) }

    private func handle(_ event: SessionEvent) {
        switch event {
        case .biosignalFrame(_, _, _, let samples):
            for sample in samples {
                guard let ts = (sample["timestamp_ms"] as? NSNumber)?.int64Value,
                      let bpm = (sample["bpm"] as? NSNumber)?.doubleValue else { continue }
                raw(ts, bpm, sample["rr_intervals_ms"] as? [Double])
            }
        case .sessionFrame(_, _, let emittedAtMs, let metrics, _):
            // A watch that sends only computed frames: its mean is the best there is.
            guard !hasRawSamples, let bpm = (metrics["hr_mean_bpm"] as? NSNumber)?.doubleValue,
                  bpm > 0 else { return }
            emit(emittedAtMs, bpm, nil)
        case .sessionError(_, let code, let message):
            // After a stop, nobody is waiting for this watch any more.
            if onSample != nil { onWatchError(code, message) }
        case .sessionStarted, .sessionSummary:
            break // the phone's own session reports these
        }
    }

    private func raw(_ timestampMs: Int64, _ bpm: Double, _ rr: [Double]?) {
        hasRawSamples = true
        emit(timestampMs, bpm, rr)
    }

    private func emit(_ timestampMs: Int64, _ bpm: Double, _ rr: [Double]?) {
        guard timestampMs > lastTimestampMs else { return }
        lastTimestampMs = timestampMs
        onSample?(BiosignalSample(timestampMs: timestampMs, bpm: bpm,
                                  rrIntervalsMs: rr, source: name))
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }
}

/// A provider whose device has to be told when a session starts and stops.
protocol SessionBoundProvider {
    func sessionDidStart(_ config: SessionConfig)
    func sessionDidStop(_ sessionId: String)
}

import Foundation

/// Phone-side relay that runs a session on a companion Apple Watch over
/// WatchConnectivity.
///
///   1. ``startSession(config:)`` sends a `start_session` command to the watch.
///   2. The watch streams its events back, as typed ``SessionEvent``s.
///   3. The stream finishes on the watch's `session_summary` or `session_error`.
///
/// The phone computes nothing here: the watch owns the session. To keep the
/// session on the phone and use the watch only as its heart-rate source, use
/// ``WatchBiosignalProvider``.
///
/// ## Sharing `WCSession`
///
/// iOS allows one `WCSession` delegate per app. By default the relay takes that
/// place. If your app already has a delegate, create the relay with
/// `takesDelegate: false` and pass what your delegate receives to
/// ``handleReceived(_:)``.
public final class WatchSessionRelay {

    private final class ActiveSession {
        let config: SessionConfig
        let continuation: AsyncStream<SessionEvent>.Continuation
        var timeout: DispatchWorkItem?

        init(config: SessionConfig, continuation: AsyncStream<SessionEvent>.Continuation) {
            self.config = config
            self.continuation = continuation
        }
    }

    private let transport: WatchTransport
    private let ackTimeout: TimeInterval

    // Main queue only.
    private var active: ActiveSession?
    private var hrListeners: [UUID: AsyncStream<WatchHrSample>.Continuation] = [:]

    init(transport: WatchTransport, ackTimeout: TimeInterval = 10) {
        self.transport = transport
        self.ackTimeout = ackTimeout
        transport.onMessage = { [weak self] body in self?.handleReceived(body) }
        transport.activate()
    }

    /// Connectivity right now. Reports nothing reachable until the system has
    /// activated the connection, shortly after the relay is created.
    public var status: WatchStatus { transport.status }

    /// Start a session on the watch and stream its events.
    ///
    /// Yields a `.sessionError` rather than throwing when the watch can't be
    /// reached or doesn't answer: a watch out of range is an ordinary condition
    /// to show, not an exception. Starting a second session ends the first
    /// stream with an error.
    public func startSession(config: SessionConfig) -> AsyncStream<SessionEvent> {
        AsyncStream(bufferingPolicy: .unbounded) { continuation in
            let session = ActiveSession(config: config, continuation: continuation)
            continuation.onTermination = { [weak self] _ in
                self?.onMain { self?.remove(session) }
            }
            onMain { self.begin(session) }
        }
    }

    /// Ask the watch to stop a session.
    ///
    /// Best effort: the watch also stops on its own duration timer, so a lost
    /// command ends the session late rather than never.
    public func stopSession(sessionId: String) {
        onMain {
            self.transport.send(["command": "stop_session", "session_id": sessionId]) { _ in }
        }
    }

    /// Heart rate the watch measured, whether or not a session is running.
    public func hrSamples() -> AsyncStream<WatchHrSample> {
        AsyncStream(bufferingPolicy: .bufferingNewest(256)) { continuation in
            let id = UUID()
            continuation.onTermination = { [weak self] _ in
                self?.onMain { self?.hrListeners[id] = nil }
            }
            onMain { self.hrListeners[id] = continuation }
        }
    }

    /// Feed one message from the watch in. Only needed with
    /// `takesDelegate: false`; messages of other kinds are ignored, so a
    /// delegate can pass on everything it receives.
    public func handleReceived(_ body: [String: Any]) {
        onMain { self.receive(body) }
    }

    // MARK: - Main queue

    private func begin(_ session: ActiveSession) {
        if let previous = active {
            fail(previous, .invalidState, "Replaced by session \(session.config.sessionId)")
        }
        active = session

        // Accepted by the system is not answered by the app, so wait for the
        // watch's first event. Without this a silent watch leaves the session
        // open forever.
        let timeout = DispatchWorkItem { [weak self, weak session] in
            guard let self = self, let session = session else { return }
            self.fail(session, .sensorUnavailable,
                      "The watch did not answer within \(Int(self.ackTimeout))s. "
                          + "Check that the companion app is installed and open on the watch.")
        }
        session.timeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + ackTimeout, execute: timeout)

        transport.send(startCommand(session.config)) { [weak self, weak session] message in
            self?.onMain {
                guard let self = self, let session = session else { return }
                self.fail(session, .sensorUnavailable, message)
            }
        }
    }

    private func receive(_ body: [String: Any]) {
        if body["type"] as? String == "hr_sample" {
            guard let bpm = (body["bpm"] as? NSNumber)?.doubleValue else { return }
            let measured = (body["timestamp_ms"] ?? body["ts_ms"]) as? NSNumber
            let sample = WatchHrSample(
                timestampMs: measured?.int64Value ?? Int64(Date().timeIntervalSince1970 * 1000),
                bpm: bpm
            )
            hrListeners.values.forEach { $0.yield(sample) }
            return
        }
        // A late event of an earlier session must not end this one.
        guard let event = SessionEvent(from: body), let session = active,
              event.sessionId == session.config.sessionId else { return }

        session.timeout?.cancel()
        session.continuation.yield(event)
        switch event {
        case .sessionSummary, .sessionError:
            session.continuation.finish()
            remove(session)
        default:
            break
        }
    }

    private func fail(_ session: ActiveSession, _ code: SessionErrorCode, _ message: String) {
        guard active === session else { return }
        session.continuation.yield(
            .sessionError(sessionId: session.config.sessionId, code: code, message: message)
        )
        session.continuation.finish()
        remove(session)
    }

    private func remove(_ session: ActiveSession) {
        session.timeout?.cancel()
        if active === session { active = nil }
    }

    private func startCommand(_ config: SessionConfig) -> [String: Any] {
        var message: [String: Any] = [
            "command": "start_session",
            "session_id": config.sessionId,
            "mode": config.mode.rawValue,
            "duration_sec": config.durationSec,
            "profile": [
                "window_sec": config.profile.windowSec,
                "emit_interval_sec": config.profile.emitIntervalSec,
            ],
        ]
        if let label = config.windowLabel { message["window_label"] = label }
        return message
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }
}

/// The connection to the watch, so tests can stand in for one.
protocol WatchTransport: AnyObject {
    var status: WatchStatus { get }
    var onMessage: (([String: Any]) -> Void)? { get set }
    func activate()
    /// `onError` gets a readable reason when the message could not be sent.
    func send(_ message: [String: Any], onError: @escaping (String) -> Void)
}

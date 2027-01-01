import XCTest
@testable import SynheartSession

private final class FakeWatch: WatchTransport {
    var status = WatchStatus(supported: true, reachable: true, paired: true, installed: true)
    var onMessage: (([String: Any]) -> Void)?
    var sent: [[String: Any]] = []
    var sendError: String?

    func activate() {}
    func send(_ message: [String: Any], onError: @escaping (String) -> Void) {
        sent.append(message)
        if let error = sendError { onError(error) }
    }

    var commands: [String] { sent.compactMap { $0["command"] as? String } }
}

@MainActor
final class WatchSessionTests: XCTestCase {
    private let watch = FakeWatch()
    private let config = SessionConfig(
        sessionId: "s1", mode: .focus, durationSec: 60,
        profile: ComputeProfile(windowSec: 60, emitIntervalSec: 1), windowLabel: "am"
    )

    private func raw(_ ts: Int64, _ bpm: Double) -> [String: Any] { ["timestamp_ms": ts, "bpm": bpm] }

    private func frame(_ session: String, _ samples: [[String: Any]]) -> [String: Any] {
        ["type": "biosignal_frame", "session_id": session, "seq": 1,
         "emitted_at_ms": Int64(1), "samples": samples]
    }

    private func summary(_ session: String) -> [String: Any] {
        ["type": "session_summary", "session_id": session, "duration_actual_sec": 5, "metrics": [:]]
    }

    private func all(_ stream: AsyncStream<SessionEvent>) async -> [SessionEvent] {
        var events: [SessionEvent] = []
        for await event in stream { events.append(event) }
        return events
    }

    private func settle() async { try? await Task.sleep(nanoseconds: 50_000_000) }

    // MARK: - Relay

    func testStartCommandCarriesTheConfig() {
        let relay = WatchSessionRelay(transport: watch)
        _ = relay.startSession(config: config)

        let command = watch.sent[0]
        XCTAssertEqual(command["command"] as? String, "start_session")
        XCTAssertEqual(command["session_id"] as? String, "s1")
        XCTAssertEqual(command["mode"] as? String, "focus")
        XCTAssertEqual(command["window_label"] as? String, "am")
        XCTAssertEqual((command["profile"] as? [String: Int])?["emit_interval_sec"], 1)
    }

    func testStreamFinishesOnTheWatchSummary() async {
        let relay = WatchSessionRelay(transport: watch)
        let stream = relay.startSession(config: config)
        relay.handleReceived(["type": "session_started", "session_id": "s1", "started_at_ms": 1])
        relay.handleReceived(summary("s1"))

        let types = await all(stream).map { $0.toDictionary()["type"] as? String }
        XCTAssertEqual(types, ["session_started", "session_summary"])
    }

    func testLateSummaryOfAnotherSessionDoesNotEndThisOne() async {
        let relay = WatchSessionRelay(transport: watch)
        let stream = relay.startSession(config: config)
        relay.handleReceived(summary("old"))
        relay.handleReceived(summary("s1"))

        let ids = await all(stream).map(\.sessionId)
        XCTAssertEqual(ids, ["s1"])
    }

    func testAnUnreachableWatchEndsTheStreamWithAnError() async {
        watch.sendError = "not reachable"
        let events = await all(WatchSessionRelay(transport: watch).startSession(config: config))
        guard case .sessionError(_, let code, let message)? = events.first else {
            return XCTFail("expected an error, got \(events)")
        }
        XCTAssertEqual(code, .sensorUnavailable)
        XCTAssertEqual(message, "not reachable")
        XCTAssertEqual(events.count, 1)
    }

    func testASilentWatchTimesOut() async {
        let relay = WatchSessionRelay(transport: watch, ackTimeout: 0.1)
        let events = await all(relay.startSession(config: config))
        guard case .sessionError? = events.first else { return XCTFail("expected an error") }
        XCTAssertEqual(events.count, 1)
    }

    func testAnAnswerStopsTheTimeout() async {
        let relay = WatchSessionRelay(transport: watch, ackTimeout: 0.1)
        let stream = relay.startSession(config: config)
        relay.handleReceived(["type": "session_started", "session_id": "s1", "started_at_ms": 1])
        try? await Task.sleep(nanoseconds: 200_000_000)
        relay.handleReceived(summary("s1"))

        let events = await all(stream)
        XCTAssertEqual(events.count, 2)
        guard case .sessionSummary? = events.last else { return XCTFail("timed out anyway") }
    }

    func testEventsSurviveTheWireFormat() {
        let events: [SessionEvent] = [
            .sessionStarted(sessionId: "s", startedAtMs: 5),
            .sessionFrame(sessionId: "s", seq: 2, emittedAtMs: 9,
                          metrics: ["hr_mean_bpm": 61.5], behavior: ["tap_rate": 1.5]),
            .sessionSummary(sessionId: "s", durationActualSec: 30, metrics: [:], behavior: nil),
            .sessionError(sessionId: "s", code: .lowBattery, message: "low"),
            .biosignalFrame(sessionId: "s", seq: 1, emittedAtMs: 7, samples: [raw(3, 60)]),
        ]
        for event in events {
            let wire = event.toDictionary() as NSDictionary
            XCTAssertEqual(SessionEvent(from: event.toDictionary())?.toDictionary() as NSDictionary?, wire)
        }
        XCTAssertNil(SessionEvent(from: ["type": "artifact", "session_id": "s"]))
    }

    // MARK: - Provider

    func testASessionStartsAndStopsTheWatch() throws {
        let session = SynheartSession(provider: WatchBiosignalProvider(relay: WatchSessionRelay(transport: watch)))
        _ = try session.startSession(config: config)
        XCTAssertEqual(watch.commands, ["start_session"])
        try session.stopSession(sessionId: "s1")
        XCTAssertEqual(watch.commands, ["start_session", "stop_session"])
    }

    func testWatchHeartRateReachesTheSummary() async throws {
        let relay = WatchSessionRelay(transport: watch)
        let session = SynheartSession(provider: WatchBiosignalProvider(relay: relay))
        let stream = try session.startSession(config: config)
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        relay.handleReceived(["type": "hr_sample", "bpm": 60.0, "timestamp_ms": now])
        // The watch repeats the first sample in its frame; it counts once.
        relay.handleReceived(frame("s1", [raw(now, 60), raw(now + 1, 80)]))
        await settle()
        try session.stopSession(sessionId: "s1")

        guard case .sessionSummary(_, _, let metrics, _)? = await all(stream).last else {
            return XCTFail("expected a summary")
        }
        XCTAssertEqual(metrics["sample_count"] as? Int, 2)
        XCTAssertEqual(metrics["hr_mean_bpm"] as? Double, 70)
    }

    func testAWatchErrorDoesNotEndThePhoneSession() async throws {
        watch.sendError = "not reachable"
        var errors: [String] = []
        let provider = WatchBiosignalProvider(relay: WatchSessionRelay(transport: watch)) { errors.append($1) }
        let session = SynheartSession(provider: provider)
        _ = try session.startSession(config: config)
        await settle()

        XCTAssertEqual(errors, ["not reachable"])
        XCTAssertNotNil(session.getStatus())
        session.dispose()
    }

    func testComputedFramesAreUsedOnlyWithoutRawSamples() async throws {
        let relay = WatchSessionRelay(transport: watch)
        let provider = WatchBiosignalProvider(relay: relay)
        var bpms: [Double] = []
        try provider.startStreaming { bpms.append($0.bpm) }
        provider.sessionDidStart(config)
        func computed(_ ts: Int64, _ bpm: Double) -> [String: Any] {
            ["type": "session_frame", "session_id": "s1", "seq": 1,
             "emitted_at_ms": ts, "metrics": ["hr_mean_bpm": bpm]]
        }
        relay.handleReceived(computed(5, 0)) // no reading yet, not a zero heart rate
        relay.handleReceived(computed(10, 65))
        relay.handleReceived(frame("s1", [raw(20, 70)]))
        relay.handleReceived(computed(30, 66))
        await settle()
        XCTAssertEqual(bpms, [65, 70])
    }

    func testWatchStatusIsNilWithoutAWatchProvider() {
        XCTAssertNil(SynheartSession(provider: MockBiosignalProvider()).getWatchStatus())
        let provider = WatchBiosignalProvider(relay: WatchSessionRelay(transport: watch))
        XCTAssertEqual(SynheartSession(provider: provider).getWatchStatus()?.canStartSession, true)
    }
}

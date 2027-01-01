import Foundation

/// Snapshot of companion-watch connectivity.
///
/// The wire shape is shared across the platform SDKs:
/// `{ supported, reachable, paired, installed }`.
public struct WatchStatus: Equatable {
    /// This device can talk to a watch at all. `false` on iPad and macOS.
    public let supported: Bool
    /// The watch app can receive a message right now: installed, in range and
    /// running in the foreground or in a workout.
    public let reachable: Bool
    /// A watch is paired with this phone.
    public let paired: Bool
    /// The companion app is installed on the paired watch.
    public let installed: Bool

    public init(supported: Bool = false, reachable: Bool = false,
                paired: Bool = false, installed: Bool = false) {
        self.supported = supported
        self.reachable = reachable
        self.paired = paired
        self.installed = installed
    }

    /// `true` when a session command would actually reach a watch.
    public var canStartSession: Bool { supported && reachable }

    /// Nothing connected, and the transport may not even exist.
    public static let unavailable = WatchStatus()
}

/// One heart-rate reading a companion watch measured.
public struct WatchHrSample: Equatable {
    /// When the watch measured it, epoch ms.
    public let timestampMs: Int64
    public let bpm: Double

    public init(timestampMs: Int64, bpm: Double) {
        self.timestampMs = timestampMs
        self.bpm = bpm
    }
}

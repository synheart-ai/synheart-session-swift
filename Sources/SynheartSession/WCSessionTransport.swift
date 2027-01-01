#if os(iOS)
import Foundation
import WatchConnectivity

extension WatchSessionRelay {
    /// - Parameters:
    ///   - session: The connection to use.
    ///   - takesDelegate: Whether the relay becomes `session`'s delegate and
    ///     activates it. Pass `false` when your app has its own delegate; then
    ///     activate the session yourself and forward its messages to
    ///     ``handleReceived(_:)``.
    public convenience init(session: WCSession = .default, takesDelegate: Bool = true) {
        self.init(transport: WCSessionTransport(session: session, takesDelegate: takesDelegate))
    }
}

/// `WCSession` behind ``WatchTransport``.
final class WCSessionTransport: NSObject, WatchTransport, WCSessionDelegate {
    private let session: WCSession
    private let takesDelegate: Bool

    // Main queue only.
    private var pending: [(message: [String: Any], onError: (String) -> Void)] = []

    var onMessage: (([String: Any]) -> Void)?

    init(session: WCSession, takesDelegate: Bool) {
        self.session = session
        self.takesDelegate = takesDelegate
    }

    var status: WatchStatus {
        guard WCSession.isSupported() else { return .unavailable }
        guard session.activationState == .activated else { return WatchStatus(supported: true) }
        return WatchStatus(supported: true, reachable: session.isReachable,
                           paired: session.isPaired, installed: session.isWatchAppInstalled)
    }

    func activate() {
        guard takesDelegate, WCSession.isSupported() else { return }
        session.delegate = self
        session.activate()
    }

    func send(_ message: [String: Any], onError: @escaping (String) -> Void) {
        guard WCSession.isSupported() else {
            onError("This device does not support a companion watch")
            return
        }
        // Other code in the app may have become the delegate since; without this
        // the watch's answers would go there.
        if takesDelegate, session.delegate !== self { activate() }
        guard session.activationState == .activated else {
            // Activation takes a moment after launch; send once it is done.
            if takesDelegate {
                pending.append((message, onError))
            } else {
                onError("The watch connection is not activated")
            }
            return
        }
        guard session.isReachable else {
            onError("The watch app is not reachable. Open it on the watch and try again.")
            return
        }
        session.sendMessage(message, replyHandler: nil) { error in
            onError("The watch did not receive the command: \(error.localizedDescription)")
        }
    }

    // MARK: - WCSessionDelegate

    func session(_ session: WCSession,
                 activationDidCompleteWith activationState: WCSessionActivationState,
                 error: Error?) {
        DispatchQueue.main.async {
            let waiting = self.pending
            self.pending = []
            for item in waiting {
                if activationState == .activated {
                    self.send(item.message, onError: item.onError)
                } else {
                    item.onError("The watch connection did not activate: "
                        + (error?.localizedDescription ?? "unknown reason"))
                }
            }
        }
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}

    /// The user switched to another watch.
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        onMessage?(message)
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                 replyHandler: @escaping ([String: Any]) -> Void) {
        onMessage?(message)
        replyHandler([:])
    }
}
#endif

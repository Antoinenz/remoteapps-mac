import Foundation

/// Turns a disconnect reason into what the user should do next.
///
/// A bare "disconnected" doesn't say whether the network dropped, the password is wrong or another
/// device took the session. Each needs a different action, so say which.
enum DropExplanation {
    /// One sentence for the user, including the next step.
    static func text(for reason: RDPSession.DropReason) -> String {
        switch reason {
        case .network:
            return L("The network dropped; reconnecting automatically. Check that the PC is on and on the same network.")
        case .credentials:
            return L("Wrong password or account. Enter it again; if you changed the Windows password, update it here too.")
        case .loggedOff:
            return L("The session on that PC was signed out; re-establishing the connection.")
        case .remoteEnded:
            return L("That PC ended the connection: someone may have signed in at it, or another device took over the session.")
        case .cancelled:
            return L("The connection was closed.")
        }
    }

    /// Reconnect wording: say how long until the next try, not just "retrying".
    static func retryText(seconds: Int, attempt: Int) -> String {
        if attempt <= 1 {
            return L("Reconnecting…")
        }
        return L("Retrying in %d s (attempt %d)", Int32(seconds), Int32(attempt))
    }
}

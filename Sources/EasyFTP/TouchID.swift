import EasyFTPCore
import Foundation
import LocalAuthentication

/// "Require Touch ID to connect": every sign-in to any server first needs a fingerprint.
/// The switch lives in the Keychain, and turning it off needs Touch ID as well, so someone at an
/// unlocked Mac cannot quietly disable it. Biometrics only: no password fallback, as asked.
@MainActor @Observable
final class TouchIDGate {
    static let shared = TouchIDGate()
    static let flagName = "requireTouchIDToConnect"
    /// After a fingerprint, the same host does not ask again for this long, so a transfer's
    /// extra connections do not each need a finger.
    static let reuseWindow: TimeInterval = 10 * 60

    private(set) var isEnabled = Keychain.flag(TouchIDGate.flagName)
    private var approvedUntil: [String: Date] = [:]

    /// Touch ID hardware present, enrolled and usable now.
    var isAvailable: Bool {
        var err: NSError?
        return LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
    }

    var unavailableReason: String {
        var err: NSError?
        if LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err) { return "" }
        switch LAError.Code(rawValue: err?.code ?? 0) {
        case .biometryNotEnrolled: return "Add a fingerprint in System Settings → Touch ID & Password first."
        case .biometryLockout: return "Touch ID is locked after too many tries. Unlock it with your password in System Settings, then try again."
        default: return "This Mac has no Touch ID available right now (for example, the lid is closed and no Touch ID keyboard is connected)."
        }
    }

    /// Asks for a fingerprint. Returns true only on a match.
    func authenticate(_ reason: String) async -> Bool {
        let ctx = LAContext()
        ctx.localizedCancelTitle = "Cancel"
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err) else {
            Log.shared.warning("security", "Touch ID unavailable", ["reason": .plain(err?.localizedDescription ?? "unknown")])
            return false
        }
        do {
            let ok = try await ctx.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason)
            Log.shared.info("security", ok ? "Touch ID confirmed" : "Touch ID not confirmed")
            return ok
        } catch {
            Log.shared.notice("security", "Touch ID not confirmed", ["reason": .plain((error as NSError).localizedDescription)])
            return false
        }
    }

    /// Before a sign-in: true when Touch ID is off, recently confirmed for this host, or confirmed now.
    func approveLogin(label: String, endpoint: String) async -> Bool {
        isEnabled = Keychain.flag(Self.flagName)
        guard isEnabled else { return true }
        if let until = approvedUntil[endpoint], until > Date() { return true }
        guard isAvailable else {
            AppModel.current?.show(.warning, "Touch ID is required to connect", unavailableReason, seconds: 12)
            return false
        }
        let ok = await authenticate("connect to \(label)")
        if ok { approvedUntil[endpoint] = Date().addingTimeInterval(Self.reuseWindow) }
        return ok
    }

    /// Turning it on checks the fingerprint works; turning it off needs a fingerprint.
    func setEnabled(_ on: Bool) async -> Bool {
        guard on != isEnabled else { return true }
        guard isAvailable else { AppModel.current?.show(.warning, "Touch ID unavailable", unavailableReason); return false }
        let ok = await authenticate(on ? "require Touch ID to connect to servers" : "stop requiring Touch ID to connect to servers")
        guard ok else { return false }
        do {
            try Keychain.setFlag(Self.flagName, on)
            isEnabled = on
            approvedUntil = [:]
            Log.shared.notice("security", on ? "Touch ID now required to connect" : "Touch ID no longer required to connect")
            return true
        } catch {
            AppModel.current?.report(error, "Could not save the Touch ID setting")
            return false
        }
    }

    /// Forget recent approvals (on sleep or screen lock), so the next sign-in asks again.
    func forgetApprovals() { approvedUntil = [:] }
}

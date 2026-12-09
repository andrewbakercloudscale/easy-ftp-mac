import Foundation

/// Every failure the app reports. Structured so the UI can say what happened and what to do,
/// the queue can decide whether a retry is safe, and the log keeps the detail.
public enum FTPError: Error, Sendable, Equatable {
    /// DNS, refused, unreachable, proxy command failed to start.
    case connectionFailed(String)
    /// The connection dropped or timed out mid-operation: the only class retried automatically.
    case connectionLost(String)
    case timeout(String)
    /// First contact: the user must decide whether to trust this key.
    case hostKeyUnknown(HostKeyInfo)
    /// The key differs from the trusted one. Blocks until the user replaces trust explicitly.
    case hostKeyChanged(expected: String, actual: HostKeyInfo)
    case authenticationFailed(String)
    /// The key file is encrypted; ask for its passphrase and try again. Carries the key's path.
    case passphraseRequired(String)
    /// The server refused every method we can offer.
    case noAuthMethod(String)
    case tlsFailure(String)
    case permissionDenied(String)
    case notFound(String)
    case alreadyExists(String)
    case notEmpty(String)
    case diskFull(String)
    case unsupported(String)
    case invalidPath(String)
    case cancelled
    /// "Require Touch ID to connect" is on and Touch ID was not confirmed.
    case loginNotApproved
    case protocolError(code: Int, message: String)
    case local(String)
    case verificationFailed(String)
    case sourceChanged(String)

    /// Network blips: retried with bounded backoff. Never auth, host key, or destructive ops.
    public var isTransient: Bool {
        switch self {
        case .connectionLost, .timeout: return true
        case .connectionFailed: return true
        default: return false
        }
    }

    public var isSecurity: Bool {
        switch self {
        case .hostKeyUnknown, .hostKeyChanged, .authenticationFailed, .passphraseRequired, .noAuthMethod, .tlsFailure: return true
        default: return false
        }
    }

    public var title: String {
        switch self {
        case .connectionFailed: return "Could not connect"
        case .connectionLost: return "Connection lost"
        case .timeout: return "Timed out"
        case .hostKeyUnknown: return "New host key"
        case .hostKeyChanged: return "Host key changed"
        case .authenticationFailed: return "Sign-in failed"
        case .passphraseRequired: return "Passphrase needed"
        case .noAuthMethod: return "No usable sign-in method"
        case .tlsFailure: return "Secure connection refused"
        case .permissionDenied: return "Permission denied"
        case .notFound: return "Not found"
        case .alreadyExists: return "Already exists"
        case .notEmpty: return "Folder not empty"
        case .diskFull: return "Disk full"
        case .unsupported: return "Not supported"
        case .invalidPath: return "Invalid name or path"
        case .cancelled: return "Cancelled"
        case .loginNotApproved: return "Touch ID not confirmed"
        case .protocolError: return "Server error"
        case .local: return "Local file error"
        case .verificationFailed: return "Verification failed"
        case .sourceChanged: return "Source changed"
        }
    }

    public var detail: String {
        switch self {
        case .connectionFailed(let s), .connectionLost(let s), .timeout(let s), .authenticationFailed(let s),
             .noAuthMethod(let s), .tlsFailure(let s), .permissionDenied(let s), .notFound(let s),
             .alreadyExists(let s), .notEmpty(let s), .diskFull(let s), .unsupported(let s), .invalidPath(let s),
             .local(let s), .verificationFailed(let s), .sourceChanged(let s):
            return s
        case .hostKeyUnknown(let k): return "\(k.endpoint) offered a \(k.keyType) key: \(k.fingerprint)"
        case .hostKeyChanged(let old, let k):
            return "\(k.endpoint) now offers \(k.keyType) \(k.fingerprint). The trusted key was \(old)."
        case .passphraseRequired(let p): return "The key \((p as NSString).lastPathComponent) is protected by a passphrase."
        case .cancelled: return "Stopped by you."
        case .loginNotApproved: return "Connecting needs Touch ID, and it was not confirmed. Nothing was sent to the server."
        case .protocolError(let c, let m): return "\(m) (code \(c))"
        }
    }

    public var suggestion: String? {
        switch self {
        case .connectionFailed: return "Check the host name, port and your network. For tunnelled hosts, check the SSH alias's ProxyCommand works in Terminal."
        case .connectionLost, .timeout: return "The transfer can be retried. Partial files are kept aside, never in place of the real file."
        case .hostKeyChanged: return "Do not continue unless you know why the server's key changed. Verify the new fingerprint with the server's administrator, then replace trust in Settings → Security."
        case .authenticationFailed: return "Check the user name, password or key. Failed sign-ins are never retried automatically."
        case .tlsFailure: return "The server's certificate is invalid, expired, self-signed or for another name. Easy FTP never falls back to an unencrypted connection."
        case .permissionDenied: return "Your account cannot do this here. Choose another folder or ask the server's administrator."
        case .diskFull: return "Free some space, then retry."
        case .unsupported: return "This protocol or server cannot do that. Easy FTP does not switch protocols behind your back."
        case .loginNotApproved: return "Try again and confirm with Touch ID. To stop asking, turn it off in Settings → Security (that needs Touch ID too)."
        default: return nil
        }
    }

    var logFields: [String: LogValue] {
        var f: [String: LogValue] = ["kind": .plain(String(describing: self).components(separatedBy: "(").first ?? "")]
        if case .protocolError(let c, _) = self { f["code"] = .plain(String(c)) }
        return f
    }
}

extension FTPError: LocalizedError {
    public var errorDescription: String? { "\(title): \(detail)" }
    public var recoverySuggestion: String? { suggestion }
}

public extension Error {
    /// Any error as an FTPError, mapping Cocoa file errors to their meaning.
    var asFTPError: FTPError {
        if let e = self as? FTPError { return e }
        if self is CancellationError { return .cancelled }
        let ns = self as NSError
        if ns.domain == NSCocoaErrorDomain {
            switch ns.code {
            case NSFileNoSuchFileError, NSFileReadNoSuchFileError: return .notFound(ns.localizedDescription)
            case NSFileWriteNoPermissionError, NSFileReadNoPermissionError: return .permissionDenied(ns.localizedDescription)
            case NSFileWriteOutOfSpaceError: return .diskFull(ns.localizedDescription)
            case NSFileWriteFileExistsError: return .alreadyExists(ns.localizedDescription)
            default: break
            }
        }
        if ns.domain == NSPOSIXErrorDomain {
            switch Int32(ns.code) {
            case ENOENT: return .notFound(ns.localizedDescription)
            case EACCES, EPERM: return .permissionDenied(ns.localizedDescription)
            case ENOSPC, EDQUOT: return .diskFull(ns.localizedDescription)
            case EEXIST: return .alreadyExists(ns.localizedDescription)
            default: break
            }
        }
        return .local(ns.localizedDescription)
    }
}

import Foundation
import LocalAuthentication
#if os(macOS)
import CoreGraphics
#endif

/// Read-only macOS session lock state parsed from `CGSessionCopyCurrentDictionary()`.
/// Uses only public CoreGraphics APIs; never unlocks or bypasses the lock screen.
struct MacSessionLockState: Equatable, Sendable {
    let locked: Bool
    let onConsole: Bool

    var isInteractive: Bool { onConsole && !locked }

    static let screenLockedKey = "CGSSessionScreenIsLocked"
    #if os(macOS)
    static let onConsoleKey = kCGSessionOnConsoleKey as String
    #else
    static let onConsoleKey = "kCGSSessionOnConsoleKey"
    #endif

    static func from(sessionDictionary: [String: Any]?) -> MacSessionLockState {
        guard let sessionDictionary else {
            return MacSessionLockState(locked: false, onConsole: true)
        }
        let screenLocked: Bool
        if let flag = sessionDictionary[screenLockedKey] as? Bool {
            screenLocked = flag
        } else if let number = sessionDictionary[screenLockedKey] as? NSNumber {
            screenLocked = number.boolValue
        } else {
            screenLocked = false
        }
        let onConsole: Bool
        if let flag = sessionDictionary[onConsoleKey] as? Bool {
            onConsole = flag
        } else if let number = sessionDictionary[onConsoleKey] as? NSNumber {
            onConsole = number.boolValue
        } else {
            onConsole = true
        }
        return MacSessionLockState(locked: screenLocked, onConsole: onConsole)
    }

    #if os(macOS)
    static func current() -> MacSessionLockState {
        from(sessionDictionary: CGSessionCopyCurrentDictionary() as? [String: Any])
    }
    #endif
}

/// What biometric hardware this iPhone/iPad actually supports and has enrolled
/// for approving a SideExtend connection locally.
enum BiometricCapability: Equatable, Sendable {
    case faceID
    case touchID
    case unavailable(reason: String)

    var isBiometric: Bool {
        switch self {
        case .faceID, .touchID: return true
        case .unavailable: return false
        }
    }

    var shortName: String? {
        switch self {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .unavailable: return nil
        }
    }

    var buttonTitle: String {
        switch self {
        case .faceID: return "Continue with Face ID"
        case .touchID: return "Continue with Touch ID"
        case .unavailable: return "Approve SideExtend connection"
        }
    }

    var symbol: String {
        switch self {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .unavailable: return "checkmark.shield"
        }
    }

    /// Plain explanation of what the iPhone approval authorizes — never claims to unlock the Mac.
    var authorizationExplanation: String {
        switch self {
        case .faceID:
            return "Face ID approves reconnecting SideExtend on this iPhone. It does not unlock your Mac."
        case .touchID:
            return "Touch ID approves reconnecting SideExtend on this iPhone. It does not unlock your Mac."
        case .unavailable(let reason):
            return "\(reason) Approving here lets SideExtend reconnect on this iPhone once you unlock your Mac."
        }
    }
}

enum BiometricApprovalResult: Equatable, Sendable {
    case approved
    case cancelled(String)
    case failed(String)
    case unavailable(String)
}

protocol BiometricApproving: Sendable {
    func capability() -> BiometricCapability
    func approve(macName: String) async -> BiometricApprovalResult
}

/// Public LocalAuthentication evaluator for approving the SideExtend connection on iPhone/iPad.
struct SystemBiometricApprover: BiometricApproving {
    static func mapCapability(canEvaluate: Bool, biometryType: LABiometryType, errorCode: LAError.Code?) -> BiometricCapability {
        if canEvaluate {
            switch biometryType {
            case .faceID: return .faceID
            case .touchID: return .touchID
            default:
                return .unavailable(reason: "Biometric approval isn’t available on this device.")
            }
        }
        switch errorCode {
        case .biometryNotEnrolled:
            return .unavailable(reason: "Face ID or Touch ID isn’t set up on this device.")
        case .biometryLockout:
            return .unavailable(reason: "Biometrics are temporarily locked on this device.")
        case .passcodeNotSet:
            return .unavailable(reason: "A device passcode and biometrics aren’t set up on this device.")
        default:
            return .unavailable(reason: "Face ID or Touch ID isn’t available on this device.")
        }
    }

    static func mapError(_ code: LAError.Code, biometryName: String) -> BiometricApprovalResult {
        switch code {
        case .userCancel, .appCancel, .systemCancel:
            return .cancelled("\(biometryName) was canceled. SideExtend stays paused until you approve.")
        case .biometryNotEnrolled:
            return .unavailable("Face ID or Touch ID isn’t set up on this device.")
        case .biometryLockout:
            return .unavailable("Biometrics are temporarily locked on this device.")
        case .biometryNotAvailable, .passcodeNotSet:
            return .unavailable("Face ID or Touch ID isn’t available on this device.")
        default:
            return .failed("\(biometryName) didn’t verify. Try again when you’re ready to resume SideExtend.")
        }
    }

    func capability() -> BiometricCapability {
        let context = LAContext()
        var error: NSError?
        let canEvaluate = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        let code = (error as? LAError)?.code
        return Self.mapCapability(canEvaluate: canEvaluate, biometryType: context.biometryType, errorCode: code)
    }

    func approve(macName: String) async -> BiometricApprovalResult {
        let context = LAContext()
        var error: NSError?
        let canEvaluate = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        let cap = Self.mapCapability(canEvaluate: canEvaluate, biometryType: context.biometryType,
                                     errorCode: (error as? LAError)?.code)
        guard let name = cap.shortName else {
            if case .unavailable(let reason) = cap { return .unavailable(reason) }
            return .unavailable("Biometric approval isn’t available on this device.")
        }
        // Keep the prompt strictly about approving SideExtend on this device; no misleading passcode prompt.
        context.localizedFallbackTitle = ""
        let reason = "Approve reconnecting SideExtend to \(macName) once it is unlocked. This does not unlock your Mac."
        return await withCheckedContinuation { continuation in
            context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) { success, evalError in
                if success {
                    continuation.resume(returning: .approved)
                } else if let laError = evalError as? LAError {
                    continuation.resume(returning: Self.mapError(laError.code, biometryName: name))
                } else {
                    continuation.resume(returning: .failed("\(name) didn’t verify. Try again when you’re ready to resume SideExtend."))
                }
            }
        }
    }
}

/// State of the honest fallback screen shown while a paired Mac's session is locked.
/// Streaming and input resume ONLY when both `macUnlocked` and `connectionApproved` are true.
struct LockedMacSessionState: Equatable {
    let macID: String
    let name: String
    let mode: RemoteAccess.Mode
    let route: DesktopConnectionRoute?
    let fallbackRoutes: [DesktopConnectionRoute]?
    let interruptedActiveSession: Bool
    var connectionApproved = false
    var macUnlocked = false
    var approvalNotice: String?

    var readyToResume: Bool { connectionApproved && macUnlocked }
}

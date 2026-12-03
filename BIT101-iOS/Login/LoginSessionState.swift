import ClientCore
import Foundation
import Security

/// 本地保存的登录凭据。
///
/// 保存学校 SSO 静默重登所需凭据；fake-cookie 由会话存储管理。
struct StoredCredentials {
    let studentID: String
    let password: String
}

nonisolated struct RegistrationCompletionError: LocalizedError, CustomNSError {
    let underlying: any Error
    var isConfirmed = false
    var errorDescription: String? {
        isConfirmed
            ? "注册或重置已完成，本机登录信息保存失败。请返回登录页，使用刚设置的新密码登录。"
            : "注册或重置结果待确认。请返回登录页，使用刚设置的新密码登录以确认结果。"
    }
    var errorUserInfo: [String: Any] {
        [
            NSUnderlyingErrorKey: underlying,
            NSLocalizedDescriptionKey: errorDescription ?? "注册或重置结果待确认。",
        ]
    }
}

/// 登录链路中的统一错误定义。
enum LoginServiceError: LocalizedError {
    case invalidSchoolLoginPage
    case schoolLoginFailed
    case schoolPasswordRejected
    case invalidCredentials
    case schoolCredentialsRequired
    case schoolCaptchaRequired
    case schoolSMSRequired(SchoolSecondFactorContext)
    case webVPNSMSRequired(challenge: String, maskedPhone: String)
    case schoolSMSCodeInvalid(String)
    case schoolSMSUnavailable(String)
    case unableToRestoreSchoolSession
    case invalidServerResponse
    case keychainWriteFailed(OSStatus)
    case keychainReadFailed(OSStatus)

    var isCredentialFailure: Bool {
        switch self {
        case .invalidCredentials, .schoolLoginFailed, .schoolPasswordRejected:
            return true
        default:
            return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidSchoolLoginPage:
            return "学校登录页结构发生变化，暂时无法完成登录。"
        case .schoolPasswordRejected:
            return "学校密码验证失败，请更新学校统一身份认证密码。"
        case .schoolLoginFailed:
            return "学校统一身份认证登录失败，请检查学号和密码。"
        case .invalidCredentials:
            return "学号或密码错误，请检查后重试。"
        case .schoolCredentialsRequired:
            return "请填写学校统一身份认证密码，以继续使用学校服务。"
        case .schoolCaptchaRequired:
            return "学校要求图形验证码，请选择校园邮箱完成身份验证。"
        case .schoolSMSRequired, .webVPNSMSRequired:
            return "学校统一身份认证需要短信验证。"
        case .schoolSMSCodeInvalid(let message):
            return message
        case .schoolSMSUnavailable(let message):
            return message
        case .unableToRestoreSchoolSession:
            return "学校登录状态已过期，且缺少可用于静默恢复的本地凭据。"
        case .invalidServerResponse:
            return "服务器返回了无法识别的数据。"
        case .keychainWriteFailed:
            return "无法保存登录信息，请稍后重试。"
        case .keychainReadFailed:
            return "无法读取登录信息，请稍后重试。"
        }
    }
}

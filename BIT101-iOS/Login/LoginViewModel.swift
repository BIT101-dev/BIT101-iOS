import Combine
import DesignSystemKit
import Foundation
import Observation
import TransportCore

private func isLoginCancellation(_ error: Error) -> Bool {
    TaskCancellation.matches(error)
}

/// 登录页当前展示的顶层状态。
///
/// 登录模块用一个枚举表达“已登录 / 未登录”两种外层场景，根视图依据枚举切换页面。
enum LoginScreenState: Equatable {
    case signedOut
    case signedIn(studentID: String)
}

/// 管理本地登录态恢复、登录提交状态和退出后的界面回退。
@MainActor
@Observable final class LoginViewModel {
    /// 学号输入框内容。
    var studentID: String
    /// 密码输入框内容。
    var password = ""
    /// 登录模块当前处于登录页还是主壳层。
    private(set) var screenState: LoginScreenState
    /// 是否正在执行登录请求。
    private(set) var isSubmitting = false
    /// 当前待展示的提示弹窗，登录模块通过 `AppAlert` 向视图层提供提示数据。
    var alert: AppAlert?

    private let service: any LoginServicing
    @ObservationIgnored var onSessionInvalidated: () -> Void
    @ObservationIgnored private var sessionSubscription: AnyCancellable?
    @ObservationIgnored private var sessionRevision = 0
    /// 启动校验在视图重建期间保持单次触发。
    @ObservationIgnored private var hasBootstrapped = false
    @ObservationIgnored private var isLoggingOut = false

    /// 用持久化的本地状态初始化登录表单与首屏。
    ///
    /// 本机已有账号时进入主界面，远端校验在后台继续推进。
    init(
        service: (any LoginServicing)? = nil,
        onSessionInvalidated: @escaping () -> Void = {}
    ) {
        let service = service ?? LoginService.appRuntimeService()
        self.service = service
        self.onSessionInvalidated = onSessionInvalidated
        let savedStudentID = service.savedStudentID
        studentID = savedStudentID
        password = ""
        screenState = service.hasCachedSession ? .signedIn(studentID: savedStudentID) : .signedOut
        sessionSubscription = service.sessionChanges.sink { [weak self] _ in
            guard let self else { return }
            self.sessionRevision &+= 1
            self.studentID = self.service.savedStudentID
            self.password = ""
            if self.service.hasCachedSession {
                self.screenState = .signedIn(studentID: self.studentID)
            } else {
                self.transitionToSignedOut()
            }
        }
    }

    private func transitionToSignedOut() {
        let wasSignedIn: Bool
        if case .signedIn = screenState { wasSignedIn = true } else { wasSignedIn = false }
        screenState = .signedOut
        if wasSignedIn, !isLoggingOut {
            onSessionInvalidated()
        }
    }

    /// 当前输入是否满足提交条件。
    ///
    /// 当前属性校验输入的非空条件与提交状态；网络结果和密码正确性由提交流程处理。
    var canSubmit: Bool {
        !studentID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty
            && !isSubmitting
    }

    /// 首次进入时检查登录态，视图重建期间沿用已完成的检查状态。
    func bootstrapIfNeeded() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true

        #if DEBUG
        if AppFileDirectories.isRunningUITest {
            await AppUITestBootstrap.prepareSessionIfNeeded()
        }
        #endif
        guard service.hasCachedSession else {
            transitionToSignedOut()
            return
        }

        let revision = sessionRevision
        do {
            let verifiedStudentID = try await service.checkLogin()
            guard sessionRevision == revision else { return }
            if let studentID = verifiedStudentID {
                self.studentID = studentID
                password = ""
                screenState = .signedIn(studentID: studentID)
            } else {
                self.studentID = service.savedStudentID
                password = ""
                transitionToSignedOut()
            }
        } catch {
            guard sessionRevision == revision else { return }
            if isLoginCancellation(error) {
                hasBootstrapped = false
                return
            }
            studentID = service.savedStudentID
            password = ""

            // 网络、超时或解析等临时错误静默保留主界面，登录态继续沿用本地会话。
            if service.hasCachedSession, !studentID.isEmpty {
                screenState = .signedIn(studentID: studentID)
            } else {
                transitionToSignedOut()
            }
        }
    }

    /// 执行一次显式登录。
    ///
    /// 登录成功后清空内存中的密码文本；`LoginStorage` 分别保存社区密码摘要与学校登录密码。
    /// 学校登录优先使用已有学校密码，需要补充时通过交互输入并验证。
    func login() async {
        guard !isSubmitting else { return }
        let trimmedStudentID = studentID.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmedStudentID.isEmpty else {
            alert = AppAlert.userInput(title: "请输入学号", message: "请输入学校统一身份认证使用的学号。")
            return
        }

        guard !password.isEmpty else {
            alert = AppAlert.userInput(title: "请输入密码", message: "请输入 BIT101 密码。")
            return
        }

        isSubmitting = true
        let revision = sessionRevision
        defer { isSubmitting = false }

        do {
            let studentID = try await service.login(studentID: trimmedStudentID, password: password)
            guard sessionRevision == revision else { return }
            self.studentID = studentID
            self.password = ""
            screenState = .signedIn(studentID: studentID)
        } catch {
            guard sessionRevision == revision else { return }
            if isLoginCancellation(error) {
                return
            }
            let loginError = error as? LoginServiceError
            if loginError?.isCredentialFailure == true {
                alert = AppAlert.userInput(
                    title: "学号或密码错误",
                    message: error.localizedDescription
                )
            } else {
                alert = AppAlert(title: "登录失败", error: error)
            }
            screenState = .signedOut
        }
    }

    /// 退出当前账号，并回退到登录页。
    ///
    /// 退出动作清除会话和内存中的密码，登录页继续显示最近一次输入的学号。
    func logout() {
        isLoggingOut = true
        defer { isLoggingOut = false }
        sessionRevision &+= 1
        service.logout()
        studentID = service.savedStudentID
        password = ""
        screenState = .signedOut
    }
}

nonisolated enum RegistrationVerificationMethod: String, CaseIterable, Hashable, Sendable {
    case school = "统一身份认证"
    case email = "校园邮箱"
}

@MainActor
@Observable final class AccountRegistrationViewModel {
    var studentID: String { didSet { invalidateVerification() } }
    var password = ""
    var confirmation = ""
    var schoolPassword = "" {
        didSet { if method == .school { invalidateVerification() } }
    }
    var code = ""
    var method: RegistrationVerificationMethod = .school {
        didSet { invalidateVerification() }
    }
    private(set) var isVerifying = false
    private(set) var isSubmitting = false
    private(set) var verified = false
    private(set) var resendAt = Date.distantPast
    var alert: AppAlert?
    @ObservationIgnored private var token = ""
    @ObservationIgnored private var revision = 0
    private let service: any AccountRegistrationServicing

    init(studentID: String, service: (any AccountRegistrationServicing)? = nil) {
        self.studentID = studentID
        self.service = service ?? LoginService.registrationService()
    }

    var account: String { studentID.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isBusy: Bool { isVerifying || isSubmitting }
    var canVerify: Bool {
        !isBusy && !account.isEmpty && (method == .email || !schoolPassword.isEmpty)
    }
    var passwordsMatch: Bool { password.count >= 8 && password == confirmation }
    var canSubmit: Bool {
        !isBusy && passwordsMatch && !token.isEmpty
            && (method == .school
                ? verified : code.count == 6 && code.allSatisfy { $0.isASCII && $0.isNumber })
    }

    private func invalidateVerification() {
        revision &+= 1
        token = ""
        code = ""
        verified = false
    }

    func verify(now: Date = Date()) async {
        guard canVerify, method == .school || now >= resendAt else { return }
        isVerifying = true
        let currentRevision = revision
        defer { isVerifying = false }
        do {
            if method == .school {
                let proof = try await service.verifyRegistration(
                    studentID: account, password: schoolPassword)
                try Task.checkCancellation()
                guard revision == currentRevision else { return }
                guard !proof.token.isEmpty, !proof.code.isEmpty else {
                    throw LoginServiceError.invalidServerResponse
                }
                token = proof.token
                code = proof.code
                verified = true
            } else {
                let mailToken = try await service.sendRegistrationEmail(studentID: account)
                try Task.checkCancellation()
                guard revision == currentRevision else { return }
                guard !mailToken.isEmpty else { throw LoginServiceError.invalidServerResponse }
                token = mailToken
                resendAt = Date().addingTimeInterval(60)
            }
        } catch {
            if revision == currentRevision && !TaskCancellation.matches(error) {
                alert = AppAlert(title: "身份验证失败", error: error)
            }
        }
    }

    func submit() async {
        guard canSubmit else { return }
        isSubmitting = true
        defer { isSubmitting = false }
        do {
            try await service.registerAccount(
                studentID: account, password: password, token: token, code: code,
                schoolPassword: method == .school ? schoolPassword : nil)
            password = ""
            confirmation = ""
            schoolPassword = ""
            invalidateVerification()
        } catch let error as RegistrationCompletionError {
            invalidateVerification()
            alert = AppAlert(title: error.isConfirmed ? "注册或重置已完成" : "注册或重置结果待确认", error: error)
        } catch {
            if !TaskCancellation.matches(error) {
                alert = AppAlert(title: "注册或重置失败", error: error)
            }
        }
    }
}

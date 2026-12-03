import ClientCore
import Foundation
import TransportCore

private nonisolated struct LoginServerResponseError: LocalizedError, SchoolServiceFailureProviding {
    let schoolServiceFailure: SchoolServiceFailure?
    let statusCode: Int
    let message: String?
    let fallbackDescription: String?

    init(
        statusCode: Int, message: String?, schoolServiceFailure: SchoolServiceFailure? = nil,
        fallbackDescription: String? = nil
    ) {
        self.statusCode = statusCode
        self.message = message
        self.schoolServiceFailure = schoolServiceFailure
        self.fallbackDescription = fallbackDescription
    }

    var indicatesCredentialFailure: Bool {
        BIT101APIClient.isCredentialFailure(message)
    }

    var errorDescription: String? {
        guard let message, !message.isEmpty else {
            return fallbackDescription ?? "请求失败，HTTP 状态码 \(statusCode)。"
        }
        return "服务器响应异常（HTTP \(statusCode)）：\(message)"
    }
}

/// WebVPN 校验初始化请求体。
struct WebVPNVerifyInitRequest: Encodable {
    let sid: String
}

/// WebVPN 校验初始化响应。
struct WebVPNVerifyInitResponse: Decodable {
    let captcha: String
    let cookie: String
    let execution: String
    let salt: String
    let fingerprint: String?
}

/// WebVPN 校验请求体。
struct WebVPNVerifyRequest: Encodable {
    let sid: String
    let password: String
    let execution: String
    let cookie: String
    let salt: String
    let fingerprint: String?
    let captcha: String
}

/// WebVPN 短信校验请求体。
struct WebVPNVerifySMSRequest: Encodable {
    let challenge: String
    let code: String
}

/// WebVPN 短信二次验证挑战。
struct WebVPNVerifySMSChallenge: Decodable {
    let challenge: String
    let maskedPhone: String?
}

/// WebVPN 校验结果。
struct WebVPNVerifyResponse: Decodable {
    let token: String
    let code: String
}

/// BIT101 登录模式注册请求体。
struct RegisterRequest: Encodable {
    let password: String
    let token: String
    let code: String
    let loginMode: Bool
}

/// BIT101 登录模式注册响应。
struct RegisterResponse: Decodable {
    let fakeCookie: String
}

struct MailVerifyResponse: Decodable {
    let token: String
}

struct CommunityLoginRequest: Encodable {
    let sid: String
    let password: String
}

/// 登录相关的网络客户端。
///
/// 既负责学校 CAS，也负责 BIT101 自己的 `webvpn_verify` / `register` 接口。
struct BIT101APIClient {
    static let shared = BIT101APIClient()
    static let browserUserAgent =
        """
        Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) \
        Chrome/150.0.0.0 Safari/537.36
        """
    private let schoolBaseURL = AppURL.required("https://sso.bit.edu.cn")
    private let bit101BaseURL = AppEndpoints.bit101

    private let httpClient: HTTPClient
    private let noRedirectHTTPClient: HTTPClient
    private let schoolCookieStorage: () -> HTTPCookieStorage
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder

    /// 初始化两套会话：
    /// 1. 正常跟随重定向
    /// 2. 手动接管 302
    ///
    /// 学校 SSO 链路需要这两种模式。
    init() {
        self.init(
            httpClient: HTTPClient(transport: NetworkSessionPool.schoolCAS),
            noRedirectHTTPClient: HTTPClient(transport: NetworkSessionPool.schoolCASManualRedirects)
        )
    }

    init(
        httpClient: HTTPClient, noRedirectHTTPClient: HTTPClient,
        schoolCookieStorage: @escaping () -> HTTPCookieStorage = {
            AppSchoolSession.teachingCenter.cookieStorage
        }
    ) {
        self.httpClient = httpClient
        self.noRedirectHTTPClient = noRedirectHTTPClient
        self.schoolCookieStorage = schoolCookieStorage

        decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
    }

    /// 拉取学校登录页并解析出后续登录所需上下文。
    ///
    /// 页面地址、表单和认证上下文沿同一次 CAS 请求传递。
    func fetchSchoolLoginPage() async throws -> SchoolCASLoginPage {
        var request = URLRequest(url: schoolBaseURL.appending(path: "cas/login"))
        request.httpMethod = "GET"
        guard let requestURL = request.url else { throw LoginServiceError.invalidServerResponse }

        let (data, response) = try await sendRequest(
            request, followRedirects: false, requiresBusinessEndpoint: true)
        if (300..<400).contains(response.statusCode),
            let location = response.value(forHTTPHeaderField: "Location"),
            let redirectURL = HTTPSURLUpgrade.resolvedURL(from: location, relativeTo: requestURL),
            Self.isSchoolSuccessLanding(redirectURL, schoolHost: schoolBaseURL.host)
        {
            return SchoolCASLoginPage(
                url: requestURL, html: "",
                context: SchoolLoginContext(salt: nil, execution: nil, isLoggedIn: true))
        }
        guard (200..<300).contains(response.statusCode) else {
            throw errorForStatusCode(response.statusCode)
        }

        let html = String(decoding: data, as: UTF8.self)
        if let failure = SchoolServiceFailure.schoolResponse(html) { throw failure }
        let documentURL = response.url ?? requestURL
        if let secondFactor = SchoolLoginHTMLParser.parseSecondFactorPage(
            html: html,
            baseURL: schoolBaseURL, documentURL: documentURL)
        {
            throw LoginServiceError.schoolSMSRequired(secondFactor)
        }
        return SchoolCASLoginPage(
            url: documentURL, html: html, context: SchoolLoginHTMLParser.parse(html: html))
    }

    /// 提交学校 CAS 登录表单。
    ///
    /// 返回值表示学校侧认证结果；BIT101 注册或登录状态由后续流程确定。
    func loginSchool(credentials: any SchoolCredentialsProviding, page: SchoolCASLoginPage)
        async throws -> Bool
    {
        let (data, response) = try await submitSchoolLoginForm(
            url: page.url, html: page.html,
            credentials: credentials, cookies: schoolCookieStorage())
        let requestURL = response.url ?? page.url

        if (300..<400).contains(response.statusCode) {
            // 正确密码时学校会进入一串 SSO 成功跳转；继续访问跳转链后，教务和乐学接口才能获得学校 cookie。
            guard let location = response.value(forHTTPHeaderField: "Location") else {
                throw LoginServiceError.invalidServerResponse
            }
            return try await finishSchoolRedirects(from: location, relativeTo: requestURL)
        }

        let html = String(decoding: data, as: UTF8.self)
        let documentURL = response.url ?? requestURL
        if let failure = SchoolServiceFailure.schoolResponse(html) { throw failure }
        if let context = SchoolLoginHTMLParser.parseSecondFactorPage(
            html: html,
            baseURL: schoolBaseURL, documentURL: documentURL
        ) {
            throw LoginServiceError.schoolSMSRequired(context)
        }
        if SchoolLoginHTMLParser.rejectsPassword(html: html) {
            throw LoginServiceError.schoolPasswordRejected
        }
        if response.statusCode == 401 {
            throw SchoolServiceFailure.authenticationRestricted
        }
        guard (200..<300).contains(response.statusCode) else {
            throw errorForStatusCode(response.statusCode)
        }

        return SchoolLoginHTMLParser.parse(html: html).isLoggedIn
    }

    private func schoolLoginResult(_ data: Data, documentURL: URL) throws -> Bool {
        let html = String(decoding: data, as: UTF8.self)
        if let failure = SchoolServiceFailure.schoolResponse(html) { throw failure }
        if let context = SchoolLoginHTMLParser.parseSecondFactorPage(
            html: html,
            baseURL: schoolBaseURL, documentURL: documentURL
        ) {
            throw LoginServiceError.schoolSMSRequired(context)
        }
        if SchoolLoginHTMLParser.rejectsPassword(html: html) {
            throw LoginServiceError.schoolPasswordRejected
        }
        return SchoolLoginHTMLParser.parse(html: html).isLoggedIn
    }

    /// 手动补走学校侧 SSO 的 302 链路，确保相关学校 cookie 真正写入磁盘。
    ///
    /// 这一步继续访问跳转链并完成学校 cookie 写入；教务和乐学接口在进入主界面后依赖这些 cookie。
    private func finishSchoolRedirects(from location: String, relativeTo baseURL: URL) async throws
        -> Bool
    {
        guard var nextURL = HTTPSURLUpgrade.resolvedURL(from: location, relativeTo: baseURL) else {
            throw LoginServiceError.invalidServerResponse
        }
        guard allowsSchoolRedirect(nextURL) else {
            throw LoginServiceError.invalidServerResponse
        }

        // 学校成功页通常会经历多次 302，这里手动接管并将中间 HTTP 地址升级为 HTTPS，满足 ATS 要求。
        for _ in 0..<8 {
            var request = URLRequest(url: nextURL)
            request.httpMethod = "GET"

            let (data, response) = try await sendRequest(request, followRedirects: false)

            if (300..<400).contains(response.statusCode),
                let nextLocation = response.value(forHTTPHeaderField: "Location"),
                let resolved = HTTPSURLUpgrade.resolvedURL(from: nextLocation, relativeTo: nextURL)
            {
                guard allowsSchoolRedirect(resolved) else {
                    throw LoginServiceError.invalidServerResponse
                }
                nextURL = resolved
                continue
            }

            // CAS 会话 Cookie 在 302 跳转时写入。成功落点 latch 路由对 URLSession GET
            // 返回 401；该路由按认证完成处理，再带 service 参数获取业务票据。
            if Self.acceptsSchoolLoginResult(
                statusCode: response.statusCode,
                url: nextURL,
                schoolHost: schoolBaseURL.host
            ) {
                return true
            }

            if (200..<300).contains(response.statusCode) {
                return try schoolLoginResult(data, documentURL: response.url ?? nextURL)
            }
            throw errorForStatusCode(response.statusCode)
        }

        throw LoginServiceError.invalidServerResponse
    }

    private func allowsSchoolRedirect(_ url: URL) -> Bool {
        guard
            url.scheme?.lowercased() == "https",
            let host = url.host?.lowercased()
        else {
            return false
        }

        let configuredSchoolHost = schoolBaseURL.host?.lowercased()
        return host == configuredSchoolHost
            || host == "bit.edu.cn"
            || host.hasSuffix(".bit.edu.cn")
    }

    static func acceptsSchoolLoginResult(
        statusCode: Int,
        url: URL,
        schoolHost: String? = "sso.bit.edu.cn"
    ) -> Bool {
        ((200..<300).contains(statusCode) || statusCode == 401)
            && isSchoolSuccessLanding(url, schoolHost: schoolHost)
    }

    static func isSchoolSuccessLanding(
        _ url: URL,
        schoolHost: String? = "sso.bit.edu.cn"
    ) -> Bool {
        url.scheme?.lowercased() == "https"
            && url.host?.lowercased() == schoolHost?.lowercased()
            && url.path == "/gate/cas-success"
    }

    /// 初始化 WebVPN 校验上下文。
    func webVPNVerifyInit(studentID: String) async throws -> WebVPNVerifyInitResponse {
        try await sendJSONRequest(
            url: bit101BaseURL.appending(path: "user/webvpn_verify_init"),
            method: "POST",
            body: WebVPNVerifyInitRequest(sid: studentID)
        )
    }

    /// 提交 WebVPN 校验。
    func webVPNVerify(
        studentID: String, password: String, execution: String, cookie: String, salt: String,
        fingerprint: String? = nil, captcha: String = ""
    ) async throws -> WebVPNVerifyResponse {
        do {
            return try await sendJSONRequest(
                url: bit101BaseURL.appending(path: "user/webvpn_verify"),
                method: "POST",
                body: WebVPNVerifyRequest(
                    sid: studentID,
                    password: password,
                    execution: execution,
                    cookie: cookie,
                    salt: salt,
                    fingerprint: fingerprint,
                    captcha: captcha
                )
            )
        } catch let error as LoginServerResponseError where error.indicatesCredentialFailure {
            throw LoginServiceError.invalidCredentials
        }
    }

    /// 提交 WebVPN 短信二次验证。
    func webVPNVerifySMS(challenge: String, code: String) async throws -> WebVPNVerifyResponse {
        do {
            return try await sendJSONRequest(
                url: bit101BaseURL.appending(path: "user/webvpn_verify_sms"),
                method: "POST",
                body: WebVPNVerifySMSRequest(challenge: challenge, code: code)
            )
        } catch let error as LoginServerResponseError
            where error.message?.contains("短信验证码错误") == true
            || error.message?.contains("验证码") == true
        {
            throw LoginServiceError.schoolSMSCodeInvalid(error.message ?? "短信验证码错误或已失效。")
        }
    }

    nonisolated static func isCredentialFailure(_ message: String?) -> Bool {
        guard let message else { return false }
        let normalized = message.lowercased()
        return normalized.contains("统一身份认证失败")
            || normalized.contains("用户名或密码")
            || normalized.contains("账号或密码")
            || normalized.contains("password") && normalized.contains("invalid")
    }

    func mailVerify(studentID: String) async throws -> MailVerifyResponse {
        try await sendJSONRequest(
            url: bit101BaseURL.appending(path: "user/mail_verify"), method: "POST",
            body: WebVPNVerifyInitRequest(sid: studentID))
    }

    func loginCommunity(studentID: String, passwordDigest: String) async throws -> RegisterResponse
    {
        do {
            return try await sendJSONRequest(
                url: bit101BaseURL.appending(path: "user/login"), method: "POST",
                body: CommunityLoginRequest(sid: studentID, password: passwordDigest))
        } catch let error as LoginServerResponseError where error.indicatesCredentialFailure {
            throw LoginServiceError.invalidCredentials
        }
    }

    static func allowsSchoolOnlyLogin(after error: Error) -> Bool {
        if TaskCancellation.matches(error) { return false }
        if error is LoginServerResponseError { return true }
        if let error = error as? LoginServiceError, case .invalidServerResponse = error {
            return true
        }
        return ErrorChain.contains(error) {
            ($0 as NSError).domain == NSURLErrorDomain || $0 is HTTPClientError
        }
    }

    /// 登录模式保留已有密码，注册或重置模式保存用户设置的密码。
    func register(password: String, token: String, code: String, loginMode: Bool = true)
        async throws -> RegisterResponse
    {
        let submit = {
            let response: RegisterResponse = try await sendJSONRequest(
                url: bit101BaseURL.appending(path: "user/register"),
                method: "POST",
                body: RegisterRequest(
                    password: password, token: token, code: code, loginMode: loginMode))
            guard !response.fakeCookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw LoginServiceError.invalidServerResponse
            }
            return response
        }
        if loginMode { return try await submit() }
        do {
            return try await HTTPRequestEvidenceContext.withMutationOutcome(operation: submit)
        } catch let error as HTTPMutationOutcomeUnknown {
            throw RegistrationCompletionError(underlying: error.underlying)
        }
    }

    /// 检查 BIT101 自己的 fake-cookie 有效性。
    func checkBIT101Login(fakeCookie: String) async throws -> Bool {
        guard !fakeCookie.isEmpty else {
            return false
        }

        var request = URLRequest(url: bit101BaseURL.appending(path: "user/check"))
        request.httpMethod = "GET"
        request.setValue(fakeCookie, forHTTPHeaderField: "fake-cookie")

        let (_, response) = try await sendRequest(
            request, followRedirects: true, requiresBusinessEndpoint: true)
        switch response.statusCode {
        case 200..<300:
            return true
        case 401:
            return false
        default:
            throw errorForStatusCode(response.statusCode)
        }
    }

    /// 发送 JSON 请求并自动解码响应体。
    ///
    /// BIT101 登录接口均在此编码请求体、发送请求、检查状态码并解码响应。
    private func sendJSONRequest<Body: Encodable, Response: Decodable>(
        url: URL,
        method: String,
        body: Body
    ) async throws -> Response {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try encoder.encode(body)

        let wire = try await sendObservedRequest(
            request, followRedirects: true, requiresBusinessEndpoint: true)
        let data = wire.data
        let response = wire.response
        guard (200..<300).contains(response.statusCode) else {
            if url.path == "/user/webvpn_verify", response.statusCode == 409,
                let sms = try? decoder.decode(WebVPNVerifySMSChallenge.self, from: data),
                !sms.challenge.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                throw LoginServiceError.webVPNSMSRequired(
                    challenge: sms.challenge, maskedPhone: sms.maskedPhone ?? "")
            }
            let message = responseMessage(from: data)
            let fallback =
                url.path == "/user/webvpn_verify" && response.statusCode == 409
                ? "WebVPN 身份校验暂时受限（HTTP 409），请稍后重试，或切换为校园邮箱完成验证。"
                : nil
            throw LoginServerResponseError(
                statusCode: response.statusCode,
                message: message,
                schoolServiceFailure: url.path == "/user/webvpn_verify_init"
                    ? message.flatMap(SchoolServiceFailure.authenticationResponse) : nil,
                fallbackDescription: fallback
            )
        }

        do {
            return try decoder.decode(Response.self, from: data)
        } catch {
            await wire.reportValidationFailure(error)
            throw LoginServiceError.invalidServerResponse
        }
    }

    private func responseMessage(from data: Data) -> String? {
        guard let message = HTTPClient.errorMessage(from: data) else { return nil }
        return String(message.prefix(200))
    }

    /// 按重定向策略选择注入客户端，并统一做 HTTPS 升级。
    func sendRequest(
        _ request: URLRequest, followRedirects: Bool, requiresBusinessEndpoint: Bool = false
    ) async throws -> (Data, HTTPURLResponse) {
        let wire = try await sendObservedRequest(
            request, followRedirects: followRedirects,
            requiresBusinessEndpoint: requiresBusinessEndpoint)
        return (wire.data, wire.response)
    }

    private func sendObservedRequest(
        _ request: URLRequest, followRedirects: Bool, requiresBusinessEndpoint: Bool
    ) async throws -> HTTPResponse {
        let activeClient = followRedirects ? httpClient : noRedirectHTTPClient
        let finalRequest: URLRequest

        if let url = request.url {
            var upgradedRequest = request
            upgradedRequest.url = HTTPSURLUpgrade.upgradedURL(from: url)
            if url.host?.hasSuffix(".bit.edu.cn") == true {
                upgradedRequest.setValue(Self.browserUserAgent, forHTTPHeaderField: "User-Agent")
            }
            finalRequest = upgradedRequest
        } else {
            finalRequest = request
        }

        let result: HTTPResponse
        do {
            result = try await activeClient.send(
                finalRequest,
                accepting: 100..<600
            )
        } catch {
            if TaskCancellation.matches(error) { throw error }
            throw describeNetworkError(error, request: finalRequest)
        }
        guard result.response.url?.scheme?.lowercased() == "https" else {
            await result.reportValidationFailure(LoginServiceError.invalidServerResponse)
            throw LoginServiceError.invalidServerResponse
        }
        if requiresBusinessEndpoint {
            let evidence = HTTPRequestEvidence(
                request: finalRequest, response: result.response, finalRequest: result.finalRequest)
            guard result.response.url == finalRequest.url, evidence.method == evidence.finalMethod
            else {
                await result.reportValidationFailure(LoginServiceError.invalidServerResponse)
                throw LoginServiceError.invalidServerResponse
            }
        }
        return result
    }

    /// 把 HTTP 状态码转成统一错误对象。
    private func errorForStatusCode(_ statusCode: Int) -> NSError {
        NSError(
            domain: "BIT101.Login",
            code: statusCode,
            userInfo: [NSLocalizedDescriptionKey: "请求失败，HTTP 状态码 \(statusCode)。"]
        )
    }

    /// 为网络错误附带更具体的 URL 与诊断信息。
    private func describeNetworkError(_ error: Error, request: URLRequest) -> NSError {
        let nsError = error as NSError
        let failingURL =
            (nsError.userInfo[NSURLErrorFailingURLErrorKey] as? URL) ?? request.url

        if nsError.domain == NSURLErrorDomain,
            nsError.code == NSURLErrorAppTransportSecurityRequiresSecureConnection
        {
            let message = """
                网络请求被 ATS 拦截。
                URL: \(failingURL?.absoluteString ?? "未知")
                code: \(nsError.code)
                \(nsError.localizedDescription)
                """

            return NSError(
                domain: nsError.domain,
                code: nsError.code,
                userInfo: [NSLocalizedDescriptionKey: message, NSUnderlyingErrorKey: error]
            )
        }

        let message = """
            网络请求失败。
            URL: \(failingURL?.absoluteString ?? "未知")
            code: \(nsError.code)
            \(nsError.localizedDescription)
            """

        return NSError(
            domain: nsError.domain,
            code: nsError.code,
            userInfo: [NSLocalizedDescriptionKey: message, NSUnderlyingErrorKey: error]
        )
    }
}

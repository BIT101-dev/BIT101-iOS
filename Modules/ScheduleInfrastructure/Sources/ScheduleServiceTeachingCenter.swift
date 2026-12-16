import ClientCore
import Foundation
import ScheduleDomain
import TransportCore

extension ScheduleService {
    /// 完成教学中心认证与接口预热，业务请求计时从此阶段完成后开始。
    public func prepareTeachingAccess() async throws {
        try await withPreparedTeaching {}
    }

    /// 查询空教室页可选校区列表。
    ///
    /// 此请求加载空教室查询的元数据；教室占用由后续查询返回。
    public func fetchCampuses() async throws -> [CampusRecord] {
        try await withPreparedTeaching {
            return try await fetchCampusesDirect()
        }
    }

    /// 查询某个校区下的教学楼列表。
    ///
    /// 教学楼会在进入空教室页时结合“最近下一节课的楼宇”做自动匹配。
    public func fetchBuildings(campusCode: String?) async throws -> [BuildingRecord] {
        try await withPreparedTeaching {
            return try await fetchBuildingsDirect(campusCode: campusCode)
        }
    }

    /// 查询某个教学楼在指定日期的教室占用情况。
    ///
    /// 空教室接口以“查询日期 + 教学楼”为粒度返回占用节次，后续再在 ViewModel 层按选中的时段块格式化。
    public func fetchClassrooms(buildingID: String, term: String, date: Date) async throws
        -> [ClassroomRecord]
    {
        try await withPreparedTeaching {
            return try await fetchClassroomsDirect(buildingID: buildingID, term: term, date: date)
        }
    }

    public func prefetchClassrooms(buildingID: String, term: String, date: Date) async throws
        -> [ClassroomRecord]?
    {
        let owner = credentials.schoolSessionIdentity
        guard teachingCenterState.isPrepared(for: owner.accountIdentifier) else { return nil }
        try Task.checkCancellation()
        let records = try await fetchClassroomsDirect(
            buildingID: buildingID, term: term, date: date)
        try validateAuthOwner(owner)
        return records
    }

    /// 教学中心读操作先选择可用路线，再执行一次会话预热。
    func withPreparedTeaching<T>(
        operation: () async throws -> T
    ) async throws -> T {
        try await withTeachingRetry {
            let owner = credentials.schoolSessionIdentity
            if !teachingCenterState.isPrepared(for: owner.accountIdentifier) {
                try await teachingCenterState.preparationRecovery.refresh(identity: owner) {
                    [self] in
                    try validateAuthOwner(owner)
                    try await prepareJXZX()
                    try validateAuthOwner(owner)
                }
            }
            return try await operation()
        }
    }

    /// 所有教学中心业务请求共用的会话入口。
    ///
    /// 首次请求前确保存在与当前账号绑定的 WebVPN Cookie。业务请求明确返回登录页、
    /// 401/403 或其他会话失效信号时，清理范围限定为教学中心状态，再重新走 bit-login。
    /// WebVPN 路线内认证恢复最多两轮；网络路线切换由外层分支处理。
    func withTeachingRetry<T>(
        operation: () async throws -> T
    ) async throws -> T {
        try await credentials.prepareSchoolCredentials()
        teachingCenterState.selectOwner(credentials.schoolSessionIdentity)
        if let nativeAuthenticator {
            return try await withNativeTeaching(nativeAuthenticator, operation: operation)
        }
        return try await withRelayTeachingRetry(operation: operation)
    }

    private func withRelayTeachingRetry<T>(operation: () async throws -> T) async throws -> T {
        let studentID = credentials.currentStudentID.trimmingCharacters(in: .whitespacesAndNewlines)
        if teachingCenterState.shouldPreferDirect(for: studentID) {
            return try await withDirectTeachingRetry(operation: operation)
        }

        do {
            return try await withWebVPNTeachingRetry(operation: operation)
        } catch {
            let webVPNError = error
            guard shouldTryDirectFallback(for: error) else { throw error }

            // 校内 SSO 直连可绕开部分 WebVPN 路由与 bit-login service URL 解析故障。
            teachingCenterState.invalidate()
            do {
                try await ensureSchoolSession()
                teachingCenterState.markDirectPreferred(for: studentID)
                return try await withDirectTeachingRetry(operation: operation)
            } catch {
                if Task.isCancelled || TaskCancellation.matches(error) {
                    throw error
                }
                if let scheduleError = error as? ScheduleServiceError {
                    switch scheduleError {
                    case .secondFactorRequired(_), .schoolSecondFactorRequired:
                        throw scheduleError
                    default:
                        break
                    }
                }
                if let failure = [error, webVPNError]
                    .compactMap(SchoolServiceFailure.from)
                    .first(where: { $0 != .sessionExpired })
                {
                    throw failure
                }
                let webVPNText = Self.stripDiagnosticTags(webVPNError.localizedDescription)
                let directText = Self.stripDiagnosticTags(error.localizedDescription)
                throw ScheduleServiceError.authenticationFailed(
                    "WebVPN 教学中心恢复失败：\(webVPNText)；学校 SSO 直连恢复失败：\(directText)"
                )
            }
        }
    }

    /// 本机 CAS 与 WebVPN 为首选，业务会话失效时恢复一次，再进入有界中转回退。
    private func withNativeTeaching<T>(
        _ authenticator: any SchoolServiceAuthenticating,
        operation: () async throws -> T
    ) async throws -> T {
        let owner = credentials.schoolSessionIdentity
        func authenticate() async throws {
            try await teachingCenterState.authenticationRecovery.refresh(identity: owner) {
                let session = try await authenticator.authenticate(.teachingCenter)
                try validateAuthOwner(owner)
                guard session.owner == owner else { throw CancellationError() }
                if session.baseURL.host == schoolBaseURL.host {
                    teachingCenterState.markDirectPreferred(for: owner.accountIdentifier)
                } else {
                    teachingCenterState.markAuthenticated(for: owner.accountIdentifier)
                }
            }
        }
        do {
            if !teachingCenterState.isPrepared(for: owner.accountIdentifier) {
                try await authenticate()
            }
            do { return try await operation() } catch  where isTeachingSessionFailure(error) {
                teachingCenterState.invalidate()
                try await authenticate()
                return try await operation()
            }
        } catch {
            try validateAuthOwner(owner)
            guard
                NativeSchoolAuthenticator.permitsFallback(error)
                    || shouldTryDirectFallback(for: error)
            else { throw error }
            let localError = error
            teachingCenterState.invalidate()
            do { return try await withRelayTeachingRetry(operation: operation) } catch {
                try validateAuthOwner(owner)
                if Task.isCancelled || TaskCancellation.matches(error) { throw error }
                throw Self.resolvedRelayFailure(localError: localError, relayError: error)
            }
        }
    }

    private static func resolvedRelayFailure(
        localError: any Error, relayError: any Error
    ) -> any Error {
        switch relayError {
        case ScheduleServiceError.secondFactorRequired,
            ScheduleServiceError.schoolSecondFactorRequired:
            return relayError
        default:
            if let failure = SchoolServiceFailure.from(localError)
                ?? SchoolServiceFailure.from(relayError)
                ?? SchoolServiceFailure.authenticationResponse(relayError.localizedDescription)
            {
                return failure
            }
            let localText = stripDiagnosticTags(localError.localizedDescription)
            let relayText = stripDiagnosticTags(relayError.localizedDescription)
            return ScheduleServiceError.authenticationFailed(
                "学校本机认证：\(localText)；中转恢复：\(relayText)"
            )
        }
    }

    private static func stripDiagnosticTags(_ message: String) -> String {
        message.replacingOccurrences(
            of: #"\s*\[[A-Za-z0-9_]+=[^\[\]]*\]"#,
            with: "",
            options: .regularExpression
        )
    }

    /// 已验证当前网络适合校内直连时直接执行；仅在业务接口明确返回登录页时恢复一次 SSO。
    private func withDirectTeachingRetry<T>(
        operation: () async throws -> T
    ) async throws -> T {
        do {
            return try await operation()
        } catch  where isTeachingSessionFailure(error) {
            try await ensureSchoolSession()
            return try await operation()
        } catch {
            guard isScheduleNetworkError(error) || isSchoolTransportFailure(error) else {
                throw error
            }
            teachingCenterState.invalidate()
            return try await withWebVPNTeachingRetry(operation: operation)
        }
    }

    /// WebVPN 网络路线或 bit-login 暂态故障时，继续使用校内直连。
    func shouldTryDirectFallback(for error: Error) -> Bool {
        if SchoolServiceFailure.from(error) == .accountLocked { return false }
        if isScheduleNetworkError(error) {
            return true
        }

        switch error {
        case ScheduleServiceError.authenticationFailed(let message),
            ScheduleServiceError.challengeInvalid(let message):
            let normalized = message.lowercased()
            let replacedRiskFlow =
                normalized.contains("risk=ustc-token") && normalized.contains("flow=replaced")
            // 认证通道流程被替换或 service URL 解析故障时，沿本机学校 SSO 恢复。
            return isTransientAuthFailure(message)
                || normalized.contains("解析 service url 失败")
                || replacedRiskFlow
        case ScheduleServiceError.teachingCenterSessionExpired:
            return true
        case ScheduleServiceError.schoolTransportFailure:
            return true
        default:
            return false
        }
    }

    /// 校外默认走 WebVPN，并保留既有的会话失效自动恢复策略。
    private func withWebVPNTeachingRetry<T>(
        operation: () async throws -> T
    ) async throws -> T {
        try await ensureTeachingAuth()

        // WebVPN 会话失效时重新认证，并在认证状态可用后重试业务请求；短信验证由用户完成。
        for recoveryAttempt in 0...2 {
            let revision = teachingCenterState.sessionRevision
            do {
                return try await operation()
            } catch  where isTeachingSessionFailure(error) {
                let studentID = credentials.currentStudentID.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                if teachingCenterState.shouldPreferDirect(for: studentID) {
                    return try await withDirectTeachingRetry(operation: operation)
                }
                if teachingCenterState.sessionRevision == revision {
                    teachingCenterState.invalidate()
                }
                guard recoveryAttempt < 2 else {
                    throw ScheduleServiceError.teachingCenterSessionExpired
                }
                if recoveryAttempt > 0 {
                    try await Task.sleep(for: .seconds(1))
                }
                if !teachingCenterState.hasUsableSession(for: studentID) {
                    try await ensureTeachingAuth(force: true)
                }
            }
        }

        throw ScheduleServiceError.teachingCenterSessionExpired
    }

    private func isTeachingSessionFailure(_ error: Error) -> Bool {
        switch error {
        case ScheduleServiceError.teachingCenterSessionExpired: true
        case ScheduleServiceError.schoolResponse(let message):
            Self.isTeachingSessionExpired(message)
        default: false
        }
    }

    /// 确保学校 SSO 会话仍然有效；过期时使用 Keychain 凭据静默恢复。
    ///
    /// BIT101 社区登录态与学校 SSO 相互独立。社区 fake-cookie 只表示社区登录态；学校 Cookie
    /// 过期后，乐学请求会直接拿到 CAS 登录页，因此这里调用学校会话专用恢复入口。
    func ensureSchoolSession(
        schoolSMSCodeHandler: SchoolSMSCodeHandler? = nil,
        smsDeliveryMode: SchoolSMSDeliveryMode = .send,
        owner: SchoolSessionIdentity? = nil
    ) async throws {
        let owner = owner ?? credentials.schoolSessionIdentity
        try validateAuthOwner(owner)
        do {
            guard try await schoolSessionRestorer.restoreSchoolSession() != nil else {
                throw ScheduleServiceError.notLoggedIn
            }
            try validateAuthOwner(owner)
        } catch let error as SchoolSessionRestorationError {
            try validateAuthOwner(owner)
            guard case .secondFactorRequired(let context) = error else { throw error }
            guard smsDeliveryMode == .preflight || schoolSMSCodeHandler != nil else {
                throw ScheduleServiceError.schoolSecondFactorRequired
            }
            try await finishSchoolVerification(
                context,
                handler: schoolSMSCodeHandler,
                smsDeliveryMode: smsDeliveryMode,
                owner: owner
            )
            guard try await schoolSessionRestorer.restoreSchoolSession() != nil else {
                throw ScheduleServiceError.notLoggedIn
            }
            try validateAuthOwner(owner)
        }
    }

    /// 直连学校接口获取校区列表。
    private func fetchCampusesDirect() async throws -> [CampusRecord] {
        let response: CampusListResponse = try await sendJSONRequest(
            path:
                "/jwapp/sys/kxjasbyMobile/modules/jxllb/ggzdpx.do?dicCode=48682&SFSY=1&order=%2BDM"
        )

        return response.datas.ggzdpx.rows.map {
            CampusRecord(id: $0.code, name: $0.displayName, code: $0.code)
        }
    }

    /// 直连学校接口获取教学楼列表。
    private func fetchBuildingsDirect(campusCode: String?) async throws -> [BuildingRecord] {
        let query: String
        if let campusCode, !campusCode.isEmpty {
            query = "?XXXQDM=\(HTTPFormEncoding.percentEncoded(campusCode))"
        } else {
            query = ""
        }

        let response: BuildingListResponse = try await sendJSONRequest(
            path: "/jwapp/sys/kxjasbyMobile/modules/jxllb/cxjxl.do\(query)"
        )

        return response.datas.cxjxl.rows.map {
            BuildingRecord(
                id: $0.buildingCode,
                name: $0.buildingName,
                buildingCode: $0.buildingCode,
                campusName: $0.campusName ?? "",
                campusCode: $0.campusCode ?? ""
            )
        }
    }

    /// 直连学校接口获取教室占用情况。
    private func fetchClassroomsDirect(buildingID: String, term: String, date: Date) async throws
        -> [ClassroomRecord]
    {
        let termParts = term.split(separator: "-")
        let termID = termParts.last.map(String.init) ?? ""
        let termYearCode = termParts.dropLast().joined(separator: "-")
        let dateString = ScheduleDateCodec.formatDate(date)

        let response: ClassroomListResponse = try await sendJSONRequest(
            path: "/jwapp/sys/kxjasbyMobile/kxjasbyController/cxkxjasqk.do",
            method: "POST",
            body: [
                ("XQDM", String(termID)),
                ("JXLDM", buildingID),
                ("RQ", dateString),
                ("XNXQDM", term),
                ("XNDM", String(termYearCode)),
            ]
        )

        return try await response.classroomRecords()
    }

    /// 教务系统接口请求前的预热步骤。
    ///
    /// 读取 App 配置和语言资源，准备教学中心会话状态。
    func prepareJXZX() async throws {
        let owner = credentials.schoolSessionIdentity
        let studentID = credentials.currentStudentID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !studentID.isEmpty else { throw ScheduleServiceError.notLoggedIn }
        guard !teachingCenterState.isPrepared(for: studentID) else { return }

        // App 配置和语言资源请求为教学中心数据请求准备服务端会话。
        _ = try await sendStringRequest(
            path: "/jwapp/sys/funauthapp/api/getAppConfig/wdkbby-5959167891382285.do")
        _ = try await sendStringRequest(path: "/jwapp/i18n.do?appName=wdkbby&EMAP_LANG=zh")
        try validateAuthOwner(owner)
        teachingCenterState.markPrepared(for: studentID)
    }

    /// 获取学校标记的当前学期编码。
    func fetchCurrentTerm() async throws -> String {
        let response: CurrentTermResponse = try await sendJSONRequest(
            path: "/jwapp/sys/wdkbby/modules/jshkcb/dqxnxq.do"
        )

        guard let term = response.datas.dqxnxq.rows.compactMap(\.code).first(where: { !$0.isEmpty })
        else {
            throw ScheduleServiceError.invalidResponse
        }

        return term
    }

    /// 拉取课程行及其周次证据，供同步流程计算小学期偏移；单条异常行降级处理以保证其余课程可用。
    func fetchParsedCoursesWithWarnings(term: String) async throws -> (
        courses: [CourseResponse.ParsedCourse], warnings: [String]
    ) {
        let response: CourseResponse = try await sendJSONRequest(
            path: "/jwapp/sys/wdkbby/modules/xskcb/cxxszhxqkb.do",
            method: "POST",
            body: [("XNXQDM", term)]
        )

        let result = response.datas.cxxszhxqkb
        let sanitized = try await response.sanitizedCoursesInBackground()
        if !result.rows.isEmpty && sanitized.courses.isEmpty {
            throw ScheduleServiceError.invalidResponse
        }
        var warnings: [String] = []
        if sanitized.normalizedPendingCount > 0 {
            warnings.append("有 \(sanitized.normalizedPendingCount) 门课程缺少完整上课时间，已归入待排课程。")
        }
        if sanitized.skippedCount > 0 {
            warnings.append("已跳过 \(sanitized.skippedCount) 条异常课程记录，其余正常课程已展示。")
        }
        return (sanitized.courses, warnings)
    }

    func fetchParsedCourses(term: String) async throws -> [CourseResponse.ParsedCourse] {
        try await fetchParsedCoursesWithWarnings(term: term).courses
    }

    /// 拉取指定目标学期的考试安排。
    func fetchExams(term: String) async throws -> [ExamRecord] {
        let response: ExamResponse = try await sendJSONRequest(
            path: "/jwapp/sys/wdksapMobile/modules/ksap/cxxsksap.do",
            method: "POST",
            body: [("XNXQDM", term), ("*order", "-KSRQ")]
        )

        return try await response.examRecords()
    }

    /// 获取指定目标学期的第一周起始日期。
    ///
    /// 课表当前周数、小组件时间线和灵动岛课程推导都依赖这个日期基准。
    func fetchFirstDayString(term: String) async throws -> String {
        let requestParam = #"{"XNXQDM":"\#(term)","ZC":"1"}"#
        let response: WeekDateResponse = try await sendJSONRequest(
            path: "/jwapp/sys/wdkbby/wdkbByController/cxzkbrq.do",
            method: "POST",
            body: [("requestParamStr", requestParam)]
        )

        guard let firstDay = response.data.first(where: { $0.week == 1 }).flatMap(\.date),
            ScheduleDateCodec.parseDate(firstDay) != nil
        else {
            throw ScheduleServiceError.invalidResponse
        }

        return firstDay
    }
}

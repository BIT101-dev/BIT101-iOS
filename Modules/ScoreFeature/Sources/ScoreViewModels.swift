import ClientCore
import Combine
import DesignSystemKit
import Foundation
import Observation
import ScoreDomain
import StorageCore
import TransportCore

nonisolated enum ScorePersistenceError: LocalizedError {
    case saveFailed
    var errorDescription: String? { "成绩已取得，本地保存失败。请重试同步。" }
}

/// 管理完整成绩查询、缓存恢复、筛选同步、统计汇总和错误提示。
@MainActor
@Observable public final class ScoreViewModel {
    /// 全量成绩数据。
    var rows: [ScoreRow] = [] { didSet { invalidateProjection() } }
    /// 实验课排课系统返回的全量实验分项成绩。
    var labItems: [ScoreLabItem] = []
    /// 页面加载状态。
    var state: ScoreLoadState = .idle
    /// 当前可选学期列表。
    var availableTerms: [String] = []
    /// 按实际成绩动态生成的课程性质列表。
    var availableCourseTypes: [String] = []
    /// 当前选中的学期集合。
    var selectedTerms: Set<String> = [] {
        didSet { invalidateProjection() }
    }
    /// 当前选中的课程性质集合。
    var selectedCourseTypes: Set<String> = [] {
        didSet { invalidateProjection() }
    }
    var allowsDiagnostics = true
    var failureCause: (any Error)?
    /// 当前成绩列表排序索引。
    var sortIndex: ScoreSortIndex = .courseName {
        didSet { visibleProjection = nil }
    }
    /// 当前成绩列表排序方向。
    var sortOrder: ScoreSortOrder = .ascending {
        didSet { visibleProjection = nil }
    }
    /// 是否正在同步基础成绩列表。
    enum RefreshPhase {
        case idle, authenticating, awaitingVerification, summary, details
        var isSyncing: Bool { self == .authenticating || self == .summary || self == .details }
    }
    var refreshPhase = RefreshPhase.idle
    var isSyncing: Bool { refreshPhase.isSyncing }
    /// 两阶段查询进度使用现有同步提示区域展示，查询过程保持页面内反馈。
    var syncStatusText = "同步中"
    /// 最近一次成功写入成绩缓存的时间；刷新失败时保留该时间。
    var lastUpdatedAt: Date?
    /// 已缓存课表可确认的未出分课程；对应学期课表缺失时返回 nil。
    var pendingCourses: [ScoreCourseSummary]?
    /// 当前等待用户输入图形或短信验证码的短期认证挑战。
    public internal(set) var verificationChallenge: BITLoginAuthenticationChallenge? {
        didSet {
            if verificationChallenge != nil {
                refreshPhase = .awaitingVerification
            } else if refreshPhase == .awaitingVerification {
                refreshPhase = .idle
            }
        }
    }
    /// 验证码提交过程的行内错误提示。
    public internal(set) var verificationError: String?
    public internal(set) var isSubmittingVerificationCode = false
    public internal(set) var completedVerificationCount = 0
    public var hasPendingVerification: Bool {
        verificationChallenge != nil || isSubmittingVerificationCode
    }
    var alert: AppAlert?
    var isEvaluationSheetPresented = false
    var isLoadingEvaluations = false
    var pendingEvaluations: [TeachingEvaluationItem] = []
    var evaluationDrafts: [String: TeachingEvaluationDraft] = [:]
    var submittingEvaluationID: String?
    var isSubmittingAllEvaluations = false
    var evaluationProgressText: String?
    var evaluationError: String?
    @ObservationIgnored var submittedEvaluationCount = 0
    @ObservationIgnored var evaluationCompletionHandler: (@MainActor (Bool) async -> Void)?
    var isSubmittingEvaluation: Bool {
        submittingEvaluationID != nil || isSubmittingAllEvaluations
    }
    var needsStorageRecovery = false
    var isRecoveringStorage = false
    var isStorageRecoveryPresented = false
    @ObservationIgnored var recoverySession: AppStorageSession?

    let service: any ScoreListServicing
    let currentScoreCacheSession: @MainActor () -> AppStorageSession
    let loadScheduleCourses: @MainActor (AppStorageSession) async -> [String: [ScoreCourseSummary]]
    var isRefreshing: Bool { refreshPhase.isSyncing }
    var hasContent: Bool {
        !rows.isEmpty || !labItems.isEmpty || (hasCachedSnapshot && state == .loaded)
    }
    public var needsInitialScoreSync: Bool {
        (!hasCachedSnapshot || !hasCachedLabItems) && !needsStorageRecovery
            && verificationChallenge == nil && !isRecoveringStorage
            && attemptedInitialSyncGeneration != accountGeneration
    }
    /// 账号切换时递增，页面与缓存写入前核对请求所属代际。
    @ObservationIgnored var accountGeneration = 0
    var accountSequence = 0
    @ObservationIgnored var presentationGeneration = 0
    @ObservationIgnored var scheduleReadGeneration = 0
    @ObservationIgnored var activeRequestID: UUID?
    @ObservationIgnored var cancelActiveRequest: (@Sendable () -> Void)?
    #if os(iOS)
    @ObservationIgnored var cachedTranscriptViewModel:
        (id: AnyHashable, model: TrustedTranscriptViewModel)?

    func transcriptViewModel(for service: any TrustedTranscriptServicing)
        -> TrustedTranscriptViewModel
    {
        let id = service.transcriptServiceIdentity
        if let cachedTranscriptViewModel, cachedTranscriptViewModel.id == id {
            return cachedTranscriptViewModel.model
        }
        cachedTranscriptViewModel?.model.cancelVerification()
        let model = TrustedTranscriptViewModel(service: service)
        cachedTranscriptViewModel = (id, model)
        return model
    }
    #endif
    @ObservationIgnored var initialSyncTask: Task<Void, Never>?
    @ObservationIgnored var initialSyncID: UUID?
    @ObservationIgnored var refreshTask: Task<Void, Never>?
    @ObservationIgnored var refreshTaskID: UUID?
    @ObservationIgnored var didRestoreCachedRows = false
    @ObservationIgnored var hasCachedSnapshot = false
    @ObservationIgnored var hasCachedLabItems = false
    @ObservationIgnored var attemptedInitialSyncGeneration: Int?
    @ObservationIgnored var didInitializeTermSelection = false
    @ObservationIgnored var didInitializeCourseTypeSelection = false
    @ObservationIgnored var isSynchronizingScoreFields = false
    /// 初始化时读取一次已持久化的筛选快照。
    let cacheStore: any ScoreCaching
    let preferenceStore: any ScoreFilterPreferencesStoring
    @ObservationIgnored var preferenceSnapshot: ScoreFilterPreferenceSnapshot?
    @ObservationIgnored var preferenceObserver: AnyCancellable?
    @ObservationIgnored var scoreCacheObserver: AnyCancellable?
    @ObservationIgnored var scheduleCacheObserver: AnyCancellable?
    @ObservationIgnored var cachedCoursesByTerm: [String: [ScoreCourseSummary]] = [:]
    @ObservationIgnored var filteredProjection: [ScoreRow]?
    @ObservationIgnored var visibleProjection: [ScoreRow]?
    @ObservationIgnored var summaryProjection: ScoreSummary?

    public init(
        service: any ScoreListServicing,
        cacheStore: any ScoreCaching,
        preferenceStore: any ScoreFilterPreferencesStoring,
        currentScoreCacheSession: @escaping @MainActor () -> AppStorageSession,
        scheduleCoursesChanges: AnyPublisher<AppStorageSession, Never>,
        loadScheduleCourses:
            @escaping @MainActor (AppStorageSession) async -> [String: [ScoreCourseSummary]]
    ) {
        self.service = service
        self.cacheStore = cacheStore
        self.preferenceStore = preferenceStore
        self.preferenceSnapshot = preferenceStore.load()
        self.currentScoreCacheSession = currentScoreCacheSession
        self.loadScheduleCourses = loadScheduleCourses
        restoreSortPreferences()
        preferenceObserver = preferenceStore.changes.sink { [weak self] session in
            guard let self, session == self.currentScoreCacheSession() else { return }
            self.applyStoredFilters()
        }
        scoreCacheObserver = cacheStore.changes.sink { [weak self] session in
            guard let self, session == self.currentScoreCacheSession() else { return }
            let generation = self.accountGeneration
            Task { @MainActor [weak self] in
                guard let self, self.accountGeneration == generation,
                    session == self.currentScoreCacheSession()
                else { return }
                await self.applySyncedScores()
            }
        }
        scheduleCacheObserver = scheduleCoursesChanges.sink { [weak self] session in
            guard let self, session == self.currentScoreCacheSession() else { return }
            let generation = self.accountGeneration
            self.scheduleReadGeneration &+= 1
            let readGeneration = self.scheduleReadGeneration
            Task { @MainActor [weak self] in
                guard let self, self.accountGeneration == generation,
                    session == self.currentScoreCacheSession(),
                    self.scheduleReadGeneration == readGeneration
                else { return }
                await self.loadCachedScheduleCourses(
                    for: session, generation: generation, readGeneration: readGeneration)
            }
        }
        updateFilterRecovery()
    }

    deinit {
        initialSyncTask?.cancel()
        refreshTask?.cancel()
        cancelActiveRequest?()
    }

    /// 切换账号后重置内存状态；下一次启动按新学号恢复磁盘缓存。
    public func resetForCurrentAccount() {
        #if os(iOS)
        cachedTranscriptViewModel?.model.cancelVerification()
        cachedTranscriptViewModel = nil
        #endif
        isSynchronizingScoreFields = false
        recoverySession = nil
        isStorageRecoveryPresented = false
        isRecoveringStorage = false
        needsStorageRecovery = false
        accountGeneration &+= 1
        accountSequence &+= 1
        presentationGeneration &+= 1
        scheduleReadGeneration &+= 1
        initialSyncTask?.cancel()
        initialSyncTask = nil
        initialSyncID = nil
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskID = nil
        cancelActiveRequest?()
        cancelActiveRequest = nil
        activeRequestID = nil
        rows = []
        labItems = []
        state = .idle
        availableTerms = []
        availableCourseTypes = []
        selectedTerms = []
        selectedCourseTypes = []
        failureCause = nil
        allowsDiagnostics = true
        pendingCourses = nil
        verificationChallenge = nil
        verificationError = nil
        isSubmittingVerificationCode = false
        isEvaluationSheetPresented = false
        isLoadingEvaluations = false
        pendingEvaluations = []
        evaluationDrafts = [:]
        submittingEvaluationID = nil
        isSubmittingAllEvaluations = false
        evaluationProgressText = nil
        evaluationError = nil
        refreshPhase = .idle
        syncStatusText = "同步中"
        lastUpdatedAt = nil
        didRestoreCachedRows = false
        hasCachedSnapshot = false
        hasCachedLabItems = false
        attemptedInitialSyncGeneration = nil
        didInitializeTermSelection = false
        didInitializeCourseTypeSelection = false
        cachedCoursesByTerm = [:]
        preferenceSnapshot = preferenceStore.load()
        restoreSortPreferences()
        alert = nil
        updateFilterRecovery()
    }

    /// 进入成绩页时恢复本地缓存；初次登录尚未同步成绩时在可见页面自动查询一次。
    public func restoreCachedDataIfNeeded() async {
        guard state == .idle || !didRestoreCachedRows,
            !isRefreshing, !isSubmittingVerificationCode, verificationChallenge == nil
        else { return }
        let presentation = presentationGeneration
        let session = currentScoreCacheSession()
        let generation = accountGeneration
        await refreshCachedCourses(for: session, generation: generation)
        guard isCurrent(session, generation: generation), presentation == presentationGeneration
        else { return }
        await restoreCachedRows(for: session, generation: generation)
        guard isCurrent(session, generation: generation) else { return }
        if state == .idle { applyRows(rows) }
    }

    public func syncInitialScoresIfNeeded() async {
        guard !Task.isCancelled else { return }
        if let task = initialSyncTask {
            await task.value
            return
        }
        let syncID = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.initialSyncID == syncID {
                    self?.initialSyncTask = nil
                    self?.initialSyncID = nil
                }
            }
            await self?.runInitialScoreSyncIfNeeded()
        }
        initialSyncID = syncID
        initialSyncTask = task
        await task.value
    }

    func runInitialScoreSyncIfNeeded() async {
        if !didRestoreCachedRows {
            await restoreCachedDataIfNeeded()
        }
        guard !Task.isCancelled, didRestoreCachedRows, needsInitialScoreSync,
            !isRefreshing, !isSubmittingVerificationCode
        else { return }
        attemptedInitialSyncGeneration = accountGeneration
        if !hasCachedSnapshot {
            await refreshInitialScores()
        } else {
            await backfillLabScoresIfNeeded()
        }
    }

    func refreshCachedCourses(
        for session: AppStorageSession,
        generation: Int
    ) async {
        guard isCurrent(session, generation: generation) else { return }
        scheduleReadGeneration &+= 1
        await loadCachedScheduleCourses(
            for: session, generation: generation, readGeneration: scheduleReadGeneration)
    }

    func loadCachedScheduleCourses(
        for session: AppStorageSession, generation: Int, readGeneration: Int
    ) async {
        let courses = await loadScheduleCourses(session)
        guard isCurrent(session, generation: generation), readGeneration == scheduleReadGeneration
        else { return }
        cachedCoursesByTerm = courses
        if state != .idle {
            let previousTerms = Set(availableTerms)
            let previousTypes = Set(availableCourseTypes)
            updateFilterOptions()
            synchronizeFilters(previousTerms: previousTerms, previousTypes: previousTypes)
            pendingCourses = calculatePendingCourses()
        }
    }

    public func suspendScoreSyncForAuth() {
        guard verificationChallenge == nil, !isSubmittingVerificationCode else { return }
        guard initialSyncTask != nil || isRefreshing else { return }
        initialSyncTask?.cancel()
        initialSyncTask = nil
        initialSyncID = nil
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskID = nil
        cancelActiveRequest?()
        cancelActiveRequest = nil
        activeRequestID = nil
        refreshPhase = .idle
        if !hasCachedSnapshot, rows.isEmpty {
            attemptedInitialSyncGeneration = nil
            state = .idle
        }
    }

    func refreshInitialScores() async {
        guard !Task.isCancelled, !isRefreshing, !isSubmittingVerificationCode,
            verificationChallenge == nil, !isRecoveringStorage, refreshTask == nil
        else { return }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.refreshTaskID == id {
                    self?.refreshTask = nil
                    self?.refreshTaskID = nil
                }
            }
            _ = await self?.performRefreshCore(showErrors: false, taskID: id)
        }
        refreshTaskID = id
        refreshTask = task
        await task.value
    }

    /// 刷新成绩列表。
    ///
    /// 页面已有内容时在原列表上刷新数据。
    func refresh(showErrors: Bool = true, promptForEvaluation: Bool = true) async {
        guard !Task.isCancelled, !isRefreshing, !isSubmittingVerificationCode,
            verificationChallenge == nil, !isRecoveringStorage, refreshTask == nil
        else { return }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.refreshTaskID == id {
                    self?.refreshTask = nil
                    self?.refreshTaskID = nil
                }
            }
            await self?.performRefresh(
                showErrors: showErrors, taskID: id, promptForEvaluation: promptForEvaluation)
        }
        refreshTaskID = id
        refreshTask = task
        await task.value
    }

    func performRefresh(showErrors: Bool, taskID: UUID, promptForEvaluation: Bool) async {
        let session = currentScoreCacheSession()
        let generation = accountGeneration
        let requiresEvaluation = await performRefreshCore(showErrors: showErrors, taskID: taskID)
        guard requiresEvaluation else { return }
        if promptForEvaluation {
            await presentPendingEvaluations(session: session, generation: generation)
        } else if isCurrent(session, generation: generation) {
            let message = "评教已提交，学校系统更新可能需要几分钟，请稍后再试。"
            if !hasContent {
                state = .failed(message)
            } else if showErrors {
                alert = AppAlert(title: "评教已提交", message: "学校系统更新可能需要几分钟，请稍后再刷新。")
            }
        }
    }

    private func performRefreshCore(showErrors: Bool, taskID: UUID) async -> Bool {
        guard !isRefreshing, !isSubmittingVerificationCode, verificationChallenge == nil,
            !isRecoveringStorage
        else { return false }
        alert = nil
        presentationGeneration &+= 1

        let session = currentScoreCacheSession()
        let generation = accountGeneration
        let hadContent = hasContent
        verificationChallenge = nil
        verificationError = nil
        refreshPhase = .authenticating
        failureCause = nil
        allowsDiagnostics = true
        syncStatusText = "同步简略成绩中"
        if !hadContent {
            state = .loading
        }

        defer {
            if isCurrent(session, generation: generation), refreshTaskID == taskID {
                refreshPhase = verificationChallenge == nil ? .idle : .awaitingVerification
            }
        }

        do {
            let challengeTask = Task { @MainActor [service = self.service] in
                try await service.startScoreChallenge()
            }
            let challenge = try await awaitTrackedRequest(challengeTask)
            guard isCurrent(session, generation: generation) else { return false }
            try await synchronizeScores(
                authenticatedBy: challenge,
                session: session,
                generation: generation
            )
            return false
        } catch ScoreServiceError.evaluationRequired {
            guard isCurrent(session, generation: generation) else { return false }
            allowsDiagnostics = false
            failureCause = ScoreServiceError.evaluationRequired
            let message = ScoreServiceError.evaluationRequired.localizedDescription
            state = hasContent ? .loaded : .failed(message)
            return true
        } catch ScoreServiceError.secondFactorRequired(let challenge) {
            guard isCurrent(session, generation: generation) else { return false }
            verificationChallenge = challenge
            state = hasContent ? .loaded : .loading
            return false
        } catch ScoreServiceError.challengeInvalid(let message) {
            guard isCurrent(session, generation: generation) else { return false }
            failureCause = ScoreServiceError.challengeInvalid(message)
            verificationChallenge = nil
            verificationError = nil
            if hasContent {
                state = .loaded
                if showErrors {
                    alert = AppAlert.userInput(
                        title: "验证已失效", message: message, underlyingError: failureCause)
                }
            } else {
                allowsDiagnostics = false
                state = .failed(message)
                if showErrors {
                    alert = AppAlert.userInput(
                        title: "验证已失效", message: message, underlyingError: failureCause)
                }
            }
            return false
        } catch {
            guard isCurrent(session, generation: generation), refreshTaskID == taskID else {
                return false
            }
            if TaskCancellation.matches(error) {
                if !hasCachedSnapshot, rows.isEmpty {
                    attemptedInitialSyncGeneration = nil
                }
                allowsDiagnostics = false
                state = hasContent ? .loaded : .failed("成绩查询已取消，请重新查询。")
                return false
            }

            if case ScoreServiceError.missingCredentials = error, !hasCachedSnapshot, rows.isEmpty {
                attemptedInitialSyncGeneration = nil
            }

            if error is ScorePersistenceError {
                failureCause = error
                state = rows.isEmpty ? .failed(error.localizedDescription) : .loaded
                if showErrors { alert = AppAlert(title: "成绩保存失败", error: error) }
                return false
            }

            if hasContent {
                state = .loaded
                if showErrors {
                    alert = AppAlert(title: "成绩刷新失败", error: error)
                }
                return false
            }

            rows = []
            availableTerms = []
            availableCourseTypes = []
            selectedTerms = []
            selectedCourseTypes = []
            failureCause = error
            state = .failed(error.localizedDescription)
            if showErrors {
                alert = AppAlert(title: "成绩查询失败", error: error)
            }
            return false
        }
    }

    /// 提交原生验证码输入框中的一次性代码，并在认证成功后完成成绩刷新。
    public func submitVerificationCode(_ code: String) async {
        guard !Task.isCancelled, let challenge = verificationChallenge,
            !isSubmittingVerificationCode, refreshTask == nil
        else { return }
        let normalizedCode = AppVerificationCode.normalize(code, isCaptcha: challenge.isCaptcha)
        guard AppVerificationCode.isValid(normalizedCode, isCaptcha: challenge.isCaptcha) else {
            verificationError = AppVerificationCode.validationMessage(
                isCaptcha: challenge.isCaptcha)
            return
        }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.refreshTaskID == id {
                    self?.refreshTask = nil
                    self?.refreshTaskID = nil
                }
            }
            await self?.performVerificationSubmission(normalizedCode, for: challenge)
        }
        refreshTaskID = id
        refreshTask = task
        await task.value
    }

    func performVerificationSubmission(
        _ normalizedCode: String, for challenge: BITLoginAuthenticationChallenge
    ) async {
        guard !isSubmittingVerificationCode else { return }
        let session = currentScoreCacheSession()
        let generation = accountGeneration

        isSubmittingVerificationCode = true
        verificationError = nil
        defer {
            if isCurrent(session, generation: generation) {
                isSubmittingVerificationCode = false
            }
        }

        do {
            let submitTask = Task { @MainActor [service = self.service] in
                try await service.submitScoreCode(normalizedCode, for: challenge)
            }
            let authenticatedChallenge = try await awaitTrackedRequest(submitTask)
            guard isCurrent(session, generation: generation) else { return }
            completedVerificationCount &+= 1
            verificationChallenge = nil
            refreshPhase = .summary
            syncStatusText = "同步简略成绩中"
            defer {
                if isCurrent(session, generation: generation) {
                    refreshPhase = verificationChallenge == nil ? .idle : .awaitingVerification
                }
            }
            try await synchronizeScores(
                authenticatedBy: authenticatedChallenge,
                session: session,
                generation: generation
            )
        } catch ScoreServiceError.evaluationRequired {
            guard isCurrent(session, generation: generation) else { return }
            verificationChallenge = nil
            verificationError = nil
            allowsDiagnostics = false
            failureCause = ScoreServiceError.evaluationRequired
            let message = ScoreServiceError.evaluationRequired.localizedDescription
            state = hasContent ? .loaded : .failed(message)
            await presentPendingEvaluations(session: session, generation: generation)
        } catch ScoreServiceError.secondFactorRequired(let challenge) {
            guard isCurrent(session, generation: generation) else { return }
            verificationChallenge = challenge
            verificationError = nil
        } catch ScoreServiceError.challengeInvalid(let message) {
            guard isCurrent(session, generation: generation) else { return }
            failureCause = ScoreServiceError.challengeInvalid(message)
            verificationChallenge = nil
            verificationError = nil
            allowsDiagnostics = false
            if rows.isEmpty {
                state = .failed(message)
            }
            alert = AppAlert.userInput(
                title: "验证已失效", message: message, underlyingError: failureCause)
        } catch {
            guard isCurrent(session, generation: generation) else { return }
            if TaskCancellation.matches(error) {
                state = rows.isEmpty ? .idle : .loaded
                return
            }
            if verificationChallenge != nil, SchoolServiceFailure.from(error) == nil {
                verificationError = error.localizedDescription
            } else {
                verificationChallenge = nil
                failureCause = error
                state = rows.isEmpty ? .failed(error.localizedDescription) : .loaded
                alert = AppAlert(
                    title: error is ScorePersistenceError ? "成绩保存失败" : "成绩查询失败", error: error)
            }
        }
    }

    func evaluationDraft(for item: TeachingEvaluationItem) -> TeachingEvaluationDraft {
        evaluationDrafts[item.id] ?? TeachingEvaluationDraft()
    }

    func setEvaluationStars(_ stars: Int, for item: TeachingEvaluationItem) {
        var draft = evaluationDraft(for: item)
        draft.stars = min(max(stars, 1), 5)
        evaluationDrafts[item.id] = draft
    }

    func setEvaluationComment(_ comment: String, for item: TeachingEvaluationItem) {
        var draft = evaluationDraft(for: item)
        draft.comment = comment
        evaluationDrafts[item.id] = draft
    }

    func dismissEvaluationSheet() {
        guard !isSubmittingEvaluation else { return }
        let hadSubmission = submittedEvaluationCount > 0
        let completion = evaluationCompletionHandler
        submittedEvaluationCount = 0
        evaluationCompletionHandler = nil
        isEvaluationSheetPresented = false
        evaluationProgressText = nil
        evaluationError = nil
        guard hadSubmission else { return }
        Task { @MainActor [weak self] in
            if let completion {
                await completion(false)
            } else {
                await self?.refresh(showErrors: true, promptForEvaluation: false)
            }
        }
    }

    func presentPendingEvaluationsForCurrentAccount(
        onCompleted: (@MainActor (Bool) async -> Void)? = nil
    ) async {
        await presentPendingEvaluations(
            session: currentScoreCacheSession(),
            generation: accountGeneration,
            onCompleted: onCompleted
        )
    }

    func presentPendingEvaluations(
        session: AppStorageSession,
        generation: Int,
        onCompleted: (@MainActor (Bool) async -> Void)? = nil
    ) async {
        submittedEvaluationCount = 0
        evaluationCompletionHandler = onCompleted
        isEvaluationSheetPresented = true
        isLoadingEvaluations = true
        evaluationError = nil
        evaluationProgressText = nil
        defer {
            if isCurrent(session, generation: generation) {
                isLoadingEvaluations = false
            }
        }
        do {
            let items = try await service.fetchPendingEvaluations()
            guard isCurrent(session, generation: generation) else { return }
            pendingEvaluations = items
            for item in items where evaluationDrafts[item.id] == nil {
                evaluationDrafts[item.id] = TeachingEvaluationDraft()
            }
        } catch {
            guard isCurrent(session, generation: generation), !TaskCancellation.matches(error)
            else { return }
            evaluationError = error.localizedDescription
        }
    }

    func submitEvaluation(for item: TeachingEvaluationItem) async {
        guard !isSubmittingEvaluation else { return }
        let session = currentScoreCacheSession()
        let generation = accountGeneration
        let draft = evaluationDraft(for: item)
        submittingEvaluationID = item.id
        evaluationError = nil
        evaluationProgressText = "正在提交 \(item.teacherName) 的评教"
        defer {
            if isCurrent(session, generation: generation) {
                submittingEvaluationID = nil
                evaluationProgressText = nil
            }
        }
        do {
            try await service.submitEvaluation(item, stars: draft.stars, comment: draft.comment)
            guard isCurrent(session, generation: generation) else { return }
            submittedEvaluationCount += 1
            pendingEvaluations.removeAll { $0.id == item.id }
            evaluationDrafts.removeValue(forKey: item.id)
            if pendingEvaluations.isEmpty {
                await finishEvaluationAndRefreshScores()
            }
        } catch {
            guard isCurrent(session, generation: generation), !TaskCancellation.matches(error)
            else { return }
            evaluationError =
                "\(item.courseName)（\(item.teacherName)）提交失败：\(error.localizedDescription)"
        }
    }

    func submitAllPendingEvaluations() async {
        guard !isSubmittingEvaluation, !pendingEvaluations.isEmpty else { return }
        let session = currentScoreCacheSession()
        let generation = accountGeneration
        let targets = pendingEvaluations
        isSubmittingAllEvaluations = true
        evaluationError = nil
        defer {
            if isCurrent(session, generation: generation) {
                isSubmittingAllEvaluations = false
                evaluationProgressText = nil
            }
        }
        for (index, item) in targets.enumerated() {
            guard isCurrent(session, generation: generation) else { return }
            let draft = evaluationDraft(for: item)
            evaluationProgressText = "正在评教 \(index + 1)/\(targets.count)：\(item.teacherName)"
            do {
                try await service.submitEvaluation(item, stars: draft.stars, comment: draft.comment)
                guard isCurrent(session, generation: generation) else { return }
                submittedEvaluationCount += 1
                pendingEvaluations.removeAll { $0.id == item.id }
                evaluationDrafts.removeValue(forKey: item.id)
            } catch {
                guard isCurrent(session, generation: generation), !TaskCancellation.matches(error)
                else { return }
                evaluationError =
                    "\(item.courseName)（\(item.teacherName)）提交失败：\(error.localizedDescription)"
                return
            }
        }
        if pendingEvaluations.isEmpty {
            await finishEvaluationAndRefreshScores()
        }
    }

    func finishEvaluationAndRefreshScores() async {
        let completion = evaluationCompletionHandler
        submittedEvaluationCount = 0
        evaluationCompletionHandler = nil
        isEvaluationSheetPresented = false
        evaluationProgressText = nil
        evaluationError = nil
        if let completion {
            await completion(false)
        } else {
            await refresh(showErrors: true, promptForEvaluation: false)
        }
    }
}

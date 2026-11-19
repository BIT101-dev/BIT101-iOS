import ClientCore
import Foundation
import Observation
import ScheduleDomain
import TransportCore

private nonisolated struct DDLPersistenceFailure: Error {}

@MainActor
@Observable public final class ScheduleDDLViewModel: ScheduleStateConsumer {
    private(set) var cache: ScheduleDDLState {
        get { repository.ddlState }
        set { repository.ddlState = newValue }
    }

    let beforeSchoolRequest: @MainActor () async -> Void
    let virtualNetworkLikely: @MainActor () -> Bool
    let repository: ScheduleRepository
    private let service: any ScheduleDDLServicing
    public var isSyncingDDL = false
    public var notice: ScheduleNotice? {
        didSet { if let notice { onNotice?(notice) } }
    }
    /// 最新提示同步给所属日程页面。
    @ObservationIgnored var onNotice: ((ScheduleNotice) -> Void)?
    var schoolSMSCodeRequest: SchoolSMSCodeRequest?
    public private(set) var completedVerificationCount = 0
    public var hasPendingVerification: Bool { schoolSMSCodeRequest != nil }
    @ObservationIgnored private var didSubmitSMSCodeInCurrentSync = false
    @ObservationIgnored private var schoolSMSContinuation: CheckedContinuation<String, Error>?
    @ObservationIgnored private(set) var schoolSMSWaitID: UUID?
    @ObservationIgnored private var attemptedAutomaticDDLSyncToken: (Int, Int)?
    @ObservationIgnored private var initialSyncTask: Task<Void, Never>?
    @ObservationIgnored private var initialSyncID: UUID?
    @ObservationIgnored private var requestTask: Task<Void, Never>?
    @ObservationIgnored private var requestID: UUID?
    @ObservationIgnored private var syncTask: Task<Bool, Never>?
    @ObservationIgnored private var syncID: UUID?
    @ObservationIgnored private var lexueURLTask: Task<Void, Never>?
    @ObservationIgnored private var lexueURLID: UUID?

    public init(
        service: any ScheduleDDLServicing, repository: ScheduleRepository,
        virtualNetworkLikely: @escaping @MainActor () -> Bool = { false },
        beforeSchoolRequest: @escaping @MainActor () async -> Void = {}
    ) {
        self.service = service
        self.beforeSchoolRequest = beforeSchoolRequest
        self.repository = repository
        self.virtualNetworkLikely = virtualNetworkLikely
    }

    deinit {
        initialSyncTask?.cancel()
        requestTask?.cancel()
        syncTask?.cancel()
        lexueURLTask?.cancel()
        schoolSMSContinuation?.resume(throwing: CancellationError())
    }

    public func refreshFromUser() async {
        guard !Task.isCancelled, !isSyncingDDL, requestTask == nil else { return }
        let id = UUID()
        let generation = accountGeneration
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.requestID == id {
                    self?.requestTask = nil
                    self?.requestID = nil
                }
            }
            guard let self else { return }
            await self.beforeSchoolRequest()
            guard !Task.isCancelled, self.accountGeneration == generation else { return }
            _ = await self.syncDDL()
        }
        requestID = id
        requestTask = task
        await task.value
    }

    public var needsAutomaticDDLSync: Bool {
        !repository.isLoading && isCacheWritable && cache.ddlUpdatedAt == nil
    }

    /// 初次登录尚未同步 DDL 时，在可见页面自动尝试同步一次。
    public func syncInitialDDLIfNeeded() async {
        guard !Task.isCancelled else { return }
        if let task = initialSyncTask {
            await task.value
            return
        }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.initialSyncID == id {
                    self?.initialSyncTask = nil
                    self?.initialSyncID = nil
                }
            }
            await self?.runInitialDDLSyncIfNeeded()
        }
        initialSyncID = id
        initialSyncTask = task
        await task.value
    }

    private func runInitialDDLSyncIfNeeded() async {
        await loadIfNeeded()
        let token = (accountGeneration, repository.recoveryGeneration)
        guard needsAutomaticDDLSync, !isSyncingDDL, schoolSMSCodeRequest == nil,
            attemptedAutomaticDDLSyncToken?.0 != token.0
                || attemptedAutomaticDDLSyncToken?.1 != token.1
        else { return }
        attemptedAutomaticDDLSyncToken = token
        let generation = accountGeneration
        await beforeSchoolRequest()
        guard !Task.isCancelled, accountGeneration == generation, needsAutomaticDDLSync else {
            return
        }
        _ = await syncDDL(showSuccessNotice: false, showErrorNotice: true)
    }

    func reset() {
        initialSyncTask?.cancel()
        initialSyncTask = nil
        initialSyncID = nil
        requestTask?.cancel()
        requestTask = nil
        requestID = nil
        syncTask?.cancel()
        syncTask = nil
        syncID = nil
        lexueURLTask?.cancel()
        lexueURLTask = nil
        lexueURLID = nil
        isSyncingDDL = false
        notice = nil
        attemptedAutomaticDDLSyncToken = nil
        didSubmitSMSCodeInCurrentSync = false
        cancelSchoolSMSWait()
    }

    public func suspendDDLSyncForAuth() {
        guard schoolSMSCodeRequest == nil else { return }
        guard initialSyncTask != nil || isSyncingDDL else { return }
        initialSyncTask?.cancel()
        initialSyncTask = nil
        initialSyncID = nil
        syncTask?.cancel()
        syncTask = nil
        syncID = nil
        isSyncingDDL = false
        if needsAutomaticDDLSync {
            attemptedAutomaticDDLSyncToken = nil
        }
    }

    public func loadIfNeeded() async { await repository.loadIfNeeded() }

    func isCancellation(_ error: Error) -> Bool { TaskCancellation.matches(error) }

    func submitSchoolSMSCode(_ code: String) {
        let normalized = code.filter(\.isNumber)
        guard (4...8).contains(normalized.count) else { return }
        didSubmitSMSCodeInCurrentSync = true
        let continuation = schoolSMSContinuation
        schoolSMSContinuation = nil
        schoolSMSWaitID = nil
        schoolSMSCodeRequest = nil
        continuation?.resume(returning: normalized)
    }

    func dismissSchoolSMSCode() {
        cancelSchoolSMSWait()
    }

    func makeSchoolSMSCodeHandler(for generation: Int? = nil) -> SchoolSMSCodeHandler {
        { @MainActor [weak self] request in
            guard let self else { throw CancellationError() }
            return try await self.awaitSchoolSMSCode(request, generation: generation)
        }
    }

    private func awaitSchoolSMSCode(
        _ request: SchoolSMSCodeRequest,
        generation: Int?
    ) async throws -> String {
        try Task.checkCancellation()
        if let generation, accountGeneration != generation {
            throw CancellationError()
        }
        guard schoolSMSContinuation == nil else { throw CancellationError() }
        let waitID = UUID()
        schoolSMSWaitID = waitID
        schoolSMSCodeRequest = request
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    self.schoolSMSWaitID = nil
                    self.schoolSMSCodeRequest = nil
                    continuation.resume(throwing: CancellationError())
                } else {
                    self.schoolSMSContinuation = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelSchoolSMSWait(matching: waitID)
            }
        }
    }

    func cancelSchoolSMSWait(matching waitID: UUID? = nil) {
        guard waitID == nil || schoolSMSWaitID == waitID else { return }
        let continuation = schoolSMSContinuation
        schoolSMSWaitID = nil
        schoolSMSContinuation = nil
        schoolSMSCodeRequest = nil
        continuation?.resume(throwing: CancellationError())
    }

    /// DDL 临近截止时的变色天数。
    public var beforeDay: Int { min(max(cache.ddlBeforeDay, 0), 30) }
    /// DDL 列表默认向后保留的天数。
    public var afterDay: Int { min(max(cache.ddlAfterDay, 0), 30) }

    /// 经过时间窗口裁剪后的 DDL 列表。
    func visibleDDLEvents(at now: Date = .now) -> [DDLEventRecord] {
        let threshold = now.addingTimeInterval(TimeInterval(-afterDay * 24 * 3600))
        return cache.ddlEvents
            .filter { $0.dueAt >= threshold }
            .sorted { lhs, rhs in
                if lhs.done != rhs.done {
                    return !lhs.done
                }
                if lhs.dueAt < now, rhs.dueAt < now {
                    return lhs.dueAt > rhs.dueAt
                }
                return lhs.dueAt < rhs.dueAt
            }
    }

    var ddlEmptyStateMessage: String {
        cache.ddlEvents.isEmpty
            ? "刷新课程中心作业，也可手动添加日程。"
            : "\(cache.ddlEvents.count) 条日程已超出显示范围。当前滞留天数为 \(afterDay) 天，可在 DDL 设置调整。"
    }

    /// 同步学校 DDL，并保留手动项目和完成状态。
    @discardableResult
    public func syncDDL(showSuccessNotice: Bool = true, showErrorNotice: Bool = true) async -> Bool
    {
        guard !Task.isCancelled, !isSyncingDDL, syncTask == nil else { return false }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.syncID == id {
                    self?.syncTask = nil
                    self?.syncID = nil
                }
            }
            guard let self else { return false }
            return await self.performSyncDDL(
                showSuccessNotice: showSuccessNotice, showErrorNotice: showErrorNotice)
        }
        syncID = id
        syncTask = task
        return await task.value
    }

    private func performSyncDDL(
        showSuccessNotice: Bool, showErrorNotice: Bool
    ) async -> Bool {
        guard !isSyncingDDL else { return false }
        let generation = accountGeneration
        notice = nil
        didSubmitSMSCodeInCurrentSync = false
        isSyncingDDL = true
        defer {
            if accountGeneration == generation {
                isSyncingDDL = false
                didSubmitSMSCodeInCurrentSync = false
            }
        }

        do {
            try repository.requireWritable()
            try Task.checkCancellation()
            let previousEvents = cache.ddlEvents
            var deliveredGroups: Set<String> = []
            let payload = try await service.syncDDLEvents(
                existingEvents: cache.ddlEvents, storedURL: cache.lexueCalendarURL,
                schoolSMSCodeHandler: makeSchoolSMSCodeHandler(for: generation),
                onSource: { [self] update in
                    try await applySyncPayload(update, generation: generation)
                    if didSubmitSMSCodeInCurrentSync {
                        didSubmitSMSCodeInCurrentSync = false
                        completedVerificationCount &+= 1
                    }
                    deliveredGroups.formUnion(update.syncedGroups)
                })
            try Task.checkCancellation()
            guard accountGeneration == generation else { return false }
            if didSubmitSMSCodeInCurrentSync {
                didSubmitSMSCodeInCurrentSync = false
                completedVerificationCount &+= 1
            }
            if deliveredGroups.isEmpty {
                try await applySyncPayload(payload, generation: generation)
            }
            if !payload.warnings.isEmpty {
                notice = .informational(
                    title: "DDL 部分更新",
                    message: (["已同步 \(payload.events.count) 条学校日程。"] + payload.warnings).joined(
                        separator: "\n")
                )
            } else if showSuccessNotice {
                func schoolContent(_ events: [DDLEventRecord]) -> Set<DDLEventRecord> {
                    Set(
                        events.filter {
                            $0.isSchoolSynced && payload.syncedGroups.contains($0.group)
                        }.map {
                            var event = $0
                            event.done = false
                            return event
                        })
                }
                if !payload.syncedGroups.isEmpty,
                    schoolContent(previousEvents) == schoolContent(cache.ddlEvents)
                {
                    notice = .informational(title: "DDL 已是最新", message: "本次获取结果与学校原始日程完全一致。")
                }
            }
            return payload.warnings.isEmpty
        } catch is DDLPersistenceFailure {
            return false
        } catch ScheduleServiceError.schoolSecondFactorRequired {
            guard accountGeneration == generation else { return false }
            presentDDLVerification()
            return false
        } catch let error as ScheduleServiceError {
            guard accountGeneration == generation else { return false }
            switch error {
            case .schoolSMSCodeInvalid:
                notice = ScheduleNotice.userInput(
                    title: "验证码错误", message: error.localizedDescription)
            case .schoolSMSUnavailable:
                notice = ScheduleNotice(title: "短信验证失败", error: error)
            default:
                if showErrorNotice {
                    notice = schoolFailureNotice(
                        title: "DDL 同步失败",
                        message: error.localizedDescription,
                        networkFailure: Self.isSchoolTransportError(error), underlyingError: error
                    )
                }
            }
            return false
        } catch {
            guard accountGeneration == generation else { return false }
            if isCancellation(error) { return false }
            if showErrorNotice {
                notice = schoolFailureNotice(
                    title: "DDL 同步失败",
                    message: error.localizedDescription,
                    networkFailure: Self.isSchoolTransportError(error), underlyingError: error
                )
            }
            return false
        }
    }

    /// DDL 页面展示的最近一次成功同步时间。
    var ddlLastUpdatedText: String {
        guard let updatedAt = cache.ddlUpdatedAt else { return "更新时间：暂无记录" }
        return "更新时间：\(updatedAt.formatted(.dateTime.month().day().hour().minute()))"
    }

    /// 强制重新抓取乐学日历订阅地址。
    ///
    /// 主要用在订阅链接失效或用户主动要求重置时。
    public func refreshLexueCalendarURL(showSuccessNotice: Bool = true) async {
        guard !Task.isCancelled, !isSyncingDDL, lexueURLTask == nil else { return }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.lexueURLID == id {
                    self?.lexueURLTask = nil
                    self?.lexueURLID = nil
                }
            }
            await self?.performRefreshLexueCalendarURL(showSuccessNotice: showSuccessNotice)
        }
        lexueURLID = id
        lexueURLTask = task
        await task.value
    }

    private func performRefreshLexueCalendarURL(showSuccessNotice: Bool) async {
        guard !isSyncingDDL else { return }
        let generation = accountGeneration
        notice = nil
        isSyncingDDL = true
        defer {
            if accountGeneration == generation {
                isSyncingDDL = false
            }
        }

        do {
            try repository.requireWritable()
            try Task.checkCancellation()
            let url = try await service.refreshLexueCalendarURL(
                schoolSMSCodeHandler: makeSchoolSMSCodeHandler(for: generation)
            )
            try Task.checkCancellation()
            guard accountGeneration == generation else { return }
            cache.lexueCalendarURL = url
            guard await persistAndWait(), accountGeneration == generation else { return }
            if showSuccessNotice {
                notice = ScheduleNotice.informational(title: "订阅链接更新成功", message: "已重新获取乐学订阅链接。")
            }
        } catch ScheduleServiceError.schoolSecondFactorRequired {
            guard accountGeneration == generation else { return }
            presentDDLVerification()
        } catch let error as ScheduleServiceError {
            guard accountGeneration == generation else { return }
            switch error {
            case .schoolSMSCodeInvalid:
                notice = ScheduleNotice.userInput(
                    title: "验证码错误", message: error.localizedDescription)
            case .schoolSMSUnavailable:
                notice = ScheduleNotice(title: "短信验证失败", error: error)
            default:
                notice = schoolFailureNotice(
                    title: "订阅链接获取失败",
                    message: error.localizedDescription,
                    networkFailure: Self.isSchoolTransportError(error), underlyingError: error
                )
            }
        } catch {
            guard accountGeneration == generation else { return }
            if isCancellation(error) { return }
            notice = schoolFailureNotice(
                title: "订阅链接获取失败",
                message: error.localizedDescription,
                networkFailure: Self.isSchoolTransportError(error), underlyingError: error
            )
        }
    }

    /// 切换某条 DDL 的完成状态。
    ///
    /// `done` 记录 App 内的完成状态。
    func toggleDDLDone(_ event: DDLEventRecord) {
        var updatedState = cache
        guard updatedState.ddlEvents.contains(where: { $0.id == event.id }) else { return }
        updatedState.ddlEvents = ScheduleDDLEditor.togglingDone(
            id: event.id, in: updatedState.ddlEvents)
        if let updated = updatedState.ddlEvents.first(where: { $0.id == event.id }),
            updated.isSchoolSynced
        {
            updatedState.lexueDDLCompletionByID[updated.id] = updated.done
        }
        cache = updatedState
        persist()
    }

    /// 把已有 DDL 记录转成编辑草稿。
    func ddlDraft(for event: DDLEventRecord?) -> DDLDraft {
        ScheduleDDLEditor.draft(for: event)
    }

    /// 新增一条本地 DDL。
    ///
    /// 手动 DDL 与乐学同步项通过 `group` 字段区分来源。
    func addDDL(_ draft: DDLDraft) throws {
        try repository.requireWritable()
        cache.ddlEvents = try ScheduleDDLEditor.adding(draft, to: cache.ddlEvents)
        persist()
    }

    /// 更新一条已有的本地 DDL。
    func updateDDL(id: String, draft: DDLDraft) throws {
        try repository.requireWritable()
        cache.ddlEvents = try ScheduleDDLEditor.updating(id: id, with: draft, in: cache.ddlEvents)
        persist()
    }

    /// 删除指定 DDL。
    func deleteDDL(id: String) throws {
        try repository.requireWritable()
        cache.ddlEvents = ScheduleDDLEditor.deleting(id: id, from: cache.ddlEvents)
        persist()
    }

    /// 修改 DDL 提前提醒窗口。
    @discardableResult
    public func setDDLBeforeDay(_ value: Int) -> Bool {
        guard isCacheWritable else { return false }
        cache.ddlBeforeDay = min(max(value, 0), 30)
        persist()
        return true
    }

    /// 修改 DDL 过期后仍保留显示的窗口。
    @discardableResult
    public func setDDLAfterDay(_ value: Int) -> Bool {
        guard isCacheWritable else { return false }
        cache.ddlAfterDay = min(max(value, 0), 30)
        persist()
        return true
    }

    /// DDL 到期时间文案。
    func ddlDueText(for event: DDLEventRecord) -> String {
        ScheduleDateCodec.formatRelativeDateTime(event.dueAt)
    }

    /// DDL 剩余/超时文案。
    func ddlRemainingText(for event: DDLEventRecord, now: Date = .now) -> String {
        let interval = event.dueAt.timeIntervalSince(now)
        guard let absolute = Int(exactly: abs((interval / 60).rounded(.towardZero))) else {
            return "截止时间超出显示范围"
        }
        let day = absolute / 1440
        let hour = (absolute % 1440) / 60
        let minute = absolute % 60

        let body: String
        if day > 0 {
            body = "\(day)天 \(hour)小时 \(minute)分钟"
        } else if hour > 0 {
            body = "\(hour)小时 \(minute)分钟"
        } else {
            body = "\(minute)分钟"
        }

        return interval <= 0 ? "已过 \(body)" : "剩余 \(body)"
    }

    /// DDL 颜色含义。
    ///
    /// 返回颜色名称，由 View 映射为具体颜色。
    func ddlTint(for event: DDLEventRecord, now: Date = .now) -> String {
        if event.done {
            return "gray"
        }

        let interval = event.dueAt.timeIntervalSince(now)
        if interval <= 0 {
            return "red"
        }

        if interval <= Double(beforeDay * 24 * 3600) {
            return "orange"
        }

        return "green"
    }

    private func applySyncPayload(_ payload: DDLSyncPayload, generation: Int) async throws {
        try Task.checkCancellation()
        guard accountGeneration == generation else { throw CancellationError() }
        try repository.requireWritable()
        var updatedState = cache
        if payload.syncedGroups.contains("lexue") { updatedState.lexueCalendarURL = payload.url }
        for event in updatedState.ddlEvents
        where event.isSchoolSynced
            && (event.done || updatedState.lexueDDLCompletionByID[event.id] != nil)
        {
            updatedState.lexueDDLCompletionByID[event.id] = event.done
        }
        let syncedEvents = payload.events.map { event in
            var event = event
            event.done = updatedState.lexueDDLCompletionByID[event.id] ?? event.done
            if event.done { updatedState.lexueDDLCompletionByID[event.id] = true }
            return event
        }
        updatedState.ddlEvents = ScheduleDDLEditor.mergingSyncedEvents(
            syncedEvents,
            into: updatedState.ddlEvents,
            syncedGroups: payload.syncedGroups
        )
        updatedState.reconcileCompleted(
            currentIDs: Set(payload.events.map(\.id)),
            syncedGroups: payload.syncedGroups, now: Date())
        updatedState.ddlUpdatedAt = Date()
        cache = updatedState
        guard await persistAndWait(), accountGeneration == generation else {
            try Task.checkCancellation()
            guard accountGeneration == generation else { throw CancellationError() }
            throw DDLPersistenceFailure()
        }
    }

    private func presentDDLVerification() {
        notice = ScheduleNotice.userInput(
            title: "需要短信验证",
            message: ScheduleServiceError.schoolSecondFactorRequired.localizedDescription
        )
    }

}

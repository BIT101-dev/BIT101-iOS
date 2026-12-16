import Combine
import Foundation
import Observation
import ScheduleDomain
import StorageCore
import TransportCore

/// 日程子功能共享的账号数据源。页面状态由各子功能拥有。
@MainActor
@Observable public final class ScheduleRepository {
    /// 各分区令牌仅在对应投影变化时递增，页面按所读分区精确刷新。
    @ObservationIgnored private var cache = ScheduleCache() {
        didSet {
            revision &+= 1
            noteSectionChanges(from: oldValue)
        }
    }
    private(set) var courseToken = 0
    private(set) var ddlToken = 0
    private(set) var classroomToken = 0
    private(set) var isWritable = false
    private(set) var isLoading = true
    private(set) var requiresRecoveryConfirmation = false
    private(set) var hasReadFailure = false
    private(set) var canRebuildCache = false
    private(set) var isConfirmingRecovery = false
    var notice: ScheduleNotice? {
        didSet { if let notice { onNotice?(notice) } }
    }
    /// 最新提示同步给所属日程页面。
    @ObservationIgnored var onNotice: ((ScheduleNotice) -> Void)?
    private(set) var hasPersistenceConflict = false
    private(set) var isResolvingPersistenceConflict = false
    @ObservationIgnored private var loadedCache: ScheduleCache?
    @ObservationIgnored private var loadedRevision = 0
    private(set) var accountGeneration = 0
    private(set) var recoveryGeneration = 0
    @ObservationIgnored private(set) var revision = 0
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var hasLoaded = false
    @ObservationIgnored private var ownerSession: AppStorageSession
    var accountSession: AppStorageSession { ownerSession }
    @ObservationIgnored private var observer: AnyCancellable?
    @ObservationIgnored private var persistenceTask: Task<Bool, Never>?
    private final class PendingPersistence {
        var snapshot: ScheduleCache
        var revision: Int
        let source: ScheduleCacheSaveSource
        init(snapshot: ScheduleCache, revision: Int, source: ScheduleCacheSaveSource) {
            self.snapshot = snapshot
            self.revision = revision
            self.source = source
        }
    }
    @ObservationIgnored private var pendingPersistence: PendingPersistence?
    @ObservationIgnored private var persistenceGeneration = 0
    @ObservationIgnored private var reloadAfterPersistence = false
    private let session: () -> AppStorageSession
    private let load: (AppStorageSession) async -> ScheduleCacheLoadResult
    private let save:
        (ScheduleCache, ScheduleCacheSaveSource, AppStorageSession) async throws -> Void

    public init(
        session: @escaping () -> AppStorageSession,
        load: @escaping (AppStorageSession) async -> ScheduleCacheLoadResult,
        save:
            @escaping (ScheduleCache, ScheduleCacheSaveSource, AppStorageSession) async throws ->
            Void,
        changes: AnyPublisher<AppStorageSession, Never> = Empty().eraseToAnyPublisher()
    ) {
        self.session = session
        self.ownerSession = session()
        self.load = load
        self.save = save
        observer = changes.sink { [weak self] account in
            guard let self, account == self.ownerSession else { return }
            let generation = self.accountGeneration
            Task { @MainActor [weak self] in
                guard let self, self.accountGeneration == generation, self.ownerSession == account
                else { return }
                await self.reload()
            }
        }
    }

    func resetForCurrentAccount() {
        persistenceTask?.cancel()
        persistenceTask = nil
        pendingPersistence = nil
        persistenceGeneration &+= 1
        reloadAfterPersistence = false
        hasPersistenceConflict = false
        isResolvingPersistenceConflict = false
        loadedCache = nil
        ownerSession = session()
        accountGeneration &+= 1
        recoveryGeneration &+= 1
        loadGeneration &+= 1
        hasLoaded = false
        requiresRecoveryConfirmation = false
        hasReadFailure = false
        canRebuildCache = false
        isConfirmingRecovery = false
        isWritable = false
        isLoading = true
        cache = ScheduleCache()
        notice = nil
    }

    func loadIfNeeded() async {
        guard !hasLoaded else { return }
        await reload()
    }

    @discardableResult
    func reload() async -> Bool {
        guard persistenceTask == nil else {
            reloadAfterPersistence = true
            return false
        }
        let account = session()
        guard !Task.isCancelled, account == ownerSession else { return false }
        let generation = accountGeneration
        let localRevision = revision
        loadGeneration &+= 1
        let request = loadGeneration
        if !hasLoaded { isLoading = true }
        defer {
            if generation == accountGeneration, account == ownerSession, request == loadGeneration {
                isLoading = false
            }
        }
        let result = await load(account)
        guard !Task.isCancelled, generation == accountGeneration, account == session(),
            request == loadGeneration, localRevision == revision
        else { return false }
        switch result {
        case .loaded(let value), .recovered(let value):
            _ = await reconcile(with: value)
            guard !Task.isCancelled, generation == accountGeneration, account == session(),
                request == loadGeneration
            else { return false }
            requiresRecoveryConfirmation = result.isRecovered
            hasReadFailure = false
            canRebuildCache = false
            isWritable = !result.isRecovered
        case .missing:
            _ = await reconcile(with: ScheduleCache())
            guard !Task.isCancelled, generation == accountGeneration, account == session(),
                request == loadGeneration
            else { return false }
            isWritable = true
            requiresRecoveryConfirmation = false
            hasReadFailure = false
            canRebuildCache = false
        case .damaged:
            isWritable = false
            hasReadFailure = true
            requiresRecoveryConfirmation = false
            canRebuildCache = true
        case .unreadable:
            hasReadFailure = true
            canRebuildCache = false
        }
        hasLoaded = true
        return true
    }

    func persist(source: ScheduleCacheSaveSource = .local) {
        _ = enqueuePersistence(source: source)
    }

    var acceptsEdits: Bool { isWritable && !hasPersistenceConflict && ownerSession == session() }

    func requireWritable() throws {
        guard acceptsEdits else {
            throw NSError(
                domain: "ScheduleRepository", code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        hasPersistenceConflict
                        ? "请先选择需要保留的日程版本，再继续编辑。"
                        : (requiresRecoveryConfirmation
                            ? "请先核对并确认日程恢复结果。" : (isLoading ? "正在读取日程，请稍后重试。" : "请重试读取日程后继续编辑。"))
                ])
        }
    }

    func confirmRecovery() async {
        guard requiresRecoveryConfirmation, !isConfirmingRecovery, persistenceTask == nil else {
            return
        }
        let generation = accountGeneration
        isConfirmingRecovery = true
        loadGeneration &+= 1
        defer { if generation == accountGeneration { isConfirmingRecovery = false } }
        if await persistAndWait(source: .recovery), generation == accountGeneration {
            recoveryGeneration &+= 1
        }
    }

    func rebuildCache(expectedGeneration: Int) async {
        guard expectedGeneration == accountGeneration, canRebuildCache, hasReadFailure,
            !isConfirmingRecovery, persistenceTask == nil
        else { return }
        let generation = accountGeneration
        isConfirmingRecovery = true
        loadGeneration &+= 1
        defer { if generation == accountGeneration { isConfirmingRecovery = false } }
        if await persistAndWait(source: .rebuild), generation == accountGeneration {
            recoveryGeneration &+= 1
        }
    }

    @discardableResult
    func persistAndWait(source: ScheduleCacheSaveSource = .local) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard let task = enqueuePersistence(source: source) else { return false }
        let saved = await task.value
        return saved && !Task.isCancelled
    }

    private func enqueuePersistence(source: ScheduleCacheSaveSource) -> Task<Bool, Never>? {
        let confirmsRecovery =
            ((source == .recovery && requiresRecoveryConfirmation && !hasReadFailure)
                || (source == .rebuild && canRebuildCache && hasReadFailure))
            && !hasPersistenceConflict && ownerSession == session()
        guard acceptsEdits || confirmsRecovery else { return nil }
        if let pendingPersistence, pendingPersistence.source == source,
            source == .local || source == .localWithoutCloudPush
        {
            pendingPersistence.snapshot = cache
            pendingPersistence.revision = revision
            return persistenceTask
        }
        let account = ownerSession
        let generation = accountGeneration
        let pending = PendingPersistence(snapshot: cache, revision: revision, source: source)
        pendingPersistence = pending
        let previous = persistenceTask
        persistenceGeneration &+= 1
        let operation = persistenceGeneration
        let task = Task { @MainActor [weak self, save] in
            _ = await previous?.value
            guard let self, !Task.isCancelled,
                self.accountGeneration == generation, account == self.session()
            else { return false }
            if self.pendingPersistence === pending { self.pendingPersistence = nil }
            let snapshot = pending.snapshot
            let localRevision = pending.revision
            defer {
                if self.persistenceGeneration == operation { self.persistenceTask = nil }
            }
            do {
                try await save(snapshot, source, account)
                guard self.accountGeneration == generation, account == self.session() else {
                    return false
                }
                self.loadedCache = snapshot
                self.loadedRevision = localRevision
                self.notice = nil
                self.hasReadFailure = false
                self.canRebuildCache = false
                if confirmsRecovery {
                    self.requiresRecoveryConfirmation = false
                    self.hasReadFailure = false
                    self.canRebuildCache = false
                    self.isWritable = true
                }
                if self.persistenceGeneration == operation, self.reloadAfterPersistence {
                    self.reloadAfterPersistence = false
                    self.persistenceTask = nil
                    await self.reload()
                }
                guard self.accountGeneration == generation, account == self.session() else {
                    return false
                }
                return true
            } catch {
                if TaskCancellation.matches(error) { return false }
                guard self.accountGeneration == generation, account == self.session(),
                    !Task.isCancelled
                else { return false }
                if let resolved = await self.attemptConflictResolution(
                    snapshot: snapshot,
                    source: source,
                    account: account,
                    generation: generation,
                    operation: operation
                ) {
                    return resolved
                }
                self.notice = ScheduleNotice(title: "日程保存失败", error: error)
                return false
            }
        }
        persistenceTask = task
        return task
    }

    private func attemptConflictResolution(
        snapshot: ScheduleCache,
        source: ScheduleCacheSaveSource,
        account: AppStorageSession,
        generation: Int,
        operation: Int
    ) async -> Bool? {
        guard persistenceGeneration == operation,
            source == .local || source == .localWithoutCloudPush,
            case .loaded(let remote) = await load(account)
        else { return nil }
        guard accountGeneration == generation, account == session(),
            persistenceGeneration == operation, !Task.isCancelled
        else { return false }
        reloadAfterPersistence = false
        guard
            remote.cloudSyncAnchorAt != snapshot.cloudSyncAnchorAt
                || remote.cloudSyncAnchorRecordTag != snapshot.cloudSyncAnchorRecordTag
                || remote.syncData.cloudSyncAnchorUserState
                    != snapshot.syncData.cloudSyncAnchorUserState
        else { return nil }
        guard await reconcile(with: remote) else { return false }
        let rebased = cache
        let rebasedRevision = revision
        do {
            try await save(rebased, source, account)
            guard accountGeneration == generation, account == session()
            else { return false }
            loadedCache = rebased
            loadedRevision = rebasedRevision
            notice = nil
            if persistenceGeneration == operation, reloadAfterPersistence {
                reloadAfterPersistence = false
                persistenceTask = nil
                await reload()
            }
            return true
        } catch {
            if TaskCancellation.matches(error) { return false }
            guard accountGeneration == generation, account == session()
            else { return false }
            notice = ScheduleNotice(title: "日程保存失败", error: error)
            return false
        }
    }

    /// 合并时沿用本机学校数据，同步版本提供用户状态及持久化参照。
    private func reconcile(
        with remote: ScheduleCache, resolution: ScheduleCacheConflictResolution? = nil
    ) async -> Bool {
        let account = ownerSession
        let generation = accountGeneration
        let request = loadGeneration
        do {
            while let loadedCache, revision != loadedRevision || hasPersistenceConflict {
                let localRevision = revision
                let merged = try await Self.merge(
                    local: cache, loaded: loadedCache, remote: remote, resolution: resolution)
                guard !Task.isCancelled, account == session(), generation == accountGeneration,
                    request == loadGeneration
                else { return false }
                guard localRevision == revision else { continue }
                guard let merged else {
                    hasPersistenceConflict = true
                    return false
                }
                loadedRevision = revision
                cache = merged
                self.loadedCache = remote
                hasPersistenceConflict = false
                notice = nil
                return true
            }
            cache = remote
            loadedRevision = revision
            loadedCache = remote
            hasPersistenceConflict = false
            notice = nil
            return true
        } catch {
            guard !TaskCancellation.matches(error), account == session(),
                generation == accountGeneration
            else { return false }
            notice = ScheduleNotice(title: "日程合并失败", error: error)
            return false
        }
    }

    @concurrent
    private static func merge(
        local: ScheduleCache, loaded: ScheduleCache, remote: ScheduleCache,
        resolution: ScheduleCacheConflictResolution?
    ) async throws -> ScheduleCache? {
        try Task.checkCancellation()
        let anchor = try ScheduleCloudStateMerge.anchor(for: loaded)
        guard
            let state = try ScheduleCloudStateMerge.merge(
                local: .init(cache: local),
                remote: .init(cache: remote), anchor: anchor, resolution: resolution)
        else { return nil }
        var merged = local
        state.apply(to: &merged)
        if !merged.isValidForPersistence {
            guard let resolution else { return nil }
            merged = resolution == .useCloud ? local.applyingCloudSyncState(from: remote) : local
            guard merged.isValidForPersistence else { return nil }
        }
        merged.cloudSyncAnchorAt = remote.cloudSyncAnchorAt
        merged.cloudSyncAnchorRecordTag = remote.cloudSyncAnchorRecordTag
        merged.syncData.cloudSyncAnchorUserState = remote.syncData.cloudSyncAnchorUserState
        let userStateChanged = try !ScheduleCloudSyncState.matches(merged, remote)
        merged.hasUnpushedCloudChanges =
            remote.hasUnpushedCloudChanges || (merged.iCloudSyncEnabled && userStateChanged)
        merged.updatedAt = max(merged.updatedAt, remote.updatedAt)
        try Task.checkCancellation()
        return merged
    }

    func resolveStorageConflict(_ resolution: ScheduleCacheConflictResolution) async {
        guard hasPersistenceConflict, !isResolvingPersistenceConflict, persistenceTask == nil else {
            return
        }
        let account = ownerSession
        let generation = accountGeneration
        isResolvingPersistenceConflict = true
        defer { if generation == accountGeneration { isResolvingPersistenceConflict = false } }
        let result = await load(account)
        guard generation == accountGeneration, account == session(), hasPersistenceConflict else {
            return
        }
        guard let remote = result.cacheIfReadable else {
            notice = .informational(title: "日程版本读取失败", message: "本机编辑已保留，请恢复缓存后重新选择版本。")
            return
        }
        guard await reconcile(with: remote, resolution: resolution) else { return }
        _ = await persistAndWait()
    }

    var persistenceSnapshot: ScheduleCache { cache }

    private func noteSectionChanges(from old: ScheduleCache) {
        let courseDataChanged = cache.courseData != old.courseData
        if courseDataChanged
            || cache.classroomData.cachedClassroomBuildingsByCampusCode
                != old.classroomData.cachedClassroomBuildingsByCampusCode
            || cache.presentation != old.presentation
            || cache.iCloudSyncEnabled != old.iCloudSyncEnabled
        {
            courseToken &+= 1
        }
        if cache.ddlData != old.ddlData { ddlToken &+= 1 }
        if cache.classroomData != old.classroomData
            || (courseDataChanged
                && (cache.courseData.firstDayString != old.courseData.firstDayString
                    || cache.courseData.timeTable != old.courseData.timeTable
                    || cache.courseData.courses != old.courseData.courses))
        {
            classroomToken &+= 1
        }
    }
}

/// 子功能使用统一账号数据源，分别管理请求、选择与提示状态。
@MainActor
protocol ScheduleStateConsumer: AnyObject {
    var repository: ScheduleRepository { get }
    var virtualNetworkLikely: @MainActor () -> Bool { get }
}

extension ScheduleStateConsumer {
    var accountGeneration: Int { repository.accountGeneration }
    var isLoadingCache: Bool { repository.isLoading }
    var isCacheWritable: Bool { repository.acceptsEdits }

    func persist(source: ScheduleCacheSaveSource = .local) {
        repository.persist(source: source)
    }

    func persistAndWait(source: ScheduleCacheSaveSource = .local) async -> Bool {
        await repository.persistAndWait(source: source)
    }
}

/// 课程状态整体传递，教学楼目录作为只读编辑上下文提供。
@dynamicMemberLookup
nonisolated struct ScheduleCourseState: Equatable {
    var data: ScheduleCourseData
    let cachedClassroomBuildingsByCampusCode: [String: [BuildingRecord]]

    init(cache: ScheduleCache) {
        data = cache.courseData
        cachedClassroomBuildingsByCampusCode =
            cache.classroomData.cachedClassroomBuildingsByCampusCode
    }

    subscript<Value>(dynamicMember keyPath: KeyPath<ScheduleCourseData, Value>) -> Value {
        data[keyPath: keyPath]
    }
    subscript<Value>(dynamicMember keyPath: WritableKeyPath<ScheduleCourseData, Value>) -> Value {
        get { data[keyPath: keyPath] }
        set { data[keyPath: keyPath] = newValue }
    }
}

typealias ScheduleDDLState = ScheduleDDLData

/// 空教室状态整体传递，课程快照作为只读查询上下文提供。
@dynamicMemberLookup
nonisolated struct ScheduleClassroomState: Equatable {
    var data: ScheduleClassroomData
    private let courseData: ScheduleCourseData

    var courses: [CourseRecord] { courseData.courses }
    var firstDay: Date? { courseData.firstDay }
    var timeTable: [TimeSlot] { courseData.timeTable }

    init(cache: ScheduleCache) {
        data = cache.classroomData
        courseData = cache.courseData
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.data == rhs.data
            && lhs.courseData.firstDayString == rhs.courseData.firstDayString
            && lhs.courseData.timeTable == rhs.courseData.timeTable
            && lhs.courseData.courses == rhs.courseData.courses
    }

    subscript<Value>(dynamicMember keyPath: KeyPath<ScheduleClassroomData, Value>) -> Value {
        data[keyPath: keyPath]
    }
    subscript<Value>(dynamicMember keyPath: WritableKeyPath<ScheduleClassroomData, Value>) -> Value
    {
        get { data[keyPath: keyPath] }
        set { data[keyPath: keyPath] = newValue }
    }
}

/// 云同步开关可由用户操作更新，云端参照状态由持久化适配维护。
nonisolated struct ScheduleSyncState: Equatable {
    var iCloudSyncEnabled: Bool
    let cloudSyncAnchorAt: Date
    let cloudSyncAnchorRecordTag: String
    let hasUnpushedCloudChanges: Bool

    init(cache: ScheduleCache) {
        iCloudSyncEnabled = cache.iCloudSyncEnabled
        cloudSyncAnchorAt = cache.cloudSyncAnchorAt
        cloudSyncAnchorRecordTag = cache.cloudSyncAnchorRecordTag
        hasUnpushedCloudChanges = cache.hasUnpushedCloudChanges
    }
}

extension ScheduleRepository {
    var presentationPreferences: SchedulePresentationPreferences {
        get {
            _ = courseToken
            return cache.presentation
        }
        set { if acceptsEdits { cache.presentation = newValue } }
    }

    var syncState: ScheduleSyncState {
        get {
            _ = courseToken
            return ScheduleSyncState(cache: cache)
        }
        set { if acceptsEdits { cache.syncData.iCloudSyncEnabled = newValue.iCloudSyncEnabled } }
    }

    var courseState: ScheduleCourseState {
        get {
            _ = courseToken
            return ScheduleCourseState(cache: cache)
        }
        set { if acceptsEdits { cache.courseData = newValue.data } }
    }

    var ddlState: ScheduleDDLState {
        get {
            _ = ddlToken
            return cache.ddlData
        }
        set { if acceptsEdits { cache.ddlData = newValue } }
    }

    var classroomState: ScheduleClassroomState {
        get {
            _ = classroomToken
            return ScheduleClassroomState(cache: cache)
        }
        set { if hasLoaded && ownerSession == session() { cache.classroomData = newValue.data } }
    }

    func resolveCurrentTerm(_ term: String) {
        guard acceptsEdits, cache.currentTerm.isEmpty else { return }
        cache.currentTerm = term
    }

    /// 本地日历跳转沿所属账号的完整快照切换展示，存储恢复期间保留内存浏览能力。
    func selectCachedCourseTerm(_ term: String) {
        guard hasLoaded, ownerSession == session(), cache.currentTerm != term,
            cache.courseData.schedulesByTerm[term] != nil
        else { return }
        cache.currentTerm = term
        if acceptsEdits { persist(source: .localWithoutCloudPush) }
    }

    func updateCourses(previousCourses: [CourseRecord], currentCourses: [CourseRecord]) {
        guard acceptsEdits else { return }
        ScheduleCourseEditor.updateCourseEditCache(
            in: &cache,
            previousCourses: previousCourses,
            currentCourses: currentCourses
        )
    }
}

import ClientCore
import Foundation
import Observation
import ScheduleDomain
import TransportCore

/// 周视图的自动定位范围。
///
/// 自动定位结果落在这个范围内，手动翻页沿用完整周次范围。
/// 冷启动、学期切换和同步等按今天计算周次的入口使用这个范围，
/// 首周日期异常时，自动定位仍落在限定周次内。
nonisolated enum ScheduleAutomaticWeekGuide {
    static let minimumWeek = -12
    static let maximumWeek = 20

    static func clamped(_ week: Int, extraWeeks: Int = 0) -> Int {
        min(max(week, minimumWeek), maximumWeek + max(extraWeeks, 0))
    }
}

extension Int {
    func modulo(_ count: Int) -> Int {
        guard count > 0 else { return 0 }
        let remainder = self % count
        return remainder >= 0 ? remainder : remainder + count
    }
}

@MainActor
/// 课表状态机与日程子功能组合入口。
///
/// 负责：
/// 课表同步、编辑与选择状态归此对象；DDL 和空教室各自拥有状态与服务接口。
/// 三个子功能通过 ScheduleRepository 共享当前账号的持久化数据。
@Observable public final class ScheduleViewModel: ScheduleStateConsumer {
    /// 课表页当前正在显示的课表分身。
    ///
    /// 主课表来自当前账号缓存；导入的课表作为只读分身追加到列表，供上下滑循环切换。
    struct CourseScheduleVariant: Identifiable, Equatable {
        let id: String
        let title: String
        let isPrimary: Bool
        let importedAt: Date?
        let sharedAt: Date?
        let currentTerm: String
        let firstDayString: String
        let timeTable: [TimeSlot]
        let courses: [CourseRecord]
        let exams: [ExamRecord]
        let customSchedules: [CustomScheduleRecord]

        var firstDay: Date? {
            ScheduleDateCodec.parseDate(firstDayString)
        }

        var hasCourseData: Bool {
            !courses.isEmpty || !exams.isEmpty
        }
    }

    @ObservationIgnored private var courseScheduleProjection:
        (token: Int, values: [CourseScheduleVariant])?

    /// 当前选中的一级分栏。
    public var selectedSection: ScheduleSection = .courses
    /// 是否正在同步课表/考试。
    public var isSyncingCourses: Bool { courseSyncCoordinator.isSyncingCourses }
    var selectedWeek = 1
    var requestedSystemCalendarEvent: ScheduleSystemCalendarNavigationRequest?
    private var selectedCourseScheduleID = "__primary__"
    var selectedCourseScheduleIndex: Int {
        get { courseSchedules.firstIndex { $0.id == selectedCourseScheduleID } ?? 0 }
        set {
            let variants = courseSchedules
            selectedCourseScheduleID = variants[min(max(newValue, 0), variants.count - 1)].id
        }
    }
    public internal(set) var notice: ScheduleNotice?
    public var verificationChallenge: BITLoginAuthenticationChallenge? {
        courseSyncCoordinator.verificationChallenge
    }
    public var verificationError: String? { courseSyncCoordinator.verificationError }
    public var isSubmittingVerificationCode: Bool {
        courseSyncCoordinator.isSubmittingVerificationCode
    }
    public var completedVerificationCount: Int {
        courseSyncCoordinator.completedVerificationCount
    }
    public var availableTerms: [String] { courseSyncCoordinator.availableTerms }
    public var isLoadingTerms: Bool { courseSyncCoordinator.isLoadingTerms }
    public var hasLoadedAvailableTerms: Bool { courseSyncCoordinator.hasLoadedAvailableTerms }
    public var syncingTerm: String? { courseSyncCoordinator.syncingTerm }

    public var isCacheWritable: Bool { repository.acceptsEdits }
    public var requiresRecoveryConfirmation: Bool { repository.requiresRecoveryConfirmation }
    public var hasCacheReadFailure: Bool { repository.hasReadFailure }
    public var isConfirmingRecovery: Bool { repository.isConfirmingRecovery }

    public var hasPersistenceConflict: Bool { repository.hasPersistenceConflict }
    public var isResolvingPersistenceConflict: Bool { repository.isResolvingPersistenceConflict }

    public func resolveStorageConflict(_ resolution: ScheduleCacheConflictResolution) async {
        await repository.resolveStorageConflict(resolution)
    }

    var persistenceSnapshot: ScheduleCache { repository.persistenceSnapshot }
    var presentationPreferences: SchedulePresentationPreferences {
        get { repository.presentationPreferences }
        set { repository.presentationPreferences = newValue }
    }
    var syncState: ScheduleSyncState {
        get { repository.syncState }
        set { repository.syncState = newValue }
    }
    public var courseSnapshot: ScheduleCourseSnapshot { persistenceSnapshot.courseSnapshot }
    var courseState: ScheduleCourseState {
        get { repository.courseState }
        set { repository.courseState = newValue }
    }

    let beforeSchoolRequest: @MainActor () async -> Void
    let virtualNetworkLikely: @MainActor () -> Bool
    let repository: ScheduleRepository
    public let ddl: ScheduleDDLViewModel
    public let classroom: ScheduleClassroomViewModel
    let courseSyncCoordinator: ScheduleCourseSyncCoordinator
    let platformActions: any SchedulePlatformActions
    let newCustomScheduleDraft: () -> CustomScheduleDraft
    @ObservationIgnored var attemptedAutomaticCourseSyncToken: (Int, Int)?
    @ObservationIgnored var initialCourseSyncTask: Task<Void, Never>?
    @ObservationIgnored var initialCourseSyncID: UUID?
    @ObservationIgnored private var initialLoadTask: Task<Void, Never>?
    @ObservationIgnored private var initialLoadID: UUID?
    @ObservationIgnored private var hasAccountResetLoad = false
    @ObservationIgnored private var initialLoadWaiters: [UUID: CheckedContinuation<Void, Never>] =
        [:]
    @ObservationIgnored var cloudSyncEnableTask: Task<Void, Never>?
    @ObservationIgnored var activityReminderEnableTask: Task<Void, Never>?
    private(set) var hasLoaded = false

    public init(
        service: any ScheduleCourseServicing,
        repository: ScheduleRepository,
        ddlService: any ScheduleDDLServicing,
        classroomService: any ScheduleClassroomServicing,
        platformActions: any SchedulePlatformActions,
        virtualNetworkLikely: @escaping @MainActor () -> Bool = { false },
        beforeSchoolRequest: @escaping @MainActor () async -> Void = {},
        newCustomScheduleDraft: @escaping () -> CustomScheduleDraft
    ) {
        self.repository = repository
        self.beforeSchoolRequest = beforeSchoolRequest
        self.virtualNetworkLikely = virtualNetworkLikely
        courseSyncCoordinator = ScheduleCourseSyncCoordinator(
            service: service, repository: repository, virtualNetworkLikely: virtualNetworkLikely)
        self.platformActions = platformActions
        self.newCustomScheduleDraft = newCustomScheduleDraft
        ddl = ScheduleDDLViewModel(
            service: ddlService, repository: repository, virtualNetworkLikely: virtualNetworkLikely,
            beforeSchoolRequest: beforeSchoolRequest)
        classroom = ScheduleClassroomViewModel(
            service: classroomService, repository: repository,
            virtualNetworkLikely: virtualNetworkLikely)
        let relayNotice: (ScheduleNotice) -> Void = { [weak self] in self?.notice = $0 }
        repository.onNotice = relayNotice
        ddl.onNotice = relayNotice
        classroom.onNotice = relayNotice
        courseSyncCoordinator.onNotice = relayNotice
        if let notice = repository.notice { relayNotice(notice) }
        classroom.onAuthenticationRequired = { [weak courseSyncCoordinator] challenge in
            courseSyncCoordinator?.waitForClassroomAuth(challenge)
        }
    }

    deinit {
        initialCourseSyncTask?.cancel()
        initialLoadTask?.cancel()
        cloudSyncEnableTask?.cancel()
        activityReminderEnableTask?.cancel()
    }

    public func dismissNotice() { notice = nil }

    public func resetForCurrentAccount() {
        initialCourseSyncTask?.cancel()
        initialCourseSyncTask = nil
        initialCourseSyncID = nil
        initialLoadTask?.cancel()
        initialLoadTask = nil
        initialLoadID = nil
        hasAccountResetLoad = false
        resumeInitialLoadWaiters()
        cloudSyncEnableTask?.cancel()
        cloudSyncEnableTask = nil
        activityReminderEnableTask?.cancel()
        activityReminderEnableTask = nil
        repository.resetForCurrentAccount()
        courseScheduleProjection = nil
        selectedSection = .courses
        selectedCourseScheduleID = "__primary__"
        selectedWeek = 1
        classroom.reset()
        ddl.reset()
        attemptedAutomaticCourseSyncToken = nil
        hasLoaded = false
        requestedSystemCalendarEvent = nil
        courseSyncCoordinator.reset()
        notice = nil
        hasAccountResetLoad = true
        startInitialLoadIfNeeded()
    }

    /// 构造日程模块统一使用的本地校验错误。
    ///
    /// 这类错误表示用户输入校验状态或本地配置格式校验状态为失败。
    /// 各分支共用同一组 domain / code。
    func scheduleValidationError(_ message: String) -> NSError {
        NSError(
            domain: "BIT101.Schedule",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }

    /// 当前显示课表的标题。
    var activeCourseScheduleTitle: String {
        activeCourseSchedule.title
    }

    /// 是否已经同步到任何课程或考试数据。
    var hasCourseData: Bool {
        activeCourseSchedule.hasCourseData
    }

    /// 所有可切换的课表列表。
    ///
    /// 顺序固定为：我的课表在前，导入的分享课表依次排在后面。
    var courseSchedules: [CourseScheduleVariant] {
        let token = repository.courseToken
        if let courseScheduleProjection, courseScheduleProjection.token == token {
            return courseScheduleProjection.values
        }
        let state = courseState
        let primary = CourseScheduleVariant(
            id: "__primary__",
            title: state.primaryScheduleTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
                ? "课表"
                : state.primaryScheduleTitle,
            isPrimary: true,
            importedAt: nil,
            sharedAt: nil,
            currentTerm: state.currentTerm,
            firstDayString: state.firstDayString,
            timeTable: state.timeTable,
            courses: state.courses,
            exams: state.exams,
            customSchedules: state.customSchedules
        )

        let shared = state.sharedSchedules.map { record in
            CourseScheduleVariant(
                id: record.id,
                title: record.title,
                isPrimary: false,
                importedAt: record.importedAt,
                sharedAt: record.sharedAt,
                currentTerm: record.currentTerm,
                firstDayString: record.firstDayString,
                timeTable: record.timeTable,
                courses: record.courses,
                exams: [],
                customSchedules: []
            )
        }

        let values = [primary] + shared
        courseScheduleProjection = (token, values)
        return values
    }

    /// 当前正在展示的那一份课表。
    var activeCourseSchedule: CourseScheduleVariant {
        let variants = courseSchedules
        return variants.first { $0.id == selectedCourseScheduleID } ?? variants[0]
    }

    /// 首次进入日程页时从本地磁盘恢复缓存。
    ///
    /// 日程页先展示本地缓存，联网同步由用户主动触发；冷启动直接进入缓存内容。
    public func loadIfNeeded() async {
        guard !hasLoaded, !Task.isCancelled else { return }
        startInitialLoadIfNeeded()
        guard initialLoadTask != nil else { return }
        let waiter = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.registerInitialLoadWaiter(waiter, continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                await self?.cancelInitialLoadWaiter(waiter)
            }
        }
    }

    private func registerInitialLoadWaiter(
        _ waiter: UUID, continuation: CheckedContinuation<Void, Never>
    ) {
        if initialLoadTask == nil || hasLoaded {
            continuation.resume()
            return
        }
        initialLoadWaiters[waiter] = continuation
        if Task.isCancelled {
            Task { @MainActor [weak self] in
                await self?.cancelInitialLoadWaiter(waiter)
            }
        }
    }

    private func startInitialLoadIfNeeded() {
        guard !hasLoaded, initialLoadTask == nil else { return }
        let loadID = UUID()
        initialLoadID = loadID
        initialLoadTask = Task { @MainActor [weak self] in
            await self?.performInitialLoad()
            guard let self, self.initialLoadID == loadID else { return }
            self.initialLoadTask = nil
            self.initialLoadID = nil
            self.hasAccountResetLoad = false
            self.resumeInitialLoadWaiters()
        }
    }

    private func cancelInitialLoadWaiter(_ waiter: UUID) async {
        guard let removed = initialLoadWaiters.removeValue(forKey: waiter) else { return }
        if initialLoadWaiters.isEmpty, !hasAccountResetLoad {
            let task = initialLoadTask
            initialLoadTask = nil
            initialLoadID = nil
            task?.cancel()
            await task?.value
        }
        removed.resume()
    }

    private func resumeInitialLoadWaiters() {
        let waiters = Array(initialLoadWaiters.values)
        initialLoadWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func performInitialLoad() async {
        guard !hasLoaded, !Task.isCancelled else { return }
        let generation = repository.accountGeneration

        // 页面先读本地缓存，打开时直接展示用户上次选择的学期；联网同步由用户主动触发。
        // 周次按当前课表首周计算，学期选择保持本地缓存值。
        guard await reloadFromDisk(), !Task.isCancelled, generation == repository.accountGeneration
        else { return }
        hasLoaded = true
        selectedWeek = resolvedAutomaticWeek()
    }

    public func requestCalendarEntry(markerID: String, term: String) {
        guard hasLoaded else { return }
        selectedSection = .courses
        requestedSystemCalendarEvent = .init(markerID: markerID, term: term)
    }

    /// 根据首周日期推导当前周次。
    func resolvedAutomaticWeek() -> Int {
        resolvedAutomaticWeek(
            for: courseState.firstDay, extraWeeks: courseState.smallTermWeekShift)
    }

    /// 根据指定首周日期推导当前周次。
    func resolvedAutomaticWeek(for firstDay: Date?, extraWeeks: Int = 0) -> Int {
        guard let firstDay else { return 1 }

        let start = ScheduleDateCodec.calendar.startOfDay(for: firstDay)
        let today = ScheduleDateCodec.calendar.startOfDay(for: Date())
        let diff =
            ScheduleDateCodec.calendar.dateComponents([.day], from: start, to: today).day ?? 0
        return ScheduleAutomaticWeekGuide.clamped(
            ScheduleWeekCodec.weekNumber(forDayOffset: diff),
            extraWeeks: extraWeeks
        )
    }

    /// 从磁盘重新加载缓存，保留用户当前正在浏览的周次和课表分身。
    @discardableResult
    func reloadFromDisk() async -> Bool {
        guard await repository.reload() else { return false }
        selectedCourseScheduleIndex = min(
            max(selectedCourseScheduleIndex, 0), max(courseSchedules.count - 1, 0))
        classroom.restoreCachedState()
        return true
    }

    /// 统一兼容任务取消错误。
    func isCancellation(_ error: Error) -> Bool {
        TaskCancellation.matches(error)
    }
}

import ClientCore
import Foundation
import Observation
import ScheduleDomain
import TransportCore

@MainActor
@Observable public final class ScheduleClassroomViewModel: ScheduleStateConsumer {
    private(set) var cache: ScheduleClassroomState {
        get { repository.classroomState }
        set { repository.classroomState = newValue }
    }

    let virtualNetworkLikely: @MainActor () -> Bool
    let repository: ScheduleRepository
    private let service: any ScheduleClassroomServicing
    private let classroomCoordinator = ScheduleClassroomCoordinator()
    var selectedBuildingID: String {
        get { cache.selectedBuildingID }
        set { cache.selectedBuildingID = newValue }
    }
    var notice: ScheduleNotice? {
        didSet { if let notice { onNotice?(notice) } }
    }
    /// 最新提示同步给所属日程页面。
    @ObservationIgnored var onNotice: ((ScheduleNotice) -> Void)?
    @ObservationIgnored var onAuthenticationRequired: ((BITLoginAuthenticationChallenge) -> Void)?
    private var classroomRecords: [ClassroomRecord] = []
    private var classroomQueryDate: Date?
    private let now: @MainActor () -> Date
    @ObservationIgnored private var classroomTask: Task<Void, Never>?
    @ObservationIgnored private var classroomTaskID: UUID?
    @ObservationIgnored private(set) var classroomPrefetchTask: Task<Void, Never>?
    @ObservationIgnored private var classroomPrefetchID: UUID?
    @ObservationIgnored private var classroomPrefetchBuildingID: String?
    @ObservationIgnored private var attemptedAutomaticClassroomSyncToken: (Int, Int)?

    public init(
        service: any ScheduleClassroomServicing, repository: ScheduleRepository,
        virtualNetworkLikely: @escaping @MainActor () -> Bool = { false },
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.service = service
        self.repository = repository
        self.virtualNetworkLikely = virtualNetworkLikely
        self.now = now
    }

    deinit {
        classroomTask?.cancel()
        classroomPrefetchTask?.cancel()
    }

    func restoreCachedState() {
        campuses = cache.cachedClassroomCampuses
        buildings = cache.cachedClassroomBuildingsByCampusCode[cache.selectedCampusCode] ?? []
        _ = restoreClassroomQuery()
    }

    var isRefreshingPage: Bool {
        shouldShowInitialClassroomSpinner
            || isLoadingClassroomMeta
            || isLoadingClassrooms
    }

    var pageRefreshText: String {
        if shouldShowInitialClassroomSpinner {
            return "正在加载空教室信息"
        }
        if isLoadingClassroomMeta {
            return "正在更新教学楼列表"
        }
        return "正在刷新当前教学楼"
    }

    func reset() {
        classroomTask?.cancel()
        classroomTask = nil
        classroomTaskID = nil
        cancelClassroomPrefetch()
        classroomCoordinator.reset()
        isLoadingClassroomMeta = false
        isLoadingClassrooms = false
        classroomLastUpdatedAt = nil
        shouldShowInitialClassroomSpinner = false
        campuses = []
        buildings = []
        classroomRecords = []
        classroomQueryDate = nil
        selectedBuildingID = ""
        attemptedAutomaticClassroomSyncToken = nil
        notice = nil
    }

    public var needsAutomaticClassroomSync: Bool {
        guard !repository.isLoading, isCacheWritable else { return false }
        let date = now()
        let buildings = cache.cachedClassroomBuildingsByCampusCode[cache.selectedCampusCode]
        guard !cache.cachedClassroomCampuses.isEmpty, let buildings, !buildings.isEmpty else {
            return true
        }
        let buildingID =
            buildings.contains(where: { $0.id == cache.selectedBuildingID })
            ? cache.selectedBuildingID : buildings[0].id
        guard let entry = cache.cachedClassroomQueriesByBuildingID?[buildingID],
            entry.records != nil
        else { return true }
        return !ScheduleDateCodec.calendar.isDate(entry.queryDate, inSameDayAs: date)
    }

    public func syncInitialClassroomsIfNeeded() async {
        guard !Task.isCancelled else { return }
        if let task = classroomTask {
            await task.value
            return
        }
        await repository.loadIfNeeded()
        let token = (accountGeneration, repository.recoveryGeneration)
        guard needsAutomaticClassroomSync,
            attemptedAutomaticClassroomSyncToken?.0 != token.0
                || attemptedAutomaticClassroomSyncToken?.1 != token.1
        else { return }
        attemptedAutomaticClassroomSyncToken = token
        startClassroomPageRefresh()
        if let task = classroomTask {
            await task.value
        }
    }

    public func suspendClassroomSyncForAuth() {
        guard classroomTask != nil else { return }
        classroomTask?.cancel()
        classroomTask = nil
        classroomTaskID = nil
        isLoadingClassroomMeta = false
        isLoadingClassrooms = false
        shouldShowInitialClassroomSpinner = false
        if needsAutomaticClassroomSync {
            attemptedAutomaticClassroomSyncToken = nil
        }
    }

    func isCancellation(_ error: Error) -> Bool { TaskCancellation.matches(error) }

    /// 是否正在加载空教室元数据（校区/教学楼）。
    var isLoadingClassroomMeta = false
    /// 是否正在加载空教室结果。
    var isLoadingClassrooms = false
    /// 当前教学楼最近一次成功刷新空教室结果的时间。
    var classroomLastUpdatedAt: Date?
    /// 首次进入空教室页且结果数组为空时，加载指示器显示为无文案状态。
    var shouldShowInitialClassroomSpinner = false
    var campuses: [CampusRecord] = []
    var buildings: [BuildingRecord] = []
    var classroomAvailabilities: [ClassroomAvailability] { classroomAvailabilities(at: now()) }

    /// 空教室页面展示的最近一次成功刷新时间。
    var classroomLastUpdatedText: String {
        guard let updatedAt = classroomLastUpdatedAt else { return "更新时间：暂无记录" }
        return "更新时间：\(updatedAt.formatted(.dateTime.month().day().hour().minute()))"
    }

    /// 切换选择时取消旧查询，由当前选择持有后续认证与读取。
    @discardableResult
    func selectCampus(code: String) -> Task<Void, Never>? {
        guard code != cache.selectedCampusCode else { return nil }
        cache.selectedCampusCode = code
        cache.selectedCampusName = campuses.first(where: { $0.code == code })?.name ?? ""
        selectedBuildingID = ""
        buildings = cache.cachedClassroomBuildingsByCampusCode[code] ?? []
        if !buildings.isEmpty { resolveBuilding() }
        classroomRecords = []
        classroomQueryDate = nil
        classroomLastUpdatedAt = nil
        _ = restoreClassroomQuery()
        persistClassroomState(source: .local)
        return startClassroomRequest { model, requestID in
            try await model.loadBuildings(requestID: requestID)
            try await model.refreshClassrooms(requestID: requestID)
        }
    }

    @discardableResult
    func selectBuilding(id: String) -> Task<Void, Never>? {
        guard id != selectedBuildingID else { return nil }
        selectedBuildingID = id
        classroomRecords = []
        classroomQueryDate = nil
        classroomLastUpdatedAt = nil
        _ = restoreClassroomQuery()
        persistClassroomState(source: .local)
        return startClassroomRequest { model, requestID in
            try await model.refreshClassrooms(requestID: requestID)
        }
    }

    /// 更新空教室节次筛选结果。
    func setClassroomSections(_ values: [Int]) {
        cache.selectedClassroomSectionIDs = ClassroomAvailabilityCalculator.normalizedSections(
            values, in: cache.timeTable)
        cache.isClassroomSectionFilterCustomized = true
        persistClassroomState(source: .local)
    }

    /// 刷新当前教学楼的空教室状态。
    ///
    /// 网络刷新先获取学校当前学期，再请求当天教室占用。
    func refreshClassrooms() async {
        await startClassroomRequest { model, requestID in
            try await model.refreshClassrooms(requestID: requestID, force: true)
        }.value
    }

    /// 当前教学楼的空教室状态刷新实现。
    ///
    /// 网络刷新入口先分配 `requestID`，UI 回写资格始终归属于最新请求。
    private func refreshClassrooms(requestID: Int, force: Bool = false) async throws {
        guard isCurrentClassroomRequest(requestID), !selectedBuildingID.isEmpty else { return }
        let buildingID = selectedBuildingID
        let queryDate = now()
        let cached = restoreClassroomQuery()
        if !force, let cached,
            ScheduleDateCodec.calendar.isDate(cached.attemptedAt, inSameDayAs: queryDate)
        {
            if cached.records != nil {
                startNextDayPrefetch(buildingID: buildingID, term: cached.term)
            }
            return
        }
        cancelClassroomPrefetch()
        var term = ""
        isLoadingClassrooms = true
        defer {
            if isCurrentClassroomRequest(requestID) {
                isLoadingClassrooms = false
            }
        }

        do {
            term = try await withClassroomTimeout { [self] in
                try await service.fetchCurrentTermOnly()
            }
            guard isCurrentClassroomRequest(requestID) else { throw CancellationError() }
            let requestTerm = term
            let records = try await withClassroomTimeout { [service] in
                try await service.fetchClassrooms(
                    buildingID: buildingID, term: requestTerm, date: queryDate)
            }
            guard isCurrentClassroomRequest(requestID) else { throw CancellationError() }
            let updatedAt = now()
            let entry = ClassroomQueryCache(
                term: term, queryDate: queryDate, attemptedAt: updatedAt,
                updatedAt: updatedAt, records: records)
            guard entry.isValid else { throw ScheduleServiceError.invalidResponse }
            storeClassroomQuery(entry, buildingID: buildingID)
            classroomRecords = records
            classroomQueryDate = queryDate
            classroomLastUpdatedAt = updatedAt
            startNextDayPrefetch(buildingID: buildingID, term: term)
        } catch {
            if isCurrentClassroomRequest(requestID), !TaskCancellation.matches(error) {
                var entry =
                    cache.cachedClassroomQueriesByBuildingID?[buildingID]
                    ?? ClassroomQueryCache(term: term, queryDate: queryDate, attemptedAt: now())
                if !term.isEmpty, entry.term != term {
                    entry = ClassroomQueryCache(
                        term: term, queryDate: queryDate, attemptedAt: now())
                }
                entry.attemptedAt = now()
                storeClassroomQuery(entry, buildingID: buildingID)
            }
            throw error
        }
    }

    @discardableResult
    private func restoreClassroomQuery() -> ClassroomQueryCache? {
        let date = now()
        if let prefetched = cache.nextDayClassroomQueriesByBuildingID?[selectedBuildingID],
            prefetched.records != nil,
            ScheduleDateCodec.calendar.isDate(prefetched.queryDate, inSameDayAs: date),
            cache.cachedClassroomQueriesByBuildingID?[selectedBuildingID].map({
                ScheduleDateCodec.calendar.isDate($0.attemptedAt, inSameDayAs: date)
            }) != true
        {
            cache.nextDayClassroomQueriesByBuildingID?.removeValue(forKey: selectedBuildingID)
            storeClassroomQuery(prefetched, buildingID: selectedBuildingID)
        }
        guard let entry = cache.cachedClassroomQueriesByBuildingID?[selectedBuildingID] else {
            classroomRecords = []
            classroomQueryDate = nil
            classroomLastUpdatedAt = nil
            return nil
        }
        classroomRecords = entry.records ?? []
        classroomQueryDate = entry.records == nil ? nil : entry.queryDate
        classroomLastUpdatedAt = entry.updatedAt
        return entry
    }

    private func storeClassroomQuery(_ entry: ClassroomQueryCache, buildingID: String) {
        let date = now()
        var queries = (cache.cachedClassroomQueriesByBuildingID ?? [:]).filter {
            ScheduleDateCodec.calendar.isDate($0.value.attemptedAt, inSameDayAs: date)
                || ScheduleDateCodec.calendar.isDate($0.value.queryDate, inSameDayAs: date)
        }
        queries[buildingID] = entry
        cache.cachedClassroomQueriesByBuildingID = queries
        persistClassroomState()
    }

    private func persistClassroomState(
        source: ScheduleCacheSaveSource = .localWithoutCloudPush
    ) {
        if repository.acceptsEdits { repository.persist(source: source) }
    }

    private func startNextDayPrefetch(buildingID: String, term: String) {
        let calendar = ScheduleDateCodec.calendar
        let date = now()
        guard classroomPrefetchTask == nil,
            let nextDay = calendar.date(
                byAdding: .day, value: 1, to: calendar.startOfDay(for: date)),
            cache.nextDayClassroomQueriesByBuildingID?[buildingID].map({
                calendar.isDate($0.queryDate, inSameDayAs: nextDay)
            }) != true
        else { return }
        let generation = accountGeneration
        let taskID = UUID()
        classroomPrefetchID = taskID
        classroomPrefetchBuildingID = buildingID
        classroomPrefetchTask = Task(priority: .utility) { @MainActor [weak self, service] in
            guard let self else { return }
            defer {
                if self.classroomPrefetchID == taskID {
                    self.classroomPrefetchTask = nil
                    self.classroomPrefetchID = nil
                    self.classroomPrefetchBuildingID = nil
                }
            }
            let entry: ClassroomQueryCache
            do {
                guard
                    let records = try await self.classroomCoordinator.withTimeout(operation: {
                        try await service.prefetchClassrooms(
                            buildingID: buildingID, term: term, date: nextDay)
                    })
                else { return }
                entry = ClassroomQueryCache(
                    term: term, queryDate: nextDay, attemptedAt: self.now(),
                    updatedAt: self.now(), records: records)
            } catch {
                guard !TaskCancellation.matches(error) else { return }
                entry = ClassroomQueryCache(term: term, queryDate: nextDay, attemptedAt: self.now())
            }
            guard !Task.isCancelled, self.accountGeneration == generation, entry.isValid,
                calendar.isDate(self.now(), inSameDayAs: date)
            else { return }
            var queries = (self.cache.nextDayClassroomQueriesByBuildingID ?? [:]).filter {
                calendar.isDate($0.value.queryDate, inSameDayAs: nextDay)
                    || calendar.isDate($0.value.queryDate, inSameDayAs: date)
            }
            queries[buildingID] = entry
            self.cache.nextDayClassroomQueriesByBuildingID = queries
            self.persistClassroomState()
        }
    }

    private func cancelClassroomPrefetch() {
        classroomPrefetchTask?.cancel()
        classroomPrefetchTask = nil
        classroomPrefetchID = nil
        classroomPrefetchBuildingID = nil
    }

    /// 供页面顶部刷新按钮使用的统一入口。
    ///
    /// 会先补齐校区/教学楼元数据，再刷新当前楼栋的空教室数据。
    /// ViewModel 持有请求任务，页面离开空教室分栏后请求继续执行。
    func refreshClassroomPage(force: Bool = true) async {
        startClassroomPageRefresh(force: force)
        guard let task = classroomTask else { return }
        await task.value
    }

    /// 启动一次由 ViewModel 持有的空教室页面刷新。
    ///
    /// 分栏进入动作负责触发，网络任务由 ViewModel 持有；已有请求进行中时复用它，
    /// 让 DDL / 空教室快速切换保持同一请求状态。
    func startClassroomPageRefresh(force: Bool = false) {
        guard classroomTask == nil else { return }
        restoreCachedState()
        applyClassroomSections()
        let date = now()
        let firstEntryToday =
            cache.classroomRefreshDay.map {
                !ScheduleDateCodec.calendar.isDate($0, inSameDayAs: date)
            } ?? true
        if firstEntryToday {
            cache.classroomRefreshDay = ScheduleDateCodec.calendar.startOfDay(for: date)
            persistClassroomState()
        }
        if !force, !firstEntryToday,
            campuses.isEmpty
                || cache.cachedClassroomBuildingsByCampusCode[cache.selectedCampusCode] == nil
        {
            return
        }
        startClassroomRequest { model, requestID in
            if force || firstEntryToday || model.campuses.isEmpty
                || model.cache.cachedClassroomBuildingsByCampusCode[model.cache.selectedCampusCode]
                    == nil
            {
                try await model.loadClassroomMeta(requestID: requestID)
            }
            try Task.checkCancellation()
            guard model.isCurrentClassroomRequest(requestID) else { return }
            try await model.refreshClassrooms(requestID: requestID, force: force || firstEntryToday)
        }
    }

    /// 页面刷新与选择查询共享任务所有权，分栏切换继续复用当前请求。
    @discardableResult
    private func startClassroomRequest(
        _ operation: @escaping @MainActor (ScheduleClassroomViewModel, Int) async throws -> Void
    ) -> Task<Void, Never> {
        classroomTask?.cancel()
        if classroomPrefetchBuildingID != selectedBuildingID { cancelClassroomPrefetch() }
        let taskID = UUID()
        let generation = accountGeneration
        let requestID = beginClassroomRequest()
        classroomTaskID = taskID
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.classroomTaskID == taskID {
                    self.finishClassroomRequest(requestID)
                    self.classroomTask = nil
                    self.classroomTaskID = nil
                }
            }
            guard self.accountGeneration == generation, !Task.isCancelled else { return }
            do { try await operation(self, requestID) } catch {
                guard self.accountGeneration == generation else { return }
                self.handleClassroomError(error, requestID: requestID, title: "空教室同步失败")
            }
        }
        classroomTask = task
        return task
    }

    /// 加载空教室所需的校区和教学楼元数据。
    private func loadClassroomMeta(requestID: Int) async throws {
        isLoadingClassroomMeta = true
        defer {
            if isCurrentClassroomRequest(requestID) {
                isLoadingClassroomMeta = false
            }
        }

        let fetchedCampuses = try await withClassroomTimeout { [self] in
            try await service.fetchCampuses()
        }
        guard isCurrentClassroomRequest(requestID) else { throw CancellationError() }
        guard !fetchedCampuses.isEmpty else { throw ScheduleServiceError.invalidResponse }

        campuses = fetchedCampuses
        cache.cachedClassroomCampuses = fetchedCampuses
        resolveCampus()
        persistClassroomState()

        try await loadBuildings(requestID: requestID, force: true)
    }

    /// 根据当前校区加载教学楼，并优先精确匹配“最近下一节课”的楼宇。
    private func loadBuildings(requestID: Int, force: Bool = false) async throws {
        let campusCode = cache.selectedCampusCode.isEmpty ? nil : cache.selectedCampusCode
        let date = now()
        if !force, let campusCode,
            let stored = cache.cachedClassroomBuildingsByCampusCode[campusCode],
            let refreshed = cache.classroomBuildingRefreshDaysByCampusCode?[campusCode],
            ScheduleDateCodec.calendar.isDate(refreshed, inSameDayAs: date)
        {
            buildings = stored
            resolveBuilding()
            return
        }
        if let campusCode {
            var refreshDays = cache.classroomBuildingRefreshDaysByCampusCode ?? [:]
            refreshDays[campusCode] = ScheduleDateCodec.calendar.startOfDay(for: date)
            cache.classroomBuildingRefreshDaysByCampusCode = refreshDays
            persistClassroomState()
        }
        let fetchedBuildings = try await withClassroomTimeout { [self] in
            try await service.fetchBuildings(campusCode: campusCode)
        }
        guard isCurrentClassroomRequest(requestID) else { throw CancellationError() }

        applyFetchedBuildings(fetchedBuildings)
    }

    /// 写入当前校区的教学楼元数据。
    private func applyFetchedBuildings(_ fetchedBuildings: [BuildingRecord]) {
        buildings = fetchedBuildings
        if !cache.selectedCampusCode.isEmpty {
            cache.cachedClassroomBuildingsByCampusCode[cache.selectedCampusCode] = fetchedBuildings
        }
        resolveBuilding()
        persistClassroomState()
    }

    /// 在校区列表变化后修正选中校区。
    private func resolveCampus() {
        let validCampusCodes = Set(campuses.map(\.code))

        if validCampusCodes.contains(cache.selectedCampusCode) {
            cache.selectedCampusName =
                campuses.first(where: { $0.code == cache.selectedCampusCode })?.name
                ?? cache.selectedCampusName
            return
        }

        if let preferredCampus = preferredCampus(from: campuses) {
            cache.selectedCampusCode = preferredCampus.code
            cache.selectedCampusName = preferredCampus.name
            return
        }

        cache.selectedCampusCode = campuses.first?.code ?? ""
        cache.selectedCampusName = campuses.first?.name ?? ""
    }

    /// 在教学楼列表变化后修正选中教学楼。
    private func resolveBuilding() {
        let validBuildingIDs = Set(buildings.map(\.buildingCode))

        if validBuildingIDs.contains(selectedBuildingID) {
            return
        }

        if let preferredBuildingID = preferredBuildingID(from: buildings),
            validBuildingIDs.contains(preferredBuildingID)
        {
            selectedBuildingID = preferredBuildingID
            return
        }

        selectedBuildingID = buildings.first?.buildingCode ?? ""
    }

    /// 按当前节次筛选把原始占用记录转换为展示模型。
    func hasExpiredClassroomData(at date: Date) -> Bool {
        guard let classroomQueryDate else { return false }
        return !ScheduleDateCodec.calendar.isDate(classroomQueryDate, inSameDayAs: date)
    }

    func classroomAvailabilities(at date: Date) -> [ClassroomAvailability] {
        guard classroomQueryDate != nil, !hasExpiredClassroomData(at: date) else { return [] }
        return ClassroomAvailabilityCalculator.availabilities(
            records: classroomRecords,
            timeTable: cache.timeTable,
            selectedSections: cache.selectedClassroomSectionIDs,
            nowMinutes: currentMinutes(at: date)
        )
    }

    /// 节次筛选摘要文本。
    var classroomSectionFilterSummary: String {
        let selected = ClassroomAvailabilityCalculator.normalizedSections(
            cache.selectedClassroomSectionIDs,
            in: cache.timeTable
        )
        return selected.isEmpty ? "当前空闲" : ClassroomAvailabilityCalculator.sectionsText(selected)
    }

    /// 当前时间在一天中的分钟偏移。
    private func currentMinutes(at date: Date? = nil) -> Int {
        let components = ScheduleDateCodec.calendar.dateComponents(
            [.hour, .minute], from: date ?? now())
        return (components.hour ?? 0) * 60 + (components.minute ?? 0)
    }

    /// 开始一轮新的空教室请求，UI 回写资格始终归属于最新请求。
    private func beginClassroomRequest() -> Int {
        let request = classroomCoordinator.beginRequest(
            hasVisibleResults: !classroomAvailabilities.isEmpty)
        shouldShowInitialClassroomSpinner = request.shouldShowInitialSpinner
        isLoadingClassroomMeta = false
        isLoadingClassrooms = false
        return request.id
    }

    /// 判断指定空教室请求是否仍然是当前最新请求。
    private func isCurrentClassroomRequest(_ requestID: Int) -> Bool {
        classroomCoordinator.isCurrent(requestID)
    }

    /// 统一处理空教室链路错误。
    ///
    /// 当前最新请求负责关闭 loading 和弹窗；在途过期请求跳过 UI 回写。
    private func handleClassroomError(_ error: Error, requestID: Int, title: String) {
        guard isCurrentClassroomRequest(requestID), !Task.isCancelled else { return }

        if isCancellation(error) {
            shouldShowInitialClassroomSpinner = false
            isLoadingClassroomMeta = false
            isLoadingClassrooms = false
            return
        }

        shouldShowInitialClassroomSpinner = false
        isLoadingClassroomMeta = false
        isLoadingClassrooms = false

        if let scheduleError = error as? ScheduleServiceError {
            if case .secondFactorRequired(let challenge) = scheduleError {
                onAuthenticationRequired?(challenge)
                return
            }
            if case .schoolSecondFactorRequired = scheduleError {
                notice = ScheduleNotice.userInput(
                    title: "需要短信验证",
                    message: ScheduleServiceError.schoolSecondFactorRequired.localizedDescription
                )
                return
            }
            if scheduleError.isSchoolTransportFailure {
                notice = schoolFailureNotice(
                    title: "学校服务连接失败",
                    message: scheduleError.schoolTransportFailureMessage,
                    networkFailure: true,
                    underlyingError: scheduleError
                )
                return
            }
            if case .challengeInvalid = scheduleError {
                notice = ScheduleNotice.userInput(
                    title: title, message: scheduleError.localizedDescription,
                    underlyingError: scheduleError)
                return
            }
        }

        notice = schoolFailureNotice(
            title: title,
            message: error.localizedDescription,
            networkFailure: Self.isSchoolTransportError(error),
            underlyingError: error
        )
    }

    /// 标记当前空教室请求已正常结束。
    private func finishClassroomRequest(_ requestID: Int) {
        guard isCurrentClassroomRequest(requestID) else { return }
        classroomCoordinator.finish(requestID)
        shouldShowInitialClassroomSpinner = false
    }

    /// 给单个空教室网络请求设置等待上限，限制学校接口的等待时长。
    private func withClassroomTimeout<T: Sendable>(
        operation: @escaping @MainActor @Sendable () async throws -> T
    ) async throws -> T {
        try await classroomCoordinator.withAuthTimeout(
            authentication: { @MainActor [service] in
                try await service.prepareTeachingAccess()
            },
            operation: operation
        )
    }

    /// 从“最近下一节课”的教室名推导最匹配的教学楼。
    ///
    /// 规则按精确匹配、前缀匹配排序；两类匹配均未命中时返回 `nil`。
    private func preferredBuildingID(from buildings: [BuildingRecord]) -> String? {
        guard let course = nextUpcomingCourse() else { return nil }
        let candidates = ClassroomAvailabilityCalculator.buildingCandidates(from: course.classroom)
        guard !candidates.isEmpty else { return nil }

        let normalizedBuildings = buildings.map {
            ($0, ClassroomAvailabilityCalculator.normalizedBuildingName($0.name))
        }

        if let exact = normalizedBuildings.first(where: { pair in
            candidates.contains(pair.1)
        }) {
            return exact.0.buildingCode
        }

        return normalizedBuildings.first { pair in
            let buildingName = pair.1
            guard !buildingName.isEmpty else { return false }
            return candidates.contains { candidate in
                candidate.hasPrefix(buildingName) || buildingName.hasPrefix(candidate)
            }
        }?.0.buildingCode
    }

    /// 从“最近下一节课”的校区信息推导默认校区。
    private func preferredCampus(from campuses: [CampusRecord]) -> CampusRecord? {
        guard let course = nextUpcomingCourse() else { return nil }
        let normalizedCampus = ClassroomAvailabilityCalculator.normalizedBuildingName(course.campus)
        guard !normalizedCampus.isEmpty else { return nil }

        return campuses.first { campus in
            let campusName = ClassroomAvailabilityCalculator.normalizedBuildingName(campus.name)
            let campusCode = ClassroomAvailabilityCalculator.normalizedBuildingName(campus.code)
            return
                (!campusName.isEmpty
                && (normalizedCampus.contains(campusName) || campusName.contains(normalizedCampus)))
                || (!campusCode.isEmpty && normalizedCampus == campusCode)
        }
    }

    /// 找出当前时间之后最近开始的一节正式课程。
    private func nextUpcomingCourse() -> CourseRecord? {
        guard let firstDay = cache.firstDay else { return nil }
        let slotMap = Dictionary(uniqueKeysWithValues: cache.timeTable.map { ($0.id, $0) })
        let now = self.now()

        return cache.courses
            .compactMap { course -> (CourseRecord, Date)? in
                let nextStart = course.weeks.compactMap { week -> Date? in
                    guard
                        let slot = slotMap[course.startSection],
                        let startDate = combineCourseDate(
                            firstDay: firstDay,
                            week: week,
                            weekday: course.weekday,
                            time: slot.start
                        )
                    else {
                        return nil
                    }
                    return startDate >= now ? startDate : nil
                }.min()

                guard let nextStart else { return nil }
                return (course, nextStart)
            }
            .min { lhs, rhs in lhs.1 < rhs.1 }?
            .0
    }

    /// 把课程的教学周/星期/节次时间拼成真实日期时间。
    private func combineCourseDate(firstDay: Date, week: Int, weekday: Int, time: String) -> Date? {
        let dayOffset = ScheduleWeekCodec.weekOffset(forWeekNumber: week) * 7 + (weekday - 1)
        guard
            let day = ScheduleDateCodec.calendar.date(
                byAdding: .day, value: dayOffset, to: firstDay)
        else {
            return nil
        }
        return ScheduleDateCodec.combine(date: day, time: time)
    }

    /// 进入或刷新空教室时，按当前时间切换到对应的节次块筛选。
    private func applyClassroomSections() {
        guard !cache.isClassroomSectionFilterCustomized else { return }
        let sectionIDs = ClassroomAvailabilityCalculator.sectionBlock(
            at: currentMinutes(), in: cache.timeTable)
        guard !sectionIDs.isEmpty else { return }

        let normalized = ClassroomAvailabilityCalculator.normalizedSections(
            sectionIDs, in: cache.timeTable)
        guard cache.selectedClassroomSectionIDs != normalized else { return }
        cache.selectedClassroomSectionIDs = normalized
        persistClassroomState()
    }
}

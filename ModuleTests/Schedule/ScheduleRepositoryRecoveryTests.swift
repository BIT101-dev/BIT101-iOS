import BIT101TestSupport
import ClientCore
import Foundation
import ScheduleDomain
import StorageCore
import Testing

@testable import ScheduleFeature

@MainActor
extension ScheduleRepositoryBorderTests {
    @Test(.timeLimit(.minutes(1))) func pendingRetryKeepsConfirmedRecoveryState() async throws {
        let loader = ModuleDeferredScheduleLoad()
        var loads = 0
        let repository = makeRepository(
            load: { account in
                loads += 1
                if loads == 1 { return .recovered(ScheduleCache()) }
                return await loader.load(account)
            }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let retry = Task { await repository.reload() }
        try await loader.waitUntilStarted()
        await repository.confirmRecovery()
        loader.continuation?.resume(returning: .recovered(ScheduleCache()))
        #expect(await retry.value == false)
        #expect(repository.isWritable && !repository.requiresRecoveryConfirmation)
    }

    @Test(.timeLimit(.minutes(1))) func pendingInitialReadRetainsStoredData() async throws {
        let loader = ModuleDeferredScheduleLoad()
        var savedCount = 0
        let repository = makeRepository(load: loader.load, save: { _, _, _ in savedCount += 1 })
        let ddl = ScheduleDDLViewModel(service: ModuleDeferredDDLService(), repository: repository)
        let task = Task { await repository.loadIfNeeded() }
        try await loader.waitUntilStarted()
        repository.presentationPreferences.showSaturday = false
        repository.courseState.primaryScheduleTitle = "修改内容"
        #expect(throws: Error.self) { try ddl.addDDL(DDLDraft()) }
        var stored = ScheduleCache()
        stored.primaryScheduleTitle = "原有课表"
        loader.continuation?.resume(returning: .loaded(stored))
        await task.value
        #expect(repository.persistenceSnapshot.primaryScheduleTitle == stored.primaryScheduleTitle)
        #expect(repository.persistenceSnapshot.presentation == stored.presentation)
        #expect(repository.persistenceSnapshot.ddlEvents.isEmpty)
        #expect(repository.isWritable && !repository.isLoading && savedCount == 0)
        await repository.loadIfNeeded()
    }

    @Test(.timeLimit(.minutes(1))) func persistenceReceivesAccountAndSource() async {
        let account = AppStorageSession(accountIdentifier: "module-account")
        var recordedAccount: AppStorageSession?
        var recordedSource: ScheduleCacheSaveSource?
        var recordedTitle: String?
        let repository = makeRepository(
            session: { account }, load: { _ in .missing },
            save: { cache, source, session in
                recordedTitle = cache.primaryScheduleTitle
                recordedSource = source
                recordedAccount = session
            })
        await repository.loadIfNeeded()
        repository.courseState.primaryScheduleTitle = "课程"
        _ = await repository.persistAndWait(source: .cloudAnchor)
        #expect(recordedAccount == account)
        #expect(recordedSource == .cloudAnchor)
        #expect(recordedTitle == "课程")
    }

    @Test(.timeLimit(.minutes(1))) func ddlResponseKeepsNewAccountUrl() async throws {
        let repository = makeRepository(load: { _ in .missing }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let service = ModuleDeferredDDLService()
        let ddl = ScheduleDDLViewModel(service: service, repository: repository)
        let task = Task { await ddl.refreshLexueCalendarURL() }
        try await service.waitUntilStarted()
        #expect(ddl.isSyncingDDL)
        repository.resetForCurrentAccount()
        ddl.reset()
        await repository.loadIfNeeded()
        repository.ddlState.lexueCalendarURL = "account-b-calendar"
        service.continuation?.resume(returning: "account-a-calendar")
        await task.value
        #expect(repository.persistenceSnapshot.lexueCalendarURL == "account-b-calendar")
        #expect(ddl.isSyncingDDL == false)
        #expect(ddl.notice == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["saved", "failed", "accountChanged"])
    func subscriptionRefreshPublishesCompletes(stage: String) async throws {
        var session = AppStorageSession(accountIdentifier: "subscription-save")
        var pending: CheckedContinuation<Void, any Error>?
        var savedURL: String?
        let repository = ScheduleRepository(
            session: { session }, load: { _ in .missing },
            save: { cache, _, _ in
                try await withCheckedThrowingContinuation { pending = $0 }
                savedURL = cache.lexueCalendarURL
            })
        await repository.loadIfNeeded()
        let service = ModuleDeferredDDLService()
        let model = ScheduleDDLViewModel(service: service, repository: repository)
        let refresh = Task { await model.refreshLexueCalendarURL() }
        try await service.waitUntilStarted()
        service.continuation?.resume(returning: "https://lexue.bit.edu.cn/calendar/owned.ics")
        try await waitForTestEvent { pending != nil }
        #expect(model.notice == nil && model.isSyncingDDL)
        if stage == "accountChanged" {
            session = AppStorageSession(accountIdentifier: "subscription-next")
            repository.resetForCurrentAccount()
            await repository.loadIfNeeded()
        }
        if stage == "failed" {
            pending?.resume(throwing: CocoaError(.fileWriteNoPermission))
        } else {
            pending?.resume()
        }
        await refresh.value
        if stage == "saved" {
            #expect(savedURL == repository.persistenceSnapshot.lexueCalendarURL)
            #expect(model.notice?.title == "订阅链接更新成功")
        } else {
            #expect(model.notice?.title != "订阅链接更新成功")
            if stage == "failed" { #expect(repository.notice?.title == "日程保存失败") }
            if stage == "accountChanged" {
                #expect(repository.persistenceSnapshot.lexueCalendarURL.isEmpty)
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func ddlPreferencesUseSharedAccountRepository() async {
        let repository = makeRepository(load: { _ in .missing }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let ddl = ScheduleDDLViewModel(service: ModuleDeferredDDLService(), repository: repository)
        ddl.setDDLBeforeDay(12)
        ddl.setDDLAfterDay(4)
        #expect(repository.persistenceSnapshot.ddlBeforeDay == 12)
        #expect(repository.persistenceSnapshot.ddlAfterDay == 4)
        #expect(ddl.beforeDay == 12)
        #expect(ddl.afterDay == 4)
    }

    @Test(.timeLimit(.minutes(1))) func sceneWritesPreserveOtherSceneChanges() async {
        let repository = makeRepository(load: { _ in .missing }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        repository.courseState.currentTerm = "2026-2027-1"
        var ddl = repository.ddlState
        var classroom = repository.classroomState

        repository.courseState.manualFirstDayStringsByTerm[repository.courseState.currentTerm] =
            "2026-09-28"
        ddl.ddlBeforeDay = 12
        repository.ddlState = ddl
        classroom.selectedCampusName = "良乡校区"
        classroom.selectedBuildingID = "building"
        repository.classroomState = classroom

        #expect(repository.persistenceSnapshot.currentTerm == "2026-2027-1")
        #expect(repository.persistenceSnapshot.firstDayString == "2026-09-28")
        #expect(repository.persistenceSnapshot.ddlBeforeDay == 12)
        #expect(repository.persistenceSnapshot.selectedCampusName == "良乡校区")
        #expect(repository.persistenceSnapshot.selectedBuildingID == "building")
        repository.resolveCurrentTerm("2025-2026-2")
        #expect(repository.persistenceSnapshot.currentTerm == "2026-2027-1")
    }

    @Test(.timeLimit(.minutes(1))) func settingsSnapshotCapturesConfiguration() async throws {
        let repository = makeRepository(load: { _ in .missing }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        repository.courseState.currentTerm = "2026-2027-1"
        repository.courseState.manualFirstDayStringsByTerm[repository.courseState.currentTerm] =
            "2026-09-28"
        repository.courseState.primaryScheduleTitle = "学业"
        repository.courseState.timeTable = [TimeSlot(id: 1, start: "08:00", end: "08:45")]
        repository.courseState.data.store(
            TermScheduleSnapshot(
                term: repository.persistenceSnapshot.currentTerm, firstDayString: "2026-09-21",
                courses: [], exams: [], updatedAt: .distantPast
            ))
        let viewModel = makeViewModel(
            service: ModuleSemesterStartDateService(), repository: repository,
            platformActions: ModuleRecordingSchedulePlatformActions()
        )
        let snapshot = viewModel.settingsSnapshot
        #expect(snapshot.currentTerm == "2026-2027-1")
        #expect(snapshot.primaryScheduleTitle == "学业")
        #expect(snapshot.firstDay == ScheduleDateCodec.parseDate("2026-09-28"))
        #expect(snapshot.schoolFirstDay == ScheduleDateCodec.parseDate("2026-09-21"))
        #expect(snapshot.timeTableText == "08:00, 08:45")
        #expect(snapshot.hasCourses == false)
        viewModel.setShowSaturday(!snapshot.showSaturday)
        #expect(viewModel.settingsSnapshot.showSaturday != snapshot.showSaturday)
        repository.resetForCurrentAccount()
        #expect(viewModel.settingsSnapshot.currentTerm.isEmpty)
        #expect(snapshot.currentTerm == "2026-2027-1")
    }

    @Test(.timeLimit(.minutes(1))) func sharingCommandsUseCurrentScheduleContext() async throws {
        let repository = makeRepository(load: { _ in .missing }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        repository.courseState.currentTerm = "2026-2027-1"
        repository.courseState.manualFirstDayStringsByTerm[repository.courseState.currentTerm] =
            "2026-09-28"
        let courses = try ScheduleCourseEditor.adding(
            CourseDraft(
                title: "界限课程", classroom: "文萃楼I203", weekday: 1, startSection: 1, endSection: 2,
                weeksText: "1-2"),
            to: [], term: repository.persistenceSnapshot.currentTerm, id: "border-course"
        )
        repository.updateCourses(previousCourses: [], currentCourses: courses)
        let viewModel = makeViewModel(
            service: ModuleSemesterStartDateService(), repository: repository,
            platformActions: ModuleRecordingSchedulePlatformActions()
        )
        let code = try await viewModel.exportScheduleCode()
        try await viewModel.importScheduleCode(code)
        let shared = try #require(repository.persistenceSnapshot.sharedSchedules.first)
        #expect(shared.courses.first?.name == "界限课程")
        #expect(shared.currentTerm == "2026-2027-1")
        #expect(viewModel.settingsSnapshot.sharedSchedules.first?.id == shared.id)
        #expect(viewModel.settingsSnapshot.sharedSchedules.first?.title == shared.title)
        #expect(viewModel.settingsSnapshot.hasCourses)
    }

    @Test(.timeLimit(.minutes(1))) func platformActionsReceiveRepositorySession() async throws {
        let session = AppStorageSession(accountIdentifier: "platform-account")
        let repository = makeRepository(
            session: { session }, load: { _ in .missing }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let actions = ModuleRecordingSchedulePlatformActions()
        let viewModel = makeViewModel(
            service: ModuleSemesterStartDateService(), repository: repository,
            platformActions: actions)
        viewModel.setICloudSyncEnabled(false)
        viewModel.setICloudSyncEnabled(true)
        viewModel.setActivityReminder(true)
        try await actions.waitForEnabledActions()
        #expect(actions.cloudSession == session)
        #expect(actions.reminderSession == session)
        #expect(viewModel.settingsSnapshot.iCloudSyncEnabled)
        #expect(try await viewModel.importTermToCalendar() == 7)
        #expect(actions.importedCourses == viewModel.courseSnapshot)
        #expect(actions.importedTerm == viewModel.persistenceSnapshot.currentTerm)
        #expect(try await viewModel.deleteImportedEvents() == .changed(3))
        #expect(actions.deleteCount == 1)
        let content = ScheduleSystemCalendarContent.courses(
            [], firstDay: Date(timeIntervalSince1970: 0), timeTable: [])
        #expect(try await viewModel.importCalendarEntries(content, term: "selected-term") == 2)
        #expect(actions.calendarContent == content)
        #expect(actions.calendarTerm == "selected-term")
        #expect(
            try await viewModel.deleteCalendarEntries(content, term: "selected-term") == .changed(2)
        )
        #expect(
            try await viewModel.deleteCalendarEntries(
                markerIDs: ["course-w1"], term: "selected-term") == .noOp)
        #expect(actions.calendarMarkerIDs == ["course-w1"])
        actions.importError = CancellationError()
        await #expect(throws: CancellationError.self) {
            try await viewModel.importTermToCalendar()
        }
        await #expect(throws: CancellationError.self) {
            try await viewModel.importCalendarEntries(content, term: "selected-term")
        }
        await #expect(throws: CancellationError.self) {
            try await viewModel.deleteCalendarEntries(content, term: "selected-term")
        }
        await #expect(throws: CancellationError.self) {
            try await viewModel.deleteCalendarEntries(
                markerIDs: ["course-w1"], term: "selected-term")
        }
    }

    @Test(.timeLimit(.minutes(1))) func sceneSubscriptionsFollowTheirOwnedFields() async {
        let repository = makeRepository(load: { _ in .missing }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let counters = sectionCounters(repository)
        let (course, ddl, classroom) = (counters.course, counters.ddl, counters.classroom)

        repository.ddlState.ddlBeforeDay = 12
        await course.settle()
        #expect((course.count, ddl.count, classroom.count) == (0, 1, 0))
        repository.ddlState.ddlBeforeDay = 12
        await course.settle()
        #expect(ddl.count == 1)

        repository.courseState.primaryScheduleTitle = "场景课表"
        await course.settle()
        #expect((course.count, ddl.count, classroom.count) == (1, 1, 0))

        repository.classroomState.selectedBuildingID = "building"
        await course.settle()
        #expect((course.count, ddl.count, classroom.count) == (1, 1, 1))

        repository.courseState.manualFirstDayStringsByTerm[repository.courseState.currentTerm] =
            "2026-09-28"
        await course.settle()
        #expect((course.count, ddl.count, classroom.count) == (2, 1, 2))
    }

    @Test(.timeLimit(.minutes(1))) func courseSceneWritePreservesOtherSceneData() async {
        var initial = ScheduleCache()
        initial.cloudSyncAnchorRecordTag = "cloud-tag"
        initial.cloudSyncAnchorAt = Date(timeIntervalSince1970: 100)
        initial.hasUnpushedCloudChanges = true
        let repository = makeRepository(load: { _ in .loaded(initial) }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        var course = repository.courseState
        repository.ddlState.lexueCalendarURL = "https://lexue.bit.edu.cn/calendar"
        repository.ddlState.ddlBeforeDay = 12
        repository.classroomState.selectedBuildingID = "building"
        repository.classroomState.cachedClassroomBuildingsByCampusCode = [
            "campus": [
                BuildingRecord(
                    id: "building", name: "教学楼", buildingCode: "building", campusName: "良乡",
                    campusCode: "campus")
            ]
        ]
        course.primaryScheduleTitle = "场景课表"
        repository.courseState = course

        #expect(repository.persistenceSnapshot.primaryScheduleTitle == "场景课表")
        #expect(
            repository.persistenceSnapshot.lexueCalendarURL == "https://lexue.bit.edu.cn/calendar")
        #expect(repository.persistenceSnapshot.ddlBeforeDay == 12)
        #expect(repository.persistenceSnapshot.selectedBuildingID == "building")
        #expect(
            repository.persistenceSnapshot.cachedClassroomBuildingsByCampusCode["campus"]?.first?.id
                == "building")
        #expect(repository.persistenceSnapshot.cloudSyncAnchorRecordTag == "cloud-tag")
        #expect(repository.persistenceSnapshot.cloudSyncAnchorAt == initial.cloudSyncAnchorAt)
        #expect(repository.persistenceSnapshot.hasUnpushedCloudChanges)
    }

    @Test func customScheduleDraftUsesTheInjectedFactory() {
        let date = Date(timeIntervalSince1970: 100)
        let draft = CustomScheduleDraft(
            title: "场景草稿", date: date, beginTime: date, endTime: date.addingTimeInterval(3600))
        let repository = makeRepository(load: { _ in .missing }, save: { _, _, _ in })
        let viewModel = makeViewModel(
            service: ModuleSemesterStartDateService(), repository: repository,
            newCustomScheduleDraft: { draft }
        )
        #expect(viewModel.customScheduleDraft(for: nil) == draft)
    }

}

@MainActor
final class ModuleRecordingSchedulePlatformActions: SchedulePlatformActions {
    var cloudSession: AppStorageSession?
    var reminderSession: AppStorageSession?
    var importedCourses: ScheduleCourseSnapshot?
    var importedTerm: String?
    var calendarContent: ScheduleSystemCalendarContent?
    var calendarTerm: String?
    var calendarMarkerIDs: Set<String>?
    var deleteCount = 0
    var importError: Error?

    func enableCloudSync(session: AppStorageSession) async {
        cloudSession = session
    }

    func enableCourseReminder(session: AppStorageSession) async {
        reminderSession = session
    }

    func importSystemCalendar(courses: ScheduleCourseSnapshot, term: String) async throws -> Int {
        if let importError { throw importError }
        importedCourses = courses
        importedTerm = term
        return 7
    }

    func rebuildSystemHistory() async throws -> Int { 0 }

    func deleteImportedEvents() async throws -> ScheduleSystemCalendarMutationResult {
        deleteCount += 1
        return .changed(3)
    }

    func importCalendarEntries(_ content: ScheduleSystemCalendarContent, term: String) async throws
        -> Int
    {
        if let importError { throw importError }
        calendarContent = content
        calendarTerm = term
        return 2
    }

    func deleteCalendarEntries(_ content: ScheduleSystemCalendarContent, term: String) async throws
        -> ScheduleSystemCalendarMutationResult
    {
        if let importError { throw importError }
        calendarContent = content
        calendarTerm = term
        return .changed(2)
    }

    func deleteCalendarEntries(markerIDs: Set<String>, term: String) async throws
        -> ScheduleSystemCalendarMutationResult
    {
        if let importError { throw importError }
        calendarMarkerIDs = markerIDs
        calendarTerm = term
        return .noOp
    }

    func waitForEnabledActions() async throws {
        try await waitForTestEvent { cloudSession != nil && reminderSession != nil }
    }

}

@MainActor
final class ModuleDeferredScheduleLoad {
    var continuation: CheckedContinuation<ScheduleCacheLoadResult, Never>?

    func load(_ session: AppStorageSession) async -> ScheduleCacheLoadResult {
        await withCheckedContinuation {
            continuation = $0
        }
    }

    func waitUntilStarted() async throws {
        try await waitForTestEvent { continuation != nil }
    }
}

@MainActor
final class ModuleDeferredDDLService: ScheduleDDLServicing {
    var continuation: CheckedContinuation<String, Never>?

    func syncDDLEvents(
        existingEvents: [DDLEventRecord], storedURL: String,
        schoolSMSCodeHandler: SchoolSMSCodeHandler?, onSource: DDLSyncSourceDelivery?
    ) async throws -> DDLSyncPayload {
        DDLSyncPayload(url: storedURL, events: existingEvents)
    }

    func refreshLexueCalendarURL(schoolSMSCodeHandler: SchoolSMSCodeHandler?) async throws -> String
    {
        await withCheckedContinuation {
            continuation = $0
        }
    }

    func waitUntilStarted() async throws {
        try await waitForTestEvent { continuation != nil }
    }
}

@MainActor
final class ModuleSemesterStartDateService: ScheduleServicing {
    var firstDayString = "2026-09-07"
    var courses: [CourseRecord] = []

    func syncCourses(term: String?) async throws -> CourseSyncPayload {
        CourseSyncPayload(
            term: term ?? "2026-2027-1",
            firstDayString: firstDayString,
            sourceFirstDayString: firstDayString,
            normalizationOffset: 0,
            rawWeeksByCourse: courses.map(\.weeks),
            courses: courses,
            exams: []
        )
    }

    func fetchAvailableTerms() async throws -> [String] {
        throw ScheduleServiceError.invalidResponse
    }
    func fetchCurrentTermOnly() async throws -> String {
        throw ScheduleServiceError.invalidResponse
    }
    func prepareTeachingAccess() async throws { throw ScheduleServiceError.invalidResponse }
    func fetchCampuses() async throws -> [CampusRecord] {
        throw ScheduleServiceError.invalidResponse
    }
    func fetchBuildings(campusCode: String?) async throws -> [BuildingRecord] {
        throw ScheduleServiceError.invalidResponse
    }
    func fetchClassrooms(buildingID: String, term: String, date: Date) async throws
        -> [ClassroomRecord]
    { throw ScheduleServiceError.invalidResponse }
    func submitTeachingCode(
        _ code: String, for challenge: BITLoginAuthenticationChallenge
    ) async throws { throw ScheduleServiceError.invalidResponse }
    func syncDDLEvents(
        existingEvents: [DDLEventRecord], storedURL: String,
        schoolSMSCodeHandler: SchoolSMSCodeHandler?, onSource: DDLSyncSourceDelivery?
    ) async throws -> DDLSyncPayload { throw ScheduleServiceError.invalidResponse }
    func refreshLexueCalendarURL(schoolSMSCodeHandler: SchoolSMSCodeHandler?) async throws -> String
    {
        throw ScheduleServiceError.invalidResponse
    }
}

@MainActor
final class ModuleCourseRequest {
    var response: CheckedContinuation<CourseSyncPayload, Error>?
    private(set) var wasCancelled = false

    func run() async throws -> CourseSyncPayload {
        defer { wasCancelled = Task.isCancelled }
        return try await withCheckedThrowingContinuation {
            response = $0
        }
    }

    func waitUntilStarted() async throws {
        try await waitForTestEvent { response != nil }
    }
}

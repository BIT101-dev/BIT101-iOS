import BIT101TestSupport
import ClientCore
import Foundation
import ScheduleDomain
import StorageCore
import Testing

@testable import ScheduleFeature

@MainActor
struct ScheduleRepositoryBorderTests {
    final class ClockClassroomService: ScheduleClassroomServicing {
        var campusRequests: [String?] = []
        var classroomDates: [Date] = []
        func fetchCurrentTermOnly() async throws -> String { "test-term" }
        func prepareTeachingAccess() async throws {}
        func fetchCampuses() async throws -> [CampusRecord] {
            [
                CampusRecord(id: "A", name: "校区A", code: "A"),
                CampusRecord(id: "B", name: "校区B", code: "B"),
            ]
        }
        func fetchBuildings(campusCode: String?) async throws -> [BuildingRecord] {
            campusRequests.append(campusCode)
            let code = campusCode ?? ""
            return [
                BuildingRecord(
                    id: "fallback", name: "默认楼", buildingCode: "fallback", campusName: "校区" + code,
                    campusCode: code),
                BuildingRecord(
                    id: code, name: code + "楼", buildingCode: code, campusName: "校区" + code,
                    campusCode: code),
            ]
        }
        func fetchClassrooms(buildingID: String, term: String, date: Date) async throws
            -> [ClassroomRecord]
        {
            classroomDates.append(date)
            return []
        }
    }

    final class SelectedClassroomService: ScheduleClassroomServicing {
        var authenticationCount = 0, cancellationCount = 0
        var suspendFirst = false
        var latch: CheckedContinuation<Void, Never>?
        var holdAuthentication = false
        var requests: [(String, String, Date)] = []
        func prepareTeachingAccess() async throws {
            authenticationCount += 1
            if suspendFirst && authenticationCount == 1 {
                do { try await Task.sleep(for: .seconds(60)) } catch {
                    cancellationCount += 1
                    throw error
                }
            }
            if holdAuthentication { await withCheckedContinuation { latch = $0 } }
        }
        func fetchCurrentTermOnly() async throws -> String { "test-term" }
        func fetchCampuses() async throws -> [CampusRecord] { [] }
        func fetchBuildings(campusCode: String?) async throws -> [BuildingRecord] {
            [
                BuildingRecord(
                    id: "building", name: "楼", buildingCode: "building", campusName: "校区",
                    campusCode: campusCode ?? "")
            ]
        }
        func fetchClassrooms(buildingID: String, term: String, date: Date) async throws
            -> [ClassroomRecord]
        {
            requests.append((buildingID, term, date))
            return [ClassroomRecord(id: buildingID, name: buildingID, busyTimeCodes: [])]
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func classroomSelectionCancelsPreviousAuth(campus: Bool) async throws {
        var initial = ScheduleCache()
        initial.currentTerm = "test-term"
        let repository = makeRepository(load: { _ in .loaded(initial) }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let service = SelectedClassroomService()
        service.suspendFirst = true
        let model = ScheduleClassroomViewModel(service: service, repository: repository)
        let first = try #require(
            campus ? model.selectCampus(code: "A") : model.selectBuilding(id: "A"))
        defer { first.cancel() }
        try await waitForTestEvent { service.authenticationCount == 1 }
        let second = try #require(
            campus ? model.selectCampus(code: "B") : model.selectBuilding(id: "B"))
        await second.value
        await first.value
        #expect(service.cancellationCount == 1 && service.requests.count == 1)
        #expect(service.requests.first?.0 == (campus ? "building" : "B"))
        #expect(model.classroomAvailabilities.map(\.id) == [campus ? "building" : "B"])
        #expect(
            model.notice == nil && !model.isLoadingClassrooms
                && !model.shouldShowInitialClassroomSpinner)
    }

    @Test(.timeLimit(.minutes(1)))
    func classroomQueryCapturesTermBuilding() async throws {
        var initial = ScheduleCache()
        initial.currentTerm = "test-term"
        let repository = makeRepository(load: { _ in .loaded(initial) }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        var date = Date(timeIntervalSince1970: 1_000)
        let service = SelectedClassroomService()
        service.holdAuthentication = true
        let model = ScheduleClassroomViewModel(
            service: service, repository: repository, now: { date })
        let work = try #require(model.selectBuilding(id: "A"))
        defer {
            work.cancel()
            service.latch?.resume()
            service.latch = nil
        }
        try await waitForTestEvent { service.latch != nil }
        repository.resolveCurrentTerm("changed-term")
        date = date.addingTimeInterval(86_400)
        service.holdAuthentication = false
        service.latch?.resume()
        service.latch = nil
        await work.value
        #expect(service.requests.count == 1 && service.requests.first?.0 == "A")
        #expect(
            service.requests.first?.1 == "test-term"
                && service.requests.first?.2 == Date(timeIntervalSince1970: 1_000))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [7, 10])
    func classroomDefaultsFollowInjectedCourseClock(hour: Int) async throws {
        let firstDay = try #require(ScheduleDateCodec.parseDate("2001-01-01"))
        let courses = ["B", "A"].enumerated().map { index, code in
            CourseRecord(
                id: code, term: "test-term", name: code, teacher: "", classroom: code + "楼101",
                description: "",
                weeks: [1], weekday: 1, startSection: index + 1, endSection: index + 1,
                campus: "校区" + code,
                number: code, credit: 1, hour: 1, type: "", category: "", department: "")
        }
        var initial = ScheduleCache()
        initial.currentTerm = "test-term"
        initial.timeTable = [
            TimeSlot(id: 1, start: "08:00", end: "09:00"),
            TimeSlot(id: 2, start: "11:00", end: "12:00"),
        ]
        initial.courseData.store(
            TermScheduleSnapshot(
                term: "test-term", firstDayString: "2001-01-01", courses: courses, exams: [],
                updatedAt: firstDay))
        let repository = makeRepository(load: { _ in .loaded(initial) }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let service = ClockClassroomService()
        let model = ScheduleClassroomViewModel(
            service: service, repository: repository,
            now: { firstDay.addingTimeInterval(Double(hour) * 3600) })
        await model.refreshClassroomPage()
        let expected = hour == 7 ? "B" : "A"
        #expect(service.campusRequests == [expected])
        #expect(service.classroomDates == [firstDay.addingTimeInterval(Double(hour) * 3600)])
        #expect(model.cache.selectedCampusCode == expected && model.selectedBuildingID == expected)
        #expect(model.notice == nil)
    }

    @Test(.timeLimit(.minutes(1))) func classroomResultsFollowMinute() async throws {
        var now = try #require(ScheduleDateCodec.parseDate("2026-09-07")).addingTimeInterval(
            7 * 3600 + 59 * 60)
        var initial = ScheduleCache()
        initial.currentTerm = "test-term"
        initial.selectedBuildingID = "building"
        initial.timeTable = [TimeSlot(id: 1, start: "08:00", end: "09:00")]
        initial.selectedClassroomSectionIDs = []
        let repository = makeRepository(load: { _ in .loaded(initial) }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let service = ModuleScheduleService()
        service.classrooms = [ClassroomRecord(id: "room", name: "101", busyTimeCodes: [1])]
        let model = ScheduleClassroomViewModel(
            service: service, repository: repository, now: { now })
        await model.refreshClassrooms()
        #expect(model.classroomAvailabilities.map(\.id) == ["room"])
        now = now.addingTimeInterval(60)
        #expect(model.classroomAvailabilities.isEmpty)
        now = now.addingTimeInterval(3600)
        #expect(model.classroomAvailabilities.map(\.id) == ["room"])
        now = now.addingTimeInterval(24 * 3600)
        #expect(model.hasExpiredClassroomData(at: now) && model.classroomAvailabilities.isEmpty)
        await model.refreshClassrooms()
        #expect(
            !model.hasExpiredClassroomData(at: now)
                && model.classroomAvailabilities.map(\.id) == ["room"])
    }

    func makeRepository(
        session: @escaping () -> AppStorageSession = {
            AppStorageSession(accountIdentifier: "schedule-border-tests")
        },
        load: @escaping (AppStorageSession) async -> ScheduleCacheLoadResult,
        save:
            @escaping (ScheduleCache, ScheduleCacheSaveSource, AppStorageSession) async throws ->
            Void
    ) -> ScheduleRepository {
        ScheduleRepository(session: session, load: load, save: save)
    }

    func makeViewModel(
        service: any ScheduleServicing,
        repository: ScheduleRepository,
        platformActions: any SchedulePlatformActions = ModuleRecordingSchedulePlatformActions(),
        newCustomScheduleDraft: @escaping () -> CustomScheduleDraft = { CustomScheduleDraft() }
    ) -> ScheduleViewModel {
        ScheduleViewModel(
            service: service,
            repository: repository,
            ddlService: service,
            classroomService: service,
            platformActions: platformActions,
            newCustomScheduleDraft: newCustomScheduleDraft
        )
    }

    @Test(.timeLimit(.minutes(1))) func staleCourseDataWritePreservesPresentation() async {
        var initial = ScheduleCache()
        initial.cloudSyncAnchorRecordTag = "cloud-tag"
        initial.cloudSyncAnchorAt = Date(timeIntervalSince1970: 100)
        initial.hasUnpushedCloudChanges = true
        let repository = makeRepository(load: { _ in .loaded(initial) }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        var course = repository.courseState
        repository.presentationPreferences.showSaturday = false
        repository.presentationPreferences.scheduleDisplayMode = .allWeeks
        repository.syncState.iCloudSyncEnabled = false
        course.primaryScheduleTitle = "场景课表"
        repository.courseState = course
        #expect(repository.persistenceSnapshot.primaryScheduleTitle == "场景课表")
        #expect(repository.persistenceSnapshot.showSaturday == false)
        #expect(repository.persistenceSnapshot.scheduleDisplayMode == .allWeeks)
        #expect(repository.persistenceSnapshot.iCloudSyncEnabled == false)
        #expect(repository.syncState.cloudSyncAnchorRecordTag == "cloud-tag")
        #expect(repository.syncState.cloudSyncAnchorAt == initial.cloudSyncAnchorAt)
        #expect(repository.syncState.hasUnpushedCloudChanges)
    }

    @Test(.timeLimit(.minutes(1))) func syncPrefWritePreservesLatestCloudAnchor() async {
        var stored = ScheduleCache()
        stored.cloudSyncAnchorRecordTag = "anchor"
        let repository = makeRepository(load: { _ in .loaded(stored) }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        var preference = repository.syncState
        stored.cloudSyncAnchorRecordTag = "cloud-tag"
        stored.cloudSyncAnchorAt = Date(timeIntervalSince1970: 100)
        stored.hasUnpushedCloudChanges = true
        await repository.reload()
        preference.iCloudSyncEnabled = false
        repository.syncState = preference
        #expect(repository.syncState.iCloudSyncEnabled == false)
        #expect(repository.syncState.cloudSyncAnchorRecordTag == "cloud-tag")
        #expect(repository.syncState.cloudSyncAnchorAt == stored.cloudSyncAnchorAt)
        #expect(repository.syncState.hasUnpushedCloudChanges)
    }

    func sectionCounters(_ repository: ScheduleRepository) -> (
        course: ObservationCounter, ddl: ObservationCounter, classroom: ObservationCounter
    ) {
        (
            ObservationCounter {
                _ = repository.courseState
                _ = repository.presentationPreferences
                _ = repository.syncState
            },
            ObservationCounter { _ = repository.ddlState },
            ObservationCounter { _ = repository.classroomState }
        )
    }

    @Test(.timeLimit(.minutes(1))) func sceneSubscriptionsSeparatePrefs() async {
        var stored = ScheduleCache()
        let repository = makeRepository(load: { _ in .loaded(stored) }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let counters = sectionCounters(repository)
        let (course, ddl, classroom) = (counters.course, counters.ddl, counters.classroom)
        await course.settle()
        let base = (course.count, ddl.count, classroom.count)
        repository.presentationPreferences.showSaturday = false
        await course.settle()
        #expect(course.count == base.0 + 1)
        repository.syncState.iCloudSyncEnabled = false
        await course.settle()
        #expect(course.count == base.0 + 2)
        stored = repository.persistenceSnapshot
        stored.cloudSyncAnchorRecordTag = "cloud-tag"
        stored.hasUnpushedCloudChanges = true
        await repository.reload()
        await course.settle()
        #expect(course.count == base.0 + 2)
        #expect(ddl.count == base.1)
        #expect(classroom.count == base.2)
    }

    @Test(.timeLimit(.minutes(1))) func semesterStartDatePersistsWithinItsAccount() async throws {
        var account = AppStorageSession(accountIdentifier: "semester-account-a")
        var savedCaches: [String: ScheduleCache] = [:]
        let repository = makeRepository(
            session: { account },
            load: { session in
                savedCaches[session.accountIdentifier].map(ScheduleCacheLoadResult.loaded)
                    ?? .missing
            },
            save: { cache, _, session in savedCaches[session.accountIdentifier] = cache }
        )
        await repository.loadIfNeeded()
        let viewModel = makeViewModel(
            service: ModuleSemesterStartDateService(), repository: repository)
        await viewModel.syncCourses(term: "2026-2027-1")
        let chosenDate = try #require(ScheduleDateCodec.parseDate("2026-09-21"))
        viewModel.setSemesterStartDate(chosenDate)
        _ = await repository.persistAndWait()
        let encoded = try JSONEncoder().encode(viewModel.persistenceSnapshot)
        let decoded = try JSONDecoder().decode(ScheduleCache.self, from: encoded)
        #expect(decoded.firstDayString == "2026-09-21")
        #expect(decoded.manualFirstDayStringsByTerm == ["2026-2027-1": "2026-09-21"])
        #expect(decoded.termSchedulesByTerm["2026-2027-1"]?.firstDayString == "2026-09-07")
        let reloaded = try JSONDecoder().decode(
            ScheduleCache.self, from: JSONEncoder().encode(decoded))
        #expect(reloaded.firstDayString == decoded.firstDayString)

        account = AppStorageSession(accountIdentifier: "semester-account-b")
        repository.resetForCurrentAccount()
        await repository.loadIfNeeded()
        await viewModel.syncCourses(term: "2026-2027-1")
        #expect(viewModel.persistenceSnapshot.firstDayString == "2026-09-07")
        #expect(viewModel.persistenceSnapshot.manualFirstDayStringsByTerm.isEmpty)

        account = AppStorageSession(accountIdentifier: "semester-account-a")
        repository.resetForCurrentAccount()
        await repository.loadIfNeeded()
        #expect(viewModel.persistenceSnapshot.firstDayString == "2026-09-21")
    }

    @Test(.timeLimit(.minutes(1))) func lateLoadKeepsCurrentAccountData() async throws {
        var account = AppStorageSession(accountIdentifier: "module-account-a")
        let loader = ModuleDeferredScheduleLoad()
        let repository = makeRepository(
            session: { account }, load: loader.load, save: { _, _, _ in })
        let task = Task { await repository.reload() }
        try await loader.waitUntilStarted()
        account = AppStorageSession(accountIdentifier: "module-account-b")
        repository.resetForCurrentAccount()
        var old = ScheduleCache()
        old.currentTerm = "account-a-term"
        loader.continuation?.resume(returning: .loaded(old))
        #expect(await task.value == false)
        #expect(repository.persistenceSnapshot.currentTerm.isEmpty)
        #expect(repository.isWritable == false)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["loaded", "missing", "unreadable"])
    func canceledInitialRecoveryAllowsPageLoadAgain(result: String) async throws {
        let loader = ModuleDeferredScheduleLoad()
        var loads = 0
        var recovered = ScheduleCache()
        recovered.currentTerm = "recovered-term"
        let repository = makeRepository(
            load: { account in
                loads += 1
                return loads == 1 ? await loader.load(account) : .loaded(recovered)
            }, save: { _, _, _ in })
        let model = makeViewModel(service: ModuleSemesterStartDateService(), repository: repository)
        let first = Task { await model.loadIfNeeded() }
        try await loader.waitUntilStarted()
        first.cancel()
        loader.continuation?.resume(
            returning: result == "loaded"
                ? .loaded(recovered) : result == "missing" ? .missing : .unreadable)
        await first.value
        #expect(!repository.isLoading && !repository.isWritable)
        #expect(model.persistenceSnapshot.currentTerm.isEmpty && model.notice == nil)
        await model.loadIfNeeded()
        #expect(loads == 2 && repository.isWritable && !repository.isLoading)
        #expect(model.persistenceSnapshot.currentTerm == recovered.currentTerm)
        #expect(model.selectedWeek == model.resolvedAutomaticWeek())
        await model.loadIfNeeded()
        #expect(loads == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func lateCanceledRecoveryKeepsReplacementLoad() async throws {
        let old = ModuleDeferredScheduleLoad()
        let current = ModuleDeferredScheduleLoad()
        var loads = 0
        let repository = makeRepository(
            load: { account in
                loads += 1
                return await (loads == 1 ? old : current).load(account)
            }, save: { _, _, _ in })
        let first = Task { await repository.loadIfNeeded() }
        try await old.waitUntilStarted()
        first.cancel()
        let replacement = Task { await repository.loadIfNeeded() }
        try await current.waitUntilStarted()
        old.continuation?.resume(returning: .missing)
        await first.value
        #expect(repository.isLoading && !repository.isWritable)
        var restored = ScheduleCache()
        restored.currentTerm = "replacement-term"
        current.continuation?.resume(returning: .loaded(restored))
        await replacement.value
        #expect(!repository.isLoading && repository.isWritable)
        #expect(repository.persistenceSnapshot.currentTerm == restored.currentTerm)
        await repository.loadIfNeeded()
        #expect(loads == 2)
    }

    @Test(.timeLimit(.minutes(1))) func delayedReloadPreservesEditsMadeDuringRead() async throws {
        let loader = ModuleDeferredScheduleLoad()
        var first = true
        let repository = makeRepository(
            load: { account in
                if first {
                    first = false
                    return .loaded(ScheduleCache())
                }
                return await loader.load(account)
            }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let task = Task { await repository.reload() }
        try await loader.waitUntilStarted()
        repository.courseState.primaryScheduleTitle = "本机编辑"
        loader.continuation?.resume(returning: .loaded(ScheduleCache()))
        #expect(await task.value == false)
        #expect(repository.persistenceSnapshot.primaryScheduleTitle == "本机编辑")
    }

    @Test(.timeLimit(.minutes(1))) func unreadableCacheKeepsVisibleEdits() async throws {
        var savedCount = 0
        var result: ScheduleCacheLoadResult = .missing
        let repository = makeRepository(
            load: { _ in
                result
            },
            save: { _, _, _ in
                guard !result.isUnreadable else { throw CocoaError(.fileReadNoPermission) }
                savedCount += 1
            })
        await repository.loadIfNeeded()
        repository.courseState.primaryScheduleTitle = "保留内容"
        result = .unreadable
        await repository.reload()
        repository.courseState.primaryScheduleTitle = "修改内容"
        #expect(await repository.persistAndWait() == false)
        #expect(repository.persistenceSnapshot.primaryScheduleTitle == "修改内容")
        #expect(repository.acceptsEdits && repository.hasReadFailure)
        try repository.requireWritable()
        result = .loaded(repository.persistenceSnapshot)
        await repository.reload()
        #expect(repository.isWritable && !repository.hasReadFailure)
        repository.courseState.primaryScheduleTitle = "修改内容"
        #expect(await repository.persistAndWait())
        #expect(savedCount == 1)
    }

    @Test(.timeLimit(.minutes(1))) func recoveredCacheWaitsConfirmation() async throws {
        var cache = ScheduleCache()
        cache.primaryScheduleTitle = "恢复内容"
        var savedSources: [ScheduleCacheSaveSource] = []
        let repository = makeRepository(
            load: { _ in .recovered(cache) }, save: { _, source, _ in savedSources.append(source) })
        await repository.loadIfNeeded()
        let classrooms = ScheduleClassroomViewModel(
            service: ClockClassroomService(), repository: repository)
        await classrooms.refreshClassroomPage()
        repository.presentationPreferences.showSaturday = false
        #expect(await repository.persistAndWait() == false)
        #expect(repository.requiresRecoveryConfirmation && !repository.isWritable)
        #expect(repository.persistenceSnapshot.showSaturday && savedSources.isEmpty)
        await repository.confirmRecovery()
        #expect(savedSources == [.recovery])
        #expect(!repository.requiresRecoveryConfirmation && repository.isWritable)
        repository.presentationPreferences.showSaturday = false
        #expect(await repository.persistAndWait())
        #expect(savedSources == [.recovery, .local])
    }
}

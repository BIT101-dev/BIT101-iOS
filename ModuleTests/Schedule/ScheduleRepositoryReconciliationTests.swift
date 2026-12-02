import BIT101TestSupport
import ClientCore
import Combine
import Foundation
import ScheduleDomain
import ScheduleInfrastructure
import StorageCore
import Testing

@testable import ScheduleFeature

@MainActor
struct ScheduleRepositoryReconciliationTests {
    @Test(.timeLimit(.minutes(1)))
    func rapidEditsSharePendingSnapshot() async throws {
        let account = AppStorageSession(accountIdentifier: "coalesced-edits")
        var disk = ScheduleCache()
        var writes = 0
        var pending: CheckedContinuation<Void, Never>?
        let repository = ScheduleRepository(
            session: { account }, load: { _ in .loaded(disk) },
            save: { cache, _, _ in
                writes += 1
                if writes == 1 { await withCheckedContinuation { pending = $0 } }
                disk = cache
            })
        await repository.loadIfNeeded()
        repository.courseState.primaryScheduleTitle = "开始"
        repository.persist()
        defer {
            pending?.resume()
            pending = nil
        }
        try await waitForTestEvent { pending != nil }
        for index in 0..<100 {
            repository.courseState.primaryScheduleTitle = "修改\(index)"
            repository.persist()
        }
        let completion = Task { await repository.persistAndWait() }
        await Task.yield()
        #expect(writes == 1)
        pending?.resume()
        pending = nil
        #expect(await completion.value)
        #expect(writes == 2 && disk.primaryScheduleTitle == "修改99")
        repository.courseState.primaryScheduleTitle = "后续修改"
        #expect(await repository.persistAndWait())
        #expect(writes == 3 && disk.primaryScheduleTitle == "后续修改")
    }

    @Test(.timeLimit(.minutes(1)))
    func eventWaitFinishesOnTimeoutCancel() async throws {
        await #expect(throws: URLError.self) {
            try await waitForTestEvent(timeout: .milliseconds(1)) { false }
        }
        do {
            try await waitForTestEvent { throw URLError(.networkConnectionLost) }
            Issue.record("事件读取失败需要传播原始错误。")
        } catch { #expect((error as? URLError)?.code == .networkConnectionLost) }
        let waiting = Task { try await waitForTestEvent { false } }
        waiting.cancel()
        do {
            try await waiting.value
            Issue.record("取消等待需要抛出取消错误。")
        } catch { #expect(error is CancellationError) }
        var ready = false
        let producer = Task { ready = true }
        try await waitForTestEvent { ready }
        await producer.value
        var pending: CheckedContinuation<Void, Never>?
        var completed = false
        let suspended = Task {
            await withCheckedContinuation { pending = $0 }
            completed = true
        }
        try await waitForTestEvent { pending != nil }
        func missingEvent() async throws {
            defer {
                suspended.cancel()
                pending?.resume()
                pending = nil
            }
            try await waitForTestEvent(timeout: .milliseconds(1)) { false }
        }
        await #expect(throws: URLError.self) { try await missingEvent() }
        try await waitForTestEvent { completed }
        await suspended.value
    }

    @Test(.timeLimit(.minutes(1)))
    func secondConflictChoiceWaitsSubmittedChoice() async throws {
        let account = AppStorageSession(accountIdentifier: "choice-queue")
        var disk = ScheduleCache()
        var pauseRead = false
        var pending: CheckedContinuation<Void, Never>?
        let repository = ScheduleRepository(
            session: { account },
            load: { _ in
                if pauseRead { await withCheckedContinuation { pending = $0 } }
                return .loaded(disk)
            },
            save: { cache, _, _ in
                guard cache.cloudSyncAnchorRecordTag == disk.cloudSyncAnchorRecordTag else {
                    throw CocoaError(.fileWriteUnknown)
                }
                disk = cache
            })
        await repository.loadIfNeeded()
        repository.courseState.primaryScheduleTitle = "本机"
        disk.primaryScheduleTitle = "同步"
        disk.cloudSyncAnchorRecordTag = "new-version"
        #expect(await repository.persistAndWait() == false)
        pauseRead = true
        let choice = Task { await repository.resolveStorageConflict(.keepLocal) }
        defer {
            pauseRead = false
            choice.cancel()
            pending?.resume()
            pending = nil
        }
        try await waitForTestEvent { pending != nil }
        #expect(repository.isResolvingPersistenceConflict)
        await repository.resolveStorageConflict(.useCloud)
        pauseRead = false
        pending?.resume()
        pending = nil
        await choice.value
        #expect(disk.primaryScheduleTitle == "本机" && !repository.isResolvingPersistenceConflict)
    }

    private func write(
        _ cache: ScheduleCache, to store: SchedulePersistenceStore,
        account: AppStorageSession, source: ScheduleCacheSaveSource = .cloud
    ) async throws {
        guard
            await store.write(
                cache, accountIdentifier: account.accountStorageIdentifier,
                legacyAccountIdentifier: account.legacyAccountDirectoryNameForMigration,
                source: source, expectedUpdatedAt: nil) != nil
        else { throw CocoaError(.fileWriteUnknown) }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func inaccessibleStorageKeepsVisibleEdits(protection: Bool) async throws {
        let account = AppStorageSession(accountIdentifier: "repository-storage-recovery")
        let files = ModuleScoreFiles()
        let store = SchedulePersistenceStore(
            files: files, storageRoot: URL(fileURLWithPath: "/repository-storage-recovery"),
            userStateMatches: ScheduleCloudSyncState.matches)
        var initial = ScheduleCache()
        initial.primaryScheduleTitle = "已保存课表"
        try await write(initial, to: store, account: account)
        let url = store.cacheFileURL(for: account.accountStorageIdentifier)
        let original = try files.readData(at: url)
        let repository = ScheduleRepository(
            session: { account }, load: { await store.load(for: $0) },
            save: { cache, source, owner in
                try await write(cache, to: store, account: owner, source: source)
            })
        await repository.loadIfNeeded()
        files.setFailures(reading: !protection, protection: protection)
        await repository.reload()
        #expect(repository.persistenceSnapshot.primaryScheduleTitle == initial.primaryScheduleTitle)
        repository.courseState.primaryScheduleTitle = "本机编辑"
        #expect(repository.acceptsEdits)
        #expect(await repository.persistAndWait() == false)
        #expect(files.storedData[url] == original)
        #expect(repository.persistenceSnapshot.primaryScheduleTitle == "本机编辑")
        files.setFailures()
        #expect(await repository.persistAndWait())
        #expect(repository.notice == nil)
        #expect(await store.load(for: account).cacheIfReadable?.primaryScheduleTitle == "本机编辑")
    }

    @Test(
        .timeLimit(.minutes(1)),
        arguments: [ScheduleCacheSaveSource.local, .localWithoutCloudPush], [false, true])
    func cloudWritesDuringQueuePreserveEdits(source: ScheduleCacheSaveSource, queuedEdit: Bool)
        async throws
    {
        let account = AppStorageSession(accountIdentifier: "repository-rebase")
        let store = SchedulePersistenceStore(
            files: ModuleScoreFiles(), storageRoot: URL(fileURLWithPath: "/repository-rebase"),
            userStateMatches: ScheduleCloudSyncState.matches)
        var initial = ScheduleCache()
        initial.iCloudSyncEnabled = true
        initial.cloudSyncAnchorRecordTag = "initial"
        initial.syncData.cloudSyncAnchorUserState = try ScheduleCloudStateMerge.anchor(
            for: initial)
        try await write(initial, to: store, account: account)
        let changes = PassthroughSubject<AppStorageSession, Never>()
        var pending: CheckedContinuation<Void, Never>?
        var writes = 0
        var pauseWrite = true
        let repository = ScheduleRepository(
            session: { account }, load: { await store.load(for: $0) },
            save: { cache, source, owner in
                writes += 1
                if writes == 1 && pauseWrite { await withCheckedContinuation { pending = $0 } }
                try await write(cache, to: store, account: owner, source: source)
            }, changes: changes.eraseToAnyPublisher())
        await repository.loadIfNeeded()
        repository.presentationPreferences.showSunday = false
        let saving = Task { await repository.persistAndWait(source: source) }
        defer {
            pauseWrite = false
            saving.cancel()
            pending?.resume()
            pending = nil
        }
        try await waitForTestEvent { pending != nil }
        var remote = initial
        remote.primaryScheduleTitle = "同步标题"
        remote.cloudSyncAnchorRecordTag = "remote"
        remote.syncData.cloudSyncAnchorUserState = try ScheduleCloudStateMerge.anchor(
            for: remote)
        try await write(remote, to: store, account: account)
        changes.send(account)
        await repository.reload()
        var second: Task<Bool, Never>?
        if queuedEdit {
            repository.presentationPreferences.showSaturday = false
            second = Task { await repository.persistAndWait(source: source) }
            await Task.yield()
        }
        pending?.resume()
        pending = nil
        _ = await saving.value
        if let second { #expect(await second.value) } else { #expect(repository.notice == nil) }
        let result = try #require(await store.load(for: account).cacheIfReadable)
        #expect(result.primaryScheduleTitle == "同步标题" && result.showSunday == false)
        #expect(result.showSaturday == !queuedEdit && result.cloudSyncAnchorRecordTag == "remote")
        #expect(repository.persistenceSnapshot.primaryScheduleTitle == "同步标题")
        repository.presentationPreferences.showExamInfo = false
        #expect(await repository.persistAndWait())
        #expect(await store.load(for: account).cacheIfReadable?.showExamInfo == false)
    }

    @Test(
        .timeLimit(.minutes(1)), arguments: [ScheduleCacheConflictResolution.keepLocal, .useCloud])
    func conflictChoiceRetainsChanges(resolution: ScheduleCacheConflictResolution) async throws {
        let account = AppStorageSession(accountIdentifier: "repository-choice")
        let store = SchedulePersistenceStore(
            files: ModuleScoreFiles(), storageRoot: URL(fileURLWithPath: "/repository-choice"),
            userStateMatches: ScheduleCloudSyncState.matches)
        var initial = ScheduleCache()
        initial.cloudSyncAnchorRecordTag = "initial"
        initial.currentTerm = "term"
        initial.courseData.store(
            TermScheduleSnapshot(
                term: "term", firstDayString: "2026-09-07",
                courses: [
                    CourseRecord(
                        id: "course", term: "term", name: "课程", teacher: "", classroom: "",
                        description: "", weeks: [1, 2], weekday: 1, startSection: 1, endSection: 1,
                        campus: "",
                        number: "course", credit: 1, hour: 1, type: "", category: "", department: ""
                    )
                ], exams: [], updatedAt: .distantPast))
        initial.customSchedules = [
            CustomScheduleRecord(
                id: "custom", title: "日程", subtitle: "", description: "",
                dateString: "2026-09-07", beginTime: "12:00", endTime: "13:00")
        ]
        initial.ddlEvents = [
            DDLEventRecord(
                id: "ddl", group: "custom", title: "待办", text: "", dueAt: .distantFuture,
                done: false)
        ]
        try await write(initial, to: store, account: account)
        let repository = ScheduleRepository(
            session: { account }, load: { await store.load(for: $0) },
            save: { cache, source, owner in
                try await write(cache, to: store, account: owner, source: source)
            })
        await repository.loadIfNeeded()
        let service = ModuleScheduleService()
        let model = ScheduleViewModel(
            service: service, repository: repository, ddlService: service,
            classroomService: service, platformActions: ModuleSchedulePlatformActions(),
            newCustomScheduleDraft: { .init() })
        repository.courseState.primaryScheduleTitle = "本机标题"
        repository.presentationPreferences.showSunday = false
        var remote = initial
        remote.primaryScheduleTitle = "同步标题"
        remote.showSaturday = false
        remote.cloudSyncAnchorRecordTag = "remote"
        try await write(remote, to: store, account: account)
        #expect(await repository.persistAndWait() == false && repository.hasPersistenceConflict)
        #expect(repository.persistenceSnapshot.primaryScheduleTitle == "本机标题")
        #expect(!repository.acceptsEdits)
        #expect(throws: (any Error).self) { try repository.requireWritable() }
        #expect(throws: (any Error).self) { try model.deleteCourse(id: "course") }
        #expect(throws: (any Error).self) {
            try model.deleteCourseOccurrence(id: "course", week: 1)
        }
        #expect(throws: (any Error).self) { try model.clearCourses(week: 1, weekday: 1) }
        #expect(throws: (any Error).self) { try model.deleteCustomSchedule(id: "custom") }
        #expect(throws: (any Error).self) { try model.ddl.deleteDDL(id: "ddl") }
        #expect(repository.persistenceSnapshot.courses == initial.courses)
        #expect(repository.persistenceSnapshot.customSchedules == initial.customSchedules)
        #expect(repository.persistenceSnapshot.ddlEvents == initial.ddlEvents)
        repository.courseState.primaryScheduleTitle = "冲突期间编辑"
        repository.presentationPreferences.showExamInfo = false
        #expect(repository.persistenceSnapshot.primaryScheduleTitle == "本机标题")
        #expect(repository.persistenceSnapshot.showExamInfo == initial.showExamInfo)
        await repository.resolveStorageConflict(resolution)
        #expect(repository.hasPersistenceConflict == false)
        #expect(repository.acceptsEdits)
        let saved = try #require(await store.load(for: account).cacheIfReadable)
        #expect(saved.primaryScheduleTitle == (resolution == .keepLocal ? "本机标题" : "同步标题"))
        #expect(saved.showSunday == false && saved.showSaturday == false)
        if resolution == .keepLocal {
            try model.deleteCourseOccurrence(id: "course", week: 1)
        } else {
            try model.deleteCourse(id: "course")
        }
        try model.clearCourses(week: 2, weekday: 1)
        try model.deleteCustomSchedule(id: "custom")
        try model.ddl.deleteDDL(id: "ddl")
        repository.presentationPreferences.showExamInfo = false
        #expect(await repository.persistAndWait())
        let edited = try #require(await store.load(for: account).cacheIfReadable)
        #expect(
            edited.courses.isEmpty && edited.customSchedules.isEmpty && edited.ddlEvents.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func initialCourseSyncRunsOnce() async throws {
        var disk: ScheduleCache?
        var syncCalls = 0
        var shouldFail = false
        let account = AppStorageSession(accountIdentifier: "auto-course-sync")
        let repository = ScheduleRepository(
            session: { account },
            load: { _ in disk.map { .loaded($0) } ?? .missing },
            save: { cache, _, _ in disk = cache })
        let service = ModuleScheduleService()
        service.onSync = { term in
            syncCalls += 1
            if shouldFail { throw URLError(.notConnectedToInternet) }
            let target = term ?? "2026-2027-1"
            return CourseSyncPayload(
                term: target, firstDayString: "2026-09-07", sourceFirstDayString: "2026-09-07",
                normalizationOffset: 0, rawWeeksByCourse: [[1, 2]],
                courses: [
                    CourseRecord(
                        id: "synced", term: target, name: "自动获取课程", teacher: "教师",
                        classroom: "教室", description: "", weeks: [1, 2], weekday: 1,
                        startSection: 1, endSection: 2, campus: "", number: "C1", credit: 2,
                        hour: 32, type: "", category: "", department: "")
                ],
                exams: [])
        }
        let model = ScheduleViewModel(
            service: service, repository: repository, ddlService: service,
            classroomService: service, platformActions: ModuleSchedulePlatformActions(),
            newCustomScheduleDraft: { .init() })
        await model.syncInitialCoursesIfNeeded()
        #expect(syncCalls == 1)
        #expect(model.notice == nil)
        #expect(model.activeCourseSchedule.courses.map(\.name) == ["自动获取课程"])
        #expect(!model.needsAutomaticCourseSync)
        await model.syncInitialCoursesIfNeeded()
        #expect(syncCalls == 1)

        var damaged = repository.courseState
        damaged.schedulesByTerm["2026-2027-1"] = TermScheduleSnapshot(
            term: "2026-2027-1", firstDayString: "", courses: [], exams: [], updatedAt: Date())
        repository.courseState = damaged
        #expect(model.needsAutomaticCourseSync)
        shouldFail = true
        let failedModel = ScheduleViewModel(
            service: service, repository: repository, ddlService: service,
            classroomService: service, platformActions: ModuleSchedulePlatformActions(),
            newCustomScheduleDraft: { .init() })
        await failedModel.syncInitialCoursesIfNeeded()
        #expect(syncCalls == 2)
        await failedModel.syncInitialCoursesIfNeeded()
        #expect(syncCalls == 2)

        shouldFail = false
        let recoveredModel = ScheduleViewModel(
            service: service, repository: repository, ddlService: service,
            classroomService: service, platformActions: ModuleSchedulePlatformActions(),
            newCustomScheduleDraft: { .init() })
        await recoveredModel.syncInitialCoursesIfNeeded()
        #expect(syncCalls == 3)
        #expect(!recoveredModel.needsAutomaticCourseSync)
    }

    @Test(.timeLimit(.minutes(1)))
    func enrolledTermsBackfillFromStudentIdentifier() async throws {
        #expect(
            AcademicTermEnrollment.enrolledTerms(
                studentID: "1120241495", throughTerm: "2026-2027-1"
            ) == [
                "2024-2025-1", "2024-2025-2", "2025-2026-1", "2025-2026-2", "2026-2027-1",
            ])
        #expect(
            AcademicTermEnrollment.enrolledTerms(studentID: "invalid", throughTerm: "2026-2027-1")
                .isEmpty)

        var disk = ScheduleCache()
        disk.courseData.currentTerm = "2025-2026-1"
        disk.courseData.store(
            TermScheduleSnapshot(
                term: "2025-2026-1", firstDayString: "2025-09-01", courses: [], exams: [],
                updatedAt: Date()))
        let repository = ScheduleRepository(
            session: { AppStorageSession(accountIdentifier: "1120241495") },
            load: { _ in .loaded(disk) },
            save: { cache, _, _ in disk = cache })
        let service = HistoricalBackfillScheduleService()
        let model = ScheduleViewModel(
            service: service, repository: repository, ddlService: service,
            classroomService: service, platformActions: ModuleSchedulePlatformActions(),
            newCustomScheduleDraft: { .init() })
        await model.loadIfNeeded()
        #expect(model.needsAutomaticCourseSync)
        await model.syncInitialCoursesIfNeeded()
        #expect(service.requestedHistoricalTerms == ["2024-2025-1", "2024-2025-2"])
        #expect(
            Set(disk.courseData.cachedCoursesByTerm.keys) == [
                "2024-2025-1", "2024-2025-2", "2025-2026-1",
            ])
        #expect(!model.needsAutomaticCourseSync)
    }

    @Test(.timeLimit(.minutes(1)))
    func unverifiedSmallTermResyncsOnce() async throws {
        var legacy = ScheduleCache()
        legacy.courseData.currentTerm = "2026-2027-1"
        legacy.courseData.store(
            TermScheduleSnapshot(
                term: "2026-2027-1", firstDayString: "2026-08-17", courses: [], exams: [],
                updatedAt: Date(timeIntervalSince1970: 1_700_000_000), hasSmallTerm: true,
                smallTermOffsetVerified: false))
        var raw = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        var courseData = try #require(raw["courseData"] as? [String: Any])
        var schedules = try #require(courseData["schedulesByTerm"] as? [String: Any])
        var snapshot = try #require(schedules["2026-2027-1"] as? [String: Any])
        snapshot.removeValue(forKey: "smallTermOffsetVerified")
        schedules["2026-2027-1"] = snapshot
        courseData["schedulesByTerm"] = schedules
        raw["courseData"] = courseData
        var disk = try JSONDecoder().decode(
            ScheduleCache.self, from: JSONSerialization.data(withJSONObject: raw))
        #expect(disk.courseData.schedulesByTerm["2026-2027-1"]?.smallTermOffsetVerified == false)

        let repository = ScheduleRepository(
            session: { AppStorageSession(accountIdentifier: "upgrade-small-term") },
            load: { _ in .loaded(disk) },
            save: { cache, _, _ in disk = cache })
        let service = ModuleScheduleService()
        var syncCalls = 0
        service.onSync = { term in
            syncCalls += 1
            return CourseSyncPayload(
                term: term ?? "2026-2027-1", firstDayString: "2026-09-07",
                sourceFirstDayString: "2026-08-17", normalizationOffset: 3,
                rawWeeksByCourse: [], courses: [], exams: [])
        }
        let model = ScheduleViewModel(
            service: service, repository: repository, ddlService: service,
            classroomService: service, platformActions: ModuleSchedulePlatformActions(),
            newCustomScheduleDraft: { .init() })
        await model.loadIfNeeded()
        #expect(model.needsAutomaticCourseSync)
        await model.syncInitialCoursesIfNeeded()
        #expect(syncCalls == 1)
        #expect(disk.courseData.schedulesByTerm["2026-2027-1"]?.firstDayString == "2026-09-07")
        #expect(disk.courseData.schedulesByTerm["2026-2027-1"]?.smallTermOffsetVerified == true)
        #expect(!model.needsAutomaticCourseSync)
    }
}

private final class HistoricalBackfillScheduleService: ScheduleServicing {
    var requestedHistoricalTerms: [String] = []

    func syncCourses(term: String?) async throws -> CourseSyncPayload {
        let resolved = term ?? "2025-2026-1"
        return CourseSyncPayload(
            term: resolved, firstDayString: "2025-09-01", sourceFirstDayString: "2025-09-01",
            normalizationOffset: 0, rawWeeksByCourse: [], courses: [], exams: [])
    }

    func fetchTermCourses(term: String) async throws -> [CourseRecord]? {
        requestedHistoricalTerms.append(term)
        return [
            CourseRecord(
                id: "hist-\(term)", term: term, name: "历史课程-\(term)", teacher: "教师",
                classroom: "教室", description: "", weeks: [1, 2], weekday: 1, startSection: 1,
                endSection: 2, campus: "良乡校区", number: "H-\(term)", credit: 2, hour: 32,
                type: "必修", category: "", department: "")
        ]
    }

    func fetchAvailableTerms() async throws -> [String] { [] }
    func submitTeachingCode(_ code: String, for challenge: BITLoginAuthenticationChallenge)
        async throws
    {}
    func fetchCurrentTermOnly() async throws -> String { "2025-2026-1" }
    func syncDDLEvents(
        existingEvents: [DDLEventRecord], storedURL: String,
        schoolSMSCodeHandler: SchoolSMSCodeHandler?, onSource: DDLSyncSourceDelivery?
    ) async throws -> DDLSyncPayload { DDLSyncPayload(url: storedURL, events: []) }
    func refreshLexueCalendarURL(schoolSMSCodeHandler: SchoolSMSCodeHandler?) async throws
        -> String
    { "" }
    func prepareTeachingAccess() async throws {}
    func fetchCampuses() async throws -> [CampusRecord] { [] }
    func fetchBuildings(campusCode: String?) async throws -> [BuildingRecord] { [] }
    func fetchClassrooms(buildingID: String, term: String, date: Date) async throws
        -> [ClassroomRecord]
    { [] }
}

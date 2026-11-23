import BIT101TestSupport
import ClientCore
import Combine
import Foundation
import ScheduleDomain
import ScheduleModels
import StorageCore
import Testing

@testable import ScheduleFeature

@MainActor
extension ScheduleFeatureTests {
    @Test func weekFollowsSuppliedClockAcrossWeekBorder() throws {
        let first = try #require(ScheduleDateCodec.parseDate("2026-09-07"))
        let next = try #require(ScheduleDateCodec.parseDate("2026-09-14"))
        #expect(resolvedCurrentWeek(firstDay: first, now: first) == 1)
        #expect(resolvedCurrentWeek(firstDay: first, now: next) == 2)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func courseSyncRetainsUnavailableExams(unavailable: Bool) async throws {
        let exam = ExamRecord(
            id: "existing", term: "term", name: "已有考试", courseID: "course", teacher: "",
            classroom: "A101",
            dateString: "2026-10-22", beginTime: "08:00", endTime: "10:00", examMode: "", seatID: ""
        )
        var cache = ScheduleCache()
        cache.currentTerm = "term"
        cache.courseData.store(
            TermScheduleSnapshot(
                term: "term", firstDayString: "2026-09-07", courses: [], exams: [exam],
                updatedAt: .distantPast))
        var saved: ScheduleCache?
        let repository = ScheduleRepository(
            session: { AppStorageSession(accountIdentifier: "partial-exams") },
            load: { _ in .loaded(cache) }, save: { value, _, _ in saved = value })
        let service = ModuleScheduleService()
        let course = try editableCourse("new", weekday: 1, weeks: "1-20")
        service.payload = CourseSyncPayload(
            term: "term", firstDayString: "2026-09-07", sourceFirstDayString: "2026-09-07",
            normalizationOffset: 0, rawWeeksByCourse: [], courses: [course],
            exams: unavailable ? nil : [], warnings: unavailable ? ["考试来源待恢复"] : [])
        let payload = try #require(service.payload)
        service.onSync = { _ in payload }
        let model = makeViewModel(
            repository: repository, actions: ModuleSchedulePlatformActions(), service: service)
        await model.loadIfNeeded()
        await model.syncCourses()
        #expect(model.activeCourseSchedule.courses == [course] && saved?.courses == [course])
        #expect(saved?.exams == (unavailable ? [exam] : []))
        if unavailable { #expect(model.notice?.message.contains("考试") == true) }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func firstCourseSyncSelectsReturnedTerm(requiresSMS: Bool) async throws {
        var saved: ScheduleCache?
        let repository = ScheduleRepository(
            session: { AppStorageSession(accountIdentifier: "first-sync") },
            load: { _ in .missing }, save: { cache, _, _ in saved = cache })
        let service = ModuleScheduleService()
        let course = try editableCourse("first-course", weekday: 1, weeks: "1-20")
        let payload = CourseSyncPayload(
            term: "term", firstDayString: "2026-09-07",
            sourceFirstDayString: "2026-09-07", normalizationOffset: 0, rawWeeksByCourse: [],
            courses: [course], exams: [])
        service.payload = payload
        if requiresSMS {
            service.challenge = BITLoginAuthenticationChallenge(
                challengeID: "first-sync", accessToken: "token",
                status: "waiting_sms", maskedPhone: "138****0000", expiresIn: 300)
        } else {
            service.onSync = { term in
                #expect(term == nil)
                return payload
            }
        }
        let model = makeViewModel(
            repository: repository, actions: ModuleSchedulePlatformActions(), service: service)
        await model.loadIfNeeded()
        #expect(model.activeCourseSchedule.currentTerm.isEmpty && !model.hasCourseData)
        await model.syncCourses()
        if requiresSMS { await model.submitVerificationCode("123456") }
        #expect(model.activeCourseSchedule.currentTerm == "term")
        #expect(model.hasCourseData && model.activeCourseSchedule.courses == [course])
        #expect(model.activeCourseSchedule.firstDayString == payload.firstDayString)
        #expect(model.courseState.coursesUpdatedAt != .distantPast)
        #expect(saved?.currentTerm == "term" && saved?.courses == [course])
        #expect(!model.isSyncingCourses && model.verificationChallenge == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func existingCourseRefreshPublishesContent(contentChanged: Bool, switchesTerm: Bool)
        async throws
    {
        let targetTerm = switchesTerm ? "next-term" : "term"
        let old = try editableCourse("same-course", weekday: 1, weeks: "1-20", title: "原课程")
        let updated = try editableCourse(
            "same-course", weekday: contentChanged ? 3 : 1,
            weeks: contentChanged ? "2-20" : "1-20", title: contentChanged ? "更新课程" : "原课程",
            term: targetTerm)
        var disk = ScheduleCache()
        disk.currentTerm = "term"
        disk.courseData.store(
            TermScheduleSnapshot(
                term: "term", firstDayString: "2026-09-07",
                courses: [old], exams: [], updatedAt: Date(timeIntervalSince1970: 1)))
        let repository = ScheduleRepository(
            session: { AppStorageSession(accountIdentifier: "existing-refresh") },
            load: { _ in .loaded(disk) }, save: { cache, _, _ in disk = cache })
        let service = ModuleScheduleService()
        service.onSync = { term in
            #expect(term == targetTerm)
            return CourseSyncPayload(
                term: targetTerm, firstDayString: "2026-09-07",
                sourceFirstDayString: "2026-09-07", normalizationOffset: 0, rawWeeksByCourse: [],
                courses: [updated], exams: [])
        }
        let model = makeViewModel(
            repository: repository, actions: ModuleSchedulePlatformActions(), service: service)
        await model.loadIfNeeded()
        let previousUpdate = model.courseState.coursesUpdatedAt
        let changes = ObservationCounter {
            _ = model.courseState
            _ = model.isSyncingCourses
        }
        if switchesTerm {
            await model.syncCourses(term: targetTerm)
        } else {
            await model.syncSelectedTerm()
        }
        #expect(model.activeCourseSchedule.currentTerm == targetTerm)
        #expect(model.activeCourseSchedule.courses == [updated] && model.hasCourseData)
        #expect(model.courseState.coursesUpdatedAt > previousUpdate)
        #expect(
            disk.courses == [updated] && disk.coursesUpdatedAt == model.courseState.coursesUpdatedAt
        )
        if switchesTerm { #expect(disk.termSchedulesByTerm["term"]?.courses == [old]) }
        await changes.settle()
        #expect(changes.count > 0 && !model.isSyncingCourses)
    }

    @Test(.timeLimit(.minutes(1))) func courseVerifyFailurePreservesChallenge() async throws {
        var saved: ScheduleCache?
        let repository = ScheduleRepository(
            session: { AppStorageSession(accountIdentifier: "verification") },
            load: { _ in .missing }, save: { cache, _, _ in saved = cache })
        await repository.loadIfNeeded()
        let service = ModuleScheduleService()
        service.challenge = BITLoginAuthenticationChallenge(
            challengeID: "course-verification", accessToken: "token",
            status: "waiting_sms", maskedPhone: "138****0000", expiresIn: 300)
        service.submissionError = .schoolSMSCodeInvalid("验证码错误")
        service.payload = CourseSyncPayload(
            term: "verified-term", firstDayString: "2026-09-07",
            sourceFirstDayString: "2026-09-07", normalizationOffset: 0, rawWeeksByCourse: [],
            courses: [], exams: [])
        let model = makeViewModel(
            repository: repository, actions: ModuleSchedulePlatformActions(), service: service)
        await model.syncCourses(term: "verified-term")
        let challenge = try #require(model.verificationChallenge)
        await model.submitVerificationCode("000000")
        #expect(model.verificationChallenge?.challengeID == challenge.challengeID)
        #expect(model.verificationError == "验证码错误")
        #expect(model.courseSyncCoordinator.courseSyncTerm == "verified-term")
        #expect(!model.isSubmittingVerificationCode)
        service.submissionError = nil
        await model.submitVerificationCode("123456")
        #expect(service.submittedCodes == ["000000", "123456"])
        #expect(model.verificationChallenge == nil)
        #expect(model.verificationError == nil)
        #expect(model.courseSyncCoordinator.continuation == nil)
        #expect(saved?.currentTerm == "verified-term")
    }

    @Test(.timeLimit(.minutes(1))) func requestsShareOnePhase() async throws {
        var session = AppStorageSession(accountIdentifier: "first")
        let repository = ScheduleRepository(
            session: { session }, load: { _ in .missing }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let service = ModuleScheduleService()
        let pending = ModuleCourseRequest()
        service.onSync = { _ in try await pending.run() }
        let model = makeViewModel(
            repository: repository, actions: ModuleSchedulePlatformActions(), service: service)
        let request = Task { await model.syncCourses(term: "first-term") }
        try await pending.waitUntilStarted()
        #expect(model.isSyncingCourses)
        await model.loadAvailableTerms()
        #expect(service.termRequests == 0)
        session = AppStorageSession(accountIdentifier: "second")
        model.resetForCurrentAccount()
        service.onSync = nil
        service.challenge = BITLoginAuthenticationChallenge(
            challengeID: "new-account", accessToken: "token",
            status: "waiting_sms", maskedPhone: "138****0000", expiresIn: 300)
        await model.syncCourses(term: "second-term")
        pending.response?.resume(
            returning: CourseSyncPayload(
                term: "first-term", firstDayString: "",
                sourceFirstDayString: "", normalizationOffset: 0, rawWeeksByCourse: [], courses: [],
                exams: []))
        await request.value
        #expect(pending.wasCancelled)
        #expect(model.verificationChallenge?.challengeID == "new-account")
        #expect(model.courseSyncCoordinator.courseSyncTerm == "second-term")
        #expect(model.persistenceSnapshot.currentTerm != "first-term")
        #expect(model.isSyncingCourses == false)
    }

    @Test(.timeLimit(.minutes(1))) func cancellingTheCallerReleasesItsRequestPhase() async throws {
        let repository = ScheduleRepository(
            session: { AppStorageSession(accountIdentifier: "cancel") },
            load: { _ in .missing }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let service = ModuleScheduleService()
        let pending = ModuleCourseRequest()
        service.onSync = { _ in try await pending.run() }
        let model = makeViewModel(
            repository: repository, actions: ModuleSchedulePlatformActions(), service: service)
        let request = Task { await model.syncCourses() }
        try await pending.waitUntilStarted()
        request.cancel()
        await Task.yield()
        #expect(!pending.wasCancelled && model.isSyncingCourses)
        model.resetForCurrentAccount()
        pending.response?.resume(throwing: CancellationError())
        await request.value
        #expect(pending.wasCancelled)
        #expect(model.isSyncingCourses == false)
        #expect(model.verificationChallenge == nil)
        #expect(model.notice == nil)
        await model.loadAvailableTerms()
        #expect(service.termRequests == 1)
        #expect(model.hasLoadedAvailableTerms)
    }

    @Test(.timeLimit(.minutes(1))) func publicAssemblyOwnsSubscenes() async {
        let repository = ScheduleRepository(
            session: { AppStorageSession(accountIdentifier: "assembly") },
            load: { _ in .missing }, save: { _, _, _ in })
        let viewModel = makeViewModel(
            repository: repository, actions: ModuleSchedulePlatformActions())
        #expect(viewModel.ddl.repository === repository)
        #expect(viewModel.classroom.repository === repository)
        await repository.loadIfNeeded()
        let generation = repository.accountGeneration
        viewModel.resetForCurrentAccount()
        #expect(repository.accountGeneration == generation + 1)
        #expect(viewModel.ddl.accountGeneration == repository.accountGeneration)
        #expect(viewModel.classroom.accountGeneration == repository.accountGeneration)
    }

    @Test(.timeLimit(.minutes(1))) func scopedChangeStreamReloadsItsAccountOwner() async throws {
        let first = AppStorageSession(accountIdentifier: "first")
        let second = AppStorageSession(accountIdentifier: "second")
        let changes = PassthroughSubject<AppStorageSession, Never>()
        var firstLoads = 0
        var secondLoads = 0
        let firstRepository = ScheduleRepository(
            session: { first },
            load: { _ in
                firstLoads += 1
                return .missing
            }, save: { _, _, _ in }, changes: changes.eraseToAnyPublisher())
        let secondRepository = ScheduleRepository(
            session: { second },
            load: { _ in
                secondLoads += 1
                return .missing
            },
            save: { _, _, _ in }, changes: changes.eraseToAnyPublisher())
        await firstRepository.loadIfNeeded()
        await secondRepository.loadIfNeeded()
        changes.send(first)
        try await waitForTestEvent { firstLoads == 2 }
        #expect(firstLoads == 2)
        #expect(secondLoads == 1)
    }

    @Test(.timeLimit(.minutes(1))) func cloudEnableWaitsOwnedSave() async {
        for saveSucceeds in [true, false] {
            var didSave = false
            var initial = ScheduleCache()
            initial.iCloudSyncEnabled = false
            let repository = ScheduleRepository(
                session: { AppStorageSession(accountIdentifier: "enable") },
                load: { _ in .loaded(initial) },
                save: { _, _, _ in
                    if !saveSucceeds { throw CocoaError(.fileWriteNoPermission) }
                    didSave = true
                })
            await repository.loadIfNeeded()
            let actions = ModuleRecordingSchedulePlatformActions()
            let viewModel = makeViewModel(repository: repository, actions: actions)
            viewModel.setICloudSyncEnabled(true)
            await viewModel.cloudSyncEnableTask?.value
            #expect(didSave == saveSucceeds)
            #expect((actions.cloudSession != nil) == saveSucceeds)
        }
    }

    @Test(.timeLimit(.minutes(1))) func calendarCommandsPreserveSelection() async throws {
        let session = AppStorageSession(accountIdentifier: "feature-test")
        let repository = ScheduleRepository(
            session: { session }, load: { _ in .missing }, save: { _, _, _ in }
        )
        await repository.loadIfNeeded()
        let actions = ModuleSchedulePlatformActions()
        let viewModel = makeViewModel(repository: repository, actions: actions)
        let content = ScheduleSystemCalendarContent.courses(
            [], firstDay: Date(timeIntervalSince1970: 0), timeTable: [])

        #expect(try await viewModel.importCalendarEntries(content, term: "chosen-term") == 2)
        #expect(actions.content == content)
        #expect(actions.term == "chosen-term")
        #expect(
            try await viewModel.deleteCalendarEntries(content, term: "chosen-term") == .changed(2))
        #expect(
            try await viewModel.deleteCalendarEntries(markerIDs: ["course-w1"], term: "chosen-term")
                == .noOp)
        #expect(actions.markerIDs == ["course-w1"])

        actions.error = CancellationError()
        await #expect(throws: CancellationError.self) {
            try await viewModel.importCalendarEntries(content, term: "chosen-term")
        }
        await #expect(throws: CancellationError.self) {
            try await viewModel.deleteCalendarEntries(content, term: "chosen-term")
        }
        await #expect(throws: CancellationError.self) {
            try await viewModel.deleteCalendarEntries(markerIDs: ["course-w1"], term: "chosen-term")
        }
    }

    @Test(.timeLimit(.minutes(1))) func sceneWritesPreserveOtherData() async {
        let session = AppStorageSession(accountIdentifier: "feature-scene-test")
        var initial = ScheduleCache()
        initial.ddlBeforeDay = 3
        initial.selectedBuildingID = "building"
        initial.cloudSyncAnchorRecordTag = "anchor"
        var saved: ScheduleCache?
        let repository = ScheduleRepository(
            session: { session }, load: { _ in .loaded(initial) },
            save: { cache, _, _ in saved = cache }
        )
        await repository.loadIfNeeded()
        repository.presentationPreferences.showSaturday = false
        _ = await repository.persistAndWait()

        #expect(saved?.showSaturday == false)
        #expect(saved?.ddlBeforeDay == 3)
        #expect(saved?.selectedBuildingID == "building")
        #expect(saved?.cloudSyncAnchorRecordTag == "anchor")
        #expect(
            ScheduleSettingsSnapshot(
                courses: repository.courseState, preferences: repository.presentationPreferences,
                sync: repository.syncState
            ).showSaturday == false)
    }

    @Test(.timeLimit(.minutes(1))) func smallTermWeekModeShiftsSchedule() async throws {
        let smallCourse = CourseRecord(
            id: "small", term: "2026-2027-1", name: "小学期实训", teacher: "", classroom: "文萃A101",
            description: "", weeks: [-3, -2, -1], weekday: 1, startSection: 1, endSection: 2,
            campus: "", number: "S1", credit: 1, hour: 16, type: "", category: "", department: "")
        let regularCourse = CourseRecord(
            id: "regular", term: "2026-2027-1", name: "高等数学", teacher: "", classroom: "理学A101",
            description: "", weeks: [1, 2], weekday: 2, startSection: 1, endSection: 2,
            campus: "", number: "R1", credit: 4, hour: 64, type: "", category: "", department: "")
        let springCourse = CourseRecord(
            id: "spring", term: "2026-2027-2", name: "大学物理", teacher: "", classroom: "理学B101",
            description: "", weeks: [1, 2], weekday: 3, startSection: 1, endSection: 2,
            campus: "", number: "P1", credit: 3, hour: 48, type: "", category: "", department: "")
        var initial = ScheduleCache()
        initial.currentTerm = "2026-2027-1"
        initial.courseData.store(
            TermScheduleSnapshot(
                term: "2026-2027-1", firstDayString: "2026-09-21",
                courses: [smallCourse, regularCourse], exams: [], updatedAt: Date()))
        initial.courseData.store(
            TermScheduleSnapshot(
                term: "2026-2027-2", firstDayString: "2027-03-01",
                courses: [springCourse], exams: [], updatedAt: Date()))
        let repository = ScheduleRepository(
            session: { AppStorageSession(accountIdentifier: "small-term-toggle") },
            load: { _ in .loaded(initial) }, save: { _, _, _ in })
        let viewModel = makeViewModel(
            repository: repository, actions: ModuleSchedulePlatformActions())
        await viewModel.loadIfNeeded()
        viewModel.selectedWeek = -2

        #expect(viewModel.settingsSnapshot.useNegativeSmallTermWeeks == true)
        #expect(viewModel.settingsSnapshot.firstDayString == "2026-09-21")
        #expect(viewModel.courseSnapshot.courses.map(\.weeks) == [[-3, -2, -1], [1, 2]])

        viewModel.setUseNegativeSmallTermWeeks(false)
        #expect(viewModel.settingsSnapshot.useNegativeSmallTermWeeks == false)
        #expect(viewModel.settingsSnapshot.firstDayString == "2026-08-31")
        #expect(
            ScheduleDateCodec.formatDate(
                try #require(viewModel.settingsSnapshot.schoolFirstDay)) == "2026-08-31")
        #expect(viewModel.courseSnapshot.courses.map(\.weeks) == [[1, 2, 3], [4, 5]])
        #expect(viewModel.selectedWeek == 2)

        try viewModel.addCourse(
            CourseDraft(
                title: "补课", weekday: 5, startSection: 1, endSection: 2, weeksText: "1,4"))
        #expect(viewModel.courseSnapshot.courses.last?.weeks == [1, 4])

        viewModel.setUseNegativeSmallTermWeeks(true)
        #expect(viewModel.settingsSnapshot.firstDayString == "2026-09-21")
        #expect(viewModel.selectedWeek == -2)
        #expect(viewModel.courseSnapshot.courses.last?.weeks == [-3, 1])

        viewModel.setUseNegativeSmallTermWeeks(false)
        repository.selectCachedCourseTerm("2026-2027-2")
        #expect(viewModel.settingsSnapshot.firstDayString == "2027-03-01")
        #expect(viewModel.courseSnapshot.courses.map(\.weeks) == [[1, 2]])
    }

    @Test(.timeLimit(.minutes(1))) func rescheduledSummaryKeepsSmallTermOffset() async throws {
        let regular = CourseRecord(
            id: "regular", term: "2026-2027-1", name: "自动控制理论", teacher: "", classroom: "文萃F404",
            description: "1-8周 星期二 3-5节 文萃F404", weeks: Array(1...8), weekday: 2,
            startSection: 3, endSection: 5, campus: "", number: "102063139", credit: 3, hour: 48,
            type: "", category: "", department: "")
        let rescheduledMain = CourseRecord(
            id: "fluid-wed", term: "2026-2027-1", name: "流体传动及控制基础", teacher: "",
            classroom: "理学C1-106",
            description: "4-15周 星期三 第8节-第9节 理学C1-106,12周 星期六 第8节-第9节 综教B304",
            weeks: Array(1...12), weekday: 3, startSection: 8, endSection: 9, campus: "",
            number: "100063145", credit: 2, hour: 32, type: "", category: "", department: "")
        let rescheduledMakeup = CourseRecord(
            id: "fluid-sat", term: "2026-2027-1", name: "流体传动及控制基础", teacher: "",
            classroom: "综教B304",
            description: "4-15周 星期三 第8节-第9节 理学C1-106,12周 星期六 第8节-第9节 综教B304",
            weeks: [9], weekday: 6, startSection: 8, endSection: 9, campus: "",
            number: "100063145", credit: 2, hour: 32, type: "", category: "", department: "")
        let normalized = SmallTermWeekNormalizer.normalize(
            term: "2026-2027-1", firstDayString: "2026-08-31",
            courses: [regular, rescheduledMain, rescheduledMakeup],
            rawWeeksByCourse: [Array(4...11), Array(4...15), [12]],
            sourceDisplayWeeksByCourse: ["1-8周", "1-12周", "9周"])
        #expect(normalized.offset == 3)
        #expect(normalized.firstDayString == "2026-09-21")

        var stale = ScheduleCache()
        stale.currentTerm = "2026-2027-1"
        stale.courseData.store(
            TermScheduleSnapshot(
                term: "2026-2027-1", firstDayString: "2026-08-31",
                courses: normalized.courses, exams: [], updatedAt: Date(timeIntervalSince1970: 1),
                hasSmallTerm: false))
        let repository = ScheduleRepository(
            session: { AppStorageSession(accountIdentifier: "rescheduled-offset") },
            load: { _ in .loaded(stale) }, save: { cache, _, _ in stale = cache })
        let service = ModuleScheduleService()
        service.payload = CourseSyncPayload(
            term: "2026-2027-1", firstDayString: normalized.firstDayString,
            sourceFirstDayString: "2026-08-31", normalizationOffset: normalized.offset,
            rawWeeksByCourse: [Array(4...11), Array(4...15), [12]],
            sourceDisplayWeeksByCourse: ["1-8周", "1-12周", "9周"],
            courses: normalized.courses, exams: [])
        let viewModel = makeViewModel(
            repository: repository, actions: ModuleSchedulePlatformActions(), service: service)
        await viewModel.loadIfNeeded()
        await viewModel.syncSelectedTerm()
        #expect(viewModel.settingsSnapshot.firstDayString == "2026-09-21")
        #expect(viewModel.notice == nil)
    }

    @Test func networkNoticeUsesInjectedContext() {
        let session = AppStorageSession(accountIdentifier: "feature-notice-test")
        let repository = ScheduleRepository(
            session: { session }, load: { _ in .missing }, save: { _, _, _ in }
        )
        let viewModel = makeViewModel(
            repository: repository, actions: ModuleSchedulePlatformActions())
        let networkNotice = viewModel.schoolFailureNotice(
            title: "学校请求", message: "请求失败", networkFailure: true)
        #expect(networkNotice.message.contains("先关掉魔法试试"))
        #expect(networkNotice.allowsDiagnostics == false)
        let serviceNotice = viewModel.schoolFailureNotice(title: "学校请求", message: "业务状态")
        #expect(serviceNotice.message == "业务状态")
        #expect(serviceNotice.allowsDiagnostics)
    }

    @Test(.timeLimit(.minutes(1))) func concurrentLoadSurvivesCallerCancel() async throws {
        let latch = AsyncStream<Void>.makeStream()
        var loads = 0
        var initial = ScheduleCache()
        initial.currentTerm = "2026-2027-1"
        initial.courseData.store(
            TermScheduleSnapshot(
                term: "2026-2027-1", firstDayString: "2026-09-07", courses: [], exams: [],
                updatedAt: .now))
        let repository = ScheduleRepository(
            session: { AppStorageSession(accountIdentifier: "coalesced-load") },
            load: { _ in
                loads += 1
                var iterator = latch.stream.makeAsyncIterator()
                _ = await iterator.next()
                return .loaded(initial)
            },
            save: { _, _, _ in }
        )
        let viewModel = makeViewModel(
            repository: repository, actions: ModuleSchedulePlatformActions())
        let firstCaller = Task { await viewModel.loadIfNeeded() }
        let secondCaller = Task { await viewModel.loadIfNeeded() }
        try await waitForTestEvent { loads == 1 }
        firstCaller.cancel()
        await firstCaller.value
        #expect(loads == 1)
        latch.continuation.yield(())
        latch.continuation.finish()
        await secondCaller.value
        await viewModel.loadIfNeeded()
        #expect(loads == 1)
        #expect(viewModel.courseSnapshot.firstDayString == "2026-09-07")
    }
}

@MainActor
final class ModuleSchedulePlatformActions: SchedulePlatformActions {
    var content: ScheduleSystemCalendarContent?
    var term: String?
    var markerIDs: Set<String>?
    var error: Error?

    func enableCloudSync(session: AppStorageSession) async {}
    func enableCourseReminder(session: AppStorageSession) async {}
    func importSystemCalendar(courses: ScheduleCourseSnapshot, term: String) async throws -> Int {
        0
    }
    func rebuildSystemHistory() async throws -> Int { 0 }

    func deleteImportedEvents() async throws -> ScheduleSystemCalendarMutationResult { .noOp }

    func importCalendarEntries(_ content: ScheduleSystemCalendarContent, term: String) async throws
        -> Int
    {
        if let error { throw error }
        self.content = content
        self.term = term
        return 2
    }

    func deleteCalendarEntries(_ content: ScheduleSystemCalendarContent, term: String) async throws
        -> ScheduleSystemCalendarMutationResult
    {
        if let error { throw error }
        self.content = content
        self.term = term
        return .changed(2)
    }

    func deleteCalendarEntries(markerIDs: Set<String>, term: String) async throws
        -> ScheduleSystemCalendarMutationResult
    {
        if let error { throw error }
        self.markerIDs = markerIDs
        self.term = term
        return .noOp
    }
}

@MainActor
final class ModuleScheduleService: ScheduleServicing {
    var challenge: BITLoginAuthenticationChallenge?
    var submissionError: ScheduleServiceError?
    var payload: CourseSyncPayload?
    var submittedCodes: [String] = []
    var onSync: ((String?) async throws -> CourseSyncPayload)?
    var termRequests = 0
    var classrooms: [ClassroomRecord] = []

    func syncCourses(term: String?) async throws -> CourseSyncPayload {
        if let onSync { return try await onSync(term) }
        if let challenge { throw ScheduleServiceError.secondFactorRequired(challenge) }
        if let payload { return payload }
        throw CancellationError()
    }
    func fetchAvailableTerms() async throws -> [String] {
        termRequests += 1
        return []
    }
    func submitTeachingCode(_ code: String, for challenge: BITLoginAuthenticationChallenge)
        async throws
    {
        submittedCodes.append(code)
        if let submissionError { throw submissionError }
        self.challenge = nil
    }
    func fetchCurrentTermOnly() async throws -> String { "test-term" }
    func syncDDLEvents(
        existingEvents: [DDLEventRecord], storedURL: String,
        schoolSMSCodeHandler: SchoolSMSCodeHandler?, onSource: DDLSyncSourceDelivery?
    ) async throws -> DDLSyncPayload { throw CancellationError() }
    func refreshLexueCalendarURL(schoolSMSCodeHandler: SchoolSMSCodeHandler?) async throws -> String
    { "" }
    func prepareTeachingAccess() async throws {}
    func fetchCampuses() async throws -> [CampusRecord] { [] }
    func fetchBuildings(campusCode: String?) async throws -> [BuildingRecord] { [] }
    func fetchClassrooms(buildingID: String, term: String, date: Date) async throws
        -> [ClassroomRecord]
    { classrooms }
}

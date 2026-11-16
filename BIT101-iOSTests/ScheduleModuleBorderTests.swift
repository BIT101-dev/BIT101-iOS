import ClientCore
import CommunityCore
import CommunityPersistence
import CommunityTransport
import CommunityUI
import Foundation
import GalleryFeature
import ScheduleDomain
import SchedulePersistence
import SchedulePorts
import ScheduleSync
import ScoreDomain
import ScoreFeature
import StorageCore
import Testing
import TransportCore

@testable import BIT101_iOS
@testable import MediaKit
@testable import MineFeature
@testable import ScheduleFeature
@testable import ScheduleInfrastructure

@MainActor
final class RecordingSchedulePlatformActions: SchedulePlatformActions {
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
final class SemesterStartDateService: ScheduleServicing {
    var authenticationChallenge: BITLoginAuthenticationChallenge?
    var firstDayString = "2026-09-07"
    var courses: [CourseRecord] = []
    var holdsCourse = false
    var holdsDDL = false
    var courseContinuation: CheckedContinuation<Void, Error>?
    var ddlContinuation: CheckedContinuation<Void, Error>?
    var ddlEvents: [DDLEventRecord] = []

    func syncCourses(term: String?) async throws -> CourseSyncPayload {
        if holdsCourse {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { courseContinuation = $0 }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.courseContinuation?.resume(throwing: CancellationError())
                    self?.courseContinuation = nil
                }
            }
        }
        if let authenticationChallenge {
            throw ScheduleServiceError.secondFactorRequired(authenticationChallenge)
        }
        return CourseSyncPayload(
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
        if let authenticationChallenge {
            throw ScheduleServiceError.secondFactorRequired(authenticationChallenge)
        }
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
    ) async throws -> DDLSyncPayload {
        if holdsDDL {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { ddlContinuation = $0 }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.ddlContinuation?.resume(throwing: CancellationError())
                    self?.ddlContinuation = nil
                }
            }
        }
        guard !ddlEvents.isEmpty else { throw ScheduleServiceError.invalidResponse }
        return DDLSyncPayload(
            url: "https://lexue.bit.edu.cn/calendar.ics", events: ddlEvents,
            syncedGroups: ["lexue"], warnings: [])
    }
    func refreshLexueCalendarURL(schoolSMSCodeHandler: SchoolSMSCodeHandler?) async throws -> String
    {
        throw ScheduleServiceError.invalidResponse
    }
}

@MainActor
struct ScheduleModuleBorderTests {
    private actor UnavailableCloud: ScheduleCloudTransport {
        var accountChecks = 0
        func accountAvailable() async throws -> Bool {
            accountChecks += 1
            return false
        }
        func record(named name: String) async throws -> ScheduleCloudRecord {
            Issue.record("iCloud 账号状态受阻时需要保留本机课表。")
            throw URLError(.notConnectedToInternet)
        }
        func save(_ record: ScheduleCloudRecord) async throws -> ScheduleCloudRecord {
            Issue.record("iCloud 账号状态受阻时需要保留本机课表。")
            throw URLError(.notConnectedToInternet)
        }
    }

    @Test(.timeLimit(.minutes(1))) func cloudAccountAvailabilityPreservesEntry() async {
        let account = ScheduleCloudAccount(
            studentID: "cloud-runtime",
            session: AppStorageSession(accountIdentifier: "cloud-runtime"), generation: 0)
        var initial = ScheduleCache()
        initial.iCloudSyncEnabled = true
        initial.primaryScheduleTitle = "本机编辑"
        let cached = initial
        let cloud = UnavailableCloud()
        var saves = 0
        var statuses: [ScheduleCloudSyncStatus] = []
        let local = ScheduleCloudLocalStore(
            currentAccount: { account }, load: { _ in .loaded(cached) },
            save: { _, _, _, _ in
                saves += 1
                return true
            })
        let manager = ScheduleSync.ScheduleCloudSyncManager(
            local: local, transport: cloud,
            presentConflict: { _, _, _ in Issue.record("账号状态受阻时需要呈现同步状态。") },
            reportStatus: { received, status in
                #expect(received == account)
                statuses.append(status)
            })
        await manager.refreshFromCloudIfNeeded()
        await manager.reconcileAfterEnabling()
        await manager.pushLatestCache()
        #expect(await cloud.accountChecks == 3)
        #expect(statuses == Array(repeating: .unavailable, count: 3) && saves == 0)
    }

    @Test func independentCourseAdjustments() throws {
        let base = ScheduleCache()
        var local = base
        var remote = base
        local.manualCourseRulesByTerm = [
            "term": [
                .init(
                    id: "local", sourceIdentity: "local-course", sourceCourses: [],
                    replacementCourses: [])
            ]
        ]
        remote.manualCourseRulesByTerm = [
            "term": [
                .init(
                    id: "remote", sourceIdentity: "remote-course", sourceCourses: [],
                    replacementCourses: [])
            ]
        ]
        local.lexueDDLCompletionByID = ["eclass:1": true]
        remote.lexueDDLCompletionByID = ["lexue:2": true]
        remote.primaryScheduleTitle = "另一台设备的标题"
        let anchor = try ScheduleCloudStateMerge.anchor(for: base)
        for (first, second) in [(local, remote), (remote, local)] {
            let merged = try #require(
                try ScheduleCloudStateMerge.merge(
                    local: .init(cache: first), remote: .init(cache: second), anchor: anchor))
            var result = first
            merged.apply(to: &result)
            #expect(
                Set(result.manualCourseRulesByTerm["term", default: []].map(\.id)) == [
                    "local", "remote",
                ])
            #expect(result.lexueDDLCompletionByID == ["eclass:1": true, "lexue:2": true])
            #expect(result.primaryScheduleTitle == remote.primaryScheduleTitle)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func invalidScheduleWritesPreserveRuntime(hasCommittedFile: Bool) async throws {
        let files = PreferenceMemoryFiles()
        let store = SchedulePersistenceStore(
            files: files, storageRoot: URL(fileURLWithPath: "/schedule"),
            userStateMatches: { $0.primaryScheduleTitle == $1.primaryScheduleTitle })
        let account = AppStorageSession(accountIdentifier: "invalid-native-write")
        let url = store.cacheFileURL(for: account.accountStorageIdentifier)
        var valid = ScheduleCache()
        valid.primaryScheduleTitle = "已保存课表"
        if hasCommittedFile {
            #expect(
                await store.write(
                    valid, accountIdentifier: account.accountStorageIdentifier,
                    legacyAccountIdentifier: account.legacyAccountDirectoryNameForMigration,
                    source: .local, expectedUpdatedAt: nil) != nil)
        }
        let previous = hasCommittedFile ? try files.readData(at: url) : nil
        var invalid = valid
        invalid.timeTable = [
            TimeSlot(id: 1, start: "08:00", end: "08:45"),
            TimeSlot(id: 1, start: "09:00", end: "09:45"),
        ]
        #expect(
            await store.write(
                invalid, accountIdentifier: account.accountStorageIdentifier,
                legacyAccountIdentifier: account.legacyAccountDirectoryNameForMigration,
                source: .local, expectedUpdatedAt: nil) == nil)
        #expect(files.fileExists(at: url) == hasCommittedFile)
        if let previous { #expect(try files.readData(at: url) == previous) }
        #expect(
            await store.load(for: account).cacheIfReadable?.primaryScheduleTitle
                == (hasCommittedFile
                    ? valid.primaryScheduleTitle : ScheduleCache().primaryScheduleTitle))
    }

    @Test(.timeLimit(.minutes(1))) func classroomOccupancyRequiresField() async throws {
        for value in ["" as Any, NSNull(), "1,2"] {
            let data = try JSONSerialization.data(withJSONObject: [
                "datas": ["cxkxjasqk": ["rows": [["JASMC": "A101", "ZYJC": value]]]]
            ])
            let response = try JSONDecoder().decode(ClassroomListResponse.self, from: data)
            let room = try #require(try await response.classroomRecords().first)
            #expect(
                room.hasValidOccupancy
                    && room.busyTimeCodes
                        == (value is NSNull || value as? String == "" ? [] : [1, 2])
            )
        }
        let missing = Data(#"{"datas":{"cxkxjasqk":{"rows":[{"JASMC":"A101"}]}}}"#.utf8)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(ClassroomListResponse.self, from: missing)
        }
        for row in [#"{"JASMC":"","ZYJC":""}"#, #"{"JASMC":"A101","ZYJC":"1,bad"}"#] {
            let data = Data((#"{"datas":{"cxkxjasqk":{"rows":["# + row + #"]}}}"#).utf8)
            let response = try JSONDecoder().decode(ClassroomListResponse.self, from: data)
            await #expect(throws: ScheduleServiceError.self) {
                try await response.classroomRecords()
            }
        }
    }

    @Test(
        .timeLimit(.minutes(1)),
        arguments: [
            (#"{"KCM":"课程","KSSJMS":"09:00-11:00","KSRQ":"2026-06-01 00:00:00"}"#, true),
            (#"{"KCM":"待排课程","KSSJMS":"待定"}"#, true), (#"{"KCH":"CS101","KSSJMS":""}"#, true),
            (#"{"KSSJMS":"待定"}"#, false), (#"{"KCM":"课程","KSSJMS":"09:00-11:00"}"#, false),
            (#"{"KCM":"课程","KSSJMS":"09:00-11:00","KSRQ":"2026-02-30"}"#, false),
            (#"{"KCM":"课程","KSSJMS":"29:00-30:00","KSRQ":"2026-06-01"}"#, false),
            (#"{"KCM":"课程","KSSJMS":"11:00-09:00","KSRQ":"2026-06-01"}"#, false),
            (#"{"KCM":"课程","KSSJMS":"invalid","KSRQ":"2026-06-01"}"#, false),
        ])
    func schoolExamRowsPreservePendingArrangements(preset: (String, Bool)) async throws {
        let (row, valid) = preset
        let data = Data((#"{"datas":{"cxxsksap":{"rows":["# + row + #"]}}}"#).utf8)
        let response = try JSONDecoder().decode(ExamResponse.self, from: data)
        if valid {
            #expect(try await response.examRecords().first?.hasValidPlacement == true)
        } else {
            await #expect(throws: ScheduleServiceError.self) { try await response.examRecords() }
        }
    }

    @Test(.timeLimit(.minutes(1))) func pendingExamsKeepDistinctCourseIdentities() async throws {
        let data = Data(
            #"""
            {"datas":{"cxxsksap":{"rows":[{"KCM":"课程A","KSSJMS":"待定"},{"KCM":"课程B","KSSJMS":"待\#
            定"}]}}}
            """#
            .utf8)
        let exams = try await JSONDecoder().decode(ExamResponse.self, from: data).examRecords()
        #expect(exams.allSatisfy(\.isPendingArrangement) && Set(exams.map(\.id)).count == 2)
    }

    private func makeRepository(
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

    private func makeViewModel(
        service: any ScheduleServicing,
        repository: ScheduleRepository,
        platformActions: any SchedulePlatformActions = RecordingSchedulePlatformActions(),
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

    @Test(.timeLimit(.minutes(1)))
    func canceledInitialScheduleRestoreLoading() async throws {
        var response: CheckedContinuation<ScheduleCacheLoadResult, Never>?
        var loads = 0
        var recovered = ScheduleCache()
        recovered.currentTerm = "recovered-term"
        let repository = makeRepository(
            load: { _ in
                loads += 1
                if loads == 1 {
                    return await withCheckedContinuation {
                        response = $0
                    }
                }
                return .loaded(recovered)
            }, save: { _, _, _ in })
        let model = makeViewModel(service: SemesterStartDateService(), repository: repository)
        let first = Task { await model.loadIfNeeded() }
        try await waitForTestEvent { response != nil }
        first.cancel()
        response?.resume(returning: .loaded(recovered))
        await first.value
        #expect(!model.isLoadingCache && !model.isCacheWritable)
        #expect(model.persistenceSnapshot.currentTerm.isEmpty)
        await model.loadIfNeeded()
        #expect(!model.isLoadingCache && model.isCacheWritable)
        #expect(model.persistenceSnapshot.currentTerm == recovered.currentTerm && loads == 2)
        await model.loadIfNeeded()
        #expect(loads == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func accountResetRestoresCoursesSection() async {
        let repository = makeRepository(load: { _ in .missing }, save: { _, _, _ in })
        let model = makeViewModel(service: SemesterStartDateService(), repository: repository)
        for section in [ScheduleSection.classroom, .ddl] {
            model.selectedSection = section
            model.resetForCurrentAccount()
            #expect(model.selectedSection == .courses)
            await model.loadIfNeeded()
            #expect(model.selectedSection == .courses)
        }
    }

    @Test(.timeLimit(.minutes(1))) func courseAndDDLSyncSurvivePageExit() async throws {
        let latched = SemesterStartDateService()
        let course = CourseRecord(
            id: "bg-course", term: "2026-2027-1", name: "编译原理", teacher: "",
            classroom: "信息楼1001", description: "1-16周 星期一 1-2节 信息楼1001",
            weeks: Array(1...16), weekday: 1, startSection: 1, endSection: 2,
            campus: "", number: "1001", credit: 3, hour: 48, type: "", category: "",
            department: "")
        latched.courses = [course]
        latched.ddlEvents = [
            DDLEventRecord(
                id: "bg-ddl", group: "lexue", title: "编译原理作业", text: "作业",
                dueAt: Date(timeIntervalSince1970: 1_800_000_000), done: false)
        ]
        latched.holdsCourse = true
        latched.holdsDDL = true
        let repository = makeRepository(load: { _ in .missing }, save: { _, _, _ in })
        let model = makeViewModel(service: latched, repository: repository)
        await model.loadIfNeeded()
        let courseCaller = Task { await model.syncInitialCoursesIfNeeded() }
        let ddlCaller = Task { await model.ddl.syncInitialDDLIfNeeded() }
        try await waitForTestEvent {
            latched.courseContinuation != nil && latched.ddlContinuation != nil
        }
        #expect(model.isSyncingCourses && model.ddl.isSyncingDDL)
        courseCaller.cancel()
        ddlCaller.cancel()
        await Task.yield()
        #expect(model.isSyncingCourses && model.ddl.isSyncingDDL)
        latched.courseContinuation?.resume()
        latched.courseContinuation = nil
        latched.ddlContinuation?.resume()
        latched.ddlContinuation = nil
        try await waitForTestEvent { !model.isSyncingCourses && !model.ddl.isSyncingDDL }
        #expect(model.persistenceSnapshot.courses == [course])
        let now = Date(timeIntervalSince1970: 1_799_000_000)
        #expect(model.ddl.visibleDDLEvents(at: now).count == 1)

        latched.holdsCourse = true
        let resetCaller = Task { await model.syncCourses(term: "2026-2027-1") }
        try await waitForTestEvent { latched.courseContinuation != nil }
        model.resetForCurrentAccount()
        _ = await resetCaller.result
        #expect(!model.isSyncingCourses)
    }

    @Test(.timeLimit(.minutes(1))) func semesterStartDatePreservesRefresh() async throws {
        let bundle = Bundle(for: ErrorReportAndScheduleGuideTests.self)
        let presetURL =
            bundle.url(
                forResource: "schedule-service-response", withExtension: "json",
                subdirectory: "Presets"
            ) ?? bundle.url(forResource: "schedule-service-response", withExtension: "json")
        let preset = try #require(presetURL)
        let courses = try JSONDecoder().decode(CourseResponse.self, from: Data(contentsOf: preset))
            .courseRecords
        let service = SemesterStartDateService()
        service.courses = courses
        let repository = makeRepository(load: { _ in .missing }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let viewModel = makeViewModel(service: service, repository: repository)
        let term = "2026-2027-1"

        await viewModel.syncCourses(term: term)
        #expect(viewModel.persistenceSnapshot.firstDayString == "2026-09-07")
        #expect(viewModel.persistenceSnapshot.manualFirstDayStringsByTerm.isEmpty)
        #expect(viewModel.persistenceSnapshot.courses == courses)

        let chosenDate = try #require(ScheduleDateCodec.parseDate("2026-09-23"))
        viewModel.setSemesterStartDate(chosenDate)
        #expect(viewModel.persistenceSnapshot.firstDayString == "2026-09-21")
        #expect(
            viewModel.persistenceSnapshot.termSchedulesByTerm[term]?.firstDayString == "2026-09-07")
        #expect(viewModel.persistenceSnapshot.courses == courses)
        #expect(viewModel.selectedWeek == viewModel.resolvedAutomaticWeek())

        service.firstDayString = "2026-09-14"
        await viewModel.syncCourses(term: term)
        #expect(viewModel.persistenceSnapshot.firstDayString == "2026-09-21")
        #expect(
            viewModel.persistenceSnapshot.termSchedulesByTerm[term]?.firstDayString == "2026-09-14")
        #expect(viewModel.persistenceSnapshot.courses == courses)

        await viewModel.syncCourses(term: "2026-2027-2")
        #expect(viewModel.persistenceSnapshot.firstDayString == "2026-09-14")
        await viewModel.syncCourses(term: term)
        #expect(viewModel.persistenceSnapshot.firstDayString == "2026-09-21")

        viewModel.setSemesterStartDate(nil)
        #expect(viewModel.persistenceSnapshot.firstDayString == "2026-09-14")
        #expect(viewModel.persistenceSnapshot.manualFirstDayStringsByTerm.isEmpty)
        #expect(viewModel.persistenceSnapshot.courses == courses)
    }

    @Test(.timeLimit(.minutes(1))) func restoreMapsEveryErrors() async {
        let errors: [LoginServiceError] = [
            .invalidSchoolLoginPage, .schoolLoginFailed, .invalidCredentials,
            .schoolSMSCodeInvalid("验证码错误"), .schoolSMSUnavailable("短信服务暂时繁忙"),
            .unableToRestoreSchoolSession, .invalidServerResponse,
            .keychainWriteFailed(-1), .keychainReadFailed(-1),
        ]
        for original in errors {
            let restorer = AppScheduleSchoolSessionRestorer(restore: { throw original })
            do {
                _ = try await restorer.restoreSchoolSession()
                Issue.record("Expected a schedule restoration error")
            } catch let mapped as ScheduleServiceError {
                #expect(mapped.localizedDescription == original.localizedDescription)
                switch (original, mapped) {
                case (.schoolSMSCodeInvalid, .schoolSMSCodeInvalid),
                    (.schoolSMSUnavailable, .schoolSMSUnavailable):
                    break
                default:
                    if case .authenticationFailed = mapped {
                    } else {
                        Issue.record("Expected a schedule authentication failure")
                    }
                }
            } catch {
                Issue.record("Expected the schedule error spec: \(error)")
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func restorePreservesSecondFactorContext() async throws {
        let baseURL = try #require(URL(string: "https://sso.bit.edu.cn/cas/"))
        let context = try #require(
            SchoolLoginHTMLParser.parseSecondFactorPage(
                html:
                    #"""
                    <form action="/cas/login"><input id="login-page-flowkey" value="flow"><inp\#
                    ut id="user-object-id" value="user"><div id="secondSmsLoginForm">短信验证</div\#
                    ></form>
                    """#,
                baseURL: baseURL
            ))
        let challenged = AppScheduleSchoolSessionRestorer(restore: {
            throw LoginServiceError.schoolSMSRequired(context)
        })
        do {
            _ = try await challenged.restoreSchoolSession()
            Issue.record("Expected a second-factor context")
        } catch let error as SchoolSessionRestorationError {
            if case .secondFactorRequired(let mapped) = error {
                #expect(mapped.execution == context.execution)
                #expect(mapped.userObjectID == context.userObjectID)
                #expect(mapped.formAction == context.formAction)
            } else {
                Issue.record("Expected the second-factor restoration case: \(error)")
            }
        }
        let cancelled = AppScheduleSchoolSessionRestorer(restore: { throw CancellationError() })
        await #expect(throws: CancellationError.self) {
            _ = try await cancelled.restoreSchoolSession()
        }
        let timedOut = AppScheduleSchoolSessionRestorer(restore: { throw URLError(.timedOut) })
        do {
            _ = try await timedOut.restoreSchoolSession()
            Issue.record("Expected a transport timeout")
        } catch let error as URLError {
            #expect(error.code == .timedOut)
        }
    }

    @Test func scoreProjectionPreservesIdentity() {
        let course = CourseRecord(
            id: "summary-course", term: "2026-2027-1", name: "高等数学", teacher: "教师",
            classroom: "教学楼101", description: "课程备注", weeks: [1, 2, 3, 5],
            weekday: 1, startSection: 1, endSection: 2, campus: "良乡", number: "MATH",
            credit: 3.5, hour: 48, type: "必修", category: "基础", department: "学院"
        )
        let summary = ScoreCourseSummary(course: course)
        #expect(summary.id == course.id)
        #expect(summary.term == course.term)
        #expect(summary.name == course.name)
        #expect(summary.number == course.number)
        #expect(summary.creditText == "3.5")
        #expect(summary.scheduleText == "星期一 第1-2节")
        #expect(
            summary.weeksText
                == ScheduleWeekCodec.formatWeeks(course.weeks).replacingOccurrences(
                    of: ",", with: "、"))
        #expect(summary.teacher == course.teacher)
        #expect(summary.classroom == course.classroom)
        #expect(summary.campus == course.campus)
        #expect(summary.type == course.type)
        #expect(summary.description == course.description)
        #expect(summary.hourText == "48")
    }

    @Test(.timeLimit(.minutes(1))) func mineDeletionUsesTheInjectedSession() async throws {
        let transport = RecordingCommunityDeletionTransport()
        let session = CommunitySession(
            httpClient: HTTPClient(transport: transport, observer: nil),
            baseURL: try #require(URL(string: "https://example.invalid")),
            credentials: {
                CommunityCredentials(
                    identity: CommunitySessionIdentity(accountIdentifier: "test-account"),
                    cookie: "module-cookie")
            }, refresh: { _ in }
        )
        let defaults = try #require(UserDefaults(suiteName: "BIT101ModulesTests.community"))
        let dependencies = AppCommunityDependencies(
            settings: AppSettingsStore(
                defaults: defaults,
                session: { AppStorageSession(accountIdentifier: "module-community") }),
            session: session, checkLogin: { true },
            messages: GalleryMessageReadStore(
                files: PreferenceMemoryFiles(),
                storageRoot: URL(fileURLWithPath: "/preference-sync"),
                defaults: defaults,
                session: { AppStorageSession(accountIdentifier: "module-community") }
            ),
            drafts: ComposerDraftStore(
                files: AppFileSystem.files,
                applicationSupport: URL(fileURLWithPath: "/module-community"),
                session: { AppStorageSession(accountIdentifier: "module-community") },
                prepareImageData: ComposerDraftImageCompressor.compress),
            submitSuggestion: { _ in }, loadCourseCredits: { [] }
        )
        try await dependencies.mine.deletePoster(42)
        let requests = transport.requests
        #expect(requests.count == 1)
        #expect(requests.first?.httpMethod == "DELETE")
        #expect(requests.first?.url?.host == "example.invalid")
        #expect(requests.first?.url?.path == "/posters/42")
    }

    @Test func mediaProjectionPreservesOriginalThumbnail() throws {
        let original = "https://example.com/original.png"
        let thumbnail = "https://example.com/thumbnail.png"
        let images = [
            CommunityImage(mid: "both", url: original, lowUrl: thumbnail),
            CommunityImage(mid: "original", url: original, lowUrl: ""),
            CommunityImage(mid: "thumbnail", url: "", lowUrl: thumbnail),
        ]
        let projected = images.map(\.previewImage)
        #expect(projected[0].originalURL == URL(string: original))
        #expect(projected[0].thumbnailURL == URL(string: thumbnail))
        #expect(projected[1].originalURL == projected[1].thumbnailURL)
        #expect(projected[2].originalURL == projected[2].thumbnailURL)
        let request = ImagePreviewRequest(remoteImages: projected, initialIndex: 2)
        #expect(request.initialIndex == 2)
    }
}

@MainActor
private final class RecordingCommunityDeletionTransport: HTTPTransport {
    private(set) var requests: [URLRequest] = []

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let url = try #require(request.url)
        let response = try #require(
            HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (Data(), response)
    }
}

import BIT101TestSupport
import ClientCore
import Combine
import Foundation
import ScheduleContracts
import ScheduleDomain
import SchedulePorts
import StorageCore
import Testing

@testable import ScheduleFeature

@MainActor
struct ScheduleFeatureTests {
    @Test("Time slots clamp negative formatting values")
    func timeSlotFormatting() {
        #expect(TimeSlot.parseMinutes("08:30") == 510)
        #expect(TimeSlot.formatMinutes(-1) == "00:00")
        #expect(TimeSlot.formatMinutes(510) == "08:30")
    }

    @Test("DDL editor toggles completion and preserves missing ID")
    func ddlCompletionState() {
        let event = DDLEventRecord(
            id: "event",
            group: "main",
            title: "任务",
            text: "说明",
            dueAt: Date(timeIntervalSince1970: 100),
            done: false
        )

        let toggled = ScheduleDDLEditor.togglingDone(id: event.id, in: [event])
        #expect(toggled.first?.done == true)
        #expect(ScheduleDDLEditor.togglingDone(id: "missing", in: toggled) == toggled)
    }

    @Test func ddlBrowserDestinationsUseStoredMetadata() throws {
        let due = Date(timeIntervalSince1970: 1_800_000_000.75)
        let lexue = DDLEventRecord(
            id: "42@lexue.bit.edu.cn", group: "lexue", title: "作业", text: "", dueAt: due,
            done: false)
        #expect(
            lexue.browserURL?.absoluteString
                == "https://lexue.bit.edu.cn/calendar/view.php?view=day&time=1800000000")
        let eclass = DDLEventRecord(
            id: "eclass:23", group: "eclass", title: "作业", text: "", dueAt: due,
            done: false, sourceCourseIDs: [42, 99])
        #expect(
            eclass.browserURL?.absoluteString
                == "https://zy-eclass.bit.edu.cn/course/42/learning-activity/full-screen#/23")
        let restored = try JSONDecoder().decode(
            DDLEventRecord.self, from: JSONEncoder().encode(eclass))
        #expect(restored.browserURL == eclass.browserURL)
        var legacy = eclass
        legacy.sourceCourseIDs = nil
        #expect(legacy.browserURL?.absoluteString == "https://zy-eclass.bit.edu.cn/user/index")
        legacy.group = "main"
        #expect(legacy.browserURL == nil)
        var invalid = lexue
        invalid.dueAt = Date(timeIntervalSince1970: .greatestFiniteMagnitude)
        #expect(invalid.browserURL == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func courseArrangementLocationsSelection() async throws {
        let course = try editableCourse("location", weekday: 1, weeks: "1")
        var cache = ScheduleCache()
        cache.currentTerm = "term"
        cache.selectedCampusCode = "B"
        cache.selectedBuildingID = "B"
        for code in ["A", "B"] {
            cache.cachedClassroomBuildingsByCampusCode[code] = [
                .init(
                    id: code, name: "文萃" + code,
                    buildingCode: code, campusName: code, campusCode: code)
            ]
        }
        cache.courseData.store(
            .init(
                term: "term", firstDayString: "2026-09-07", courses: [course], exams: [],
                updatedAt: .distantPast))
        let repository = ScheduleRepository(
            session: { .init(accountIdentifier: "course-location") },
            load: { _ in .loaded(cache) }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let model = makeViewModel(
            repository: repository, actions: ModuleSchedulePlatformActions(),
            service: ModuleScheduleService())
        model.classroom.restoreCachedState()
        #expect(model.classroom.buildings.map(\.name) == ["文萃B"])
        #expect(model.courseArrangementBuildings.map(\.name) == ["文萃A", "文萃B"])
        var arrangements = model.courseArrangementDrafts(forCourseID: course.id)
        #expect(
            arrangements.first?.draft.buildingName == "文萃A"
                && arrangements.first?.draft.roomNumber == "101")
        arrangements[0].draft.buildingName = "文萃B"
        arrangements[0].draft.roomNumber = "202"
        try model.updateCourseArrangements(arrangements)
        #expect(model.courseState.courses.first?.classroom == "文萃B 202")
    }

    @Test(.timeLimit(.minutes(1)))
    func widgetNavigationRestoresPrimarySchedule() async throws {
        let today = ScheduleDateCodec.calendar.startOfDay(for: Date())
        let firstDay = ScheduleDateCodec.formatDate(today)
        var cache = ScheduleCache()
        cache.currentTerm = "term"
        cache.courseData.store(
            .init(term: "term", firstDayString: firstDay, courses: [], exams: [], updatedAt: today))
        cache.sharedSchedules = [
            .init(
                id: "shared", title: "分享课表",
                payload: .init(
                    currentTerm: "shared",
                    firstDayString: ScheduleDateCodec.formatDate(
                        today.addingTimeInterval(-7 * 24 * 3600)), timeTable: cache.timeTable,
                    courses: []))
        ]
        let repository = ScheduleRepository(
            session: { .init(accountIdentifier: "widget-navigation") },
            load: { _ in .loaded(cache) }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let model = makeViewModel(
            repository: repository, actions: ModuleSchedulePlatformActions(),
            service: ModuleScheduleService())
        model.selectedCourseScheduleIndex = 1
        model.selectedWeek = 10
        model.showPrimarySchedule()
        #expect(
            model.selectedCourseScheduleIndex == 0
                && model.activeCourseSchedule.currentTerm == "term")
        #expect(model.selectedWeek == model.resolvedAutomaticWeek(for: today))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func calendarNavigationOpensAnotherOffline(recovered: Bool) async throws {
        let course = try editableCourse("target", weekday: 1, weeks: "2", term: "A")
        var cache = ScheduleCache()
        cache.currentTerm = "B"
        for term in ["A", "B"] {
            cache.courseData.store(
                .init(
                    term: term, firstDayString: "2026-09-07", courses: term == "A" ? [course] : [],
                    exams: [], updatedAt: Date()))
        }
        let repository = ScheduleRepository(
            session: { .init(accountIdentifier: "calendar-navigation") },
            load: { _ in recovered ? .recovered(cache) : .loaded(cache) }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let model = makeViewModel(
            repository: repository, actions: ModuleSchedulePlatformActions(),
            service: ModuleScheduleService())
        let target = model.selectCalendarTarget(
            .init(markerID: ScheduleSystemCalendarMarkerID.course(course.id, week: 2), term: "A"))
        guard case .course(let found, let week) = target else {
            Issue.record("日历应定位已缓存学期的课程")
            return
        }
        #expect(found == course && week == 2 && model.courseState.currentTerm == "A")
        #expect(
            model.selectedCourseScheduleIndex == 0
                && model.courseState.termSchedulesByTerm["B"] != nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["session", "authentication", "denied"])
    func schoolOutagesPreserveCachedCourses(failure: String) async throws {
        let course = try editableCourse("cached", weekday: 1, weeks: "1-2", title: "已保存课程")
        var cache = ScheduleCache()
        cache.currentTerm = "term"
        cache.courseData.store(
            TermScheduleSnapshot(
                term: "term", firstDayString: "2026-09-07",
                courses: [course], exams: [], updatedAt: Date()))
        var saved: [ScheduleCache] = []
        let repository = ScheduleRepository(
            session: { AppStorageSession(accountIdentifier: "school-outage") },
            load: { _ in .loaded(cache) }, save: { value, _, _ in saved.append(value) })
        await repository.loadIfNeeded()
        let service = ModuleScheduleService()
        service.onSync = { _ in
            switch failure {
            case "session": throw ScheduleServiceError.teachingCenterSessionExpired
            case "authentication":
                throw ScheduleServiceError.authenticationFailed(
                    "认证信息无效。 [risk=ustc-token, flow=replaced]")
            default: throw ScheduleServiceError.schoolResponse("学校教务服务返回“无权访问该资源”")
            }
        }
        let model = makeViewModel(
            repository: repository, actions: ModuleSchedulePlatformActions(), service: service)
        let previousWrites = saved.count
        await model.syncSelectedTerm()
        #expect(
            model.courseState.currentTerm == "term"
                && model.courseState.courses.map(\.id) == [course.id])
        #expect(model.notice != nil && !model.isSyncingCourses && saved.count == previousWrites)
        var arrangements = model.courseArrangementDrafts(forCourseID: course.id)
        #expect(arrangements.count == 1)
        arrangements[0].draft.teacher = "本地调整教师"
        try model.updateCourseArrangements(arrangements)
        #expect(await repository.persistAndWait())
        #expect(
            model.courseState.courses.first?.teacher == "本地调整教师" && saved.count > previousWrites)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["timeout", "unpublished", "parse"])
    func courseDownloadFailureReleasesChallenge(failure: String) async throws {
        let repository = ScheduleRepository(
            session: { AppStorageSession(accountIdentifier: "verified-download") },
            load: { _ in .missing }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let service = ModuleScheduleService()
        service.challenge = BITLoginAuthenticationChallenge(
            challengeID: "verified", accessToken: "token",
            status: "waiting_sms", maskedPhone: nil, expiresIn: 300)
        let model = makeViewModel(
            repository: repository, actions: ModuleSchedulePlatformActions(), service: service)
        await model.syncCourses(term: "term")
        service.onSync = { term in
            #expect(term == "term" && model.isSyncingCourses && model.verificationChallenge == nil)
            if failure == "timeout" { throw URLError(.timedOut) }
            if failure == "unpublished" { throw ScheduleServiceError.schoolResponse("课表尚未发布") }
            throw ScheduleServiceError.invalidResponse
        }
        await model.submitVerificationCode("123456")
        #expect(
            model.verificationChallenge == nil && model.verificationError == nil
                && !model.isSyncingCourses)
        #expect(model.notice != nil && service.submittedCodes == ["123456"])
        service.onSync = nil
        service.payload = CourseSyncPayload(
            term: "term", firstDayString: "2026-09-07", sourceFirstDayString: "2026-09-07",
            normalizationOffset: 0, rawWeeksByCourse: [], courses: [], exams: [])
        await model.syncCourses(term: "term")
        #expect(
            model.verificationChallenge == nil && model.notice?.allowsDiagnostics == false
                && service.submittedCodes == ["123456"])
    }

    @Test(.timeLimit(.minutes(1))) func lockedVerifyEndsScheduleChallenge() async throws {
        let repository = ScheduleRepository(
            session: { AppStorageSession(accountIdentifier: "locked-verification") },
            load: { _ in .missing }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let service = ModuleScheduleService()
        service.challenge = BITLoginAuthenticationChallenge(
            challengeID: "locked", accessToken: "token",
            status: "waiting_captcha", maskedPhone: nil, expiresIn: 300)
        service.submissionError = .authenticationFailed("账号已被锁定 (code:1030028)")
        let model = makeViewModel(
            repository: repository, actions: ModuleSchedulePlatformActions(), service: service)
        await model.syncCourses(term: "term")
        await model.submitVerificationCode("aB12")
        #expect(model.verificationChallenge == nil && model.verificationError == nil)
        #expect(SchoolServiceFailure.from(model.notice?.underlyingError) == .accountLocked)
        await model.submitVerificationCode("aB12")
        #expect(service.submittedCodes == ["aB12"])
    }

    private func editableCourse(
        _ id: String, weekday: Int, weeks: String, title: String = "同一课程",
        sections: [Int] = [1, 2], term: String = "term"
    ) throws -> CourseRecord {
        try #require(
            ScheduleCourseEditor.adding(
                CourseDraft(
                    title: title, classroom: "文萃A101",
                    weekday: weekday, weeksText: weeks, selectedSections: sections), to: [],
                term: term, id: id
            ).first)
    }

    @Test(.timeLimit(.minutes(1)))
    func batchCourseArrangementMerges() async throws {
        for swap in [false, true] {
            for reverse in [false, true] {
                let first = try editableCourse("first", weekday: 1, weeks: "1-5")
                let second = try editableCourse("second", weekday: 2, weeks: "6-10")
                let other = try editableCourse("other", weekday: 7, weeks: "20", title: "其他课程")
                var cache = ScheduleCache()
                cache.currentTerm = "term"
                cache.courseData.store(
                    TermScheduleSnapshot(
                        term: "term", firstDayString: "2026-09-07",
                        courses: [first, second, other], exams: [], updatedAt: Date()))
                var saved: ScheduleCache?
                let repository = ScheduleRepository(
                    session: { AppStorageSession(accountIdentifier: "batch-course-edit") },
                    load: { _ in .loaded(cache) }, save: { value, _, _ in saved = value })
                await repository.loadIfNeeded()
                let model = makeViewModel(
                    repository: repository, actions: ModuleSchedulePlatformActions())
                let occurrence = model.courseArrangementDraft(for: first, week: 2)
                #expect(
                    occurrence.availableWeeks == first.weeks && occurrence.draft.weeksText == "2")
                var arrangements = model.courseArrangementDrafts(forCourseID: first.id)
                #expect(arrangements.count == 2)
                arrangements[0].draft.weekday = 2
                if swap { arrangements[1].draft.weekday = 1 }
                if reverse { arrangements.reverse() }
                try model.updateCourseArrangements(arrangements)
                #expect(await repository.persistAndWait())
                let courses = model.courseState.courses
                #expect(Set(courses.map(\.id)) == ["first", "second", "other"])
                #expect(courses.first { $0.id == "first" }?.weeks == Array(1...5))
                #expect(courses.first { $0.id == "second" }?.weeks == Array(6...10))
                #expect(courses.first { $0.id == "first" }?.weekday == 2)
                #expect(courses.first { $0.id == "second" }?.weekday == (swap ? 1 : 2))
                #expect(
                    saved?.manualCourseRulesByTerm["term"]?.flatMap(\.replacementCourses).filter {
                        $0.name == "同一课程"
                    }.count == 2)
            }
        }
    }

    @Test func occurrenceActionsFollowClickedDaySections() throws {
        let monday = try editableCourse("monday", weekday: 1, weeks: "1-5")
        let wednesday = try editableCourse("wednesday", weekday: 3, weeks: "1-5")
        let later = try editableCourse("later", weekday: 3, weeks: "6-10")
        let otherTime = try editableCourse("afternoon", weekday: 3, weeks: "1-5", sections: [5, 6])
        let courses = [monday, otherTime, later, wednesday]
        let entry = ScheduleCalendarEntry(
            id: "clicked", sourceID: wednesday.id, sourceIDs: courses.map(\.id),
            dayOfWeek: 3, startSection: 0, endSection: 2, title: "同一课程", subtitle: "",
            detailLines: [], kind: .course)
        #expect(entry.courseOccurrence(in: courses, currentWeek: 2)?.course.id == wednesday.id)
        #expect(entry.courseOccurrence(in: courses, currentWeek: 7)?.course.id == later.id)
        #expect(entry.courseOccurrence(in: courses, currentWeek: 0)?.course.id == wednesday.id)
        #expect(entry.courseOccurrence(in: courses, currentWeek: 0)?.week == 1)
        #expect(entry.courseOccurrence(in: [monday, otherTime], currentWeek: 2) == nil)
    }

    @Test func explicitEmptySections() throws {
        var draft = CourseDraft(title: "课程", weeksText: "1-5")
        #expect(try ScheduleCourseEditor.resolve(draft).startSection == 1)
        draft.selectedSections = []
        #expect(throws: Error.self) { try ScheduleCourseEditor.resolve(draft) }
        draft.selectedSections = [2, 3]
        #expect(try ScheduleCourseEditor.resolve(draft).startSection == 2)
        let original = try editableCourse("original", weekday: 1, weeks: "1-5")
        for weeks in [[], [18], [1, 18]] {
            #expect(throws: Error.self) {
                try ScheduleCourseEditor.updatingOccurrence(
                    id: original.id, weeks: weeks, with: draft, in: [original])
            }
        }
    }

    @Test(arguments: [false, true]) func manualDDLFieldsRespectTheSharedByteBudget(detail: Bool)
        throws
    {
        let limit = ScheduleCourseConstraints.maximumFieldBytes
        let within =
            String(repeating: "界", count: limit / 3) + String(repeating: "a", count: limit % 3)
        var draft = DDLDraft(title: detail ? "DDL" : within, text: detail ? within : "")
        let original = try ScheduleDDLEditor.adding(draft, to: [], id: "budget")
        #expect(original.count == 1)
        if detail { draft.text += "a" } else { draft.title += "a" }
        #expect(throws: (any Error).self) {
            try ScheduleDDLEditor.adding(draft, to: [], id: "budget")
        }
        #expect(throws: (any Error).self) {
            try ScheduleDDLEditor.updating(id: "budget", with: draft, in: original)
        }
        #expect(original.first?.title == (detail ? "DDL" : within))
    }

    @Test(arguments: [1e300, -1e300, Double(Int.min) * 60, .infinity, -.infinity, .nan])
    func ddlRemainingTimeRange(interval: Double) {
        let repository = ScheduleRepository(
            session: { AppStorageSession(accountIdentifier: "ddl-range") },
            load: { _ in .missing }, save: { _, _, _ in })
        let model = makeViewModel(repository: repository, actions: ModuleSchedulePlatformActions())
        let now = Date(timeIntervalSinceReferenceDate: 0)
        let event = DDLEventRecord(
            id: "range", group: "custom", title: "日程", text: "",
            dueAt: Date(timeIntervalSinceReferenceDate: interval), done: false)
        #expect(model.ddl.ddlRemainingText(for: event, now: now) == "截止时间超出显示范围")
        var regular = event
        regular.dueAt = now.addingTimeInterval(90_060)
        #expect(model.ddl.ddlRemainingText(for: regular, now: now) == "剩余 1天 1小时 1分钟")
        regular.dueAt = now.addingTimeInterval(-90_060)
        #expect(model.ddl.ddlRemainingText(for: regular, now: now) == "已过 1天 1小时 1分钟")
    }

    @Test(.timeLimit(.minutes(1))) func repeatingSchedulesUseDisplayedWeek() async throws {
        var cache = ScheduleCache()
        cache.currentTerm = "term"
        cache.courseData.store(
            TermScheduleSnapshot(
                term: "term", firstDayString: "2026-09-07",
                courses: [], exams: [], updatedAt: Date()))
        var saved: ScheduleCache?
        let repository = ScheduleRepository(
            session: { AppStorageSession(accountIdentifier: "repeating") },
            load: { _ in .loaded(cache) }, save: { value, _, _ in saved = value })
        await repository.loadIfNeeded()
        let model = makeViewModel(repository: repository, actions: ModuleSchedulePlatformActions())
        model.selectedWeek = 4
        #expect(model.courseDraft(for: model.selectedWeek).weeksText == "4")
        var draft = model.customScheduleDraft(for: nil)
        #expect(draft.selectedWeeks == [4])
        let weekday = ScheduleDateCodec.weekdayIndex(from: draft.date)
        draft.title = "每周活动"
        draft.beginTime = try #require(ScheduleDateCodec.parseTime("12:10"))
        draft.endTime = try #require(ScheduleDateCodec.parseTime("12:40"))
        draft.selectedWeeks = [6, 4, 5, 4]
        try model.addCustomSchedule(draft)
        #expect(await repository.persistAndWait())
        let record = try #require(saved?.customSchedules.first)
        #expect(saved?.customSchedules.count == 1)
        #expect(record.occurrenceDateStrings.count == 3)
        #expect(model.customScheduleDraft(for: record).selectedWeeks == [4, 5, 6])
        for text in record.occurrenceDateStrings {
            #expect(
                ScheduleDateCodec.weekdayIndex(
                    from: try #require(ScheduleDateCodec.parseDate(text))) == weekday)
        }
        for title in [
            "", " \n ", String(repeating: "中", count: ScheduleCourseConstraints.maximumFieldBytes),
        ] {
            var invalid = draft
            invalid.title = title
            #expect(throws: Error.self) { try model.addCustomSchedule(invalid) }
            #expect(throws: Error.self) {
                try model.updateCustomSchedule(id: record.id, draft: invalid)
            }
            #expect(model.customScheduleDraft(for: record).title == record.title)
        }
        var edit = model.customScheduleDraft(for: record)
        edit.title = "统一修改"
        edit.selectedWeeks = [5, 7]
        try model.updateCustomSchedule(id: record.id, draft: edit)
        #expect(await repository.persistAndWait())
        let updated = try #require(saved?.customSchedules.first)
        #expect(updated.id == record.id && updated.title == "统一修改")
        #expect(model.customScheduleDraft(for: updated).selectedWeeks == [5, 7])
        let decoded = try JSONDecoder().decode(
            ScheduleCache.self, from: JSONEncoder().encode(try #require(saved)))
        #expect(decoded.customSchedules == saved?.customSchedules)
        var empty = edit
        empty.selectedWeeks = []
        #expect(throws: Error.self) { try model.updateCustomSchedule(id: record.id, draft: empty) }
        try model.deleteCustomSchedule(id: record.id)
        #expect(await repository.persistAndWait())
        #expect(saved?.customSchedules.isEmpty == true)
    }

    private func makeViewModel(
        repository: ScheduleRepository, actions: any SchedulePlatformActions,
        service: ModuleScheduleService = ModuleScheduleService()
    ) -> ScheduleViewModel {
        return ScheduleViewModel(
            service: service,
            repository: repository,
            ddlService: service,
            classroomService: service,
            platformActions: actions,
            virtualNetworkLikely: { true },
            newCustomScheduleDraft: { CustomScheduleDraft() }
        )
    }

    @Test(.timeLimit(.minutes(1))) func scheduleSelectionFollowsReload() async {
        let payload = ScheduleExportPayload(
            currentTerm: "term", firstDayString: "2026-09-07", timeTable: TimeSlot.default,
            courses: [])
        var cache = ScheduleCache()
        cache.sharedSchedules = [
            SharedScheduleRecord(id: "z", title: "Z", payload: payload),
            SharedScheduleRecord(id: "a", title: "A", payload: payload),
        ]
        let repository = ScheduleRepository(
            session: { AppStorageSession(accountIdentifier: "selection") },
            load: { _ in .loaded(cache) }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let model = makeViewModel(repository: repository, actions: ModuleSchedulePlatformActions())
        model.selectedCourseScheduleIndex = 1
        cache.sharedSchedules.reverse()
        await model.reloadFromDisk()
        #expect(model.activeCourseSchedule.id == "z")
        #expect(model.selectedCourseScheduleIndex == 2)
        repository.courseState.sharedSchedules.reverse()
        #expect(model.activeCourseSchedule.id == "z")
        #expect(model.selectedCourseScheduleIndex == 1)
        repository.courseState.sharedSchedules.removeAll { $0.id == "z" }
        #expect(model.activeCourseSchedule.isPrimary)
        #expect(model.selectedCourseScheduleIndex == 0)
    }

    @Test func weekFollowsSuppliedClockAcrossWeekBoundary() throws {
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
        initial.cloudSyncBaselineRecordTag = "baseline"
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
        #expect(saved?.cloudSyncBaselineRecordTag == "baseline")
        #expect(
            ScheduleSettingsSnapshot(
                courses: repository.courseState, preferences: repository.presentationPreferences,
                sync: repository.syncState
            ).showSaturday == false)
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
        let gate = AsyncStream<Void>.makeStream()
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
                var iterator = gate.stream.makeAsyncIterator()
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
        gate.continuation.yield(())
        gate.continuation.finish()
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

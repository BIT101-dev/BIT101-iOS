import BIT101TestSupport
import Foundation
import ScheduleDomain
import ScheduleInfrastructure
import StorageCore
import Testing

@testable import ScheduleFeature

@MainActor
struct ScheduleTimeTableTests {
    @Test func sharingScheduledCoursesKeepsCoursesInCache() throws {
        let scheduled = try #require(
            ScheduleCourseEditor.adding(
                CourseDraft(title: "已排课程", weeksText: "1"),
                to: [], term: "term", id: "scheduled"
            ).first)
        var object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(scheduled)) as? [String: Any])
        object["id"] = "pending"
        object["name"] = "待排课程"
        object["weeks"] = [] as [Int]
        for field in ["weekday", "startSection", "endSection"] { object[field] = 0 }
        let pending = try JSONDecoder().decode(
            CourseRecord.self, from: JSONSerialization.data(withJSONObject: object))
        var cache = ScheduleCache()
        cache.currentTerm = "term"
        cache.courseData.store(
            .init(
                term: "term", firstDayString: "2026-09-07", courses: [scheduled, pending],
                exams: [], updatedAt: .distantPast))
        let code = try ScheduleShareCodeCodec.encodeLatest(cache: cache)
        let restored = try ScheduleShareCodeCodec.decode(code, using: cache)
        #expect(restored.courses.map(\.name) == [scheduled.name])
        #expect(cache.courses == [scheduled, pending])
        let malformed = scheduled.replacingWeeks([])
        #expect(throws: ScheduleShareCodeError.self) {
            try ScheduleShareCodeCodec.encodeLatest(courses: [scheduled, malformed])
        }
    }

    @Test(
        .timeLimit(.minutes(1)), arguments: [false, true],
        ["ddl", "custom", "shared", "rules", "presentation", "course", "json"])
    func damagedBlocksReset(legacy: Bool, block: String) async throws {
        let courses = try ScheduleCourseEditor.adding(
            CourseDraft(title: "已有课表", weekday: 1, weeksText: "1-4"),
            to: [], term: "term", id: "course")
        var cache = ScheduleCache()
        cache.currentTerm = "term"
        cache.courseData.store(
            .init(
                term: "term", firstDayString: "2026-09-07", courses: courses,
                exams: [], updatedAt: Date(timeIntervalSince1970: 100)))
        var root = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(cache)) as? [String: Any])
        var course = try #require(root["courseData"] as? [String: Any])
        let courseKey = [
            "custom": "customSchedules", "shared": "sharedSchedules",
            "rules": "manualCourseRulesByTerm", "course": "schedulesByTerm",
        ][block]
        if let courseKey { course[courseKey] = "damaged" }
        root["courseData"] = course
        if block == "ddl" { root["ddlData"] = ["ddlEvents": "damaged"] }
        if block == "presentation" { root["presentation"] = ["showSaturday": "damaged"] }
        if legacy {
            var flat: [String: Any] = ["storedCourseScheduleParserVersion": 2]
            for key in ["courseData", "ddlData", "presentation"] {
                flat.merge(try #require(root[key] as? [String: Any])) { _, value in value }
            }
            flat["termSchedulesByTerm"] = flat.removeValue(forKey: "schedulesByTerm")
            root = flat
        }
        let bytes =
            block == "json"
            ? Data("{damaged".utf8) : try JSONSerialization.data(withJSONObject: root)
        let files = ModuleScoreFiles()
        let account = AppStorageSession(accountIdentifier: "block-reset")
        let store = SchedulePersistenceStore(
            files: files, storageRoot: URL(fileURLWithPath: "/block-reset"),
            userStateMatches: { _, _ in true })
        let url = store.cacheFileURL(for: account.accountStorageIdentifier)
        try files.writeData(bytes, to: url, options: .atomic)
        let result = await store.load(for: account)
        if block == "json" {
            #expect(result.isUnreadable)
            #expect(try files.readData(at: url) == bytes)
            return
        }
        let restored = try #require(result.cacheIfReadable)
        #expect(restored.isValidForPersistence)
        #expect(restored.courses == (block == "course" ? [] : courses))
        #expect(try files.readData(at: url) == bytes)
        #expect(await store.load(for: account).cacheIfReadable?.courseData == restored.courseData)
        #expect(try files.readData(at: url) == bytes)
    }

    @Test(.timeLimit(.minutes(1))) func unselectedCachedTermCourses() async throws {
        let courses = try ScheduleCourseEditor.adding(
            CourseDraft(title: "已有课表", weekday: 1, weeksText: "1-4"),
            to: [], term: "term", id: "course")
        var cache = ScheduleCache()
        cache.courseData.store(
            .init(
                term: "term", firstDayString: "2026-09-07", courses: courses, exams: [],
                updatedAt: .distantPast))
        let files = ModuleScoreFiles()
        let account = AppStorageSession(accountIdentifier: "cached-term")
        let store = SchedulePersistenceStore(
            files: files, storageRoot: URL(fileURLWithPath: "/cached-term"),
            userStateMatches: { _, _ in true })
        let url = store.cacheFileURL(for: account.accountStorageIdentifier)
        try files.writeData(JSONEncoder().encode(cache), to: url, options: .atomic)
        let restored = try #require(await store.load(for: account).cacheIfReadable)
        #expect(restored.currentTerm == "term" && restored.courses == courses)
        #expect(
            SchedulePersistenceStore.decodeCache(try files.readData(at: url)).cacheIfReadable?
                .currentTerm == "")
    }

    @Test func touchingSectionEndpointsRoundTripCache() throws {
        let slots = [
            TimeSlot(id: 1, start: "08:00", end: "08:45"),
            TimeSlot(id: 2, start: "08:45", end: "09:30"),
        ]
        #expect(TimeSlot.isValidTable(slots))
        #expect(slots[0].endMinutes == slots[1].startMinutes)
        try ScheduleExportPayload(
            currentTerm: "term", firstDayString: "2026-09-07", timeTable: slots, courses: []
        ).validate()
        var cache = ScheduleCache()
        cache.timeTable = slots
        let decoded = try #require(
            SchedulePersistenceStore.decodeCache(try JSONEncoder().encode(cache)).cacheIfReadable)
        #expect(decoded.timeTable == slots)
    }

    @Test(.timeLimit(.minutes(1))) func coursesKeepTimeTableEditingAvailable() async throws {
        let scheduled = try #require(
            try ScheduleCourseEditor.adding(
                CourseDraft(title: "待排课程", weeksText: "1"),
                to: [], term: "term", id: "pending"
            ).first)
        var object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(scheduled)) as? [String: Any])
        object["weeks"] = [] as [Int]
        for field in ["weekday", "startSection", "endSection"] { object[field] = 0 }
        let pending = try JSONDecoder().decode(
            CourseRecord.self, from: JSONSerialization.data(withJSONObject: object))
        var cache = ScheduleCache()
        cache.currentTerm = "term"
        cache.courseData.store(
            .init(
                term: "term", firstDayString: "", courses: [pending], exams: [], updatedAt: Date()))
        let repository = ScheduleRepository(
            session: { .init(accountIdentifier: "pending") },
            load: { _ in .loaded(cache) }, save: { _, _, _ in })
        await repository.loadIfNeeded()
        let service = ModuleScheduleService()
        let model = ScheduleViewModel(
            service: service, repository: repository, ddlService: service,
            classroomService: service, platformActions: ModuleSchedulePlatformActions(),
            newCustomScheduleDraft: { .init() })
        try model.setTimeTable(from: "08:00,08:45")
        #expect(await repository.persistAndWait())
        #expect(repository.persistenceSnapshot.courses == [pending])
        #expect(
            repository.persistenceSnapshot.timeTable == [.init(id: 1, start: "08:00", end: "08:45")]
        )
    }

    @Test(.timeLimit(.minutes(1))) func schoolCoursesArrivingPreserveSnapshot() async throws {
        var cache = ScheduleCache()
        cache.currentTerm = "term"
        var writes = 0
        let repository = ScheduleRepository(
            session: { .init(accountIdentifier: "school-slots") },
            load: { _ in .loaded(cache) }, save: { _, _, _ in writes += 1 })
        await repository.loadIfNeeded()
        let service = ModuleScheduleService()
        let incoming = try ScheduleCourseEditor.adding(
            CourseDraft(title: "晚间课程", weeksText: "1", selectedSections: [11, 12]),
            to: [], term: "term", id: "school")
        service.onSync = { _ in
            CourseSyncPayload(
                term: "term", firstDayString: "2026-09-07",
                sourceFirstDayString: "2026-09-07", normalizationOffset: 0,
                rawWeeksByCourse: incoming.map(\.weeks),
                courses: incoming, exams: [])
        }
        let model = ScheduleViewModel(
            service: service, repository: repository, ddlService: service,
            classroomService: service, platformActions: ModuleSchedulePlatformActions(),
            newCustomScheduleDraft: { .init() })
        try model.setTimeTable(from: "08:00,08:45")
        #expect(await repository.persistAndWait())
        let writesBeforeSync = writes
        await model.syncCourses(term: "term")
        #expect(writes > writesBeforeSync && repository.persistenceSnapshot.courses == incoming)
        #expect(
            repository.persistenceSnapshot.timeTable == [.init(id: 1, start: "08:00", end: "08:45")]
        )
        #expect(model.notice?.title == "课表已更新")
        #expect(!repository.persistenceSnapshot.allActiveCoursesMatchTimeTable)
        try model.setTimeTable(
            from: TimeSlot.default.map { "\($0.start),\($0.end)" }.joined(separator: "\n"))
        #expect(await repository.persistAndWait())
        #expect(repository.persistenceSnapshot.allActiveCoursesMatchTimeTable)
    }

    @Test(.timeLimit(.minutes(1))) func extraCourseSectionsPersistSnapshot() async throws {
        let files = ModuleScoreFiles()
        let store = SchedulePersistenceStore(
            files: files, storageRoot: URL(fileURLWithPath: "/time-table"),
            userStateMatches: { _, _ in true })
        let account = AppStorageSession(accountIdentifier: "sections")
        let cache = ScheduleCache()
        let saved = try #require(
            await store.write(
                cache, accountIdentifier: account.accountStorageIdentifier,
                legacyAccountIdentifier: account.legacyAccountDirectoryNameForMigration,
                source: .cloud, expectedUpdatedAt: nil))
        var extended = saved
        extended.currentTerm = "term"
        extended.timeTable = [.init(id: 1, start: "08:00", end: "08:45")]
        let courses = try ScheduleCourseEditor.adding(
            CourseDraft(title: "晚间课程", weeksText: "1", selectedSections: [12]),
            to: [], term: "term", id: "course")
        extended.courseData.store(
            .init(term: "term", firstDayString: "", courses: courses, exams: [], updatedAt: Date()))
        let persisted = try #require(
            await store.write(
                extended, accountIdentifier: account.accountStorageIdentifier,
                legacyAccountIdentifier: account.legacyAccountDirectoryNameForMigration,
                source: .local,
                expectedUpdatedAt: saved.updatedAt))
        #expect(persisted.courses == courses)
        #expect(persisted.timeTable == [.init(id: 1, start: "08:00", end: "08:45")])
    }

    @Test(.timeLimit(.minutes(1))) func classroomCalculatorRunsInBackground() async {
        let result = await Self.backgroundClassrooms()
        #expect(result.count == 5_000 && result.allSatisfy(\.isFreeNow))
    }

    @concurrent
    private static func backgroundClassrooms() async -> [ClassroomAvailability] {
        ClassroomAvailabilityCalculator.availabilities(
            records: (0..<10_000).map {
                ClassroomRecord(
                    id: String($0), name: String($0), busyTimeCodes: $0.isMultiple(of: 2) ? [1] : []
                )
            },
            timeTable: [TimeSlot(id: 1, start: "08:00", end: "08:45")], selectedSections: [],
            nowMinutes: 8 * 60)
    }
    @Test(arguments: ["invalid", "reverse", "overlap", "id", "order", "start", "gap"])
    func invalidTablesFailAtCacheAndShareBorders(kind: String) throws {
        let first = TimeSlot(id: 1, start: "08:00", end: "08:45")
        let second: TimeSlot
        switch kind {
        case "invalid": second = .init(id: 2, start: "bad", end: "09:45")
        case "reverse": second = .init(id: 2, start: "10:00", end: "09:45")
        case "overlap": second = .init(id: 2, start: "08:30", end: "09:45")
        case "id": second = .init(id: 0, start: "09:00", end: "09:45")
        case "start": second = .init(id: 2, start: "09:00", end: "09:45")
        case "gap": second = .init(id: 3, start: "09:00", end: "09:45")
        default: second = .init(id: 1, start: "09:00", end: "09:45")
        }
        var cache = ScheduleCache()
        cache.timeTable = kind == "start" ? [second] : [first, second]
        let payload = ScheduleExportPayload(
            currentTerm: "", firstDayString: "", timeTable: cache.timeTable, courses: [])
        #expect(throws: ScheduleShareCodeError.self) { try payload.validate() }
        #expect(SchedulePersistenceStore.decodeCache(try JSONEncoder().encode(cache)).isUnreadable)
        let legacy = try JSONSerialization.data(withJSONObject: [
            "timeTable": cache.timeTable.map {
                ["id": $0.id, "start": $0.start, "end": $0.end] as [String: Any]
            }
        ])
        #expect(SchedulePersistenceStore.decodeCache(legacy).isUnreadable)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["school", "manual", "shared"])
    func extraSectionCachedCoursesLoadDirectly(source: String) async throws {
        let files = ModuleScoreFiles()
        let store = SchedulePersistenceStore(
            files: files, storageRoot: URL(fileURLWithPath: "/time-table"),
            userStateMatches: { _, _ in true })
        let account = AppStorageSession(accountIdentifier: "extra-sections")
        let courses = try ScheduleCourseEditor.adding(
            CourseDraft(title: "晚间课程", weeksText: "1", selectedSections: [7]),
            to: [], term: "term", id: "course")
        var cache = ScheduleCache()
        cache.currentTerm = "term"
        let slots = Array(TimeSlot.default.prefix(6))
        if source == "shared" {
            cache.sharedSchedules = [
                .init(
                    id: "shared", title: "分享课表",
                    payload: .init(
                        currentTerm: "term", firstDayString: "", timeTable: slots, courses: courses)
                )
            ]
        } else {
            cache.timeTable = slots
            if source == "manual" {
                cache.manualCourseRulesByTerm = [
                    "term": [
                        .init(
                            id: "rule", sourceIdentity: "course", sourceCourses: [],
                            replacementCourses: courses)
                    ]
                ]
            } else {
                cache.courseData.store(
                    .init(
                        term: "term", firstDayString: "", courses: courses, exams: [],
                        updatedAt: Date()))
            }
        }
        let bytes = try JSONEncoder().encode(cache)
        let url = store.cacheFileURL(for: account.accountStorageIdentifier)
        try files.writeData(bytes, to: url, options: .atomic)
        let repository = ScheduleRepository(
            session: { account }, load: { await store.load(for: $0) },
            save: { cache, source, _ in
                guard
                    await store.write(
                        cache, accountIdentifier: account.accountStorageIdentifier,
                        legacyAccountIdentifier: account.legacyAccountDirectoryNameForMigration,
                        source: source, expectedUpdatedAt: nil) != nil
                else { throw CocoaError(.fileWriteUnknown) }
            })
        await repository.loadIfNeeded()
        #expect(repository.isWritable && !repository.requiresRecoveryConfirmation)
        #expect(await store.load(for: account).cacheIfReadable?.isValidForPersistence == true)
    }

    @Test(.timeLimit(.minutes(1))) func dayBorderHasOneSpec() async throws {
        let slots = [TimeSlot(id: 1, start: "23:00", end: "24:00")]
        #expect(TimeSlot.isValidTable(slots))
        try ScheduleExportPayload(
            currentTerm: "", firstDayString: "", timeTable: slots, courses: []
        ).validate()
        var cache = ScheduleCache()
        cache.currentTerm = "term"
        let courses = try ScheduleCourseEditor.adding(
            CourseDraft(title: "课程", weeksText: "1", selectedSections: [2]),
            to: [], term: "term", id: "course")
        cache.manualCourseRulesByTerm = [
            "term": [
                .init(
                    id: "rule", sourceIdentity: "", sourceCourses: [], replacementCourses: courses)
            ]
        ]
        var writes = 0
        let repository = ScheduleRepository(
            session: { AppStorageSession(accountIdentifier: "time-table") },
            load: { _ in .loaded(cache) }, save: { _, _, _ in writes += 1 })
        await repository.loadIfNeeded()
        let service = ModuleScheduleService()
        let model = ScheduleViewModel(
            service: service, repository: repository, ddlService: service,
            classroomService: service, platformActions: ModuleSchedulePlatformActions(),
            newCustomScheduleDraft: { .init() })
        #expect(throws: Error.self) { try model.setTimeTable(from: "23:00,24:00") }
        #expect(repository.persistenceSnapshot.timeTable == TimeSlot.default && writes == 0)
        #expect(repository.persistenceSnapshot.courses == courses)
        repository.courseState.manualCourseRulesByTerm = [:]
        try model.setTimeTable(from: "23:00,24:00")
        #expect(repository.persistenceSnapshot.timeTable == slots)
    }

    @Test(.timeLimit(.minutes(1)))
    func smartTimeColumnModesAndResets() throws {
        let morningCourses = try ScheduleCourseEditor.adding(
            CourseDraft(
                title: "高数",
                weekday: 1,
                startSection: 1,
                endSection: 2,
                weeksText: "1"
            ),
            to: [],
            term: "2026-2027-1",
            id: "morning"
        )
        let primaryCourses = try ScheduleCourseEditor.adding(
            CourseDraft(
                title: "大物",
                weekday: 1,
                startSection: 3,
                endSection: 4,
                weeksText: "1"
            ),
            to: morningCourses,
            term: "2026-2027-1",
            id: "second"
        )
        let sharedCourses = try ScheduleCourseEditor.adding(
            CourseDraft(
                title: "英语",
                weekday: 2,
                startSection: 1,
                endSection: 2,
                weeksText: "1"
            ),
            to: [],
            term: "2026-2027-1",
            id: "shared-course"
        )
        let primary = ScheduleViewModel.CourseScheduleVariant(
            id: "primary",
            title: "我的课表",
            isPrimary: true,
            importedAt: nil,
            sharedAt: nil,
            currentTerm: "2026-2027-1",
            firstDayString: "2026-09-07",
            timeTable: TimeSlot.default,
            courses: primaryCourses,
            exams: [],
            customSchedules: []
        )
        let shared = ScheduleViewModel.CourseScheduleVariant(
            id: "shared-1",
            title: "同学课表",
            isPrimary: false,
            importedAt: nil,
            sharedAt: nil,
            currentTerm: "2026-2027-1",
            firstDayString: "2026-09-07",
            timeTable: TimeSlot.default,
            courses: sharedCourses,
            exams: [],
            customSchedules: []
        )
        let schedules = [primary, shared]
        let slot1 = TimeSlot.default[0]

        func makeDate(_ day: String, hour: Int, minute: Int) throws -> Date {
            let base = try #require(ScheduleDateCodec.parseDate(day))
            return try #require(
                ScheduleDateCodec.calendar.date(
                    bySettingHour: hour, minute: minute, second: 0, of: base))
        }

        var state = ScheduleTimeColumnState()
        let t0759 = try makeDate("2026-09-07", hour: 7, minute: 59)
        state.observeTimeChange(schedules: schedules, now: t0759)
        #expect(state.resolvedMode(for: primary, now: t0759) == .startTime)
        #expect(
            ScheduleTimeColumnMode.startTime.accessibilityLabel(section: 1, slot: slot1)
                == "第1节，上课时间08:00"
        )
        #expect(
            ScheduleTimeColumnMode.endTime.accessibilityLabel(section: 1, slot: slot1)
                == "第1节，下课时间08:45"
        )

        let t0800 = try makeDate("2026-09-07", hour: 8, minute: 0)
        state.observeTimeChange(schedules: schedules, now: t0800)
        #expect(state.resolvedMode(for: primary, now: t0800) == .endTime)
        #expect(state.resolvedMode(for: shared, now: t0800) == .startTime)

        let t0847 = try makeDate("2026-09-07", hour: 8, minute: 47)
        state.observeTimeChange(schedules: schedules, now: t0847)
        #expect(state.resolvedMode(for: primary, now: t0847) == .endTime)

        state.toggle(for: primary, now: t0847)
        state.toggle(for: shared, now: t0847)
        #expect(state.resolvedMode(for: primary, now: t0847) == .startTime)
        #expect(state.resolvedMode(for: shared, now: t0847) == .endTime)

        let t0910 = try makeDate("2026-09-07", hour: 9, minute: 10)
        state.observeTimeChange(schedules: schedules, now: t0910)
        #expect(state.resolvedMode(for: primary, now: t0910) == .startTime)
        #expect(state.resolvedMode(for: shared, now: t0910) == .endTime)

        let t0935 = try makeDate("2026-09-07", hour: 9, minute: 35)
        state.observeTimeChange(schedules: schedules, now: t0935)
        #expect(state.resolvedMode(for: primary, now: t0935) == .startTime)
        #expect(state.resolvedMode(for: shared, now: t0935) == .endTime)

        let t0955 = try makeDate("2026-09-07", hour: 9, minute: 55)
        state.observeTimeChange(schedules: schedules, now: t0955)
        #expect(state.resolvedMode(for: primary, now: t0955) == .endTime)
        #expect(state.resolvedMode(for: shared, now: t0955) == .endTime)

        state.toggle(for: primary, now: t0955)
        #expect(state.resolvedMode(for: primary, now: t0955) == .startTime)
        state.reset()
        #expect(state.resolvedMode(for: primary, now: t0955) == .endTime)
        #expect(state.resolvedMode(for: shared, now: t0955) == .startTime)

        state.toggle(for: shared, now: t0955)
        #expect(state.resolvedMode(for: shared, now: t0955) == .endTime)
        let nextDay = try makeDate("2026-09-08", hour: 7, minute: 30)
        state.observeTimeChange(schedules: schedules, now: nextDay)
        #expect(state.resolvedMode(for: shared, now: nextDay) == .startTime)
    }

    @Test(.timeLimit(.minutes(1)))
    func syncToleratesMissingFirstDayAndConflict() async throws {
        var cache = ScheduleCache()
        cache.currentTerm = "2026-2027-1"
        let colliding = try ScheduleCourseEditor.adding(
            CourseDraft(title: "高数", weeksText: "1", selectedSections: [1, 2]),
            to: [], term: "2026-2027-1", id: "dup-id")
        cache.courseData.store(
            .init(
                term: "2026-2027-1", firstDayString: "2026-09-07", courses: [], exams: [],
                updatedAt: Date()))
        cache.manualCourseRulesByTerm["2026-2027-1"] = [
            .init(
                id: "local-add", sourceIdentity: "", sourceCourses: [],
                replacementCourses: colliding)
        ]
        var writes = 0
        let repository = ScheduleRepository(
            session: { .init(accountIdentifier: "avail-sync") },
            load: { _ in .loaded(cache) }, save: { _, _, _ in writes += 1 })
        await repository.loadIfNeeded()
        let service = ModuleScheduleService()
        service.onSync = { _ in
            CourseSyncPayload(
                term: "2026-2027-1", firstDayString: "", sourceFirstDayString: "",
                normalizationOffset: 0, rawWeeksByCourse: colliding.map(\.weeks),
                courses: colliding, exams: [],
                warnings: ["课程已更新，校历首周日期暂不可用，日期标尺待恢复。"])
        }
        let model = ScheduleViewModel(
            service: service, repository: repository, ddlService: service,
            classroomService: service, platformActions: ModuleSchedulePlatformActions(),
            newCustomScheduleDraft: { .init() })
        await model.syncCourses(term: "2026-2027-1")
        #expect(writes > 0 && repository.persistenceSnapshot.courses == colliding)
        #expect(repository.persistenceSnapshot.firstDayString == "2026-09-07")
        #expect(repository.persistenceSnapshot.manualCourseRulesByTerm["2026-2027-1"] == nil)
        #expect(model.notice?.title == "课表已更新")
    }
}

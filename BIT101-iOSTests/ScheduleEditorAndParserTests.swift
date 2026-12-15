import EventKit
import Foundation
import ScheduleModels
import Testing

@testable import BIT101_iOS
@testable import CourseFeature
@testable import ScheduleDomain
@testable import ScheduleFeature
@testable import ScheduleInfrastructure

@Suite("Course row schedule parsing")
struct CourseScheduleRowParserTests {
    @Test(arguments: [
        ("1-16周(单)", [1, 3, 5, 7, 9, 11, 13, 15]),
        ("1-16周（双）", [2, 4, 6, 8, 10, 12, 14, 16]),
        ("1-16(单周)", [1, 3, 5, 7, 9, 11, 13, 15]),
        ("1-16（双）周", [2, 4, 6, 8, 10, 12, 14, 16]),
        ("1-16周 双周", [2, 4, 6, 8, 10, 12, 14, 16]),
        ("1-8周(单),10-16周(双)", [1, 3, 5, 7, 10, 12, 14, 16]),
    ])
    func schoolRowsAndDescriptionsPreserveOdd(preset: (String, [Int])) throws {
        let (text, expected) = preset
        let row: [String: Any] = [
            "XNXQDM": "term", "KCM": "单双周课程", "KCH": "parity",
            "JASMC": "文萃楼M227", "SKXQ": 4, "KSJC": 6, "JSJC": 9,
            "SKZC": String(repeating: "1", count: 16), "ZCMC": text,
            "YPSJDD": text + " 星期四 6-9节 文萃楼M227",
        ]
        let data = try JSONSerialization.data(withJSONObject: [
            "datas": ["cxxszhxqkb": ["rows": [row]]]
        ])
        let course = try #require(
            JSONDecoder().decode(CourseResponse.self, from: data).courseRecords.first)
        #expect(course.weeks == expected)
        let stale = course.replacingWeeks(Array(1...16))
        #expect(CourseScheduleRowParser.narrowedCourses([stale]).first?.weeks == expected)
        #expect(SmallTermWeekNormalizer.weeksDescribed(in: text) == Set(expected))
    }

    @Test(arguments: [false, true])
    func sparseSchoolFlags(even: Bool) throws {
        let expected = Array(1...16).filter { $0.isMultiple(of: 2) == even }
        let row: [String: Any] = [
            "XNXQDM": "term", "KCM": "单双周课程", "KCH": "parity",
            "JASMC": "文萃楼M227", "SKXQ": 4, "KSJC": 6, "JSJC": 9,
            "SKZC": (1...16).map { expected.contains($0) ? "1" : "0" }.joined(), "ZCMC": "1-16周",
            "YPSJDD": "1-16周(\(even ? "双" : "单")) 星期四 6-9节 文萃楼M227",
        ]
        let data = try JSONSerialization.data(withJSONObject: [
            "datas": ["cxxszhxqkb": ["rows": [row]]]
        ])
        let course = try #require(
            JSONDecoder().decode(CourseResponse.self, from: data).courseRecords.first)
        #expect(course.weeks == expected)
        let stale = course.replacingWeeks(Array(1...16))
        var cache = ScheduleCache()
        cache.currentTerm = "term"
        cache.courseData.store(
            TermScheduleSnapshot(
                term: "term", firstDayString: "2026-09-07",
                courses: [stale], exams: [], updatedAt: .distantPast))
        let replacement = try ScheduleCourseEditor.updatingArrangements(
            [
                (
                    stale.id,
                    CourseDraft(
                        title: "手动调课", weekday: 2, startSection: 6, endSection: 9,
                        weeksText: even ? "2,4" : "1,3")
                )
            ], in: [stale])
        ScheduleCourseEditor.updateCourseEditCache(
            in: &cache, previousCourses: [stale], currentCourses: replacement)
        let restored = try JSONDecoder().decode(
            ScheduleCache.self, from: JSONEncoder().encode(cache))
        #expect(restored.courseData.schoolCourses(for: "term").first?.weeks == expected)
        #expect(restored.courses == replacement)
        #expect(
            restored.manualCourseRulesByTerm["term"]?.first?.sourceCourses.first?.weeks == expected)
        #expect(
            try JSONDecoder().decode(ScheduleCache.self, from: JSONEncoder().encode(restored))
                .courseData == restored.courseData)
    }

    @Test("Duplicate school course rows keep unique identities")
    func deduplicatesAndDisambiguatesSchoolRows() throws {
        let first: [String: Any] = [
            "XNXQDM": "2026-2027-1", "KCM": "综合实验", "KCH": "LAB101", "SKJS": "张老师",
            "JASMC": "实验楼101", "SKXQ": 2, "KSJC": 11, "JSJC": 14,
            "SKZC": "1100", "ZCMC": "1-2周",
        ]
        let coTaught: [String: Any] = [
            "XNXQDM": "2026-2027-1", "KCM": "综合实验", "KCH": "LAB101", "SKJS": "李老师",
            "JASMC": "实验楼101", "SKXQ": 2, "KSJC": 11, "JSJC": 14,
            "SKZC": "1100", "ZCMC": "1-2周",
        ]
        let data = try JSONSerialization.data(withJSONObject: [
            "datas": ["cxxszhxqkb": ["rows": [first, first, coTaught]]]
        ])
        let courses = try JSONDecoder().decode(CourseResponse.self, from: data).courseRecords
        #expect(courses.count == 2)
        #expect(Set(courses.map(\.id)).count == 2)
        #expect(courses.map(\.teacher) == ["张老师", "李老师"])
    }

    @Test("School row weeks and identities come from ZCMC")
    func decodesRowSpecificWeeksFromCourseResponse() throws {
        let data = Data(
            """
            {
                "datas": {
                    "cxxszhxqkb": {
                        "rows": [
                            {
                                "XNXQDM": "2026-2027-1",
                                "KCM": "文献检索",
                                "KCH": "100960001",
                                "JASMC": "文萃楼M227",
                                "SKXQ": 4,
                                "KSJC": 6,
                                "JSJC": 9,
                                "SKZC": "001000000000000000000",
                                "ZCMC": "-1周",
                                "YPSJDD": "-2周 星期四 6-9节 文萃楼M227,-1周 星期四 6-9节 文萃楼M227"
                            },
                            {
                                "XNXQDM": "2026-2027-1",
                                "KCM": "文献检索",
                                "KCH": "100960001",
                                "JASMC": "文萃楼M227",
                                "SKXQ": 4,
                                "KSJC": 6,
                                "JSJC": 9,
                                "SKZC": "010000000000000000000",
                                "ZCMC": "-2周",
                                "YPSJDD": "-2周 星期四 6-9节 文萃楼M227,-1周 星期四 6-9节 文萃楼M227"
                            }
                        ]
                    }
                }
            }
            """.utf8)
        let response = try JSONDecoder().decode(CourseResponse.self, from: data)
        let courses = response.courseRecords

        #expect(courses.map(\.weeks) == [[-1], [-2]])
        #expect(Set(courses.map(\.id)).count == 2)

        let evidenceCourses =
            courses + [
                makeCourse(
                    id: "evidence-a",
                    description: "1-2周 星期一",
                    weeks: [1, 2],
                    weekday: 1
                ),
                makeCourse(
                    id: "evidence-b",
                    description: "1-2周 星期二",
                    weeks: [1, 2],
                    weekday: 2
                ),
            ]
        let normalized = SmallTermWeekNormalizer.normalize(
            term: "2026-2027-1",
            firstDayString: "2026-08-31",
            courses: evidenceCourses,
            rawWeeksByCourse: [[-1], [-2], [4, 5], [4, 5]]
        )

        #expect(normalized.offset == 3)
        #expect(normalized.firstDayString == "2026-09-21")
        #expect(normalized.courses.prefix(2).map(\.weeks) == [[-1], [-2]])
    }

    @Test("Aggregated descriptions keep only the row's matching weeks")
    func narrowsWeeksToMatchingRow() {
        let description =
            "-2周 星期四 6-9节 文萃楼M227,-1周 星期四 6-9节 文萃楼M227,-1周 星期二 6-9节 文萃楼M227,-1周 星期五 6-9节 文萃楼M227"
        let courses = [
            makeCourse(id: "tue", description: description, weeks: [-2, -1], weekday: 2),
            makeCourse(id: "thu", description: description, weeks: [-2, -1], weekday: 4),
            makeCourse(id: "fri", description: description, weeks: [-2, -1], weekday: 5),
        ]

        let narrowed = CourseScheduleRowParser.narrowedCourses(courses)

        #expect(narrowed[0].weeks == [-1])
        #expect(narrowed[1].weeks == [-2, -1])
        #expect(narrowed[2].weeks == [-1])
    }

    @Test("Negative week description wins over shifted raw flag")
    func restoresNegativeWeekFromDescription() {
        let course = makeCourse(
            id: "negative",
            description: "-2周 星期三 6-9节 文萃楼M227",
            weeks: [-1],
            weekday: 3
        )

        let narrowed = CourseScheduleRowParser.narrowedCourses([course])

        #expect(narrowed[0].weeks == [-2])
    }

    private func makeCourse(
        id: String,
        description: String,
        weeks: [Int],
        weekday: Int
    ) -> CourseRecord {
        CourseRecord(
            id: id,
            term: "2026-2027-1",
            name: "文献检索",
            teacher: "",
            classroom: "文萃楼M227",
            description: description,
            weeks: weeks,
            weekday: weekday,
            startSection: 6,
            endSection: 9,
            campus: "",
            number: "100960001",
            credit: 1,
            hour: 16,
            type: "",
            category: "",
            department: ""
        )
    }
}

@Suite("Schedule course editing")
struct ScheduleCourseEditorTests {
    @Test("Week ranges accept Chinese punctuation, deduplicate and sort")
    func parsesWeekRanges() throws {
        #expect(try ScheduleCourseEditor.parseWeeks("3，1-2, 2,5-6") == [1, 2, 3, 5, 6])
        #expect(ScheduleWeekCodec.formatWeeks([6, 2, 1, 5, 2, 3]) == "1-3,5-6")
    }

    @Test("Invalid week ranges are rejected")
    func rejectsInvalidWeeks() {
        #expect(throws: Error.self) { try ScheduleCourseEditor.parseWeeks("") }
        #expect(throws: Error.self) { try ScheduleCourseEditor.parseWeeks("0,2") }
        #expect(throws: Error.self) { try ScheduleCourseEditor.parseWeeks("4-2") }
        #expect(throws: Error.self) { try ScheduleCourseEditor.parseWeeks("1-2-3") }
    }

    @Test("Draft resolution trims fields and supports a fixed occurrence week")
    func resolvesDraft() throws {
        let draft = CourseDraft(
            title: "  编译原理  ",
            teacher: " 教师 ",
            classroom: " 综教A101 ",
            weekday: 3,
            startSection: 3,
            endSection: 5,
            weeksText: "1-16"
        )

        let resolved = try ScheduleCourseEditor.resolve(draft, fixedWeeks: [8])
        #expect(resolved.title == "编译原理")
        #expect(resolved.teacher == "教师")
        #expect(resolved.classroom == "综教A101")
        #expect(resolved.weeks == [8])
        #expect(resolved.weekday == 3)
        #expect(resolved.startSection == 3)
        #expect(resolved.endSection == 5)
    }

    @Test("Draft resolution validates required and bounded fields")
    func validatesDraft() {
        #expect(throws: Error.self) {
            try ScheduleCourseEditor.resolve(CourseDraft(title: " ", weeksText: "1"))
        }
        #expect(throws: Error.self) {
            try ScheduleCourseEditor.resolve(CourseDraft(title: "课程", weekday: 8, weeksText: "1"))
        }
        #expect(throws: Error.self) {
            try ScheduleCourseEditor.resolve(
                CourseDraft(
                    title: "课程",
                    startSection: 3,
                    endSection: 2,
                    weeksText: "1"
                ))
        }
    }

    @Test("Editing one occurrence preserves the remaining weeks")
    func editsOneOccurrence() throws {
        let original = makeCourse(id: "original", weeks: [1, 2], weekday: 1)
        let draft = CourseDraft(
            title: "调整后的课程",
            weekday: 3,
            startSection: 5,
            endSection: 6,
            weeksText: "ignored"
        )

        let courses = try ScheduleCourseEditor.updatingOccurrence(
            id: original.id,
            week: 1,
            with: draft,
            in: [original],
            adjustedID: "adjusted"
        )

        #expect(courses.count == 2)
        #expect(courses.first(where: { $0.id == "original" })?.weeks == [2])
        let adjusted = courses.first(where: { $0.id == "adjusted" })
        #expect(adjusted?.weeks == [1])
        #expect(adjusted?.weekday == 3)
        #expect(adjusted?.name == "调整后的课程")
    }

    @Test("Day transfer replaces target occurrences and preserves other weeks")
    func transfersOneDay() throws {
        let source = makeCourse(id: "source", weeks: [1, 2], weekday: 1)
        let target = makeCourse(id: "target", weeks: [1, 3], weekday: 2)

        let courses = try ScheduleCourseEditor.transferring(
            courses: [source, target],
            fromWeek: 1,
            fromWeekday: 1,
            toWeek: 1,
            toWeekday: 2,
            makeID: { "moved" }
        )

        #expect(courses.first(where: { $0.id == "source" })?.weeks == [2])
        #expect(courses.first(where: { $0.id == "target" })?.weeks == [3])
        let moved = courses.first(where: { $0.id == "moved" })
        #expect(moved?.weeks == [1])
        #expect(moved?.weekday == 2)
    }

    private func makeCourse(id: String, weeks: [Int], weekday: Int) -> CourseRecord {
        CourseRecord(
            id: id,
            term: "2026-2027-1",
            name: id,
            teacher: "教师",
            classroom: "教室",
            description: "说明",
            weeks: weeks,
            weekday: weekday,
            startSection: 1,
            endSection: 2,
            campus: "良乡",
            number: "100001",
            credit: 1,
            hour: 16,
            type: "必修",
            category: "专业课",
            department: "学院"
        )
    }
}

@Suite("Schedule DDL editing")
struct ScheduleDDLEditorTests {
    @Test("Manual events survive Lexue synchronization and remain sorted")
    func mergesSyncedEvents() {
        let later = Date(timeIntervalSince1970: 200)
        let earlier = Date(timeIntervalSince1970: 100)
        let manual = DDLEventRecord(
            id: "manual",
            group: "main",
            title: "手动",
            text: "",
            dueAt: later,
            done: false
        )
        let staleLexue = DDLEventRecord(
            id: "stale",
            group: "lexue",
            title: "旧乐学",
            text: "",
            dueAt: later,
            done: false
        )
        let synced = DDLEventRecord(
            id: "synced",
            group: "lexue",
            title: "新乐学",
            text: "",
            dueAt: earlier,
            done: true
        )

        let result = ScheduleDDLEditor.mergingSyncedEvents(
            [synced],
            into: [manual, staleLexue]
        )

        #expect(result.map(\.id) == ["synced", "manual"])
    }

    @Test("Manual drafts are trimmed and empty titles are rejected")
    func validatesManualDrafts() throws {
        let dueAt = Date(timeIntervalSince1970: 100)
        let result = try ScheduleDDLEditor.adding(
            DDLDraft(title: "  作业  ", dueAt: dueAt, text: "说明"),
            to: [],
            id: "new"
        )
        #expect(result.first?.title == "作业")
        #expect(result.first?.id == "new")
        #expect(throws: Error.self) {
            try ScheduleDDLEditor.adding(DDLDraft(title: "   "), to: [])
        }
    }
}

@MainActor
@Suite("Schedule sharing codec")
struct ScheduleShareCodeCodecTests {
    @Test("Latest exports use V3 and preserve course credits")
    func v3RoundTrip() throws {
        var cache = ScheduleCache()
        cache.currentTerm = "2025-2026-2"
        let courses = [
            CourseRecord(
                id: "course-1",
                term: cache.currentTerm,
                name: "编译原理",
                teacher: "教师",
                classroom: "综教A101",
                description: "",
                weeks: [1, 2, 3],
                weekday: 3,
                startSection: 3,
                endSection: 5,
                campus: "良乡",
                number: "100001",
                credit: 4,
                hour: 48,
                type: "专业课",
                category: "必修",
                department: "计算机学院"
            )
        ]

        cache.courseData.store(
            TermScheduleSnapshot(
                term: cache.currentTerm, firstDayString: "2026-03-02",
                courses: courses, exams: [], updatedAt: .distantPast))
        let code = try ScheduleShareCodeCodec.encodeLatest(cache: cache)
        let decoded = try ScheduleShareCodeCodec.decode(code, using: cache)
        let coursesCode = try ScheduleShareCodeCodec.encodeLatest(courses: cache.courses)
        let coursesDecoded = try ScheduleShareCodeCodec.decode(coursesCode, using: cache)

        #expect(code.hasPrefix("BIT101SCH3:"))
        #expect(coursesCode.hasPrefix("BIT101SCH3:"))
        #expect(decoded.courses.count == 1)
        #expect(coursesDecoded.courses.count == 1)
        #expect(decoded.courses[0].name == "编译原理")
        #expect(decoded.courses[0].credit == 4)
        #expect(decoded.exportedAt == nil)
    }

    @Test("V4 decodes export time to minute precision while exports remain V3")
    func v4ShareTimeRoundTrip() throws {
        let cache = ScheduleCache()
        let sourceTime = Date(timeIntervalSince1970: 1_777_777_777)
        let payload = ScheduleExportCompactPayloadV4(cache: cache, exportedAt: sourceTime)
        let expectedTime = Date(timeIntervalSince1970: 1_777_777_740)
        #expect(payload.exportedAt == expectedTime)

        let jsonData = try JSONEncoder().encode(payload)
        guard let compressedData = try (jsonData as NSData).compressed(using: .lzfse) as Data?
        else {
            throw ScheduleShareCodeError.compressionFailed
        }
        let code = "BIT101SCH4:\(compressedData.base64EncodedString())"
        let decoded = try ScheduleShareCodeCodec.decode(code, using: cache)
        let importedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let record = SharedScheduleRecord(
            title: "测试课表",
            importedAt: importedAt,
            payload: decoded
        )

        #expect(decoded.exportedAt == expectedTime)
        #expect(record.sharedAt == expectedTime)
        #expect(record.importedAt == importedAt)
        #expect(ScheduleShareCodeCodec.latestExportVersion == 3)
    }

    @Test("Older imported schedules keep a missing share time optional")
    func decodesLegacySharedSchedule() throws {
        let json = """
            {"id":"legacy","title":"旧课表","importedAt":0,"currentTerm":"2025-2026-2","firstDayString\
            ":"2026-03-02","timeTable":[],"courses":[]}
            """
        let record = try JSONDecoder().decode(SharedScheduleRecord.self, from: Data(json.utf8))
        #expect(record.sharedAt == nil)
    }

    @Test("A newer share format requests an app update")
    func unsupportedNewerFormat() {
        #expect(throws: ScheduleShareCodeError.unsupportedNewerFormat(5)) {
            _ = try ScheduleShareCodeCodec.decode("BIT101SCH5:anything", using: ScheduleCache())
        }
    }
}

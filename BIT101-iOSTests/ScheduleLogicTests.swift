import EventKit
import Foundation
import ScheduleModels
import Testing

@testable import BIT101_iOS
@testable import CourseFeature
@testable import ScheduleDomain
@testable import ScheduleFeature
@testable import ScheduleInfrastructure

func shanghaiDate(_ year: Int, _ month: Int, _ day: Int) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    guard let timeZone = TimeZone(identifier: "Asia/Shanghai") else {
        preconditionFailure("Asia/Shanghai time zone unavailable")
    }
    calendar.timeZone = timeZone
    guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else {
        preconditionFailure("Invalid test date")
    }
    return date
}

@Suite("System calendar schedule export")
struct ScheduleSystemCalendarEventBuilderTests {
    @Test("Calendar export applies the shared week bounds before date arithmetic")
    func calendarExportKeepsValidWeekBorders() throws {
        let original = try #require(
            ScheduleCourseEditor.adding(
                CourseDraft(
                    title: "周次界限", weekday: 1, startSection: 1, endSection: 1, weeksText: "1"),
                to: [], term: "2026-2027-1", id: "border"
            ).first)
        let course = original.replacingWeeks([Int.min, -54, -53, -1, 0, 1, 53, 54, Int.max])
        let drafts = ScheduleSystemCalendarEventBuilder.makeDrafts(
            courses: [course], firstDay: shanghaiDate(2026, 9, 7), timeTable: TimeSlot.default
        )
        #expect(
            drafts.map(\.markerID) == [
                "border-w-53", "border-w-1", "border-w1", "border-w53",
            ])
        #expect(
            drafts.map { ScheduleDateCodec.formatDate($0.startDate) } == [
                "2025-09-01", "2026-08-31", "2026-09-07", "2027-09-06",
            ])
    }

    @Test("Course weeks expand into exact class dates and timetable bounds")
    func expandsCourseOccurrences() throws {
        let course = CourseRecord(
            id: "course-a",
            term: "2026-2027-1",
            name: "软件工程导论",
            teacher: "测试教师",
            classroom: "综教A101",
            description: "课程说明",
            weeks: [-1, 1, 3],
            weekday: 3,
            startSection: 3,
            endSection: 4,
            campus: "良乡校区",
            number: "CS101",
            credit: 2,
            hour: 32,
            type: "",
            category: "",
            department: ""
        )

        let drafts = ScheduleSystemCalendarEventBuilder.makeDrafts(
            courses: [course],
            firstDay: shanghaiDate(2026, 9, 7),
            timeTable: TimeSlot.default
        )

        let selectedContent = ScheduleSystemCalendarContent.courses(
            [course], firstDay: shanghaiDate(2026, 9, 7), timeTable: TimeSlot.default, week: 1
        )
        #expect(
            try ScheduleSystemCalendarEventBuilder.makeDrafts(for: selectedContent).map(\.markerID)
                == ["course-a-w1"])
        let previousWeekContent = ScheduleSystemCalendarContent.courses(
            [course], firstDay: shanghaiDate(2026, 9, 7), timeTable: TimeSlot.default, week: -1
        )
        #expect(
            try ScheduleSystemCalendarEventBuilder.makeDrafts(for: previousWeekContent).map(
                \.markerID) == ["course-a-w-1"])
        let wholeCourseContent = ScheduleSystemCalendarContent.courses(
            [course], firstDay: shanghaiDate(2026, 9, 7), timeTable: TimeSlot.default
        )
        #expect(
            try ScheduleSystemCalendarEventBuilder.makeDrafts(for: wholeCourseContent) == drafts)
        #expect(drafts.count == 3)
        #expect(ScheduleDateCodec.formatDate(drafts[0].startDate) == "2026-09-02")
        #expect(ScheduleDateCodec.formatDate(drafts[1].startDate) == "2026-09-09")
        #expect(ScheduleDateCodec.formatDate(drafts[2].startDate) == "2026-09-23")
        let startComponents = ScheduleSharedDateCodec.calendar.dateComponents(
            [.hour, .minute], from: drafts[1].startDate)
        let endComponents = ScheduleSharedDateCodec.calendar.dateComponents(
            [.hour, .minute], from: drafts[1].endDate)
        #expect(startComponents.hour == 9 && startComponents.minute == 55)
        #expect(endComponents.hour == 11 && endComponents.minute == 30)
        #expect(drafts[1].location == "良乡校区 · 综教A101")
        #expect(drafts[1].structuredLocation?.title == "北京理工大学 · 良乡校区 · 综教A")
        #expect(drafts[1].structuredLocation?.latitude == 39.733193)
        #expect(drafts[1].structuredLocation?.longitude == 116.170654)
        let event = EKEvent(eventStore: EKEventStore())
        event.structuredLocation = drafts[1].calendarLocation
        #expect(event.location == "良乡校区 · 综教A101")
        #expect(event.structuredLocation?.geoLocation?.coordinate.latitude == 39.733193)
        #expect(event.structuredLocation?.geoLocation?.coordinate.longitude == 116.170654)
        #expect(drafts[1].notes.contains("教师：测试教师"))
    }

    @Test("Structured calendar locations distinguish the Zhongguancun campus")
    func structuredLocationUsesCampusAndBuilding() {
        let course = CourseRecord(
            id: "course-zhongguancun",
            term: "2026-2027-1",
            name: "测试课",
            teacher: "",
            classroom: "中关村校区主楼133",
            description: "",
            weeks: [1],
            weekday: 1,
            startSection: 1,
            endSection: 2,
            campus: "中关村校区",
            number: "",
            credit: 0,
            hour: 0,
            type: "",
            category: "",
            department: ""
        )

        let draft = ScheduleSystemCalendarEventBuilder.makeDrafts(
            courses: [course],
            firstDay: shanghaiDate(2026, 9, 7),
            timeTable: TimeSlot.default
        ).first

        #expect(draft?.location == "中关村校区主楼133")
        #expect(draft?.structuredLocation?.title == "北京理工大学 · 中关村校区 · 主楼")
        #expect(draft?.structuredLocation?.latitude == 39.9597)
        #expect(draft?.structuredLocation?.longitude == 116.321642)
        let event = EKEvent(eventStore: EKEventStore())
        event.structuredLocation = draft?.calendarLocation
        #expect(event.location == "中关村校区主楼133")
        #expect(event.structuredLocation?.geoLocation?.coordinate.latitude == 39.9597)
        #expect(event.structuredLocation?.geoLocation?.coordinate.longitude == 116.321642)
    }

    @Test(arguments: ["文萃楼F404", "文萃F404", "良乡校区文萃楼F404"])
    func calendarLocationKeepsWencuiRoom(classroom: String) throws {
        let schedule = CustomScheduleRecord(
            id: "wencui", title: "课程", subtitle: classroom,
            description: "", dateString: "2026-09-07", beginTime: "08:00", endTime: "09:35")
        let draft = try #require(ScheduleSystemCalendarEventBuilder.makeDraft(for: schedule))
        let event = EKEvent(eventStore: EKEventStore())
        event.structuredLocation = draft.calendarLocation
        #expect(event.location == classroom)
        #expect(draft.structuredLocation?.title == "北京理工大学 · 良乡校区 · 文萃楼F")
        #expect(event.structuredLocation?.geoLocation?.coordinate.latitude == 39.73206)
        #expect(event.structuredLocation?.geoLocation?.coordinate.longitude == 116.173821)
    }

    @Test func calendarLocationKeepsUnmappedCoordinates() {
        let draft = ScheduleSystemCalendarEventDraft(
            markerID: "custom", title: "组会", location: "体育馆",
            structuredLocation: nil, notes: "", startDate: Date(),
            endDate: Date().addingTimeInterval(3_600))
        let event = EKEvent(eventStore: EKEventStore())
        event.structuredLocation = draft.calendarLocation
        #expect(event.location == "体育馆")
        #expect(event.structuredLocation?.geoLocation == nil)
    }

    @Test("Exam and custom schedule records share calendar event drafts")
    func buildsExamAndCustomDrafts() throws {
        let exam = ExamRecord(
            id: "exam-1",
            term: "2026-2027-1",
            name: "软件工程导论",
            courseID: "CS101",
            teacher: "测试教师",
            classroom: "综教A101",
            dateString: "2026-09-08",
            beginTime: "10:00",
            endTime: "11:30",
            examMode: "闭卷",
            seatID: "A12"
        )
        let custom = CustomScheduleRecord(
            id: "custom-1",
            title: "实验室组会",
            subtitle: "综教A201",
            description: "准备周报",
            dateString: "2026-09-09",
            beginTime: "14:00",
            endTime: "16:00"
        )

        let examDraft = ScheduleSystemCalendarEventBuilder.makeDraft(for: exam)
        let customDraft = ScheduleSystemCalendarEventBuilder.makeDraft(for: custom)
        #expect(
            try ScheduleSystemCalendarEventBuilder.makeDrafts(for: .exam(exam))
                == [examDraft].compactMap { $0 })
        #expect(
            try ScheduleSystemCalendarEventBuilder.makeDrafts(for: .customSchedule(custom))
                == [customDraft].compactMap { $0 })

        #expect(examDraft?.markerID == "exam-exam-1")
        #expect(examDraft?.title == "[考试] 软件工程导论")
        #expect(examDraft?.location == "综教A101")
        #expect(examDraft?.notes.contains("座位号：A12") == true)
        #expect(customDraft?.markerID == "custom-custom-1-2026-09-09")
        #expect(customDraft?.title == "实验室组会")
        #expect(customDraft?.location == "综教A201")
        #expect(customDraft?.notes == "准备周报")
    }

    @Test func recurringCustomSchedulesMarkers() throws {
        let schedule = CustomScheduleRecord(
            id: "weekly", title: "组会", subtitle: "地点", description: "描述",
            dateString: "2026-09-09", beginTime: "12:10", endTime: "12:40",
            additionalDateStrings: ["2026-09-16", "2026-09-23", "2026-09-16"])
        let drafts = try ScheduleSystemCalendarEventBuilder.makeDrafts(
            for: .customSchedule(schedule))
        #expect(
            drafts.map(\.markerID) == [
                "custom-weekly-2026-09-09", "custom-weekly-2026-09-16", "custom-weekly-2026-09-23",
            ])
        #expect(
            drafts.map { ScheduleDateCodec.formatDate($0.startDate) }
                == schedule.occurrenceDateStrings)
        #expect(drafts.allSatisfy { $0.endDate.timeIntervalSince($0.startDate) == 1_800 })
        var edited = schedule
        edited.dateString = "2026-09-16"
        edited.additionalDateStrings = ["2026-09-23"]
        let current = try ScheduleSystemCalendarEventBuilder.makeDrafts(
            for: .customSchedule(edited))
        #expect(current.map(\.markerID) == Array(drafts.dropFirst()).map(\.markerID))
        let selection = ScheduleSystemCalendarEventMarker.Selection(Set(current.map(\.markerID)))
        #expect(drafts.allSatisfy { selection.contains($0.markerID) })
        #expect(selection.contains("custom-weekly"))
        #expect(!selection.contains("custom-other-2026-09-16") && !selection.contains("course-w4"))
    }

    @Test("Courses with missing timetable sections are skipped")
    func skipsInvalidTimetableBounds() {
        let course = CourseRecord(
            id: "course-b",
            term: "2026-2027-1",
            name: "测试课",
            teacher: "",
            classroom: "",
            description: "",
            weeks: [1],
            weekday: 1,
            startSection: 99,
            endSection: 100,
            campus: "",
            number: "",
            credit: 0,
            hour: 0,
            type: "",
            category: "",
            department: ""
        )

        #expect(
            ScheduleSystemCalendarEventBuilder.makeDrafts(
                courses: [course],
                firstDay: shanghaiDate(2026, 9, 7),
                timeTable: TimeSlot.default
            ).isEmpty)
    }

    @Test("Numeric course numbers retain their course identity")
    func preventsCourseNumberPhoneDetection() throws {
        let rawNumber = "10001234567"
        let protectedNumber = ScheduleSystemCalendarEventBuilder.escapedCourseNumber(rawNumber)
        #expect(protectedNumber.replacingOccurrences(of: "\u{2060}", with: "") == rawNumber)

        let notes = "课程编号：\(protectedNumber)"
        let detector = try NSDataDetector(
            types: NSTextCheckingResult.CheckingType.phoneNumber.rawValue
        )
        #expect(
            detector.matches(
                in: notes,
                range: NSRange(notes.startIndex..., in: notes)
            ).isEmpty)
    }
}

@Suite("Schedule calendar layer ordering")
struct ScheduleCalendarLayerOrderingTests {
    @Test func quantizedAxisRetainsOffHours() {
        let entries = [
            ("course", CGFloat(0), CGFloat(2), ScheduleCalendarKind.course),
            ("lunch", 4, 4, .exam), ("evening", 12, 12, .custom), ("short", 2, 2.01, .custom),
        ].map {
            ScheduleCalendarEntry(
                id: $0.0, sourceID: $0.0, sourceIDs: [$0.0], dayOfWeek: 1,
                startSection: $0.1, endSection: $0.2, startMinutes: 720, endMinutes: 730,
                title: $0.0, subtitle: "", detailLines: ["原始时间"], kind: $0.3)
        }
        let groups = quantizedCalendarGroups(entries: entries)
        #expect(groups.grid.map(\.id) == ["course"])
        #expect(groups.outside.map(\.id) == ["lunch", "evening", "short"])
        #expect(Set((groups.grid + groups.outside).map(\.id)) == Set(entries.map(\.id)))
        #expect(groups.outside.allSatisfy { $0.startMinutes == 720 && $0.endMinutes == 730 })
    }

    @Test func weeklyConflictsPreserveEveryKind() {
        func entry(
            _ id: String, _ kind: ScheduleCalendarKind, _ start: CGFloat, _ end: CGFloat,
            day: Int = 1
        ) -> ScheduleCalendarEntry {
            ScheduleCalendarEntry(
                id: id, sourceID: id, sourceIDs: [id], dayOfWeek: day,
                startSection: start, endSection: end, startMinutes: 480, endMinutes: 600,
                title: id, subtitle: "地点", detailLines: ["详情"], kind: kind)
        }
        let entries = [
            entry("course", .course, 0, 3), entry("exam", .exam, 1, 2),
            entry("custom", .custom, 1.5, 2.5), entry("partial", .course, 2, 4),
            entry("next", .course, 4, 5), entry("other-day", .exam, 1, 2, day: 2),
        ]
        let placements = calendarPlacements(entries: entries.reversed())
        #expect(Set(placements.map(\.id)) == Set(entries.map(\.id)))
        for placement in placements {
            let original = entries.first { $0.id == placement.id }
            #expect(placement.entry.startSection == original?.startSection)
            #expect(placement.entry.endSection == original?.endSection)
            #expect(placement.entry.resolvedSourceIDs == original?.resolvedSourceIDs)
            #expect(placement.entry.detailLines == original?.detailLines)
        }
        #expect(placements.prefix(4).allSatisfy { $0.columnCount == 3 })
        #expect(placements.first { $0.id == "next" }?.columnCount == 1)
        #expect(placements.first { $0.id == "other-day" }?.columnCount == 1)
        for lhs in placements {
            for rhs in placements
            where lhs.id != rhs.id && lhs.entry.dayOfWeek == rhs.entry.dayOfWeek
                && lhs.entry.startSection < rhs.entry.endSection
                && rhs.entry.startSection < lhs.entry.endSection
            {
                #expect(lhs.column != rhs.column)
            }
        }
        #expect(calendarPlacements(entries: entries).map(\.id) == placements.map(\.id))
        #expect(
            calendarPlacements(entries: entries, separateOverlaps: false).allSatisfy {
                $0.columnCount == 1
            })
    }

    @Test("Earlier course center is rendered above later course center")
    func earlierCenterIsOnTop() {
        let entry = ScheduleCalendarEntry(
            id: "overlap",
            sourceID: "first",
            sourceIDs: ["first", "second"],
            dayOfWeek: 1,
            startSection: 0,
            endSection: 5,
            title: "重叠课程",
            subtitle: "",
            detailLines: [],
            kind: .course,
            backgroundLayers: [
                ScheduleCalendarLayer(id: "first", startSection: 0, endSection: 3),
                ScheduleCalendarLayer(id: "second", startSection: 2, endSection: 5),
            ]
        )

        #expect(entry.orderedBackgroundLayers.map(\.id) == ["second", "first"])
        #expect(
            (entry.orderedBackgroundLayers.last?.displayZIndex ?? 0)
                > (entry.orderedBackgroundLayers.first?.displayZIndex ?? 0)
        )
    }
}

@Suite("Small-term week normalization")
struct SmallTermWeekNormalizerTests {
    @Test("First-semester small terms shift dates and labels together")
    func normalizesFirstSemester() {
        let courses = [
            makeCourse(id: "a", description: "1-5周 星期一", weeks: Array(4...8)),
            makeCourse(id: "b", description: "7-12周 星期一", weeks: Array(10...15)),
        ]
        let result = SmallTermWeekNormalizer.normalize(
            term: "2026-2027-1",
            firstDayString: "2026-08-31",
            courses: courses
        )

        #expect(result.offset == 3)
        #expect(result.firstDayString == "2026-09-21")
        #expect(result.courses[0].weeks == Array(1...5))
        #expect(result.courses[1].weeks == Array(7...12))
    }

    @Test("Second semester preserves its original week offset")
    func leavesSecondSemesterUnchanged() {
        let course = makeCourse(id: "a", description: "1-5周 星期一", weeks: Array(4...8))
        let result = SmallTermWeekNormalizer.normalize(
            term: "2026-2027-2",
            firstDayString: "2027-03-01",
            courses: [course]
        )

        #expect(result.offset == 0)
        #expect(result.firstDayString == "2027-03-01")
        #expect(result.courses == [course])
    }

    @Test("Conflicting evidence fails closed")
    func rejectsMixedOffsets() {
        let courses = [
            makeCourse(id: "a", description: "1-5周 星期一", weeks: Array(4...8)),
            makeCourse(id: "b", description: "1-5周 星期二", weeks: Array(1...5)),
        ]
        let result = SmallTermWeekNormalizer.normalize(
            term: "2026-2027-1",
            firstDayString: "2026-08-31",
            courses: courses
        )

        #expect(result.offset == 0)
        #expect(result.firstDayString == "2026-08-31")
        #expect(result.courses == courses)
    }

    @Test("Common week offset survives pre-start outliers")
    func ignoresPreStartOutliers() {
        let courses = [
            makeCourse(id: "a", description: "1-5周 星期一", weeks: Array(4...8)),
            makeCourse(id: "b", description: "7-12周 星期二", weeks: Array(10...15)),
            makeCourse(id: "c", description: "-2周 星期三,-1周 星期四", weeks: [1, 2]),
        ]
        let result = SmallTermWeekNormalizer.normalize(
            term: "2026-2027-1",
            firstDayString: "2026-08-31",
            courses: courses
        )

        #expect(result.offset == 3)
        #expect(result.firstDayString == "2026-09-21")
        #expect(result.courses[0].weeks == Array(1...5))
        #expect(result.courses[2].weeks == [-2, -1])
    }

    @Test("Offsets other than three weeks leave every course unchanged")
    func rejectsNonThreeWeekOffset() {
        let courses = [
            makeCourse(id: "a", description: "1-5周 星期一", weeks: Array(3...7)),
            makeCourse(id: "b", description: "7-12周 星期二", weeks: Array(9...14)),
        ]
        let result = SmallTermWeekNormalizer.normalize(
            term: "2026-2027-1",
            firstDayString: "2026-08-31",
            courses: courses
        )

        #expect(result.offset == 0)
        #expect(result.firstDayString == "2026-08-31")
        #expect(result.courses == courses)
    }

    private func makeCourse(id: String, description: String, weeks: [Int]) -> CourseRecord {
        CourseRecord(
            id: id,
            term: "2026-2027-1",
            name: "测试课程\(id)",
            teacher: "",
            classroom: "",
            description: description,
            weeks: weeks,
            weekday: 1,
            startSection: 1,
            endSection: 2,
            campus: "",
            number: id,
            credit: 1,
            hour: 16,
            type: "",
            category: "",
            department: ""
        )
    }
}

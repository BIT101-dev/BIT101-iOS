#if os(iOS)
import ScheduleDomain
import ScheduleModels
import SwiftUI

/// 统一压缩教室名称里的冗长楼名，提升课表卡片可读性。
private func normalizeClassroom(_ value: String) -> String {
    ScheduleDisplayNormalizer.courseCardClassroomText(value)
}

/// 将课程标题转换为展示文本。
private func normalizeCourseTitle(_ value: String) -> String {
    ScheduleDisplayNormalizer.normalizeCourseTitle(value)
}

@MainActor
final class ScheduleCalendarEntryProjection {
    struct Key: Equatable {
        let schedule: ScheduleViewModel.CourseScheduleVariant
        let week: Int
        let displayMode: ScheduleDisplayMode
        let showExams: Bool
    }
    private var key: Key?
    private var entries: [ScheduleCalendarEntry] = []

    func resolve(_ key: Key, build: () -> [ScheduleCalendarEntry]) -> [ScheduleCalendarEntry] {
        if self.key != key {
            entries = build()
            self.key = key
        }
        return entries
    }
}

extension CourseScheduleTabView {
    var scheduleEntries: [ScheduleCalendarEntry] {
        calendarEntryProjection.resolve(
            .init(
                schedule: activeSchedule, week: viewModel.selectedWeek,
                displayMode: viewModel.presentationPreferences.scheduleDisplayMode,
                showExams: viewModel.presentationPreferences.showExamInfo)
        ) { makeScheduleEntries() }
    }

    private func makeScheduleEntries() -> [ScheduleCalendarEntry] {
        let courseEntries: [ScheduleCalendarEntry]
        switch viewModel.presentationPreferences.scheduleDisplayMode {
        case .weekly:
            courseEntries = activeSchedule.courses
                .filter { $0.weeks.contains(viewModel.selectedWeek) }
                .map { courseEntry(for: $0) }
        case .allWeeks:
            courseEntries = makeAllWeeksCourseEntries(from: activeSchedule.courses)
        }

        guard let firstDay = activeSchedule.firstDay else {
            return courseEntries
        }

        // 课表网格按当前周展示，课程、考试和自定义日程统一转换为日历块模型。
        let weekStart =
            ScheduleDateCodec.calendar.date(
                byAdding: .day,
                value: ScheduleWeekCodec.weekOffset(forWeekNumber: viewModel.selectedWeek) * 7,
                to: firstDay
            ) ?? firstDay
        let weekEnd =
            ScheduleDateCodec.calendar.date(byAdding: .day, value: 7, to: weekStart)
            ?? weekStart

        let examEntries =
            viewModel.presentationPreferences.showExamInfo
            ? activeSchedule.exams.compactMap { exam -> ScheduleCalendarEntry? in
                guard let date = ScheduleDateCodec.parseDate(exam.dateString),
                    date >= weekStart, date < weekEnd
                else { return nil }
                return examEntry(for: exam)
            } : []
        let customEntries = activeSchedule.customSchedules.flatMap { schedule in
            schedule.occurrenceDateStrings.compactMap { dateString -> ScheduleCalendarEntry? in
                guard let date = ScheduleDateCodec.parseDate(dateString), date >= weekStart,
                    date < weekEnd
                else { return nil }
                return customEntry(for: schedule, dateString: dateString)
            }
        }

        return courseEntries + examEntries + customEntries
    }

    func examEntry(for exam: ExamRecord) -> ScheduleCalendarEntry? {
        guard let examDate = ScheduleDateCodec.parseDate(exam.dateString) else { return nil }
        let weekday = ScheduleDateCodec.weekdayIndex(from: examDate)
        guard
            let startMinutes = TimeSlot.validMinutes(exam.beginTime),
            let endMinutes = TimeSlot.validMinutes(exam.endTime)
        else { return nil }
        let startSection = convertTimeToSection(
            timeText: exam.beginTime, timeTable: activeSchedule.timeTable)
        let endSection = convertTimeToSection(
            timeText: exam.endTime, timeTable: activeSchedule.timeTable)

        guard endMinutes > startMinutes else { return nil }

        return ScheduleCalendarEntry(
            id: "exam-\(exam.id)",
            sourceID: exam.id,
            sourceIDs: [exam.id],
            dayOfWeek: weekday,
            startSection: startSection,
            endSection: endSection,
            startMinutes: startMinutes,
            endMinutes: endMinutes,
            title: "(考试)\n\(exam.name)",
            subtitle: normalizeClassroom(exam.classroom),
            detailLines: [
                exam.teacher.isEmpty ? nil : "教师：\(exam.teacher)",
                exam.classroom.isEmpty ? nil : "教室：\(normalizeClassroom(exam.classroom))",
                exam.examMode.isEmpty ? nil : "形式：\(exam.examMode)",
                (exam.beginTime.isEmpty || exam.endTime.isEmpty)
                    ? nil : "时间：\(exam.beginTime)-\(exam.endTime)",
                exam.seatID.isEmpty ? nil : "座位号：\(exam.seatID)",
            ].compactMap { $0 },
            kind: .exam
        )
    }

    func customEntry(for schedule: CustomScheduleRecord, dateString: String)
        -> ScheduleCalendarEntry?
    {
        guard let date = ScheduleDateCodec.parseDate(dateString) else { return nil }
        let weekday = ScheduleDateCodec.weekdayIndex(from: date)
        guard
            let startMinutes = TimeSlot.validMinutes(schedule.beginTime),
            let endMinutes = TimeSlot.validMinutes(schedule.endTime)
        else { return nil }
        let startSection = convertTimeToSection(
            timeText: schedule.beginTime, timeTable: activeSchedule.timeTable)
        let endSection = convertTimeToSection(
            timeText: schedule.endTime, timeTable: activeSchedule.timeTable)
        guard endMinutes > startMinutes else { return nil }

        return ScheduleCalendarEntry(
            id: schedule.occurrenceID(for: dateString),
            sourceID: schedule.id,
            sourceIDs: [schedule.id],
            dayOfWeek: weekday,
            startSection: startSection,
            endSection: endSection,
            startMinutes: startMinutes,
            endMinutes: endMinutes,
            title: schedule.title,
            subtitle: schedule.subtitle,
            detailLines: [
                schedule.subtitle.isEmpty ? nil : "副标题：\(schedule.subtitle)",
                schedule.description.isEmpty ? nil : "描述：\(schedule.description)",
                "日期：\(dateString)",
                "时间：\(schedule.beginTime)-\(schedule.endTime)",
            ].compactMap { $0 },
            kind: .custom
        )
    }

    func courseEntry(
        for course: CourseRecord,
        sourceIDs: [String] = [],
        includeWeekInfo: Bool = false
    ) -> ScheduleCalendarEntry {
        let subtitleParts =
            includeWeekInfo
            ? [compactWeekText(course.weeks)].compactMap { $0 }
            : [course.classroom.isEmpty ? nil : normalizeClassroom(course.classroom)].compactMap {
                $0
            }

        return ScheduleCalendarEntry(
            id: "course-\(course.id)",
            sourceID: course.id,
            sourceIDs: sourceIDs.isEmpty ? [course.id] : sourceIDs,
            dayOfWeek: course.weekday,
            startSection: CGFloat(course.startSection - 1),
            endSection: CGFloat(course.endSection),
            startMinutes: activeSchedule.timeTable.first(where: { $0.id == course.startSection }
            )?.startMinutes,
            endMinutes: activeSchedule.timeTable.first(where: { $0.id == course.endSection })?
                .endMinutes,
            title: normalizeCourseTitle(course.name),
            subtitle: subtitleParts.joined(separator: "\n"),
            subtitleDisplaysWeeks: includeWeekInfo,
            detailLines: [
                course.teacher.isEmpty ? nil : "教师：\(course.teacher)",
                course.classroom.isEmpty ? nil : "教室：\(normalizeClassroom(course.classroom))",
                "学分：\(course.creditText)",
                "节次：\(course.sectionText)",
                course.description.isEmpty ? nil : course.description,
            ].compactMap { $0 },
            kind: .course
        )
    }

    /// 全学期模式合并重叠课程，文字展示合并后的周次范围，背景保留每条记录的原始范围。
    func makeAllWeeksCourseEntries(from courses: [CourseRecord]) -> [ScheduleCalendarEntry] {
        let grouped = Dictionary(grouping: courses, by: scheduleCourseIdentity)
        let entries = courses.map { course in
            let sourceIDs = grouped[scheduleCourseIdentity(course)]?.map(\.id) ?? [course.id]
            return courseEntry(for: course, sourceIDs: sourceIDs, includeWeekInfo: true)
        }

        var result: [ScheduleCalendarEntry] = []
        for day in 1...7 {
            let dayEntries =
                entries
                .filter { $0.dayOfWeek == day }
                .sorted {
                    if $0.startSection == $1.startSection {
                        return $0.endSection < $1.endSection
                    }
                    return $0.startSection < $1.startSection
                }

            var cluster: [ScheduleCalendarEntry] = []
            var clusterEnd: CGFloat = -.greatestFiniteMagnitude
            for entry in dayEntries {
                if !cluster.isEmpty, entry.startSection >= clusterEnd {
                    result.append(mergedCourseEntry(from: cluster))
                    cluster.removeAll(keepingCapacity: true)
                    clusterEnd = -.greatestFiniteMagnitude
                }
                cluster.append(entry)
                clusterEnd = max(clusterEnd, entry.endSection)
            }
            if !cluster.isEmpty {
                result.append(mergedCourseEntry(from: cluster))
            }
        }
        return result
    }

    func mergedCourseEntry(from entries: [ScheduleCalendarEntry]) -> ScheduleCalendarEntry {
        var courses: [CourseRecord] = []
        var seenIDs = Set<String>()
        for entry in entries {
            for sourceID in entry.resolvedSourceIDs {
                guard seenIDs.insert(sourceID).inserted,
                    let course = activeSchedule.courses.first(where: { $0.id == sourceID })
                else { continue }
                courses.append(course)
            }
        }

        var courseGroups: [[CourseRecord]] = []
        for course in courses {
            if let index = courseGroups.firstIndex(where: {
                scheduleCourseIdentity($0[0]) == scheduleCourseIdentity(course)
            }) {
                courseGroups[index].append(course)
            } else {
                courseGroups.append([course])
            }
        }

        let orderedCourseGroups = courseGroups.sorted { lhs, rhs in
            let lhsCenter = courseGroupCenter(lhs)
            let rhsCenter = courseGroupCenter(rhs)
            if lhsCenter == rhsCenter {
                return lhs[0].name.localizedStandardCompare(rhs[0].name) == .orderedAscending
            }
            return lhsCenter < rhsCenter
        }
        let orderedCourses = orderedCourseGroups.flatMap { $0 }

        let title =
            orderedCourseGroups
            .map { normalizeCourseTitle($0[0].name) }
            .joined(separator: "\n")
        let subtitle =
            orderedCourseGroups
            .compactMap { compactWeekText($0.flatMap(\.weeks)) }
            .joined(separator: "\n")
        let detailLines = orderedCourses.flatMap { course -> [String] in
            let weekText = compactWeekText(course.weeks) ?? "未知周次"
            return [
                "课程：\(normalizeCourseTitle(course.name))（\(weekText)）",
                course.teacher.isEmpty ? nil : "教师：\(course.teacher)",
                course.classroom.isEmpty ? nil : "教室：\(normalizeClassroom(course.classroom))",
                "学分：\(course.creditText)",
                "节次：\(course.sectionText)",
            ].compactMap { $0 }
        }

        let day = entries[0].dayOfWeek
        let section = entries[0].startSection
        let courseIDs = entries.map(\.id).joined(separator: ",")
        return ScheduleCalendarEntry(
            id: "course-overview-\(day)-\(section)-\(courseIDs)",
            sourceID: courses.first?.id ?? entries[0].sourceID,
            sourceIDs: orderedCourses.map(\.id),
            dayOfWeek: entries[0].dayOfWeek,
            startSection: entries.map(\.startSection).min() ?? entries[0].startSection,
            endSection: entries.map(\.endSection).max() ?? entries[0].endSection,
            startMinutes: entries.compactMap(\.startMinutes).min(),
            endMinutes: entries.compactMap(\.endMinutes).max(),
            title: title,
            subtitle: subtitle,
            subtitleDisplaysWeeks: true,
            detailLines: detailLines,
            kind: .course,
            backgroundLayers: entries.flatMap(\.backgroundLayers)
        )
    }

    func courseGroupCenter(_ group: [CourseRecord]) -> CGFloat {
        guard !group.isEmpty else { return 0 }
        let centers = group.map { CGFloat($0.startSection - 1 + $0.endSection) / 2 }
        return centers.reduce(0, +) / CGFloat(centers.count)
    }

    func compactWeekText(_ weeks: [Int]) -> String? {
        let sorted = Array(Set(weeks)).sorted()
        guard !sorted.isEmpty else { return nil }

        var ranges: [String] = []
        var start = sorted[0]
        var end = start
        for week in sorted.dropFirst() {
            if week == end + 1 {
                end = week
            } else {
                ranges.append(start == end ? "\(start)" : "\(start)-\(end)")
                start = week
                end = week
            }
        }
        ranges.append(start == end ? "\(start)" : "\(start)-\(end)")
        return ranges.joined(separator: "\n")
    }
}

#endif

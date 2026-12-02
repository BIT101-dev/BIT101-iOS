import Foundation
import ScheduleModels

public nonisolated struct ScheduleCourseData: Codable, Equatable, Sendable {
    public var primaryScheduleTitle: String = "课表"
    public var currentTerm: String = ""
    public var useNegativeSmallTermWeeks: Bool = true
    public var manualFirstDayStringsByTerm: [String: String] = [:]
    public var manualCourseRulesByTerm: [String: [ScheduleCourseRule]] = [:]
    public var customSchedules: [CustomScheduleRecord] = []
    public var timeTable: [TimeSlot] = TimeSlot.default
    public var sharedSchedules: [SharedScheduleRecord] = []
    /// 每学期学校数据的唯一来源；历史课程继续供成绩页匹配。
    public var schedulesByTerm: [String: TermScheduleSnapshot] = [:]
    /// 完整日程按相邻两个学期滚动保留，归档学期保留原始课程。
    public var archivedTerms: Set<String> = []

    public var termSchedulesByTerm: [String: TermScheduleSnapshot] {
        schedulesByTerm.filter { !archivedTerms.contains($0.key) }
    }
    public var cachedCoursesByTerm: [String: [CourseRecord]] {
        schedulesByTerm.mapValues(\.courses)
    }
    public func schoolCourses(for term: String) -> [CourseRecord] {
        schedulesByTerm[term]?.courses ?? []
    }
    public func smallTermWeekShift(for term: String) -> Int {
        guard !useNegativeSmallTermWeeks else { return 0 }
        let hasSmallTerm =
            schedulesByTerm[term]?.hasSmallTerm
            ?? TermScheduleSnapshot.defaultHasSmallTerm(for: term)
        return hasSmallTerm ? SmallTermWeekNormalizer.correctionOffset : 0
    }
    public var smallTermWeekShift: Int {
        smallTermWeekShift(for: currentTerm)
    }
    private var selectedSchedule: TermScheduleSnapshot? {
        archivedTerms.contains(currentTerm) ? nil : schedulesByTerm[currentTerm]
    }
    public var schoolFirstDay: Date? {
        guard let selectedSchedule else { return nil }
        let shifted = SmallTermWeekNormalizer.shiftingFirstDayString(
            selectedSchedule.firstDayString, byWeeks: -smallTermWeekShift)
        return ScheduleCache.parseScheduleFirstDay(shifted)
    }
    public var firstDayString: String {
        let base =
            manualFirstDayStringsByTerm[currentTerm] ?? selectedSchedule?.firstDayString ?? ""
        guard !base.isEmpty else { return "" }
        return SmallTermWeekNormalizer.shiftingFirstDayString(base, byWeeks: -smallTermWeekShift)
    }
    public var firstDay: Date? { ScheduleCache.parseScheduleFirstDay(firstDayString) }
    public var coursesUpdatedAt: Date { selectedSchedule?.updatedAt ?? .distantPast }
    public var exams: [ExamRecord] { selectedSchedule?.exams ?? [] }
    public var courses: [CourseRecord] {
        let reconciled = ScheduleCourseEditor.reconcile(
            rules: manualCourseRulesByTerm[currentTerm] ?? [],
            with: selectedSchedule?.courses ?? []
        ).courses
        return SmallTermWeekNormalizer.shiftingCourses(reconciled, byWeekOffset: smallTermWeekShift)
    }

    public mutating func store(_ snapshot: TermScheduleSnapshot) {
        schedulesByTerm[snapshot.term] = snapshot
        archivedTerms.remove(snapshot.term)
        let result = ScheduleCourseEditor.reconcile(
            rules: manualCourseRulesByTerm[snapshot.term] ?? [], with: snapshot.courses
        )
        setRules(result.validRules, for: snapshot.term)
    }

    public mutating func archive(term: String) {
        guard let snapshot = schedulesByTerm[term] else { return }
        schedulesByTerm[term] = TermScheduleSnapshot(
            term: term, firstDayString: "", courses: snapshot.courses,
            exams: [], updatedAt: snapshot.updatedAt, hasSmallTerm: snapshot.hasSmallTerm,
            smallTermOffsetVerified: snapshot.smallTermOffsetVerified
        )
        archivedTerms.insert(term)
    }

    public mutating func storeArchivedCourses(
        _ courses: [CourseRecord], for term: String, updatedAt: Date
    ) {
        guard schedulesByTerm[term] == nil else { return }
        schedulesByTerm[term] = TermScheduleSnapshot(
            term: term, firstDayString: "", courses: courses, exams: [], updatedAt: updatedAt
        )
        archivedTerms.insert(term)
    }

    public mutating func setRules(_ rules: [ScheduleCourseRule], for term: String) {
        manualCourseRulesByTerm[term] = rules.isEmpty ? nil : rules
    }

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case primaryScheduleTitle, currentTerm, useNegativeSmallTermWeeks
        case manualFirstDayStringsByTerm, manualCourseRulesByTerm, customSchedules
        case timeTable, sharedSchedules, schedulesByTerm, archivedTerms
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        primaryScheduleTitle = try container.decode(String.self, forKey: .primaryScheduleTitle)
        currentTerm = try container.decode(String.self, forKey: .currentTerm)
        useNegativeSmallTermWeeks =
            try container.decodeIfPresent(Bool.self, forKey: .useNegativeSmallTermWeeks) ?? true
        manualFirstDayStringsByTerm = try container.decode(
            [String: String].self, forKey: .manualFirstDayStringsByTerm)
        manualCourseRulesByTerm = try container.decode(
            [String: [ScheduleCourseRule]].self, forKey: .manualCourseRulesByTerm)
        customSchedules = try container.decode(
            [CustomScheduleRecord].self, forKey: .customSchedules)
        timeTable = try container.decode([TimeSlot].self, forKey: .timeTable)
        sharedSchedules = try container.decode(
            [SharedScheduleRecord].self, forKey: .sharedSchedules)
        schedulesByTerm = try container.decode(
            [String: TermScheduleSnapshot].self, forKey: .schedulesByTerm)
        archivedTerms = try container.decode(Set<String>.self, forKey: .archivedTerms)
    }
}

public nonisolated struct ScheduleDDLData: Codable, Equatable, Sendable {
    public var lexueCalendarURL: String = ""
    public var ddlEvents: [DDLEventRecord] = []
    public var lexueDDLCompletionByID: [String: Bool] = [:]
    public var schoolDDLCompletionRetiredAtByID: [String: Date]?

    /// 成功同步的来源保留消失项目一年的完成状态，再随用户状态同步回收。
    public mutating func reconcileCompleted(
        currentIDs: Set<String>, syncedGroups: Set<String>, now: Date
    ) {
        var retired = schoolDDLCompletionRetiredAtByID ?? [:]
        let cutoff =
            Calendar(identifier: .gregorian).date(byAdding: .year, value: -1, to: now)
            ?? .distantPast
        for id in lexueDDLCompletionByID.keys {
            let group = id.hasPrefix("eclass:") ? "eclass" : "lexue"
            guard syncedGroups.contains(group) else { continue }
            if currentIDs.contains(id) {
                retired[id] = nil
            } else if let retiredAt = retired[id], retiredAt <= cutoff {
                lexueDDLCompletionByID[id] = nil
                retired[id] = nil
            } else if retired[id] == nil {
                retired[id] = now
            }
        }
        retired = retired.filter { lexueDDLCompletionByID[$0.key] != nil }
        schoolDDLCompletionRetiredAtByID = retired.isEmpty ? nil : retired
    }
    public var ddlUpdatedAt: Date? = nil
    public var ddlBeforeDay: Int = 7
    public var ddlAfterDay: Int = 3
    public init() {}
}

public nonisolated struct SchedulePresentationPreferences: Codable, Equatable, Sendable {
    public var showSaturday: Bool = true
    public var showSunday: Bool = true
    public var showExamInfo: Bool = true
    public var scheduleDisplayMode: ScheduleDisplayMode = .weekly
    public var scheduleCardContentMode: ScheduleCardContentMode = .nameAndLocation
    public var showCourseLiveActivityReminder: Bool = false
    public var courseLiveActivityLeadMinutes: Int = 20 {
        didSet {
            courseLiveActivityLeadMinutes = Self.normalizedLeadMinutes(
                courseLiveActivityLeadMinutes)
        }
    }
    public init() {}

    public static func normalizedLeadMinutes(_ value: Int) -> Int {
        min(max(value, 1), 60)
    }

    private enum CodingKeys: String, CodingKey {
        case showSaturday, showSunday, showExamInfo, scheduleDisplayMode, scheduleCardContentMode
        case showCourseLiveActivityReminder, courseLiveActivityLeadMinutes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        showSaturday = try container.decode(Bool.self, forKey: .showSaturday)
        showSunday = try container.decode(Bool.self, forKey: .showSunday)
        showExamInfo = try container.decode(Bool.self, forKey: .showExamInfo)
        scheduleDisplayMode = try container.decode(
            ScheduleDisplayMode.self, forKey: .scheduleDisplayMode)
        scheduleCardContentMode = try container.decode(
            ScheduleCardContentMode.self, forKey: .scheduleCardContentMode)
        showCourseLiveActivityReminder = try container.decode(
            Bool.self, forKey: .showCourseLiveActivityReminder)
        courseLiveActivityLeadMinutes = Self.normalizedLeadMinutes(
            try container.decode(Int.self, forKey: .courseLiveActivityLeadMinutes)
        )
    }
}

public nonisolated struct ScheduleSyncData: Codable, Equatable, Sendable {
    public var iCloudSyncEnabled: Bool = true
    public var cloudSyncAnchorAt: Date = .distantPast
    public var cloudSyncAnchorRecordTag: String = ""
    public var cloudSyncAnchorUserState: Data?
    public var hasUnpushedCloudChanges: Bool = false
    public init() {}

    private enum CodingKeys: String, CodingKey {
        case iCloudSyncEnabled
        case cloudSyncAnchorAt = "cloudSyncBaselineAt"
        case cloudSyncAnchorRecordTag = "cloudSyncBaselineRecordTag"
        case cloudSyncAnchorUserState = "cloudSyncBaselineUserState"
        case hasUnpushedCloudChanges
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        iCloudSyncEnabled =
            try container.decodeIfPresent(Bool.self, forKey: .iCloudSyncEnabled) ?? true
        cloudSyncAnchorAt =
            try container.decodeIfPresent(Date.self, forKey: .cloudSyncAnchorAt) ?? .distantPast
        cloudSyncAnchorRecordTag =
            try container.decodeIfPresent(String.self, forKey: .cloudSyncAnchorRecordTag) ?? ""
        cloudSyncAnchorUserState = try container.decodeIfPresent(
            Data.self, forKey: .cloudSyncAnchorUserState)
        hasUnpushedCloudChanges =
            try container.decodeIfPresent(Bool.self, forKey: .hasUnpushedCloudChanges) ?? false
    }
}

/// 历史磁盘格式的集中解码与迁移。
nonisolated struct LegacyScheduleCache: Decodable, Sendable {
    /// 课程周次已经按学校响应的行级周次完成解析。
    ///
    /// 缓存解码依据此版本判断是否需要行级周次转换。
    private static let courseScheduleParserVersion = 2

    var primaryScheduleTitle = "课表"
    var storedCourseScheduleParserVersion = Self.courseScheduleParserVersion
    var currentTerm: String = ""
    var firstDayString: String = ""
    /// 当前账号在本机为各学期选择的首周日期；学期快照保留学校同步日期。
    var manualFirstDayStringsByTerm: [String: String] = [:]
    /// 最近一次从学校成功同步课表与考试的时间，用于缓存迁移和快照时间戳。
    var coursesUpdatedAt: Date = .distantPast
    var lexueCalendarURL: String = ""
    var courses: [CourseRecord] = []
    /// 已成功同步过的各学期课表快照，供成绩页本地判断尚未出分的课程。
    var cachedCoursesByTerm: [String: [CourseRecord]] = [:]
    /// 这里保留学校最近一次成功返回的原始课表，手动调课存入规则层。
    var schoolCoursesByTerm: [String: [CourseRecord]] = [:]
    /// 手动调课规则，课表页面展示时叠加到学校原始课表。
    var manualCourseRulesByTerm: [String: [ScheduleCourseRule]] = [:]
    /// 当前学期和下一学期的完整转换快照，滚动本地缓存保留相邻两个学期。
    var termSchedulesByTerm: [String: TermScheduleSnapshot] = [:]
    var exams: [ExamRecord] = []
    var customSchedules: [CustomScheduleRecord] = []
    var ddlEvents: [DDLEventRecord] = []
    /// 学校 DDL 的完成状态按事件 ID 保存，供账号同步与刷新复用。
    var lexueDDLCompletionByID: [String: Bool] = [:]
    /// 最近一次成功同步学校 DDL 的时间。
    var ddlUpdatedAt: Date?
    var ddlBeforeDay = 7
    var ddlAfterDay = 3
    var selectedCampusName: String = ""
    var selectedCampusCode: String = ""
    var selectedBuildingID: String = ""
    var cachedClassroomCampuses: [CampusRecord] = []
    var cachedClassroomBuildingsByCampusCode: [String: [BuildingRecord]] = [:]
    var selectedClassroomSectionIDs: [Int] = []
    var isClassroomSectionFilterCustomized = false
    var showSaturday = true
    var showSunday = true
    var showExamInfo = true
    var scheduleDisplayMode: ScheduleDisplayMode = .weekly
    var scheduleCardContentMode: ScheduleCardContentMode = .nameAndLocation
    var showCourseLiveActivityReminder = false
    var courseLiveActivityLeadMinutes = 20
    var timeTable: [TimeSlot] = TimeSlot.default
    var sharedSchedules: [SharedScheduleRecord] = []
    var iCloudSyncEnabled = true
    var updatedAt: Date = .distantPast
    var cloudSyncAnchorAt: Date = .distantPast
    var cloudSyncAnchorRecordTag = ""
    var hasUnpushedCloudChanges = false

    /// 首周日期的解码结果，便于课表直接计算当前周数。
    var firstDay: Date? {
        ScheduleCache.parseScheduleFirstDay(firstDayString)
    }

    private enum CodingKeys: String, CodingKey {
        case primaryScheduleTitle
        case storedCourseScheduleParserVersion
        case currentTerm
        case firstDayString
        case manualFirstDayStringsByTerm
        case coursesUpdatedAt
        case lexueCalendarURL
        case courses
        case cachedCoursesByTerm
        case schoolCoursesByTerm
        case manualCourseRulesByTerm
        case termSchedulesByTerm
        case exams
        case customSchedules
        case ddlEvents
        case lexueDDLCompletionByID
        case ddlUpdatedAt
        case ddlBeforeDay
        case ddlAfterDay
        case selectedCampusName
        case selectedCampusCode
        case selectedBuildingID
        case cachedClassroomCampuses
        case cachedClassroomBuildingsByCampusCode
        case selectedClassroomSectionIDs
        case isClassroomSectionFilterCustomized
        case showSaturday
        case showSunday
        case showExamInfo
        case scheduleDisplayMode
        case scheduleCardContentMode = "scheduleCardContentModeV2"
        case showCourseLiveActivityReminder
        case courseLiveActivityLeadMinutes
        case timeTable
        case sharedSchedules
        case iCloudSyncEnabled
        case updatedAt
        case cloudSyncAnchorAt = "cloudSyncBaselineAt"
        case cloudSyncAnchorRecordTag = "cloudSyncBaselineRecordTag"
        case hasUnpushedCloudChanges
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard !container.allKeys.isEmpty else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "Legacy schedule cache requires a recognized schedule field.")
            )
        }

        currentTerm = try container.decodeIfPresent(String.self, forKey: .currentTerm) ?? ""
        let decodedCourseScheduleParserVersion =
            try container.decodeIfPresent(
                Int.self,
                forKey: .storedCourseScheduleParserVersion
            ) ?? 1
        primaryScheduleTitle = Self.clampedScheduleTitle(
            try container.decodeIfPresent(String.self, forKey: .primaryScheduleTitle) ?? "课表"
        )
        firstDayString = try container.decodeIfPresent(String.self, forKey: .firstDayString) ?? ""
        manualFirstDayStringsByTerm =
            try container.decodeIfPresent(
                [String: String].self,
                forKey: .manualFirstDayStringsByTerm
            ) ?? [:]
        let decodedCoursesUpdatedAt = try container.decodeIfPresent(
            Date.self, forKey: .coursesUpdatedAt)
        lexueCalendarURL =
            try container.decodeIfPresent(String.self, forKey: .lexueCalendarURL) ?? ""
        courses = try container.decodeIfPresent([CourseRecord].self, forKey: .courses) ?? []
        cachedCoursesByTerm =
            try container.decodeIfPresent(
                [String: [CourseRecord]].self,
                forKey: .cachedCoursesByTerm
            ) ?? [:]
        schoolCoursesByTerm =
            try container.decodeIfPresent(
                [String: [CourseRecord]].self,
                forKey: .schoolCoursesByTerm
            ) ?? [:]
        manualCourseRulesByTerm =
            try container.decodeIfPresent(
                [String: [ScheduleCourseRule]].self,
                forKey: .manualCourseRulesByTerm
            ) ?? [:]
        termSchedulesByTerm =
            try container.decodeIfPresent(
                [String: TermScheduleSnapshot].self,
                forKey: .termSchedulesByTerm
            ) ?? [:]
        // 将根级课程数组合入当前学期缓存项。
        if !currentTerm.isEmpty, !courses.isEmpty, cachedCoursesByTerm[currentTerm]?.isEmpty ?? true
        {
            cachedCoursesByTerm[currentTerm] = schoolCoursesByTerm[currentTerm] ?? courses
        }
        exams = try container.decodeIfPresent([ExamRecord].self, forKey: .exams) ?? []
        customSchedules =
            try container.decodeIfPresent([CustomScheduleRecord].self, forKey: .customSchedules)
            ?? []
        ddlEvents = try container.decodeIfPresent([DDLEventRecord].self, forKey: .ddlEvents) ?? []
        lexueDDLCompletionByID =
            try container.decodeIfPresent(
                [String: Bool].self,
                forKey: .lexueDDLCompletionByID
            ) ?? [:]
        ddlUpdatedAt = try container.decodeIfPresent(Date.self, forKey: .ddlUpdatedAt)
        ddlBeforeDay = try container.decodeIfPresent(Int.self, forKey: .ddlBeforeDay) ?? 7
        ddlAfterDay = try container.decodeIfPresent(Int.self, forKey: .ddlAfterDay) ?? 3
        selectedCampusName =
            try container.decodeIfPresent(String.self, forKey: .selectedCampusName) ?? ""
        selectedCampusCode =
            try container.decodeIfPresent(String.self, forKey: .selectedCampusCode) ?? ""
        selectedBuildingID =
            try container.decodeIfPresent(String.self, forKey: .selectedBuildingID) ?? ""
        cachedClassroomCampuses =
            try container.decodeIfPresent([CampusRecord].self, forKey: .cachedClassroomCampuses)
            ?? []
        cachedClassroomBuildingsByCampusCode =
            try container.decodeIfPresent(
                [String: [BuildingRecord]].self,
                forKey: .cachedClassroomBuildingsByCampusCode
            ) ?? [:]
        selectedClassroomSectionIDs =
            try container.decodeIfPresent([Int].self, forKey: .selectedClassroomSectionIDs) ?? []
        isClassroomSectionFilterCustomized =
            try container.decodeIfPresent(
                Bool.self,
                forKey: .isClassroomSectionFilterCustomized
            ) ?? !selectedClassroomSectionIDs.isEmpty
        showSaturday = try container.decodeIfPresent(Bool.self, forKey: .showSaturday) ?? true
        showSunday = try container.decodeIfPresent(Bool.self, forKey: .showSunday) ?? true
        showExamInfo = try container.decodeIfPresent(Bool.self, forKey: .showExamInfo) ?? true
        scheduleDisplayMode =
            try container.decodeIfPresent(ScheduleDisplayMode.self, forKey: .scheduleDisplayMode)
            ?? .weekly
        // V2 使用独立存储键，早期开发版的两态实验值按默认值处理，默认显示名称+地点。
        scheduleCardContentMode =
            try container.decodeIfPresent(
                ScheduleCardContentMode.self, forKey: .scheduleCardContentMode) ?? .nameAndLocation
        showCourseLiveActivityReminder =
            try container.decodeIfPresent(Bool.self, forKey: .showCourseLiveActivityReminder)
            ?? false
        courseLiveActivityLeadMinutes = SchedulePresentationPreferences.normalizedLeadMinutes(
            try container.decodeIfPresent(Int.self, forKey: .courseLiveActivityLeadMinutes) ?? 20
        )
        timeTable =
            try container.decodeIfPresent([TimeSlot].self, forKey: .timeTable) ?? TimeSlot.default
        sharedSchedules =
            (try container.decodeIfPresent([SharedScheduleRecord].self, forKey: .sharedSchedules)
            ?? []).map {
                var schedule = $0
                schedule.title = Self.clampedScheduleTitle(schedule.title)
                return schedule
            }
        iCloudSyncEnabled =
            try container.decodeIfPresent(Bool.self, forKey: .iCloudSyncEnabled) ?? true
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .distantPast
        cloudSyncAnchorAt =
            try container.decodeIfPresent(Date.self, forKey: .cloudSyncAnchorAt) ?? .distantPast
        cloudSyncAnchorRecordTag =
            try container.decodeIfPresent(String.self, forKey: .cloudSyncAnchorRecordTag) ?? ""
        hasUnpushedCloudChanges =
            try container.decodeIfPresent(Bool.self, forKey: .hasUnpushedCloudChanges) ?? false
        // coursesUpdatedAt 缺失时，使用现有缓存更新时间作为课程数据的时间参考。
        coursesUpdatedAt = decodedCoursesUpdatedAt ?? (courses.isEmpty ? .distantPast : updatedAt)
        if !currentTerm.isEmpty, !courses.isEmpty {
            if termSchedulesByTerm[currentTerm]?.courses.isEmpty ?? true {
                termSchedulesByTerm[currentTerm] = TermScheduleSnapshot(
                    term: currentTerm,
                    firstDayString: firstDayString,
                    courses: courses,
                    exams: termSchedulesByTerm[currentTerm]?.exams ?? exams,
                    updatedAt: termSchedulesByTerm[currentTerm]?.updatedAt ?? coursesUpdatedAt
                )
            }
        }

        let anchorTerms = Set(termSchedulesByTerm.keys)
            .union(cachedCoursesByTerm.keys)
            .union(schoolCoursesByTerm.keys)
            .union(currentTerm.isEmpty ? [] : [currentTerm])
        for term in anchorTerms where schoolCoursesByTerm[term] == nil {
            schoolCoursesByTerm[term] =
                termSchedulesByTerm[term]?.courses
                ?? cachedCoursesByTerm[term]
                ?? (term == currentTerm ? courses : [])
        }
        for term in anchorTerms {
            if let schoolCourses = schoolCoursesByTerm[term] {
                cachedCoursesByTerm[term] = schoolCourses
                if let snapshot = termSchedulesByTerm[term], snapshot.courses != schoolCourses {
                    termSchedulesByTerm[term] = TermScheduleSnapshot(
                        term: snapshot.term,
                        firstDayString: snapshot.firstDayString,
                        courses: schoolCourses,
                        exams: snapshot.exams,
                        updatedAt: snapshot.updatedAt
                    )
                }
            }
        }

        normalizeCachedCourses(decodedParserVersion: decodedCourseScheduleParserVersion)

        if let anchor = schoolCoursesByTerm[currentTerm] {
            let reconciliation = ScheduleCourseEditor.reconcile(
                rules: manualCourseRulesByTerm[currentTerm] ?? [],
                with: anchor
            )
            courses = reconciliation.courses
            cachedCoursesByTerm[currentTerm] = anchor
        }
        firstDayString = manualFirstDayStringsByTerm[currentTerm] ?? firstDayString
    }

    private mutating func normalizeCachedCourses(decodedParserVersion: Int) {
        // 解析器版本低于当前版本时，按行级周次规范化 `-1` 小学期记录。
        // 规范化后的 offset 为 0，重复解码保持周次稳定；cachedCoursesByTerm 的课程也应用此规则。
        let migrationTerms = Set(termSchedulesByTerm.keys)
            .union(cachedCoursesByTerm.keys)
            .union(schoolCoursesByTerm.keys)
        for term in migrationTerms {
            let snapshot = termSchedulesByTerm[term]
            let sourceCourses: [CourseRecord]
            if let schoolCourses = schoolCoursesByTerm[term], !schoolCourses.isEmpty {
                sourceCourses = schoolCourses
            } else if let snapshot, !snapshot.courses.isEmpty {
                sourceCourses = snapshot.courses
            } else {
                sourceCourses = cachedCoursesByTerm[term] ?? snapshot?.courses ?? []
            }
            guard !sourceCourses.isEmpty else { continue }
            let normalized = SmallTermWeekNormalizer.normalize(
                term: term,
                firstDayString: snapshot?.firstDayString
                    ?? (term == currentTerm ? firstDayString : ""),
                courses: sourceCourses
            )
            let narrowedCourses: [CourseRecord]
            if decodedParserVersion < Self.courseScheduleParserVersion {
                narrowedCourses = CourseScheduleRowParser.narrowedCourses(normalized.courses)
            } else {
                narrowedCourses = normalized.courses
            }
            guard
                normalized.offset == SmallTermWeekNormalizer.correctionOffset
                    || narrowedCourses != sourceCourses
            else { continue }
            if let snapshot {
                termSchedulesByTerm[term] = TermScheduleSnapshot(
                    term: term,
                    firstDayString: normalized.firstDayString,
                    courses: narrowedCourses,
                    exams: snapshot.exams,
                    updatedAt: snapshot.updatedAt
                )
            }
            cachedCoursesByTerm[term] = narrowedCourses
            schoolCoursesByTerm[term] = narrowedCourses
            if currentTerm == term {
                firstDayString = normalized.firstDayString
                courses = narrowedCourses
            }
        }

    }

    /// 把课表标题裁到统一长度上限。调用方先提供默认标题，再传入需要裁切的文本。
    private static func clampedScheduleTitle(_ title: String) -> String {
        String(
            title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(scheduleNameCharacterLimit)
        )
    }

}

extension LegacyScheduleCache {
    nonisolated func migrated() -> ScheduleCache {
        var cache = ScheduleCache()
        cache.courseData.primaryScheduleTitle = primaryScheduleTitle
        cache.courseData.currentTerm = currentTerm
        cache.courseData.manualFirstDayStringsByTerm = manualFirstDayStringsByTerm
        cache.courseData.manualCourseRulesByTerm = manualCourseRulesByTerm
        cache.courseData.customSchedules = customSchedules
        cache.courseData.timeTable = timeTable
        cache.courseData.sharedSchedules = sharedSchedules
        cache.ddlData.lexueCalendarURL = lexueCalendarURL
        cache.ddlData.ddlEvents = ddlEvents
        cache.ddlData.lexueDDLCompletionByID = lexueDDLCompletionByID
        cache.ddlData.ddlUpdatedAt = ddlUpdatedAt
        cache.ddlData.ddlBeforeDay = ddlBeforeDay
        cache.ddlData.ddlAfterDay = ddlAfterDay
        cache.classroomData.selectedCampusName = selectedCampusName
        cache.classroomData.selectedCampusCode = selectedCampusCode
        cache.classroomData.selectedBuildingID = selectedBuildingID
        cache.classroomData.cachedClassroomCampuses = cachedClassroomCampuses
        cache.classroomData.cachedClassroomBuildingsByCampusCode =
            cachedClassroomBuildingsByCampusCode
        cache.classroomData.selectedClassroomSectionIDs = selectedClassroomSectionIDs
        cache.classroomData.isClassroomSectionFilterCustomized = isClassroomSectionFilterCustomized
        cache.presentation.showSaturday = showSaturday
        cache.presentation.showSunday = showSunday
        cache.presentation.showExamInfo = showExamInfo
        cache.presentation.scheduleDisplayMode = scheduleDisplayMode
        cache.presentation.scheduleCardContentMode = scheduleCardContentMode
        cache.presentation.showCourseLiveActivityReminder = showCourseLiveActivityReminder
        cache.presentation.courseLiveActivityLeadMinutes = courseLiveActivityLeadMinutes
        cache.syncData.iCloudSyncEnabled = iCloudSyncEnabled
        cache.syncData.cloudSyncAnchorAt = cloudSyncAnchorAt
        cache.syncData.cloudSyncAnchorRecordTag = cloudSyncAnchorRecordTag
        cache.syncData.hasUnpushedCloudChanges = hasUnpushedCloudChanges
        cache.updatedAt = updatedAt
        cache.courseData.schedulesByTerm = termSchedulesByTerm
        if cache.courseData.schedulesByTerm[currentTerm] == nil,
            !currentTerm.isEmpty || !firstDayString.isEmpty || !courses.isEmpty || !exams.isEmpty
        {
            cache.courseData.schedulesByTerm[currentTerm] = TermScheduleSnapshot(
                term: currentTerm, firstDayString: firstDayString,
                courses: schoolCoursesByTerm[currentTerm] ?? courses, exams: exams,
                updatedAt: coursesUpdatedAt
            )
        }
        for (term, courses) in cachedCoursesByTerm
        where cache.courseData.schedulesByTerm[term] == nil {
            cache.courseData.schedulesByTerm[term] = TermScheduleSnapshot(
                term: term, firstDayString: "", courses: courses, exams: [], updatedAt: .distantPast
            )
            cache.courseData.archivedTerms.insert(term)
        }
        return cache
    }
}

/// 一条手动调课规则。
///
/// `sourceCourses` 保存规则创建时的学校原始课程；`replacementCourses` 保存显示层结果。
/// 刷新时先比较来源快照，再决定规则继续生效或移除。
public nonisolated struct ScheduleCourseRule: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let sourceIdentity: String
    public let sourceCourses: [CourseRecord]
    public let replacementCourses: [CourseRecord]

    public init(
        id: String = UUID().uuidString,
        sourceIdentity: String,
        sourceCourses: [CourseRecord],
        replacementCourses: [CourseRecord]
    ) {
        self.id = id
        self.sourceIdentity = sourceIdentity
        self.sourceCourses = sourceCourses
        self.replacementCourses = replacementCourses
    }

    public var isLocalAddition: Bool {
        sourceCourses.isEmpty
    }
}

/// 一个学期的完整课表快照。滚动本地缓存保留相邻的两个学期。
public nonisolated struct TermScheduleSnapshot: Codable, Equatable, Sendable {
    public let term: String
    public let firstDayString: String
    public let courses: [CourseRecord]
    public let exams: [ExamRecord]
    public let updatedAt: Date
    public let hasSmallTerm: Bool
    public let smallTermOffsetVerified: Bool

    public static func defaultHasSmallTerm(for term: String) -> Bool {
        term.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("-1")
    }

    public var firstDay: Date? {
        ScheduleCache.parseScheduleFirstDay(firstDayString)
    }

    public var hasDisplayableData: Bool {
        !courses.isEmpty || !exams.isEmpty
    }
    public init(
        term: String, firstDayString: String, courses: [CourseRecord], exams: [ExamRecord],
        updatedAt: Date, hasSmallTerm: Bool? = nil, smallTermOffsetVerified: Bool = true
    ) {
        self.term = term
        self.firstDayString = firstDayString
        self.courses = courses
        self.exams = exams
        self.updatedAt = updatedAt
        self.hasSmallTerm = hasSmallTerm ?? Self.defaultHasSmallTerm(for: term)
        self.smallTermOffsetVerified = smallTermOffsetVerified
    }

    private enum CodingKeys: String, CodingKey {
        case term, firstDayString, courses, exams, updatedAt, hasSmallTerm, smallTermOffsetVerified
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        term = try container.decode(String.self, forKey: .term)
        firstDayString = try container.decode(String.self, forKey: .firstDayString)
        courses = try container.decode([CourseRecord].self, forKey: .courses)
        exams = try container.decode([ExamRecord].self, forKey: .exams)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        hasSmallTerm =
            try container.decodeIfPresent(Bool.self, forKey: .hasSmallTerm)
            ?? Self.defaultHasSmallTerm(for: term)
        smallTermOffsetVerified =
            try container.decodeIfPresent(Bool.self, forKey: .smallTermOffsetVerified) ?? false
    }
}

/// 导入到本地后的分享课表记录。
///
/// 这类课表用于查看与切换；提醒、DDL、空教室偏好继续使用当前账号的私有课表逻辑。
public nonisolated struct SharedScheduleRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public var title: String
    public let importedAt: Date
    public let sharedAt: Date?
    public let currentTerm: String
    public let firstDayString: String
    public let timeTable: [TimeSlot]
    public let courses: [CourseRecord]

    public init(
        id: String = UUID().uuidString,
        title: String,
        importedAt: Date = Date(),
        payload: ScheduleExportPayload
    ) {
        self.id = id
        self.title = title
        self.importedAt = importedAt
        self.sharedAt = payload.exportedAt
        self.currentTerm = payload.currentTerm
        self.firstDayString = payload.firstDayString
        self.timeTable = payload.timeTable
        self.courses = payload.courses
    }

    public var isEmpty: Bool {
        courses.isEmpty
    }
}

/// 地图与外部展示消费的课程快照。
public nonisolated struct ScheduleCourseSnapshot: Equatable, Sendable {
    public let firstDayString: String
    public let timeTable: [TimeSlot]
    public let courses: [CourseRecord]

    public init(firstDayString: String, timeTable: [TimeSlot], courses: [CourseRecord]) {
        self.firstDayString = firstDayString
        self.timeTable = timeTable
        self.courses = courses
    }

    public var firstDay: Date? { ScheduleCache.parseScheduleFirstDay(firstDayString) }
}

extension ScheduleCache {
    public var courseSnapshot: ScheduleCourseSnapshot {
        ScheduleCourseSnapshot(
            firstDayString: firstDayString, timeTable: timeTable, courses: courses)
    }
}

public nonisolated enum ScheduleCacheTimestamp {
    public static func next(after previous: Date, now: Date) -> Date {
        max(now, previous.addingTimeInterval(0.001))
    }

    public static func restored(recordDate: Date, payloadDate: Date, serverDate: Date? = nil)
        -> Date?
    {
        guard abs(recordDate.timeIntervalSince(payloadDate)) <= 1.1 else { return nil }
        return max(recordDate, serverDate ?? recordDate)
    }

    public static func afterCloudSave(_ serverDate: Date, currentDate: Date) -> Date {
        max(serverDate, currentDate)
    }
}

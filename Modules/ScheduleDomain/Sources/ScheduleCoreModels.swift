import Foundation
import ScheduleModels

/// 课程在周视图中的排布方式。
///
/// 按周显示是原有行为；全学期叠加用于快速查看一学期内固定时段的课程概览。
public nonisolated enum ScheduleDisplayMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case weekly
    case allWeeks

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .weekly:
            return "按周显示"
        case .allWeeks:
            return "全学期叠加"
        }
    }
}

/// 课程卡片在“名称”和“地点”之间切换的内容模式。
public nonisolated enum ScheduleCardContentMode: String, CaseIterable, Codable, Identifiable,
    Sendable
{
    case nameAndLocation
    case name
    case location

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .nameAndLocation:
            return "名称和地点"
        case .name:
            return "名称"
        case .location:
            return "地点"
        }
    }
}

/// 节次与时间段的映射。
///
/// `TimeSlot` 是课表、空教室、当前时间线、小组件和灵动岛共同依赖的基础模型。
public nonisolated struct TimeSlot: Codable, Hashable, Identifiable, Sendable {
    public let id: Int
    public let start: String
    public let end: String

    /// 节次身份、时间顺序与日界点规则供缓存、分享和设置共用。
    public static func isValidTable(_ slots: [TimeSlot]) -> Bool {
        guard !slots.isEmpty, slots.count <= ScheduleCourseConstraints.maximumSection else {
            return false
        }
        var previousID = 0
        var previousEnd = -1
        for slot in slots {
            guard slot.id == previousID + 1,
                let start = validMinutes(slot.start), let end = validMinutes(slot.end),
                start >= previousEnd, end > start
            else { return false }
            previousID = slot.id
            previousEnd = end
        }
        return true
    }

    public static func supports(_ courses: [CourseRecord], in slots: [TimeSlot]) -> Bool {
        let ids = Set(slots.map(\.id))
        return courses.allSatisfy { course in
            guard course.hasValidPlacement else { return false }
            if course.weeks.isEmpty { return true }
            return (course.startSection...course.endSection).allSatisfy(ids.contains)
        }
    }

    /// 节次开始时间对应的分钟数，便于当前时间线比较。
    public var startMinutes: Int {
        TimeSlot.parseMinutes(start)
    }

    /// 节次结束时间对应的分钟数。
    public var endMinutes: Int {
        TimeSlot.parseMinutes(end)
    }

    /// 节次区间的可读文本。
    public var rangeText: String {
        "\(start)-\(end)"
    }

    /// 北理当前默认节次表。
    public static let `default`: [TimeSlot] = [
        TimeSlot(id: 1, start: "08:00", end: "08:45"),
        TimeSlot(id: 2, start: "08:50", end: "09:35"),
        TimeSlot(id: 3, start: "09:55", end: "10:40"),
        TimeSlot(id: 4, start: "10:45", end: "11:30"),
        TimeSlot(id: 5, start: "11:35", end: "12:20"),
        TimeSlot(id: 6, start: "13:20", end: "14:05"),
        TimeSlot(id: 7, start: "14:10", end: "14:55"),
        TimeSlot(id: 8, start: "15:15", end: "16:00"),
        TimeSlot(id: 9, start: "16:05", end: "16:50"),
        TimeSlot(id: 10, start: "16:55", end: "17:40"),
        TimeSlot(id: 11, start: "18:30", end: "19:15"),
        TimeSlot(id: 12, start: "19:20", end: "20:05"),
        TimeSlot(id: 13, start: "20:10", end: "20:55"),
    ]

    /// 把 `HH:mm` 字符串解析成分钟数，支持 `24:00` 作为日界点。
    public static func parseMinutes(_ string: String) -> Int {
        validMinutes(string) ?? 0
    }

    public static func validMinutes(_ string: String) -> Int? {
        let parts = string.split(separator: ":", omittingEmptySubsequences: false)
        guard
            parts.count == 2,
            let hour = Int(parts[0]),
            let minute = Int(parts[1]),
            (0...23).contains(hour) || (hour == 24 && minute == 0),
            (0...59).contains(minute)
        else {
            return nil
        }
        return hour * 60 + minute
    }

    /// 把分钟数格式化回 `HH:mm` 文本，最大值为 `24:00`。
    public static func formatMinutes(_ minutes: Int) -> String {
        let clamped = min(max(minutes, 0), 24 * 60)
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }
    public init(id: Int, start: String, end: String) {
        self.id = id
        self.start = start
        self.end = end
    }
}

/// 课表课程记录。
///
/// 这是 iOS 端保存后的统一课程模型，教务接口、缓存、小组件、灵动岛都围绕它工作。
public nonisolated struct CourseRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let term: String
    public let name: String
    public let teacher: String
    public let classroom: String
    public let description: String
    public let weeks: [Int]
    public let weekday: Int
    public let startSection: Int
    public let endSection: Int
    public let campus: String
    public let number: String
    public let credit: Double
    public let hour: Int
    public let type: String
    public let category: String
    public let department: String

    /// 学分使用有限数值；待排课程保留空坐标，已排课程携带完整周次与上课坐标。
    public var hasValidPlacement: Bool {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, credit.isFinite else {
            return false
        }
        if weeks.isEmpty && weekday == 0 && startSection == 0 && endSection == 0 { return true }
        return !weeks.isEmpty && weeks.allSatisfy(ScheduleCourseConstraints.isValidWeek)
            && (1...7).contains(weekday) && startSection > 0 && endSection >= startSection
            && endSection <= ScheduleCourseConstraints.maximumSection
    }

    private enum CodingKeys: String, CodingKey {
        case id, term, name, teacher, classroom, description, weeks, weekday, startSection,
            endSection
        case campus, number, credit, hour, type, category, department
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        term = try values.decode(String.self, forKey: .term)
        name = try values.decode(String.self, forKey: .name)
        teacher = try values.decode(String.self, forKey: .teacher)
        classroom = try values.decode(String.self, forKey: .classroom)
        description = try values.decode(String.self, forKey: .description)
        weeks = try values.decode([Int].self, forKey: .weeks)
        weekday = try values.decode(Int.self, forKey: .weekday)
        startSection = try values.decode(Int.self, forKey: .startSection)
        endSection = try values.decode(Int.self, forKey: .endSection)
        campus = try values.decode(String.self, forKey: .campus)
        number = try values.decode(String.self, forKey: .number)
        credit = try values.decode(Double.self, forKey: .credit)
        hour = try values.decode(Int.self, forKey: .hour)
        type = try values.decode(String.self, forKey: .type)
        category = try values.decode(String.self, forKey: .category)
        department = try values.decode(String.self, forKey: .department)
        guard hasValidPlacement else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription:
                        "Course requires finite credits, valid weeks, weekday and bounded sections."
                ))
        }
    }

    /// 课程占用的节次文本。
    public var sectionText: String {
        "第\(startSection)-\(endSection)节"
    }

    public var creditText: String {
        guard credit.isFinite, credit > 0 else { return "-" }
        if credit.rounded() == credit {
            return String(format: "%.0f", credit)
        }
        return String(format: "%.1f", credit)
    }

    /// 根据当前时间表配置，把节次映射成具体的起止时间。
    public func timeText(using timeTable: [TimeSlot]) -> String {
        guard
            let start = timeTable.first(where: { $0.id == startSection }),
            let end = timeTable.first(where: { $0.id == endSection })
        else {
            return sectionText
        }

        return "\(start.start)-\(end.end)"
    }

    /// 只替换周次，供学校行解析和小学期整体校正共用。
    public nonisolated func replacingWeeks(_ weeks: [Int]) -> CourseRecord {
        CourseRecord(
            id: id,
            term: term,
            name: name,
            teacher: teacher,
            classroom: classroom,
            description: description,
            weeks: weeks,
            weekday: weekday,
            startSection: startSection,
            endSection: endSection,
            campus: campus,
            number: number,
            credit: credit,
            hour: hour,
            type: type,
            category: category,
            department: department
        )
    }

    /// 仅替换课程标识，供教务重复排课行去重区分使用。
    public nonisolated func replacingID(_ id: String) -> CourseRecord {
        CourseRecord(
            id: id,
            term: term,
            name: name,
            teacher: teacher,
            classroom: classroom,
            description: description,
            weeks: weeks,
            weekday: weekday,
            startSection: startSection,
            endSection: endSection,
            campus: campus,
            number: number,
            credit: credit,
            hour: hour,
            type: type,
            category: category,
            department: department
        )
    }
    public init(
        id: String,
        term: String,
        name: String,
        teacher: String,
        classroom: String,
        description: String,
        weeks: [Int],
        weekday: Int,
        startSection: Int,
        endSection: Int,
        campus: String,
        number: String,
        credit: Double,
        hour: Int,
        type: String,
        category: String,
        department: String
    ) {
        self.id = id
        self.term = term
        self.name = name
        self.teacher = teacher
        self.classroom = classroom
        self.description = description
        self.weeks = weeks
        self.weekday = weekday
        self.startSection = startSection
        self.endSection = endSection
        self.campus = campus
        self.number = number
        self.credit = credit
        self.hour = hour
        self.type = type
        self.category = category
        self.department = department
    }
}

/// 手动新增课程时使用的草稿模型。
///
/// 课程本体使用 `CourseRecord` 保存，草稿用于表单输入和本地校验。
public struct CourseDraft: Equatable {
    public var title = ""
    public var teacher = ""
    public var classroom = ""
    public var buildingName = ""
    public var roomNumber = ""
    public var weekday = 1
    public var startSection = 1
    public var endSection = 2
    public var weeksText = ""
    /// 空值沿起止节次初始化，空数组保留用户清空后的选择。
    public var selectedSections: [Int]?
    public init(
        title: String = "",
        teacher: String = "",
        classroom: String = "",
        buildingName: String = "",
        roomNumber: String = "",
        weekday: Int = 1,
        startSection: Int = 1,
        endSection: Int = 2,
        weeksText: String = "",
        selectedSections: [Int]? = nil
    ) {
        self.title = title
        self.teacher = teacher
        self.classroom = classroom
        self.buildingName = buildingName
        self.roomNumber = roomNumber
        self.weekday = weekday
        self.startSection = startSection
        self.endSection = endSection
        self.weeksText = weeksText
        self.selectedSections = selectedSections
    }
}

/// 课程本体的稳定身份，用于合并同一门课的多条排课记录。
public nonisolated func scheduleCourseIdentity(_ course: CourseRecord) -> String {
    scheduleCourseIdentity(number: course.number, name: course.name, teacher: course.teacher)
}

public nonisolated func scheduleCourseIdentity(number: String, name: String, teacher: String)
    -> String
{
    let number = number.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if !number.isEmpty {
        return "number:\(number)|name:\(name)"
    }
    return
        """
        name:\(name)|teacher:\
        \(teacher.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        """
}

/// 同一门课在同一星期、同一节次的排课身份。
public nonisolated func arrangementIdentity(_ course: CourseRecord) -> String {
    let campus = course.campus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let classroom = course.classroom.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return
        """
        \(scheduleCourseIdentity(course))|weekday:\(course.weekday)|sections:\
        \(course.startSection)-\(course.endSection)|campus:\(campus)|classroom:\(classroom)
        """
}

/// 课表刷新时用于定位同一门学校课程的稳定身份。
public nonisolated func courseSourceIdentity(_ course: CourseRecord) -> String {
    let number = course.number.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if !number.isEmpty {
        return "number:\(number)"
    }
    return "name:\(course.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
}

/// 比较学校课程来源数据，排除服务器记录 ID。
public nonisolated func scheduleCourseSourceValue(_ course: CourseRecord) -> String {
    [
        course.term,
        course.name,
        course.teacher,
        course.classroom,
        course.description,
        course.weeks.sorted().map(String.init).joined(separator: ","),
        String(course.weekday),
        String(course.startSection),
        String(course.endSection),
        course.campus,
        course.number,
        course.credit.description,
        String(course.hour),
        course.type,
        course.category,
        course.department,
    ].joined(separator: "\u{001F}")
}

public nonisolated func courseSourcesEqual(_ lhs: [CourseRecord], _ rhs: [CourseRecord]) -> Bool {
    guard lhs.count == rhs.count else { return false }
    if lhs.isEmpty { return true }
    return lhs.map(scheduleCourseSourceValue).sorted()
        == rhs.map(scheduleCourseSourceValue).sorted()
}

public nonisolated func courseDisplaysEqual(_ lhs: [CourseRecord], _ rhs: [CourseRecord]) -> Bool {
    guard lhs.count == rhs.count else { return false }
    if lhs.isEmpty { return true }
    return lhs.map { "\($0.id)\u{001F}\(scheduleCourseSourceValue($0))" }.sorted()
        == rhs.map { "\($0.id)\u{001F}\(scheduleCourseSourceValue($0))" }.sorted()
}

/// 考试记录。
///
/// 考试数据用于课表页展示，模型保留完整字段，供扩展按需复用。
public nonisolated struct ExamRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let term: String
    public let name: String
    public let courseID: String
    public let teacher: String
    public let classroom: String
    public let dateString: String
    public let beginTime: String
    public let endTime: String
    public let examMode: String
    public let seatID: String
    public var isPendingArrangement: Bool { beginTime.isEmpty && endTime.isEmpty }
    public var hasValidPlacement: Bool {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !courseID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return false }
        if isPendingArrangement {
            return dateString.isEmpty || ScheduleSharedDateCodec.parseDate(dateString) != nil
        }
        guard ScheduleSharedDateCodec.parseDate(dateString) != nil,
            let start = TimeSlot.validMinutes(beginTime), let end = TimeSlot.validMinutes(endTime)
        else { return false }
        return start < 24 * 60 && end > start
    }
    public init(
        id: String,
        term: String,
        name: String,
        courseID: String,
        teacher: String,
        classroom: String,
        dateString: String,
        beginTime: String,
        endTime: String,
        examMode: String,
        seatID: String
    ) {
        self.id = id
        self.term = term
        self.name = name
        self.courseID = courseID
        self.teacher = teacher
        self.classroom = classroom
        self.dateString = dateString
        self.beginTime = beginTime
        self.endTime = endTime
        self.examMode = examMode
        self.seatID = seatID
    }
}

public nonisolated enum DDLImageGuide {
    public static let maximumImageCount = 9
    public static let maximumImageBytes = 1_024 * 1_024
    public static let maximumTotalBytes = 16 * 1_024 * 1_024
    public static func totalBytes(in events: [DDLEventRecord]) -> Int {
        events.reduce(0) { $0 + ($1.images ?? []).reduce(0) { $0 + $1.data.count } }
    }
    public static func isValid(_ images: [DDLImageAttachment]) -> Bool {
        images.count <= maximumImageCount && Set(images.map(\.id)).count == images.count
            && images.allSatisfy { !$0.data.isEmpty && $0.data.count <= maximumImageBytes }
    }
}

public nonisolated struct DDLImageAttachment: Codable, Identifiable, Hashable, Sendable {
    public let id: UUID
    public let data: Data
    public init(id: UUID = UUID(), data: Data) {
        self.id = id
        self.data = data
    }
}

/// 学校同步与手动新建共用的 DDL 本地记录。
public nonisolated struct DDLEventRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public var group: String
    public var title: String
    public var text: String
    public var dueAt: Date
    public var done: Bool
    public var sourceCourseIDs: Set<Int>?
    public var images: [DDLImageAttachment]?
    public var isSchoolSynced: Bool { group == "lexue" || group == "eclass" }
    public var displayTitle: String {
        guard group == "lexue" else { return title }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = " 已到期"
        guard trimmedTitle.hasSuffix(suffix) else { return title }
        return String(trimmedTitle.dropLast(suffix.count)).trimmingCharacters(
            in: .whitespacesAndNewlines)
    }
    public var hasValidRecord: Bool {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            dueAt.timeIntervalSince1970.isFinite,
            DDLImageGuide.isValid(images ?? [])
        else { return false }
        return isSchoolSynced
            || !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && title.utf8.count <= ScheduleCourseConstraints.maximumFieldBytes
                && text.utf8.count <= ScheduleCourseConstraints.maximumFieldBytes
    }
    public var sourceTitle: String {
        switch group {
        case "lexue": "乐学"
        case "eclass": "课程中心"
        default: "自定义"
        }
    }
    /// 学校记录沿已有标识打开作业或对应日期的日历。
    public var browserURL: URL? {
        switch group {
        case "lexue":
            guard let timestamp = Int(exactly: dueAt.timeIntervalSince1970.rounded(.down)) else {
                return nil
            }
            return URL(
                string: "https://lexue.bit.edu.cn/calendar/view.php?view=day&time=\(timestamp)")
        case "eclass":
            if id.hasPrefix("eclass:"), let activityID = Int(id.dropFirst("eclass:".count)),
                activityID > 0,
                let courseID = sourceCourseIDs?.filter({ $0 > 0 }).min()
            {
                return URL(
                    string:
                        """
                        https://zy-eclass.bit.edu.cn/course/\(courseID)/learning-activity/full-\
                        screen#/\(activityID)
                        """
                )
            }
            return URL(string: "https://zy-eclass.bit.edu.cn/user/index")
        default:
            return nil
        }
    }
    public init(
        id: String, group: String, title: String, text: String, dueAt: Date, done: Bool,
        sourceCourseIDs: Set<Int>? = nil, images: [DDLImageAttachment]? = nil
    ) {
        self.id = id
        self.group = group
        self.title = title
        self.text = text
        self.dueAt = dueAt
        self.done = done
        self.sourceCourseIDs = sourceCourseIDs
        self.images = images
    }
}

/// 手动新增 / 编辑 DDL 时使用的草稿模型。
///
/// 草稿模型用于表单编辑过程。
public struct DDLDraft: Equatable {
    public var title = ""
    public var dueAt = Date()
    public var text = ""
    public var images: [DDLImageAttachment] = []
    public init(
        title: String = "", dueAt: Date = Date(), text: String = "",
        images: [DDLImageAttachment] = []
    ) {
        self.title = title
        self.dueAt = dueAt
        self.text = text
        self.images = images
    }
}

/// 自定义课程块记录。
///
/// 用于补充学校接口之外的个人日程，也参与灵动岛“下一项”判断。
public nonisolated struct CustomScheduleRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public var title: String
    public var subtitle: String
    public var description: String
    public var dateString: String
    public var beginTime: String
    public var endTime: String
    public var additionalDateStrings: [String]?
    public var hasValidPlacement: Bool {
        let dates = [dateString] + (additionalDateStrings ?? [])
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            [title, subtitle, description].allSatisfy({
                $0.utf8.count <= ScheduleCourseConstraints.maximumFieldBytes
            }),
            dates.allSatisfy({ ScheduleSharedDateCodec.parseDate($0) != nil }),
            Set(dates).count == dates.count,
            let start = TimeSlot.validMinutes(beginTime), let end = TimeSlot.validMinutes(endTime)
        else { return false }
        return start < 24 * 60 && end > start
    }
    public var occurrenceDateStrings: [String] {
        Array(Set([dateString] + (additionalDateStrings ?? []))).sorted()
    }
    public func occurrenceID(for dateString: String) -> String {
        "custom-\(id)-\(dateString)"
    }
    public init(
        id: String, title: String, subtitle: String, description: String, dateString: String,
        beginTime: String, endTime: String, additionalDateStrings: [String]? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.description = description
        self.dateString = dateString
        self.beginTime = beginTime
        self.endTime = endTime
        self.additionalDateStrings = additionalDateStrings
    }
}

/// 自定义课程块编辑草稿。
public struct CustomScheduleDraft: Equatable {
    public var title = ""
    public var subtitle = ""
    public var description = ""
    public var date = Date()
    public var beginTime = Date()
    public var endTime = Date()
    public var selectedWeeks: [Int] = []
    public init(
        title: String = "",
        subtitle: String = "",
        description: String = "",
        date: Date = Date(),
        beginTime: Date = Date(),
        endTime: Date = Date(),
        selectedWeeks: [Int] = []
    ) {
        self.title = title
        self.subtitle = subtitle
        self.description = description
        self.date = date
        self.beginTime = beginTime
        self.endTime = endTime
        self.selectedWeeks = selectedWeeks
    }
}

/// 空教室查询使用的校区记录。
///
/// 学校返回的校区元数据，用于填充选择器。
public nonisolated struct CampusRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let code: String
    public init(id: String, name: String, code: String) {
        self.id = id
        self.name = name
        self.code = code
    }
}

/// 空教室查询使用的教学楼记录。
///
/// 教学楼记录会被缓存，并用于“根据下一节课教室自动匹配教学楼”的逻辑。
public nonisolated struct BuildingRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let buildingCode: String
    public let campusName: String
    public let campusCode: String
    public init(
        id: String, name: String, buildingCode: String, campusName: String, campusCode: String
    ) {
        self.id = id
        self.name = name
        self.buildingCode = buildingCode
        self.campusName = campusName
        self.campusCode = campusCode
    }
}

/// 空教室接口原始教室记录。
///
/// 原始记录保存占用时段，视图模型据此生成空闲时段文案。
public nonisolated struct ClassroomRecord: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let busyTimeCodes: [Int]
    public var hasValidOccupancy: Bool {
        !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && busyTimeCodes.allSatisfy {
                (1...ScheduleCourseConstraints.maximumSection).contains($0)
            }
    }
    public init(id: String, name: String, busyTimeCodes: [Int]) {
        self.id = id
        self.name = name
        self.busyTimeCodes = busyTimeCodes
    }
}

/// 供界面展示的教室空闲状态。
///
/// 这是已经完成格式化、适合直接渲染到列表中的衍生模型。
public nonisolated struct ClassroomAvailability: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let prettyFreeTimes: String
    public let isFreeNow: Bool
    public let freeSections: [Int]
    public init(
        id: String, name: String, prettyFreeTimes: String, isFreeNow: Bool, freeSections: [Int]
    ) {
        self.id = id
        self.name = name
        self.prettyFreeTimes = prettyFreeTimes
        self.isFreeNow = isFreeNow
        self.freeSections = freeSections
    }
}

import Foundation

extension Notification.Name {
    /// 共享课表快照更新通知。
    ///
    /// 当前进程的 Watch App 页面监听这条通知，在本地镜像更新后刷新视图；
    /// Widget 通过 `WidgetCenter` 刷新时间线。iPhone 与 Watch 的跨进程更新
    /// 通过 App Group 文件和 WatchConnectivity 传递。
    public static let scheduleExternalSnapshotDidChange = Notification.Name(
        "BIT101.ScheduleExternalSnapshotDidChange")
}

/// 课表外部展示能力共用的 App Group 标识。
///
/// 桌面/锁屏 Widget、Apple Watch App 和 Smart Stack 共用这份共享快照；
/// Live Activity 由 ActivityKit 状态契约承载展示内容。各外部展示层复用这一层抽象，
/// 保持容器标识和文件路径一致。
public nonisolated enum ScheduleSharedContainer {
    public static let identifier = "group.BIT101-dev.BIT101-iOS.shared"
    public static let directoryName = "Widgets"
    /// 主 App、Widget 与 Watch 通过 App Group 使用此快照文件名。
    public static let snapshotFileName = "schedule-widget-snapshot.json"
}

/// 对外部展示层暴露的精简节次模型。
///
/// 该模型独立于主 App 的 `TimeSlot`，供 Watch、Widget 和 Live Activity 依赖。
public nonisolated struct ScheduleExternalTimeSlotSnapshot: Codable, Hashable, Sendable {
    public init(id: Int, start: String, end: String) {
        self.id = id
        self.start = start
        self.end = end
    }

    public let id: Int
    public let start: String
    public let end: String
}

/// 对外部展示层暴露的精简课程模型。
///
/// 共享模型包含计算当前课程与后续课程所需字段。
public nonisolated struct ScheduleExternalCourseSnapshot: Codable, Hashable, Sendable {
    public init(
        id: String, name: String, classroom: String, teacher: String, weeks: [Int], weekday: Int,
        startSection: Int, endSection: Int
    ) {
        self.id = id
        self.name = name
        self.classroom = classroom
        self.teacher = teacher
        self.weeks = weeks
        self.weekday = weekday
        self.startSection = startSection
        self.endSection = endSection
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, classroom, teacher, weeks, weekday, startSection, endSection
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        classroom = try values.decodeIfPresent(String.self, forKey: .classroom) ?? ""
        teacher = try values.decodeIfPresent(String.self, forKey: .teacher) ?? ""
        weeks = try values.decode([Int].self, forKey: .weeks)
        weekday = try values.decode(Int.self, forKey: .weekday)
        startSection = try values.decode(Int.self, forKey: .startSection)
        endSection = try values.decodeIfPresent(Int.self, forKey: .endSection) ?? startSection
    }

    public let id: String
    public let name: String
    public let classroom: String
    public let teacher: String
    public let weeks: [Int]
    public let weekday: Int
    public let startSection: Int
    public let endSection: Int
}

/// Widget 与 Watch 共用个人日程的日期与时间范围。
public nonisolated struct ScheduleExternalCustomScheduleSnapshot: Codable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let dateStrings: [String]
    public let beginTime: String
    public let endTime: String

    public init(
        id: String, title: String, subtitle: String, dateStrings: [String], beginTime: String,
        endTime: String
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.dateStrings = dateStrings
        self.beginTime = beginTime
        self.endTime = endTime
    }

    public var hasValidRecord: Bool {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !dateStrings.isEmpty,
            dateStrings.count <= ScheduleExternalSnapshotCodec.maximumCourseCount,
            Set(dateStrings).count == dateStrings.count,
            ([id, title, subtitle, beginTime, endTime] + dateStrings).allSatisfy({
                $0.utf8.count <= ScheduleCourseConstraints.maximumFieldBytes
            })
        else { return false }
        return dateStrings.allSatisfy { value in
            guard let day = ScheduleSharedDateCodec.parseDate(value),
                let start = ScheduleSharedDateCodec.combine(date: day, time: beginTime),
                let end = ScheduleSharedDateCodec.combine(date: day, time: endTime)
            else { return false }
            return ScheduleSharedDateCodec.calendar.isDate(start, inSameDayAs: day) && end > start
        }
    }
}

/// DDL 小组件消费的最小待办摘要。
public nonisolated struct ScheduleExternalDeadlineSnapshot: Codable, Hashable, Identifiable,
    Sendable
{
    public let id: String
    public let title: String
    public let subtitle: String
    public let sourceTitle: String
    public let dueAt: Date

    public init(id: String, title: String, subtitle: String, sourceTitle: String, dueAt: Date) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.sourceTitle = sourceTitle
        self.dueAt = dueAt
    }

    public var hasValidRecord: Bool {
        !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && dueAt.timeIntervalSince1970.isFinite
            && [id, title, subtitle, sourceTitle].allSatisfy {
                $0.utf8.count <= ScheduleCourseConstraints.maximumFieldBytes
            }
    }
}

/// 主 App 导出、Widget 和 Watch 读取的统一日程快照。
///
/// 这份结构定义跨 target 的稳定界限：
/// - 主 App 从完整缓存裁剪出可共享的最小信息
/// - Widget 和 Watch 依赖这份快照，与主 App 状态机保持解耦
public nonisolated struct ScheduleExternalSnapshot: Codable, Hashable, Sendable {
    public let generatedAt: Date
    public let revision: UInt64
    public let isLoggedIn: Bool
    /// 跨设备账号隔离使用的稳定摘要；字段名沿用既有传输约定。
    public let studentID: String
    public let firstDayString: String
    public let timeTable: [ScheduleExternalTimeSlotSnapshot]
    public let courses: [ScheduleExternalCourseSnapshot]
    public let customSchedules: [ScheduleExternalCustomScheduleSnapshot]
    public let deadlines: [ScheduleExternalDeadlineSnapshot]
    public let ddlAfterDay: Int

    public init(
        generatedAt: Date = Date(),
        revision: UInt64 = 0,
        isLoggedIn: Bool,
        studentID: String,
        firstDayString: String,
        timeTable: [ScheduleExternalTimeSlotSnapshot],
        courses: [ScheduleExternalCourseSnapshot],
        customSchedules: [ScheduleExternalCustomScheduleSnapshot] = [],
        deadlines: [ScheduleExternalDeadlineSnapshot] = [],
        ddlAfterDay: Int = 3
    ) {
        self.generatedAt = generatedAt
        self.revision = revision
        self.isLoggedIn = isLoggedIn
        self.studentID = studentID
        self.firstDayString = firstDayString
        self.timeTable = timeTable
        self.courses = courses
        self.customSchedules = customSchedules
        self.deadlines = deadlines
        self.ddlAfterDay = ddlAfterDay
    }

    /// Returns a copy carrying the opaque local account namespace used for cross-device validation.
    public func replacingStudentID(with identifier: String) -> ScheduleExternalSnapshot {
        ScheduleExternalSnapshot(
            generatedAt: generatedAt,
            revision: revision,
            isLoggedIn: isLoggedIn,
            studentID: identifier,
            firstDayString: firstDayString,
            timeTable: timeTable,
            courses: courses,
            customSchedules: customSchedules,
            deadlines: deadlines,
            ddlAfterDay: ddlAfterDay
        )
    }

    /// 接收端携带已接受版本，主端恢复后继续推进共享快照序列。
    public func advancingRevision(after knownRevision: UInt64) -> ScheduleExternalSnapshot? {
        guard knownRevision >= revision else { return self }
        guard knownRevision < UInt64.max else { return nil }
        return ScheduleExternalSnapshot(
            generatedAt: generatedAt, revision: knownRevision + 1,
            isLoggedIn: isLoggedIn, studentID: studentID, firstDayString: firstDayString,
            timeTable: timeTable, courses: courses, customSchedules: customSchedules,
            deadlines: deadlines, ddlAfterDay: ddlAfterDay)
    }

    private enum CodingKeys: String, CodingKey {
        case generatedAt
        case revision
        case isLoggedIn
        case studentID
        case firstDayString
        case timeTable
        case courses
        case customSchedules
        case deadlines
        case ddlAfterDay
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        generatedAt = try container.decodeIfPresent(Date.self, forKey: .generatedAt) ?? .distantPast
        revision = try container.decodeIfPresent(UInt64.self, forKey: .revision) ?? 0
        isLoggedIn = try container.decodeIfPresent(Bool.self, forKey: .isLoggedIn) ?? false
        studentID = try container.decodeIfPresent(String.self, forKey: .studentID) ?? ""
        firstDayString = try container.decodeIfPresent(String.self, forKey: .firstDayString) ?? ""
        timeTable =
            try container.decodeIfPresent(
                [ScheduleExternalTimeSlotSnapshot].self, forKey: .timeTable) ?? []
        courses =
            try container.decodeIfPresent([ScheduleExternalCourseSnapshot].self, forKey: .courses)
            ?? []
        customSchedules =
            try container.decodeIfPresent(
                [ScheduleExternalCustomScheduleSnapshot].self, forKey: .customSchedules) ?? []
        deadlines =
            try container.decodeIfPresent(
                [ScheduleExternalDeadlineSnapshot].self, forKey: .deadlines) ?? []
        ddlAfterDay = try container.decodeIfPresent(Int.self, forKey: .ddlAfterDay) ?? 3
    }
}

public nonisolated enum WatchScheduleSyncError: Error, Equatable, Sendable {
    case notSupported, noSnapshot, invalidPayload, staleSnapshot, persistenceFailed, transferFailed
}

public nonisolated enum WatchScheduleSyncOutcome: Equatable, Sendable {
    case received, requested
}

/// `ScheduleExternalSnapshot` 的统一传输编解码器。
///
/// 磁盘快照和 WatchConnectivity 采用相同的日期策略。每次调用创建独立的
/// encoder / decoder，隔离并发消费方的可变 Foundation 编码器。
public nonisolated enum ScheduleExternalSnapshotCodec {
    public static let maximumEncodedBytes = 1_048_576
    public static let maximumCourseCount = 4_096
    public static let maximumFieldBytes = ScheduleCourseConstraints.maximumFieldBytes

    private enum ValidationFailure: String {
        case revision
        case firstDay
        case timeTable
        case coursePlacement
        case courseCount
        case courseFieldSize
        case customScheduleCount
        case customScheduleRecord
        case customScheduleDuplicateID
        case deadlineCount
        case deadlineRecord
        case deadlineDuplicateID
        case ddlAfterDay
        case timeTableCount
        case metadataFieldSize

        var code: Int {
            switch self {
            case .revision: 1
            case .firstDay: 2
            case .timeTable: 3
            case .coursePlacement: 4
            case .courseCount: 5
            case .courseFieldSize: 6
            case .customScheduleCount: 7
            case .customScheduleRecord: 8
            case .customScheduleDuplicateID: 9
            case .deadlineCount: 10
            case .deadlineRecord: 11
            case .deadlineDuplicateID: 12
            case .ddlAfterDay: 13
            case .timeTableCount: 14
            case .metadataFieldSize: 15
            }
        }
    }

    private static func invalidValue(_ reason: ValidationFailure) -> CocoaError {
        CocoaError(
            .coderInvalidValue,
            userInfo: [
                NSUnderlyingErrorKey: NSError(
                    domain: "BIT101.ScheduleExternalSnapshot.\(reason.rawValue)",
                    code: reason.code
                )
            ]
        )
    }

    private static func validate(_ snapshot: ScheduleExternalSnapshot) throws {
        guard snapshot.revision < UInt64.max else { throw invalidValue(.revision) }
        try validateCourses(snapshot)
        try validateCustomSchedules(snapshot)
        try validateDeadlines(snapshot)
        guard (0...30).contains(snapshot.ddlAfterDay) else { throw invalidValue(.ddlAfterDay) }
        guard snapshot.timeTable.count <= ScheduleCourseConstraints.maximumSection else {
            throw invalidValue(.timeTableCount)
        }
        guard
            [snapshot.studentID, snapshot.firstDayString].allSatisfy({
                $0.utf8.count <= maximumFieldBytes
            }),
            snapshot.timeTable.allSatisfy({
                $0.start.utf8.count <= maximumFieldBytes && $0.end.utf8.count <= maximumFieldBytes
            })
        else { throw invalidValue(.metadataFieldSize) }
        try validateTotalBytes(snapshot)
    }

    private static func validateCourses(_ snapshot: ScheduleExternalSnapshot) throws {
        guard snapshot.courses.count <= maximumCourseCount else {
            throw invalidValue(.courseCount)
        }
        guard
            snapshot.courses.allSatisfy({ course in
                course.weeks.count <= ScheduleCourseConstraints.maximumWeek * 2
                    && [course.id, course.name, course.classroom, course.teacher].allSatisfy {
                        $0.utf8.count <= maximumFieldBytes
                    }
            })
        else { throw invalidValue(.courseFieldSize) }
        guard snapshot.isLoggedIn, !snapshot.courses.isEmpty else { return }
        guard ScheduleSharedDateCodec.parseDate(snapshot.firstDayString) != nil else {
            throw invalidValue(.firstDay)
        }
        let uniqueSlots = Set(snapshot.timeTable.map(\.id))
        guard uniqueSlots.count == snapshot.timeTable.count else {
            throw invalidValue(.timeTable)
        }
        guard ScheduleOccurrenceResolver.hasValidCourses(snapshot) else {
            throw invalidValue(.coursePlacement)
        }
    }

    private static func validateCustomSchedules(_ snapshot: ScheduleExternalSnapshot) throws {
        guard snapshot.customSchedules.count <= maximumCourseCount else {
            throw invalidValue(.customScheduleCount)
        }
        guard snapshot.customSchedules.allSatisfy(\.hasValidRecord) else {
            throw invalidValue(.customScheduleRecord)
        }
        guard Set(snapshot.customSchedules.map(\.id)).count == snapshot.customSchedules.count else {
            throw invalidValue(.customScheduleDuplicateID)
        }
    }

    private static func validateDeadlines(_ snapshot: ScheduleExternalSnapshot) throws {
        guard snapshot.deadlines.count <= maximumCourseCount else {
            throw invalidValue(.deadlineCount)
        }
        guard snapshot.deadlines.allSatisfy(\.hasValidRecord) else {
            throw invalidValue(.deadlineRecord)
        }
        guard Set(snapshot.deadlines.map(\.id)).count == snapshot.deadlines.count else {
            throw invalidValue(.deadlineDuplicateID)
        }
    }

    private static func validateTotalBytes(_ snapshot: ScheduleExternalSnapshot) throws {
        var totalBytes = snapshot.studentID.utf8.count + snapshot.firstDayString.utf8.count
        for slot in snapshot.timeTable {
            totalBytes += slot.start.utf8.count + slot.end.utf8.count
        }
        for course in snapshot.courses {
            totalBytes +=
                course.id.utf8.count + course.name.utf8.count
                + course.classroom.utf8.count + course.teacher.utf8.count
        }
        for item in snapshot.customSchedules {
            totalBytes +=
                item.id.utf8.count + item.title.utf8.count + item.subtitle.utf8.count
                + item.beginTime.utf8.count + item.endTime.utf8.count
            for dateString in item.dateStrings {
                totalBytes += dateString.utf8.count
            }
        }
        for deadline in snapshot.deadlines {
            totalBytes +=
                deadline.id.utf8.count + deadline.title.utf8.count
                + deadline.subtitle.utf8.count + deadline.sourceTitle.utf8.count
        }
        guard totalBytes <= maximumEncodedBytes else {
            throw CocoaError(.fileReadTooLarge)
        }
    }

    public nonisolated static func encode(
        _ snapshot: ScheduleExternalSnapshot,
        outputFormatting: JSONEncoder.OutputFormatting = []
    ) throws -> Data {
        try validate(snapshot)
        let encoder = JSONEncoder()
        encoder.outputFormatting = outputFormatting
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snapshot)
        guard data.count <= maximumEncodedBytes else { throw CocoaError(.fileReadTooLarge) }
        return data
    }

    public nonisolated static func decode(_ data: Data) throws -> ScheduleExternalSnapshot {
        guard data.count <= maximumEncodedBytes else { throw CocoaError(.fileReadTooLarge) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot = try decoder.decode(ScheduleExternalSnapshot.self, from: data)
        try validate(snapshot)
        return snapshot
    }
}

/// iPhone 与 Watch 之间传输课表镜像时使用的稳定字段约定。
public enum WatchScheduleTransferProtocol {
    public nonisolated static let snapshotDataKey = "schedule_external_snapshot_data"
    public nonisolated static let requestLatestSnapshotKey = "request_latest_schedule_snapshot"
    public nonisolated static let knownRevisionKey = "known_schedule_revision"

    public nonisolated static func snapshotContext(_ data: Data) -> [String: Any] {
        [snapshotDataKey: data]
    }

    public nonisolated static func requestContext(knownRevision: UInt64 = 0) -> [String: Any] {
        [requestLatestSnapshotKey: true, knownRevisionKey: String(knownRevision)]
    }

    public nonisolated static func knownRevision(from context: [String: Any]) -> UInt64? {
        guard requestsLatestSnapshot(context), let value = context[knownRevisionKey] as? String
        else { return nil }
        guard let revision = UInt64(value), revision < UInt64.max else { return nil }
        return revision
    }

    public nonisolated static func snapshotData(from context: [String: Any]) -> Data? {
        context[snapshotDataKey] as? Data
    }

    public nonisolated static func requestsLatestSnapshot(_ context: [String: Any]) -> Bool {
        context[requestLatestSnapshotKey] as? Bool == true
    }
}

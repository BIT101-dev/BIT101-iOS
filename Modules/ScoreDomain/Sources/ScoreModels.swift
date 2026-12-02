import Foundation

/// 实验课排课系统返回的单条实验分项成绩。
public nonisolated struct ScoreLabItem: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let term: String
    public let courseNumber: String
    public let courseName: String
    public let projectName: String
    public let scoreText: String
    public let remark: String

    public init(
        id: String,
        term: String,
        courseNumber: String,
        courseName: String,
        projectName: String,
        scoreText: String,
        remark: String = ""
    ) {
        self.id = id
        self.term = term
        self.courseNumber = courseNumber
        self.courseName = courseName
        self.projectName = projectName
        self.scoreText = scoreText
        self.remark = remark
    }
}

/// 成绩页面消费的学校课程摘要，由应用组合层投影。
public nonisolated struct ScoreCourseSummary: Identifiable, Hashable, Sendable {
    public let id: String
    public let term: String
    public let name: String
    public let number: String
    public let type: String
    public let teacher: String
    public let classroom: String
    public let campus: String
    public let description: String
    public let creditText: String
    public let scheduleText: String
    public let weeksText: String
    public let hourText: String
    public let labItems: [ScoreLabItem]

    public init(
        id: String,
        term: String,
        name: String,
        number: String,
        type: String,
        teacher: String,
        classroom: String,
        campus: String,
        description: String,
        creditText: String,
        scheduleText: String,
        weeksText: String,
        hourText: String,
        labItems: [ScoreLabItem] = []
    ) {
        self.id = id
        self.term = term
        self.name = name
        self.number = number
        self.type = type
        self.teacher = teacher
        self.classroom = classroom
        self.campus = campus
        self.description = description
        self.creditText = creditText
        self.scheduleText = scheduleText
        self.weeksText = weeksText
        self.hourText = hourText
        self.labItems = labItems
    }
}

/// 此结构表示单个成绩字段。
///
/// 服务端以二维表返回成绩；模型将表头和值保存为键值对，详情页复用这些字段。
public nonisolated struct ScoreField: Codable, Hashable, Sendable {
    public let key: String
    public let value: String
}

/// 此结构表示成绩表中的一行课程记录。
///
/// 模型保留原始表头和值的对应关系，并提供常用字段访问器。
public nonisolated struct ScoreRow: Codable, Identifiable, Hashable, Sendable {
    public static let requiredHeaderNames: Set<String> = ["课程名称", "课程编号", "成绩", "学分"]
    public let id: String
    public let values: [ScoreField]

    fileprivate init(id: String, values: [ScoreField]) {
        self.id = id
        self.values = values
    }

    /// 使用表头和值数组构造单行成绩记录。
    ///
    /// 模型按表头名称建立字段映射；接口字段顺序变化时，访问器仍按键名读取字段。
    public init(index: Int, headers: [String], values: [String]) {
        let pairs = zip(headers, values).map { ScoreField(key: $0, value: $1) }
        self.values = pairs

        let identifier =
            pairs.first(where: { $0.key == "序号" })?.value
            ?? pairs.first(where: { $0.key == "课程编号" })?.value
            ?? "\(index)"
        // 同一课程可能存在多条记录，追加接口行号保持列表标识唯一。
        id = "\(identifier)|\(index)"
    }

    /// 此下标器按原始表头读取任意字段，详情页使用它读取字段。
    public subscript(_ key: String) -> String {
        values.first(where: { $0.key == key })?.value ?? ""
    }

    public var courseName: String { self["课程名称"] }
    public var score: String { self["成绩"] }
    public var averageScore: String { self["平均分"] }
    public var creditText: String { self["学分"] }
    public var term: String { self["开课学期"] }
    public var courseType: String { self["课程性质"] }
    public var classRank: String { self["本人成绩在班级中占"] }
    public var majorRank: String { self["本人成绩在专业中占"] }
    public var courseNumber: String { self["课程编号"] }
    public var hasValidCourseIdentity: Bool {
        !courseName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !courseNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    public var teachingClassesCompletionStatus: String {
        self["该课程所有教学班成绩录入完毕"]
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 此属性将学分转换为数值，统计逻辑用该数值计算加权结果。
    public var numericCredit: Double? {
        Double(creditText.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

public nonisolated struct ScoreDetailSelection: Hashable, Sendable {
    public let pendingCourseID: String?
    private let rowID: String?
    private let term: String
    private let number: String
    private let name: String

    public init(row: ScoreRow) {
        rowID = row.id
        pendingCourseID = nil
        term = Self.normalized(row.term)
        number = Self.normalized(row.courseNumber)
        name = Self.normalized(row.courseName)
    }

    public init(course: ScoreCourseSummary) {
        rowID = nil
        pendingCourseID = course.id
        term = Self.normalized(course.term)
        number = Self.normalized(course.number)
        name = Self.normalized(course.name)
    }

    public func row(in rows: [ScoreRow]) -> ScoreRow? {
        let matches = rows.filter { row in
            let rowTerm = Self.normalized(row.term)
            let rowNumber = Self.normalized(row.courseNumber)
            guard term == rowTerm || (rowID != nil && (term.isEmpty || rowTerm.isEmpty)) else {
                return false
            }
            if !number.isEmpty, !rowNumber.isEmpty { return number == rowNumber }
            return !name.isEmpty && name == Self.normalized(row.courseName)
        }
        if let rowID, let row = matches.first(where: { $0.id == rowID }) { return row }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func normalized(_ value: String) -> String {
        value.precomposedStringWithCompatibilityMapping
            .components(separatedBy: .whitespacesAndNewlines).joined().lowercased()
    }
}

/// 对比完整成绩与简略载荷，维护缓存状态和刷新反馈。
public nonisolated enum ScoreRowComparison {
    private static let ignoredBriefKeys: Set<String> = ["序号", "操作栏"]

    public static func retainingDetailedFields(_ briefRows: [ScoreRow], from cachedRows: [ScoreRow])
        -> [ScoreRow]
    {
        guard !briefRows.isEmpty else { return briefRows }
        var indexes: [Set<String>: [String: [ScoreRow]]] = [:]
        return briefRows.map { row in
            let keys = comparableKeys(from: [row])
            if indexes[keys] == nil {
                indexes[keys] = Dictionary(grouping: cachedRows) {
                    signatures(for: [$0], keys: keys)[0]
                }
            }
            let signature = signatures(for: [row], keys: keys)[0]
            guard let matches = indexes[keys]?[signature], matches.count == 1 else { return row }
            let present = Set(row.values.map(\.key)).union(ignoredBriefKeys)
            return ScoreRow(
                id: row.id,
                values: row.values + matches[0].values.filter { !present.contains($0.key) })
        }
    }

    public static func briefRowsMatchCache(_ briefRows: [ScoreRow], cachedRows: [ScoreRow]) -> Bool
    {
        guard !briefRows.isEmpty, !cachedRows.isEmpty else { return false }
        let briefKeys = comparableKeys(from: briefRows)
        guard !briefKeys.isEmpty else { return false }
        return signatures(for: briefRows, keys: briefKeys)
            == signatures(for: cachedRows, keys: briefKeys)
    }

    public static func rowsMatch(_ lhs: [ScoreRow], _ rhs: [ScoreRow]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        guard !lhs.isEmpty else { return true }
        let keys = comparableKeys(from: lhs + rhs)
        guard !keys.isEmpty else { return false }
        return signatures(for: lhs, keys: keys) == signatures(for: rhs, keys: keys)
    }

    private static func comparableKeys(from rows: [ScoreRow]) -> Set<String> {
        Set(rows.flatMap { $0.values.map(\.key) }).subtracting(ignoredBriefKeys)
    }

    private static func signatures(for rows: [ScoreRow], keys: Set<String>) -> [String] {
        let sortedKeys = keys.sorted()
        return rows.map { row in
            sortedKeys.map { key in
                let value = row[key].trimmingCharacters(in: .whitespacesAndNewlines)
                return "\(key.count):\(key)\(value.count):\(value)"
            }.joined(separator: "|")
        }.sorted()
    }

}

/// 此结构表示成绩统计摘要。
///
/// 统计逻辑参考网页端：同一课程编号对应多条记录时，选择最高成绩参与加权计算。
public nonisolated struct ScoreSummary: Sendable {
    public let selectedCourseCount: Int
    public let totalCredit: Double
    public let weightedAverageScore: Double?
    public let weightedAverageGPA: Double?

    /// 从筛选后的成绩列表生成统计摘要。
    ///
    /// 同一课程编号出现多次时，统计逻辑选择最高分参与总学分和加权成绩计算。
    public static func make(from rows: [ScoreRow]) -> ScoreSummary {
        var bestRowsByCourse: [String: ScoreRow] = [:]
        var fallbackRows: [ScoreRow] = []

        for row in rows {
            guard let grade = statisticalGrade(from: row.score), let credit = row.numericCredit,
                credit.isFinite, credit > 0, (grade.score * credit).isFinite
            else { continue }
            let courseNumber = normalizedCourseNumber(row.courseNumber)
            if courseNumber.isEmpty {
                fallbackRows.append(row)
                continue
            }

            if let existing = bestRowsByCourse[courseNumber] {
                if grade.score > (statisticalGrade(from: existing.score)?.score ?? 0) {
                    bestRowsByCourse[courseNumber] = row
                }
            } else {
                bestRowsByCourse[courseNumber] = row
            }
        }

        let selectedRows = Array(bestRowsByCourse.values) + fallbackRows
        var totalCredit = 0.0
        var totalScore = 0.0
        var totalGPA = 0.0
        var selectedCourseCount = 0

        for row in selectedRows {
            guard let credit = row.numericCredit, let grade = statisticalGrade(from: row.score)
            else { continue }
            guard (totalCredit + credit).isFinite, (totalScore + grade.score * credit).isFinite,
                (totalGPA + grade.gpa * credit).isFinite
            else { continue }
            totalCredit += credit
            totalScore += grade.score * credit
            totalGPA += grade.gpa * credit
            selectedCourseCount += 1
        }

        return ScoreSummary(
            selectedCourseCount: selectedCourseCount,
            totalCredit: totalCredit,
            weightedAverageScore: totalCredit > 0 ? totalScore / totalCredit : nil,
            weightedAverageGPA: totalCredit > 0 ? totalGPA / totalCredit : nil
        )
    }

    private static func normalizedCourseNumber(_ value: String) -> String {
        value.components(separatedBy: .whitespacesAndNewlines)
            .joined()
            .lowercased()
    }

    /// 将网页端等级描述映射为百分制成绩和 GPA。
    fileprivate static func gradeMapping(from raw: String) -> (score: Double, gpa: Double)? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "优秀":
            return (95, 4)
        case "良好":
            return (85, 3.6)
        case "中等":
            return (75, 2.8)
        case "及格":
            return (65, 1.7)
        case "不及格":
            return (0, 0)
        default:
            return nil
        }
    }

    /// 将成绩转换为统计用百分制数值。
    private static func statisticalGrade(from raw: String) -> (score: Double, gpa: Double)? {
        if let mapping = gradeMapping(from: raw) { return mapping }
        guard let score = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
            score.isFinite, (0...100).contains(score)
        else { return nil }
        if score < 60 { return (score, 0) }
        // 百分制使用学校公布的连续公式；等级制由上方的等级映射处理。
        return (score, 4 - 3 * (100 - score) * (100 - score) / 1600)
    }
}

/// 成绩页本地筛选偏好快照。
public nonisolated struct ScoreFilterPreferenceSnapshot: Codable, Equatable, Sendable {
    private let schemaVersion = 1
    public var selectedTerms: [String] = []
    public var selectedCourseTypes: [String] = []
    public var sortIndex: String?
    public var sortOrder: String?

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion, selectedTerms, selectedCourseTypes, sortIndex, sortOrder
    }

    public static var storageKeys: Set<String> { Set(CodingKeys.allCases.map(\.rawValue)) }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.schemaVersion),
            try container.decode(Int.self, forKey: .schemaVersion) != 1
        {
            throw DecodingError.dataCorruptedError(
                forKey: .schemaVersion, in: container,
                debugDescription: "Unsupported score preference format")
        }
        selectedTerms = try container.decode([String].self, forKey: .selectedTerms)
        selectedCourseTypes = try container.decode([String].self, forKey: .selectedCourseTypes)
        sortIndex = try container.decodeIfPresent(String.self, forKey: .sortIndex)
        sortOrder = try container.decodeIfPresent(String.self, forKey: .sortOrder)
    }

    public init(
        selectedTerms: [String] = [], selectedCourseTypes: [String] = [], sortIndex: String? = nil,
        sortOrder: String? = nil
    ) {
        self.selectedTerms = selectedTerms
        self.selectedCourseTypes = selectedCourseTypes
        self.sortIndex = sortIndex
        self.sortOrder = sortOrder
    }
}

public nonisolated enum ScoreSortIndex: String, CaseIterable, Identifiable, Sendable {
    case courseName
    case score
    case averageScore
    case credit
    case term
    case courseType

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .courseName: "名称"
        case .score: "成绩"
        case .averageScore: "均分"
        case .credit: "学分"
        case .term: "学期"
        case .courseType: "种类"
        }
    }

    private enum SortKey {
        case text(String)
        case number(Double?)

        var isMissing: Bool {
            switch self {
            case .text(let value): value.isEmpty
            case .number(let value): value == nil
            }
        }

        func compare(to other: SortKey) -> ComparisonResult {
            switch (self, other) {
            case (.text(let lhs), .text(let rhs)):
                return lhs.localizedStandardCompare(rhs)
            case (.number(let lhs), .number(let rhs)):
                guard let lhs else { return rhs == nil ? .orderedSame : .orderedDescending }
                guard let rhs else { return .orderedAscending }
                if lhs < rhs { return .orderedAscending }
                if lhs > rhs { return .orderedDescending }
                return .orderedSame
            default:
                return .orderedSame
            }
        }
    }

    private func sortKey(for row: ScoreRow) -> SortKey {
        switch self {
        case .courseName: .text(normalizedText(row.courseName))
        case .score: .number(scoreComparableValue(from: row.score))
        case .averageScore: .number(numericComparableValue(from: row.averageScore))
        case .credit: .number(numericComparableValue(from: row.creditText))
        case .term: .text(normalizedText(row.term))
        case .courseType: .text(normalizedText(row.courseType))
        }
    }

    public func isMissingValue(in row: ScoreRow) -> Bool {
        sortKey(for: row).isMissing
    }

    public func compare(_ lhs: ScoreRow, _ rhs: ScoreRow) -> ComparisonResult {
        sortKey(for: lhs).compare(to: sortKey(for: rhs))
    }

    public func sorted(_ rows: [ScoreRow], order: ScoreSortOrder) -> [ScoreRow] {
        let keyed = rows.enumerated().map {
            (offset: $0.offset, row: $0.element, key: sortKey(for: $0.element))
        }
        return keyed.sorted { lhs, rhs in
            let lhsMissing = lhs.key.isMissing
            let rhsMissing = rhs.key.isMissing
            if lhsMissing != rhsMissing { return !lhsMissing }
            let comparison = lhs.key.compare(to: rhs.key)
            if comparison == .orderedSame { return lhs.offset < rhs.offset }
            switch order {
            case .ascending: return comparison == .orderedAscending
            case .descending: return comparison == .orderedDescending
            }
        }.map(\.row)
    }

    private func normalizedText(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func numericComparableValue(from raw: String) -> Double? {
        guard let value = Double(normalizedText(raw)), value.isFinite else { return nil }
        return value
    }

    private func scoreComparableValue(from raw: String) -> Double? {
        let trimmed = normalizedText(raw)
        return ScoreSummary.gradeMapping(from: trimmed)?.score
            ?? numericComparableValue(from: trimmed)
    }
}

public nonisolated enum ScoreSortOrder: String, CaseIterable, Identifiable, Sendable {
    case ascending
    case descending

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .ascending: "升序"
        case .descending: "降序"
        }
    }

    public var toggled: ScoreSortOrder {
        switch self {
        case .ascending: .descending
        case .descending: .ascending
        }
    }
}

/// 成绩 iCloud 同步快照，保留详细字段和本地新鲜度，使新设备直接复用已有数据。
public nonisolated struct ScoreCacheSyncPayload: Codable, Equatable, Sendable {
    public var rows: [ScoreRow]
    public var labItems: [ScoreLabItem]?
    public var updatedAt: Date?
    public var detailedUpdatedAt: Date?
    public init(
        rows: [ScoreRow], labItems: [ScoreLabItem]? = nil,
        updatedAt: Date?, detailedUpdatedAt: Date?
    ) {
        self.rows = rows
        self.labItems = labItems
        self.updatedAt = updatedAt
        self.detailedUpdatedAt = detailedUpdatedAt
    }
}

/// 成绩本地快照，把行数据和新鲜度时间放在同一个原子文件中。
public nonisolated struct ScoreCacheSnapshot: Codable, Sendable {
    public var rows: [ScoreRow]?
    public var labItems: [ScoreLabItem]?
    public var updatedAt: Date?
    public var detailedUpdatedAt: Date?

    public init(
        rows: [ScoreRow]? = nil, labItems: [ScoreLabItem]? = nil,
        updatedAt: Date? = nil, detailedUpdatedAt: Date? = nil
    ) {
        self.rows = rows
        self.labItems = labItems
        self.updatedAt = updatedAt
        self.detailedUpdatedAt = detailedUpdatedAt
    }

    public var containsData: Bool {
        rows != nil || labItems != nil || updatedAt != nil || detailedUpdatedAt != nil
    }
}

import Foundation
import ScheduleDomain
import ScheduleModels

/// 当前学期接口响应体。
nonisolated struct CurrentTermResponse: Decodable, Sendable {
    nonisolated struct Datas: Decodable, Sendable {
        nonisolated struct Rows: Decodable, Sendable {
            let rows: [TermRow]
        }

        let dqxnxq: Rows
    }

    nonisolated struct TermRow: Decodable, Sendable {
        enum CodingKeys: String, CodingKey {
            case code = "DM"
        }

        let code: String?

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            code = try container.decodeIfPresent(String.self, forKey: .code)
        }
    }

    let datas: Datas
}

/// 可选学期列表接口响应体。
nonisolated struct TermsResponse: Decodable, Sendable {
    nonisolated struct Datas: Decodable, Sendable {
        nonisolated struct Rows: Decodable, Sendable {
            let rows: [TermRow]
        }

        let xnxqcx: Rows
    }

    nonisolated struct TermRow: Decodable, Sendable {
        enum CodingKeys: String, CodingKey {
            case code = "DM"
        }

        let code: String?

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            code = try container.decodeIfPresent(String.self, forKey: .code)
        }
    }

    let datas: Datas
}

/// 课程表接口响应体。
nonisolated struct CourseResponse: Decodable, Sendable {
    nonisolated struct Datas: Decodable, Sendable {
        nonisolated struct Rows: Decodable, Sendable {
            let rows: [CourseRow]
            let extParams: ExtParams?
        }

        nonisolated struct ExtParams: Decodable, Sendable {
            enum CodingKeys: String, CodingKey {
                case code, msg
            }

            let code: Int?
            let msg: String?

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                code = container.decodeOptionalInt(forKey: .code)
                msg = container.decodeLossyOptionalString(forKey: .msg)
            }
        }

        let cxxszhxqkb: Rows
    }

    nonisolated struct CourseRow: Decodable, Sendable {
        enum CodingKeys: String, CodingKey {
            case term = "XNXQDM"
            case name = "KCM"
            case teacher = "SKJS"
            case classroom = "JASMC"
            case scheduleDescription = "YPSJDD"
            case rawWeeks = "SKZC"
            case displayWeeks = "ZCMC"
            case weekday = "SKXQ"
            case startSection = "KSJC"
            case endSection = "JSJC"
            case campus = "XXXQMC"
            case courseNumber = "KCH"
            case credit = "XF"
            case hour = "XS"
            case type = "KCXZDM_DISPLAY"
            case category = "KCLBDM_DISPLAY"
            case department = "KKDWDM_DISPLAY"
        }

        let term: String?
        let name: String?
        let teacher: String?
        let classroom: String?
        let scheduleDescription: String?
        let rawWeeks: String?
        let displayWeeks: String?
        let weekday: Int?
        let startSection: Int?
        let endSection: Int?
        let campus: String?
        let courseNumber: String?
        let credit: Double?
        let hour: Int?
        let type: String?
        let category: String?
        let department: String?

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            term = container.decodeLossyOptionalString(forKey: .term)
            name = container.decodeLossyOptionalString(forKey: .name)
            teacher = container.decodeLossyOptionalString(forKey: .teacher)
            classroom = container.decodeLossyOptionalString(forKey: .classroom)
            scheduleDescription = container.decodeLossyOptionalString(forKey: .scheduleDescription)
            rawWeeks = container.decodeLossyOptionalString(forKey: .rawWeeks)
            displayWeeks = container.decodeLossyOptionalString(forKey: .displayWeeks)
            weekday = container.decodeOptionalInt(forKey: .weekday)
            startSection = container.decodeOptionalInt(forKey: .startSection)
            endSection = container.decodeOptionalInt(forKey: .endSection)
            campus = container.decodeLossyOptionalString(forKey: .campus)
            courseNumber = container.decodeLossyOptionalString(forKey: .courseNumber)
            credit = container.decodeOptionalDouble(forKey: .credit)
            hour = container.decodeOptionalInt(forKey: .hour)
            type = container.decodeLossyOptionalString(forKey: .type)
            category = container.decodeLossyOptionalString(forKey: .category)
            department = container.decodeLossyOptionalString(forKey: .department)
        }
    }

    let datas: Datas
}
nonisolated

    extension KeyedDecodingContainer
{
    fileprivate func decodeOptionalDouble(forKey key: Key) -> Double? {
        if let value = try? decodeIfPresent(Double.self, forKey: key), value.isFinite {
            return value
        }
        if let value = try? decodeIfPresent(Int.self, forKey: key) {
            return Double(value)
        }
        if let value = try? decodeIfPresent(String.self, forKey: key),
            let number = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)),
            number.isFinite
        {
            return number
        }
        return nil
    }

    fileprivate func decodeOptionalInt(forKey key: Key) -> Int? {
        if let value = try? decodeIfPresent(Int.self, forKey: key) {
            return value
        }
        if let value = try? decodeIfPresent(Double.self, forKey: key), value.isFinite,
            value.rounded(.towardZero) == value,
            value >= Double(Int.min), value <= Double(Int.max)
        {
            return Int(value)
        }
        if let raw = try? decodeIfPresent(String.self, forKey: key) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let value = Int(trimmed) { return value }
            if let value = Double(trimmed), value.isFinite, value.rounded(.towardZero) == value,
                value >= Double(Int.min), value <= Double(Int.max)
            {
                return Int(value)
            }
        }
        return nil
    }

    fileprivate func decodeLossyOptionalString(forKey key: Key) -> String? {
        if let value = try? decodeIfPresent(String.self, forKey: key) {
            return value
        }
        if let value = try? decodeIfPresent(Int.self, forKey: key) {
            return String(value)
        }
        if let value = try? decodeIfPresent(Double.self, forKey: key), value.isFinite {
            return value.rounded(.towardZero) == value ? String(Int(value)) : String(value)
        }
        return nil
    }
}

nonisolated extension CourseResponse {
    nonisolated struct ParsedCourse: Sendable {
        let course: CourseRecord
        let rawWeeks: [Int]
        let sourceDisplayWeeks: String?
    }

    /// 将课表接口的每一行转换成独立课程记录。
    ///
    /// `ZCMC` 是学校为当前行返回的周次字段。`YPSJDD` 汇总了同一课程的全部安排，
    /// 作为描述文本保存，当前行周次沿用 `ZCMC`。
    var parsedCourses: [ParsedCourse] {
        Self.deduplicateParsedCourses(datas.cxxszhxqkb.rows.map(Self.parseCourse))
    }

    func parsedCoursesCancellable() throws -> [ParsedCourse] {
        let rows = datas.cxxszhxqkb.rows
        var courses: [ParsedCourse] = []
        courses.reserveCapacity(rows.count)
        for (index, row) in rows.enumerated() {
            if index.isMultiple(of: 64) {
                try Task.checkCancellation()
            }
            courses.append(Self.parseCourse(row))
        }
        return Self.deduplicateParsedCourses(courses)
    }

    nonisolated struct SanitizedCoursesResult: Sendable {
        let courses: [ParsedCourse]
        let skippedCount: Int
        let normalizedPendingCount: Int
    }

    func sanitizedCoursesCancellable() throws -> SanitizedCoursesResult {
        let rows = datas.cxxszhxqkb.rows
        var courses: [ParsedCourse] = []
        courses.reserveCapacity(rows.count)
        var skippedCount = 0
        var normalizedPendingCount = 0
        for (index, row) in rows.enumerated() {
            if index.isMultiple(of: 64) { try Task.checkCancellation() }
            let name = (row.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let number = (row.courseNumber ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty || !number.isEmpty else {
                skippedCount += 1
                continue
            }
            let parsed = Self.parseCourse(row)
            if parsed.course.hasValidPlacement {
                courses.append(parsed)
                continue
            }
            if let repaired = Self.repairCoursePlacement(parsed) {
                if repaired.course.weeks.isEmpty { normalizedPendingCount += 1 }
                courses.append(repaired)
            } else {
                skippedCount += 1
            }
        }
        return SanitizedCoursesResult(
            courses: Self.deduplicateParsedCourses(courses),
            skippedCount: skippedCount,
            normalizedPendingCount: normalizedPendingCount
        )
    }

    private static func repairCoursePlacement(_ parsed: ParsedCourse) -> ParsedCourse? {
        let course = parsed.course
        let validWeeks = course.weeks.filter(ScheduleCourseConstraints.isValidWeek)
        let hasValidCoordinates =
            !validWeeks.isEmpty
            && (1...7).contains(course.weekday)
            && course.startSection > 0
            && course.endSection >= course.startSection
            && course.endSection <= ScheduleCourseConstraints.maximumSection
        let repairedCourse = CourseRecord(
            id: course.id, term: course.term, name: course.name, teacher: course.teacher,
            classroom: course.classroom, description: course.description,
            weeks: hasValidCoordinates ? validWeeks : [],
            weekday: hasValidCoordinates ? course.weekday : 0,
            startSection: hasValidCoordinates ? course.startSection : 0,
            endSection: hasValidCoordinates ? course.endSection : 0,
            campus: course.campus, number: course.number,
            credit: course.credit.isFinite ? course.credit : 0,
            hour: course.hour, type: course.type, category: course.category,
            department: course.department
        )
        guard repairedCourse.hasValidPlacement else { return nil }
        return ParsedCourse(
            course: repairedCourse,
            rawWeeks: hasValidCoordinates ? parsed.rawWeeks : [],
            sourceDisplayWeeks: parsed.sourceDisplayWeeks
        )
    }

    /// 去除教务返回的完全重复排课行，并为同标识的差异排课行附加稳定序号。
    private static func deduplicateParsedCourses(_ items: [ParsedCourse]) -> [ParsedCourse] {
        var result: [ParsedCourse] = []
        result.reserveCapacity(items.count)
        var seenExact: Set<CourseRecord> = []
        var idCounts: [String: Int] = [:]
        for item in items {
            guard seenExact.insert(item.course).inserted else { continue }
            let baseID = item.course.id
            let count = (idCounts[baseID] ?? 0) + 1
            idCounts[baseID] = count
            guard count > 1 else {
                result.append(item)
                continue
            }
            result.append(
                ParsedCourse(
                    course: item.course.replacingID("\(baseID)-#\(count)"),
                    rawWeeks: item.rawWeeks,
                    sourceDisplayWeeks: item.sourceDisplayWeeks
                ))
        }
        return result
    }

    private static func parseCourse(_ row: CourseRow) -> ParsedCourse {
        let name = (row.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let number = (row.courseNumber ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawWeeks = (row.rawWeeks ?? "").enumerated().compactMap { index, flag in
            flag == "1" ? index + 1 : nil
        }
        let displayWeeks = SmallTermWeekNormalizer.weeksDescribed(in: row.displayWeeks ?? "")
        let weeks =
            displayWeeks.isEmpty || (!rawWeeks.isEmpty && Set(rawWeeks).isSubset(of: displayWeeks))
            ? rawWeeks : displayWeeks.sorted()
        let scheduleIdentity = [
            row.term ?? "",
            number.isEmpty
                ? scheduleCourseIdentity(number: number, name: name, teacher: row.teacher ?? "")
                : number,
            String(row.weekday ?? 0),
            String(row.startSection ?? 0),
            String(row.endSection ?? 0),
            row.classroom ?? "",
            weeks.map(String.init).joined(separator: ","),
        ].joined(separator: "-")

        let course = CourseRecord(
            id: scheduleIdentity,
            term: row.term ?? "",
            name: name.isEmpty ? number : name,
            teacher: row.teacher ?? "",
            classroom: row.classroom ?? "",
            description: row.scheduleDescription ?? "",
            weeks: weeks,
            weekday: row.weekday ?? 0,
            startSection: row.startSection ?? 0,
            endSection: row.endSection ?? 0,
            campus: row.campus ?? "",
            number: number,
            credit: row.credit ?? 0,
            hour: row.hour ?? 0,
            type: row.type ?? "",
            category: row.category ?? "",
            department: row.department ?? ""
        )
        return ParsedCourse(
            course: course, rawWeeks: rawWeeks, sourceDisplayWeeks: row.displayWeeks)
    }

    var courseRecords: [CourseRecord] {
        parsedCourses.map(\.course)
    }
}

/// 考试安排接口响应体。
nonisolated struct ExamResponse: Decodable, Sendable {
    nonisolated struct Datas: Decodable, Sendable {
        nonisolated struct Rows: Decodable, Sendable {
            let rows: [ExamRow]
        }

        let cxxsksap: Rows
    }

    nonisolated struct ExamRow: Decodable, Sendable {
        enum CodingKeys: String, CodingKey {
            case location = "JASMC"
            case timeDescription = "KSSJMS"
            case dateString = "KSRQ"
            case seatID = "ZWH"
            case examMode = "KSMC"
            case termCode = "XNXQDM_DISPLAY"
            case courseName = "KCM"
            case teacherName = "ZJJSXM"
            case courseID = "KCH"
        }

        let location: String?
        let timeDescription: String?
        let dateString: String?
        let seatID: String?
        let examMode: String?
        let termCode: String?
        let courseName: String?
        let teacherName: String?
        let courseID: String?

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            location = container.decodeLossyOptionalString(forKey: .location)
            timeDescription = container.decodeLossyOptionalString(forKey: .timeDescription)
            dateString = container.decodeLossyOptionalString(forKey: .dateString)
            seatID = container.decodeLossyOptionalString(forKey: .seatID)
            examMode = container.decodeLossyOptionalString(forKey: .examMode)
            termCode = container.decodeLossyOptionalString(forKey: .termCode)
            courseName = container.decodeLossyOptionalString(forKey: .courseName)
            teacherName = container.decodeLossyOptionalString(forKey: .teacherName)
            courseID = container.decodeLossyOptionalString(forKey: .courseID)
        }
    }

    let datas: Datas
}

/// 周起始日期接口响应体。
nonisolated struct WeekDateResponse: Decodable, Sendable {
    nonisolated struct WeekDateRow: Decodable, Sendable {
        enum CodingKeys: String, CodingKey {
            case week = "XQ"
            case date = "RQ"
        }

        let week: Int?
        let date: String?

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            week = container.decodeOptionalInt(forKey: .week)
            date = container.decodeLossyOptionalString(forKey: .date)
        }
    }

    let data: [WeekDateRow]
}

/// 校区列表接口响应体。
nonisolated struct CampusListResponse: Decodable, Sendable {
    nonisolated struct Datas: Decodable, Sendable {
        nonisolated struct Rows: Decodable, Sendable {
            let rows: [CampusRow]
        }

        let ggzdpx: Rows
    }

    nonisolated struct CampusRow: Decodable, Sendable {
        enum CodingKeys: String, CodingKey {
            case displayName = "MC"
            case code = "DM"
        }

        let displayName: String
        let code: String
    }

    let datas: Datas
}

/// 教学楼列表接口响应体。
nonisolated struct BuildingListResponse: Decodable, Sendable {
    nonisolated struct Datas: Decodable, Sendable {
        nonisolated struct Rows: Decodable, Sendable {
            let rows: [BuildingRow]
        }

        let cxjxl: Rows
    }

    nonisolated struct BuildingRow: Decodable, Sendable {
        enum CodingKeys: String, CodingKey {
            case buildingName = "JXLMC"
            case buildingCode = "JXLDM"
            case campusName = "XXXQDM_DISPLAY"
            case campusCode = "XXXQDM"
        }

        let buildingName: String
        let buildingCode: String
        let campusName: String?
        let campusCode: String?
    }

    let datas: Datas
}

/// 空教室接口响应体。
nonisolated struct ClassroomListResponse: Decodable, Sendable {
    nonisolated struct Datas: Decodable, Sendable {
        nonisolated struct Rows: Decodable, Sendable {
            let rows: [ClassroomRow]
        }

        let cxkxjasqk: Rows
    }

    nonisolated struct ClassroomRow: Decodable, Sendable {
        enum CodingKeys: String, CodingKey {
            case classroomName = "JASMC"
            case busyTimeString = "ZYJC"
        }

        let classroomName: String
        let busyTimeString: String?
        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            classroomName = try container.decode(String.self, forKey: .classroomName)
            guard container.contains(.busyTimeString) else {
                throw DecodingError.keyNotFound(
                    CodingKeys.busyTimeString,
                    .init(codingPath: decoder.codingPath, debugDescription: "教室占用字段需要存在。"))
            }
            busyTimeString = try container.decodeIfPresent(String.self, forKey: .busyTimeString)
        }
    }

    let datas: Datas
}

extension ClassroomListResponse {
    @concurrent
    func classroomRecords() async throws -> [ClassroomRecord] {
        let rows = datas.cxkxjasqk.rows
        try Task.checkCancellation()
        var classrooms: [ClassroomRecord] = []
        classrooms.reserveCapacity(rows.count)
        for (index, row) in rows.enumerated() {
            if index.isMultiple(of: 64) {
                try Task.checkCancellation()
            }
            let value = row.busyTimeString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let busy: [Int] =
                try value.isEmpty
                ? []
                : value.split(separator: ",", omittingEmptySubsequences: false).map { token in
                    guard let section = Int(token.trimmingCharacters(in: .whitespacesAndNewlines)),
                        section > 0, section <= ScheduleCourseConstraints.maximumSection
                    else { throw ScheduleServiceError.invalidResponse }
                    return section
                }
            let classroom = ClassroomRecord(
                id: row.classroomName, name: row.classroomName, busyTimeCodes: busy.sorted())
            guard classroom.hasValidOccupancy else { throw ScheduleServiceError.invalidResponse }
            classrooms.append(classroom)
        }
        try Task.checkCancellation()
        return classrooms
    }
}

extension CourseResponse {
    @concurrent
    func parsedCoursesInBackground() async throws -> [CourseResponse.ParsedCourse] {
        try Task.checkCancellation()
        let courses = try parsedCoursesCancellable()
        try Task.checkCancellation()
        return courses
    }
    @concurrent
    func sanitizedCoursesInBackground() async throws -> CourseResponse.SanitizedCoursesResult {
        try Task.checkCancellation()
        let result = try sanitizedCoursesCancellable()
        try Task.checkCancellation()
        return result
    }
}

extension ExamResponse {
    private nonisolated static let examTimeExpression: NSRegularExpression? =
        try? NSRegularExpression(pattern: #"(\d{2}:\d{2})-(\d{2}:\d{2})"#)

    @concurrent
    func examRecords() async throws -> [ExamRecord] {
        var exams: [ExamRecord] = []
        exams.reserveCapacity(datas.cxxsksap.rows.count)
        var seenExact: Set<ExamRecord> = []
        var idCounts: [String: Int] = [:]
        for (index, row) in datas.cxxsksap.rows.enumerated() {
            if index.isMultiple(of: 64) {
                try Task.checkCancellation()
            }
            let rawCourseName = row.courseName ?? ""
            let name =
                rawCourseName
                .split(separator: "]")
                .first?
                .split(separator: "[")
                .last
                .map(String.init) ?? rawCourseName

            let timeDescription = row.timeDescription ?? ""
            let times = timeDescription.captureGroups(regex: Self.examTimeExpression)
            let beginTime = times.count == 2 ? (times.first ?? "") : ""
            let endTime = times.count == 2 ? (times.dropFirst().first ?? "") : ""
            let courseID = (row.courseID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            let term = row.termCode ?? ""
            let reference = courseID.isEmpty ? name : courseID
            let date = row.dateString ?? ""
            let baseID = "\(term)-\(reference)-\(date)-\(timeDescription)"
            let normalizedDate =
                date.split(separator: " ").first.map(String.init) ?? date
            let exam = ExamRecord(
                id: baseID,
                term: term,
                name: name,
                courseID: courseID,
                teacher: row.teacherName ?? "",
                classroom: row.location ?? "",
                dateString: normalizedDate,
                beginTime: beginTime,
                endTime: endTime,
                examMode: row.examMode ?? "",
                seatID: row.seatID ?? ""
            )
            guard exam.hasValidPlacement else { continue }
            guard seenExact.insert(exam).inserted else { continue }
            let count = (idCounts[baseID] ?? 0) + 1
            idCounts[baseID] = count
            guard count > 1 else {
                exams.append(exam)
                continue
            }
            exams.append(
                ExamRecord(
                    id: "\(baseID)-#\(count)", term: exam.term, name: exam.name,
                    courseID: exam.courseID, teacher: exam.teacher, classroom: exam.classroom,
                    dateString: exam.dateString, beginTime: exam.beginTime, endTime: exam.endTime,
                    examMode: exam.examMode, seatID: exam.seatID
                ))
        }
        try Task.checkCancellation()
        return exams
    }
}

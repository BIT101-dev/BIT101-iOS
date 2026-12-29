import Foundation

/// 教务评教系统（pj.bit.edu.cn/pjxt2.0）待评课程与任课教师项。
public nonisolated struct TeachingEvaluationItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let term: String
    public let courseCode: String
    public let courseName: String
    public let teacherName: String
    public let status: String
    public let kcdldm: String
    public let yxdm: String
    public let zydm: String
    public let njdm: String
    public let jsdm: String
    public let jszgh: String
    public let rwh: String
    public let zc: String
    public let xqj: String
    public let jc: String
    public let skrq: String
    public let kclbdm: String
    public let wjid: String

    public init(
        term: String,
        courseCode: String,
        courseName: String,
        teacherName: String,
        status: String,
        kcdldm: String,
        yxdm: String,
        zydm: String,
        njdm: String,
        jsdm: String,
        jszgh: String,
        rwh: String,
        zc: String,
        xqj: String,
        jc: String,
        skrq: String,
        kclbdm: String,
        wjid: String
    ) {
        self.term = term
        self.courseCode = courseCode
        self.courseName = courseName
        self.teacherName = teacherName
        self.status = status
        self.kcdldm = kcdldm
        self.yxdm = yxdm
        self.zydm = zydm
        self.njdm = njdm
        self.jsdm = jsdm
        self.jszgh = jszgh
        self.rwh = rwh
        self.zc = zc
        self.xqj = xqj
        self.jc = jc
        self.skrq = skrq
        self.kclbdm = kclbdm
        self.wjid = wjid
        self.id = [rwh, jszgh, wjid, courseCode, teacherName].joined(separator: "|")
    }
}

/// 单个任课教师的评教草稿；默认满星 5 颗、评语「无」。
public nonisolated struct TeachingEvaluationDraft: Equatable, Sendable {
    public static let defaultStars = 5
    public static let defaultComment = "无"

    public var stars: Int
    public var comment: String

    public init(stars: Int = defaultStars, comment: String = defaultComment) {
        self.stars = min(max(stars, 1), 5)
        self.comment = comment
    }
}

import ScoreDomain

#if os(iOS)
import DesignSystemKit
import SwiftUI

/// 已出分和未出分课程共用两行列布局，初始化器提供各自的显示字段。
struct ScoreListRowCard: View {
    let courseName: String
    let creditText: String
    let termText: String
    let scoreText: String
    let secondaryMiddleText: String
    let courseTypeText: String

    private init(
        courseName: String,
        creditText: String,
        termText: String,
        scoreText: String,
        secondaryMiddleText: String,
        courseTypeText: String
    ) {
        self.courseName = courseName
        self.creditText = creditText
        self.termText = termText
        self.scoreText = scoreText
        self.secondaryMiddleText = secondaryMiddleText
        self.courseTypeText = courseTypeText
    }

    init(row: ScoreRow) {
        let courseName = Self.trimmed(row.courseName)
        let credit = Self.trimmed(row.creditText)
        let term = Self.trimmed(row.term)
        let score = Self.trimmed(row.score)
        let courseType = Self.trimmed(row.courseType)
        self.init(
            courseName: courseName.isEmpty ? "未命名课程" : courseName,
            creditText: credit.isEmpty ? "-" : "\(credit)学分",
            termText: term.isEmpty ? "-" : term,
            scoreText: score.isEmpty ? "-" : score,
            secondaryMiddleText: "均分 \(formatScoreText(row.averageScore))",
            courseTypeText: courseType.isEmpty ? "-" : courseType
        )
    }

    init(course: ScoreCourseSummary) {
        let courseName = Self.trimmed(course.name)
        let term = Self.trimmed(course.term)
        let courseType = Self.trimmed(course.type)
        let middleText =
            course.labItems.isEmpty ? "均分 -" : "已出 \(course.labItems.count) 项"
        self.init(
            courseName: courseName.isEmpty ? "未命名课程" : courseName,
            creditText: course.creditText != "-" ? "\(course.creditText)学分" : "-",
            termText: term.isEmpty ? "-" : term,
            scoreText: "-",
            secondaryMiddleText: middleText,
            courseTypeText: courseType.isEmpty ? "-" : courseType
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.tiny) {
            AppFixedColumnRow(
                items: [
                    AppFixedColumnItem(
                        text: courseName,
                        ratio: 0.55,
                        font: AppDesignSystem.Typography.title,
                        color: AppDesignSystem.Foreground.primaryColor
                    ),
                    AppFixedColumnItem(
                        text: creditText,
                        ratio: 0.15,
                        font: AppDesignSystem.Typography.caption,
                        color: AppDesignSystem.Foreground.secondaryColor
                    ),
                    AppFixedColumnItem(
                        text: termText,
                        ratio: 0.3,
                        font: AppDesignSystem.Typography.caption,
                        color: AppDesignSystem.Foreground.secondaryColor,
                        alignment: .trailing
                    ),
                ],
                height: AppDesignSystem.Size.CompactRow.primaryHeight
            )

            AppFixedColumnRow(
                items: [
                    AppFixedColumnItem(
                        text: "成绩 \(scoreText)",
                        ratio: 0.25,
                        font: AppDesignSystem.Typography.subheadlineEmphasis,
                        color: AppDesignSystem.Foreground.primaryColor
                    ),
                    AppFixedColumnItem(
                        text: secondaryMiddleText,
                        ratio: 0.45,
                        font: AppDesignSystem.Typography.subheadlineEmphasis,
                        color: AppDesignSystem.Foreground.primaryColor
                    ),
                    AppFixedColumnItem(
                        text: courseTypeText,
                        ratio: 0.3,
                        font: AppDesignSystem.Typography.caption,
                        color: AppDesignSystem.Foreground.secondaryColor,
                        alignment: .trailing
                    ),
                ],
                height: AppDesignSystem.Size.CompactRow.secondaryHeight
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    private var accessibilitySummary: String {
        """
        \(courseName)，\(creditText)，\(termText)，成绩 \(scoreText)，\(secondaryMiddleText)，\
        \(courseTypeText)
        """
    }

    private static func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 单条实验分项成绩展示行。
struct ScoreLabItemRow: View {
    let item: ScoreLabItem

    var body: some View {
        let project = item.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = project.isEmpty ? "实验项目" : project
        let score = item.scoreText.trimmingCharacters(in: .whitespacesAndNewlines)
        let scoreDisplay = score.isEmpty ? "-" : score
        let remark = item.remark.trimmingCharacters(in: .whitespacesAndNewlines)
        if remark.isEmpty {
            LabeledContent(title, value: scoreDisplay)
        } else {
            LabeledContent {
                Text(scoreDisplay)
            } label: {
                Text(title)
                Text(remark)
                    .font(AppDesignSystem.Typography.caption)
                    .foregroundStyle(AppDesignSystem.Foreground.secondary)
            }
        }
    }
}

/// 未出分课程详情页。
///
/// 页面展示对应学期课程信息，总评未发布而已有实验分项成绩时在顶部呈现分项明细。
struct PendingScoreDetailView: View {
    let course: ScoreCourseSummary

    private var creditSummaryText: String {
        course.creditText != "-" ? "学分 \(course.creditText)" : "学分 -"
    }

    private var middleSummaryText: String {
        course.labItems.isEmpty ? "均分 -" : "已出 \(course.labItems.count) 项"
    }

    private var courseTitleText: String {
        let name = course.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "未命名课程" : name
    }

    @ViewBuilder
    private var headerSection: some View {
        VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.content) {
            Text(courseTitleText)
                .font(AppDesignSystem.Typography.titleEmphasis)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: AppDesignSystem.Spacing.section) {
                Text("成绩 -")
                Text(middleSummaryText)
                Text(creditSummaryText)
            }
            .font(AppDesignSystem.Typography.body)
            .foregroundStyle(AppDesignSystem.Foreground.secondary)

            VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.regular) {
                ScoreDetailMetaRow(title: "课程号", value: course.number)
                ScoreDetailMetaRow(title: "学期", value: course.term)
                ScoreDetailMetaRow(title: "课程性质", value: course.type)
            }
            .font(AppDesignSystem.Typography.body)
        }
    }

    @ViewBuilder
    private var labDetailSection: some View {
        VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.regular) {
            Text("详细信息")
                .font(AppDesignSystem.Typography.title)
            ForEach(course.labItems) { item in
                ScoreLabItemRow(item: item)
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.section) {
                headerSection

                if !course.labItems.isEmpty {
                    Divider()
                    labDetailSection
                }

                Divider()

                VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.regular) {
                    Text("课程信息")
                        .font(AppDesignSystem.Typography.title)
                    ScoreDetailMetaRow(title: "教师", value: course.teacher)
                    ScoreDetailMetaRow(title: "教室", value: course.classroom)
                    ScoreDetailMetaRow(title: "校区", value: course.campus)
                    ScoreDetailMetaRow(title: "上课时间", value: course.scheduleText)
                    ScoreDetailMetaRow(title: "教学周", value: course.weeksText)
                    ScoreDetailMetaRow(title: "学时", value: course.hourText)
                    if !course.description.trimmingCharacters(in: .whitespacesAndNewlines)
                        .isEmpty
                    {
                        ScoreDetailMetaRow(title: "备注", value: course.description)
                    }
                }
            }
            .padding(.horizontal, AppDesignSystem.Spacing.section)
            .padding(.top, AppDesignSystem.Spacing.section)
            .padding(.bottom, AppDesignSystem.Spacing.section)
        }
        .accessibilityIdentifier("interaction.PendingScoreDetailView.scroll")
        .background(AppDesignSystem.Palette.Background.grouped)
        .navigationTitle("成绩详情")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ScoreDetailMetaRow: View {
    let title: String
    let value: String

    var body: some View {
        LabeledContent(
            title,
            value: displayValue
        )
    }

    private var displayValue: String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "-" : trimmed
    }
}

/// 成绩详情页。
///
/// 页面以分组列表展示成绩、课程评价、课程信息和其它字段；实验分项成绩展示在详细信息顶部。
struct ScoreDetailView: View {
    let row: ScoreRow
    let labItems: [ScoreLabItem]
    let onSearchCourse: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                let courseName = row.courseName.trimmingCharacters(in: .whitespacesAndNewlines)
                Text(courseName.isEmpty ? "未命名课程" : courseName)
                    .font(AppDesignSystem.Typography.title)
                LabeledContent("成绩", value: displayValue(row.score))
                LabeledContent("平均分", value: formattedAverageScore)
                LabeledContent("学分", value: formattedCreditValue)
            }

            Section("课程评价") {
                courseEvaluationLink
            }

            Section("课程信息") {
                LabeledContent("课程号", value: displayValue(row.courseNumber))
                LabeledContent("学期", value: displayValue(row.term))
                LabeledContent("课程性质", value: displayValue(row.courseType))
            }

            Section("详细信息") {
                if labItems.isEmpty && remainingFields.isEmpty {
                    Text("暂无更多信息")
                } else {
                    ForEach(labItems) { item in
                        ScoreLabItemRow(item: item)
                    }
                    ForEach(Array(remainingFields.enumerated()), id: \.offset) { _, field in
                        LabeledContent(field.key, value: displayValue(field.value))
                    }
                }
            }
        }
        .accessibilityIdentifier("interaction.ScoreDetailView.list")
        .appGroupedListStyle()
        .navigationTitle("成绩详情")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var courseEvaluationLink: some View {
        Button {
            dismiss()
            onSearchCourse(row.courseName)
        } label: {
            AppCourseEvaluationRow()
        }
        .buttonStyle(.plain)
        .appInteractiveListRow()
        .accessibilityIdentifier("ui.score-detail-view.course-evaluation")
    }

    private var remainingFields: [ScoreField] {
        let hiddenKeys: Set<String> = ["课程名称", "成绩", "平均分", "学分", "课程编号", "开课学期", "课程性质"]
        return row.values.filter { field in
            let value = field.value.trimmingCharacters(in: .whitespacesAndNewlines)
            return !value.isEmpty && !hiddenKeys.contains(field.key)
        }
    }

    private var formattedCreditValue: String {
        let trimmed = row.creditText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "-" : trimmed
    }

    private var formattedAverageScore: String {
        formatScoreText(row.averageScore)
    }

    private func displayValue(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "-" : trimmed
    }
}

func formatScoreDecimal(_ value: Double) -> String {
    value.formatted(.number.precision(.fractionLength(2)))
}

func formatOptionalScore(_ value: Double?) -> String {
    guard let value else { return "-" }
    return formatScoreDecimal(value)
}

func formatScoreText(_ value: String) -> String {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "-" }
    guard let value = Double(trimmed) else { return trimmed }
    return formatScoreDecimal(value)
}
#endif

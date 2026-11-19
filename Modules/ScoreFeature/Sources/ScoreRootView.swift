import ScoreDomain

#if os(iOS)
import ClientCore
import DesignSystemKit
import MediaKit
import SwiftUI
import UIKit

public struct ScoreRefreshStatusRow: View {
    @Bindable private var viewModel: ScoreViewModel
    public init(viewModel: ScoreViewModel) { self.viewModel = viewModel }
    public var body: some View {
        AppRefreshStatusRow(
            isRefreshing: viewModel.isSyncing || viewModel.isRecoveringStorage,
            refreshingText: viewModel.isRecoveringStorage
                ? "正在恢复成绩存储" : viewModel.syncStatusText,
            lastUpdatedText: viewModel.lastUpdatedText,
            actionTitle: viewModel.rows.isEmpty ? "查询成绩" : "刷新",
            onRefresh: {
                Task { await viewModel.refresh() }
            },
            actionAccessibilityIdentifier: "score.query"
        )
    }
}

public struct ScoreListPage: View {
    @Environment(\.appPageIsVisible) private var isPageVisible
    @Bindable var viewModel: ScoreViewModel
    let onSearchCourse: (String) -> Void
    let transcriptService: any TrustedTranscriptServicing
    private let onSurfaceStep: ((Int) -> Bool)?
    @State private var selectedPage: ScorePageSelection?

    private enum ScorePageSelection: Hashable {
        case course(ScoreDetailSelection)
        case transcript, terms, types, sort
        var course: ScoreDetailSelection? {
            if case .course(let value) = self { value } else { nil }
        }
    }

    public init(
        viewModel: ScoreViewModel, transcriptService: any TrustedTranscriptServicing,
        onSurfaceStep: ((Int) -> Bool)? = nil, onSearchCourse: @escaping (String) -> Void
    ) {
        self.viewModel = viewModel
        self.transcriptService = transcriptService
        self.onSearchCourse = onSearchCourse
        self.onSurfaceStep = onSurfaceStep
    }

    public var body: some View {
        AppBrowserLayout(
            selection: $selectedPage, title: "选择一项成绩", symbol: "chart.bar.doc.horizontal"
        ) {
            content.appPageSwitch { onSurfaceStep?($0) ?? false }
                .appAccessibilitySurface()
                .accessibilityIdentifier("score.browse")
        } detail: { page in
            detail(page).appReadableContent(fillsAvailableWidth: true)
        }
    }

    @ViewBuilder
    private func failureContent(message: String) -> some View {
        VStack {
            AppFailureState(
                title: "成绩查询失败",
                systemImage: "exclamationmark.triangle",
                message: message,
                retryTitle: "重新查询",
                allowsDiagnostics: viewModel.allowsDiagnostics,
                underlyingError: viewModel.failureCause,
                onRetry: {
                    Task { await viewModel.refresh() }
                }
            )
            .disabled(viewModel.isRecoveringStorage)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if viewModel.needsStorageRecovery {
                storageRecoveryButton.padding(AppDesignSystem.Spacing.section)
            }
        }
        .background(AppDesignSystem.Palette.Background.grouped)
    }

    @ViewBuilder
    private func scoreRowItem(row: ScoreRow, isSelected: Bool) -> some View {
        AppBrowserListRow(
            isSelected: isSelected,
            action: { selectedPage = .course(.init(row: row)) }
        ) {
            ScoreListRowCard(row: row)
        }
        .accessibilityIdentifier("ui.score-list-page.score.\(row.id)")
    }

    @ViewBuilder
    private func scoreListSection(
        visibleRows: [ScoreRow], selectedRowID: ScoreRow.ID?
    ) -> some View {
        Section("成绩列表") {
            if visibleRows.isEmpty {
                AppEmptyState(
                    title: "暂无成绩",
                    systemImage: "chart.bar.doc.horizontal",
                    message: "当前筛选条件下暂无成绩。"
                )
                .frame(maxWidth: .infinity)
            } else {
                ForEach(visibleRows) { row in
                    scoreRowItem(row: row, isSelected: selectedRowID == row.id)
                }
            }
        }
        .appGroupedSectionStyle()
    }

    @ViewBuilder
    private func pendingCourseItem(course: ScoreCourseSummary, isSelected: Bool) -> some View {
        AppBrowserListRow(
            isSelected: isSelected,
            action: { selectedPage = .course(.init(course: course)) }
        ) {
            ScoreListRowCard(course: course)
        }
        .accessibilityIdentifier("ui.score-list-page.pending-course.\(course.id)")
    }

    @ViewBuilder
    private func pendingCoursesSection(pendingCourses: [ScoreCourseSummary]) -> some View {
        Section("未出分") {
            ForEach(pendingCourses) { course in
                pendingCourseItem(
                    course: course,
                    isSelected: selectedPage?.course?.pendingCourseID == course.id
                )
            }
        }
        .appGroupedSectionStyle()
    }

    @ViewBuilder
    private func loadedScoreList(
        visibleRows: [ScoreRow], selectedRowID: ScoreRow.ID?
    ) -> some View {
        List {
            scoreControls
            scoreListSection(visibleRows: visibleRows, selectedRowID: selectedRowID)

            if let pendingCourses = viewModel.pendingCourses, !pendingCourses.isEmpty {
                pendingCoursesSection(pendingCourses: pendingCourses)
            }
        }
        .accessibilityIdentifier("interaction.ScoreListPage.list")
        .appGroupedListStyle()
        .background(AppDesignSystem.Palette.Background.grouped)
    }

    @ViewBuilder private var content: some View {
        ZStack {
            switch viewModel.state {
            case .idle, .loading:
                AppLoadingState(title: "正在查询成绩")
                    .background(AppDesignSystem.Palette.Background.grouped)
            case .failed(let message):
                failureContent(message: message)
            case .loaded:
                if !viewModel.hasContent && viewModel.needsInitialScoreSync {
                    AppLoadingState(title: "正在查询成绩")
                        .background(AppDesignSystem.Palette.Background.grouped)
                } else {
                    let visibleRows = viewModel.visibleRows
                    let selectedRowID = selectedPage?.course?.row(in: viewModel.rows)?.id
                    loadedScoreList(visibleRows: visibleRows, selectedRowID: selectedRowID)
                }
            }
        }
        .task(id: "\(isPageVisible)|\(viewModel.accountSequence)") {
            if isPageVisible {
                await viewModel.syncInitialScoresIfNeeded()
            } else {
                await viewModel.restoreCachedDataIfNeeded()
            }
        }
        .alert("恢复成绩存储", isPresented: $viewModel.isStorageRecoveryPresented) {
            Button("取消", role: .cancel, action: viewModel.cancelStorageRecovery)
            Button("恢复", role: .destructive) { Task { await viewModel.recoverStorage() } }
        } message: {
            Text("将重建本账号的本机成绩缓存与筛选偏好，当前可用成绩会保留。其他账号和课表数据继续保留。")
        }
        .diagnosticAlert(item: $viewModel.alert)
        .sheet(
            item: Binding(
                get: { isPageVisible ? viewModel.verificationChallenge : nil },
                set: { challenge in
                    if isPageVisible, challenge == nil {
                        viewModel.dismissChallenge()
                    }
                }
            )
        ) { challenge in
            AppVerificationSheet(
                maskedPhone: challenge.maskedPhone,
                isSubmitting: viewModel.isSubmittingVerificationCode,
                errorMessage: viewModel.verificationError,
                submitTitle: "验证并查询成绩",
                onCancel: viewModel.dismissChallenge,
                onSubmit: { code in
                    await viewModel.submitVerificationCode(code)
                },
                isCaptcha: challenge.isCaptcha, captchaImage: challenge.captchaImageData
            )
        }
    }

    @ViewBuilder
    private var scoreControls: some View {
        let summary = viewModel.summary
        Section {
            ScoreRefreshStatusRow(viewModel: viewModel)
            if viewModel.needsStorageRecovery {
                Text("当前可用成绩和筛选继续生效，可通过“恢复成绩存储”重建本账号的本机缓存与筛选偏好。")
                    .font(AppDesignSystem.Typography.caption)
                    .foregroundStyle(AppDesignSystem.Foreground.secondary)
                storageRecoveryButton
            }
        }
        .appGroupedSectionStyle()

        Section {
            AppBrowserListRow(
                isSelected: selectedPage == .transcript, action: { selectedPage = .transcript }
            ) {
                Text("申请可信成绩单")
            }
            .disabled(viewModel.isSyncing)
        }
        .appGroupedSectionStyle()

        Section {
            AppBrowserListRow(
                isSelected: selectedPage == .terms, action: { selectedPage = .terms }
            ) {
                LabeledContent(
                    "学期",
                    value: selectionDescription(
                        selected: viewModel.selectedTerms, all: viewModel.availableTerms))
            }

            if !viewModel.availableCourseTypes.isEmpty {
                AppBrowserListRow(
                    isSelected: selectedPage == .types, action: { selectedPage = .types }
                ) {
                    LabeledContent(
                        "种类",
                        value: selectionDescription(
                            selected: viewModel.selectedCourseTypes,
                            all: viewModel.availableCourseTypes))
                }
            }

            AppBrowserListRow(
                isSelected: selectedPage == .sort, action: { selectedPage = .sort }
            ) {
                LabeledContent("排序", value: viewModel.sortDescription)
            }
            .accessibilityIdentifier("ui.score-list-page.排序")
        }
        .appGroupedSectionStyle()

        Section("统计") {
            LabeledContent("参与加权", value: "\(summary.selectedCourseCount)")
            if let pendingCourseCount = viewModel.pendingCourseCount {
                LabeledContent("未出分", value: "\(pendingCourseCount)")
            }
            LabeledContent("总学分", value: formatScoreDecimal(summary.totalCredit))
            LabeledContent("加权平均分", value: formatOptionalScore(summary.weightedAverageScore))
            LabeledContent("加权 GPA", value: formatOptionalScore(summary.weightedAverageGPA))
        }
        .appGroupedSectionStyle()

    }

    @ViewBuilder private func detail(_ page: ScorePageSelection) -> some View {
        switch page {
        case .course(let selection):
            if let row = selection.row(in: viewModel.rows) {
                ScoreDetailView(row: row, onSearchCourse: onSearchCourse)
            } else if let course = viewModel.pendingCourses?.first(where: {
                $0.id == selection.pendingCourseID
            }) {
                PendingScoreDetailView(course: course)
            } else {
                AppEmptyState(
                    title: "成绩列表已更新", systemImage: "chart.bar.doc.horizontal",
                    message: "请选择当前列表中的课程。")
            }
        case .transcript:
            TrustedTranscriptDestination(
                service: transcriptService,
                viewModel: viewModel.transcriptViewModel(for: transcriptService))
        case .terms:
            ScoreFilterPage(
                title: "学期筛选", options: viewModel.availableTerms,
                selectedValues: Binding(
                    get: { viewModel.selectedTerms }, set: { viewModel.setSelectedTerms($0) }),
                onToggleAll: viewModel.toggleAllTerms)
        case .types:
            ScoreFilterPage(
                title: "种类筛选", options: viewModel.availableCourseTypes,
                selectedValues: Binding(
                    get: { viewModel.selectedCourseTypes },
                    set: { viewModel.setSelectedCourseTypes($0) }),
                onToggleAll: viewModel.toggleAllCourseTypes)
        case .sort:
            ScoreSortPage(
                sortIndex: Binding(
                    get: { viewModel.sortIndex }, set: { viewModel.setSortIndex($0) }),
                sortOrder: Binding(
                    get: { viewModel.sortOrder }, set: { viewModel.setSortOrder($0) }),
                onToggleOrder: viewModel.toggleSortOrder)
        }
    }

    private var storageRecoveryButton: some View {
        Button("恢复成绩存储", action: viewModel.requestStorageRecovery)
            .disabled(viewModel.isSyncing || viewModel.isRecoveringStorage)
            .appInteractiveListRow()
            .accessibilityIdentifier("score.recover-storage")
    }

    /// 该方法根据当前筛选状态生成摘要文本。
    private func selectionDescription(selected: Set<String>, all: [String]) -> String {
        guard !all.isEmpty else { return "-" }
        if selected.count == all.count {
            return "全部"
        }
        if selected.isEmpty {
            return "未选择"
        }
        let ordered = all.filter { selected.contains($0) }
        if ordered.count <= 2 {
            return ordered.joined(separator: "、")
        }
        return "\(ordered.prefix(2).joined(separator: "、")) 等 \(ordered.count) 项"
    }
}

/// 学校可信成绩单申请与预览页。
struct TrustedTranscriptDestination: View {
    let service: any TrustedTranscriptServicing
    var viewModel: TrustedTranscriptViewModel?

    var body: some View {
        TrustedTranscriptPage(service: service, viewModel: viewModel)
            .id(service.transcriptServiceIdentity)
    }
}

private struct TrustedTranscriptPage: View {
    @Environment(\.appPageIsVisible) private var isPageVisible
    @State private var viewModel: TrustedTranscriptViewModel
    @State private var imageViewer: ImagePreviewRequest?
    @State private var retryGeneration = 0
    @State private var isPresentedInHierarchy = false

    init(
        service: any TrustedTranscriptServicing,
        viewModel: TrustedTranscriptViewModel? = nil
    ) {
        _viewModel = State(
            initialValue: viewModel ?? TrustedTranscriptViewModel(service: service))
    }

    var body: some View {
        Group {
            switch viewModel.state {
            case .idle, .loading:
                AppLoadingState(title: "正在向学校申请可信成绩单")
            case .failed(let message):
                AppFailureState(
                    title: "可信成绩单申请失败",
                    systemImage: "exclamationmark.triangle",
                    message: message,
                    allowsDiagnostics: viewModel.allowsDiagnostics,
                    underlyingError: viewModel.failureCause,
                    onRetry: {
                        viewModel.prepareRetry()
                        retryGeneration &+= 1
                    }
                )
            case .loaded:
                transcriptLoadedContent
            }
        }
        .navigationTitle("可信成绩单")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .background(AppDesignSystem.Palette.Background.grouped)
        .systemImagePreview(item: $imageViewer)
        .task(id: retryGeneration) {
            // 页面从成绩页进入后立即申请可信成绩单，入口直接执行申请操作。
            await viewModel.applyIfNeeded(cancelsWithCaller: false)
        }
        .onAppear { isPresentedInHierarchy = true }
        .onDisappear { isPresentedInHierarchy = false }
        .sheet(
            item: Binding(
                get: { isPageVisible ? viewModel.verificationChallenge : nil },
                set: { challenge in
                    if challenge == nil, isPageVisible, isPresentedInHierarchy {
                        viewModel.dismissChallenge()
                    }
                }
            )
        ) { challenge in
            AppVerificationSheet(
                maskedPhone: challenge.maskedPhone,
                isSubmitting: viewModel.isSubmittingVerificationCode,
                errorMessage: viewModel.verificationError,
                submitTitle: "验证并申请成绩单",
                onCancel: viewModel.dismissChallenge,
                onSubmit: { code in
                    await viewModel.startSubmitVerificationCode(code)
                },
                isCaptcha: challenge.isCaptcha, captchaImage: challenge.captchaImageData
            )
        }
    }

    @ViewBuilder
    private func deliveryWarningView(warning: String) -> some View {
        AppFailureState(
            title: "部分成绩单待恢复", systemImage: "doc.text",
            message: warning,
            allowsDiagnostics: viewModel.allowsDiagnostics,
            underlyingError: viewModel.failureCause,
            onRetry: {
                viewModel.prepareRetry()
                retryGeneration &+= 1
            }
        )
        .disabled(viewModel.isLoadingPages)
        Button("重新申请") {
            viewModel.prepareReapplication()
            retryGeneration &+= 1
        }
        .disabled(viewModel.isLoadingPages)
        .appInteractiveListRow()
        .accessibilityIdentifier("ui.trusted-transcript-page.reapply")
    }

    @ViewBuilder
    private func transcriptImageButton(index: Int, image: UIImage) -> some View {
        Button {
            imageViewer = ImagePreviewRequest(
                localImages: viewModel.images, initialIndex: index)
        } label: {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("可信成绩单第\(viewModel.pageNumbers[index])页")
        .accessibilityValue("共\(viewModel.expectedPageCount)页")
        .accessibilityHint("双击查看大图")
    }

    @ViewBuilder
    private var transcriptScrollView: some View {
        ScrollView {
            LazyVStack(spacing: AppDesignSystem.Spacing.content) {
                if let warning = viewModel.deliveryWarning {
                    deliveryWarningView(warning: warning)
                }
                if viewModel.isLoadingPages {
                    AppInlineLoadingState("正在补全成绩单")
                }
                ForEach(Array(viewModel.images.enumerated()), id: \.offset) { index, image in
                    transcriptImageButton(index: index, image: image)
                }
            }
            .padding(AppDesignSystem.Spacing.section)
        }
        .accessibilityIdentifier("interaction.TrustedTranscriptPage.scroll")
        .background(AppDesignSystem.Palette.Background.secondary)
    }

    @ViewBuilder
    private var transcriptLoadedContent: some View {
        if viewModel.images.isEmpty {
            AppEmptyState(
                title: "暂无可信成绩单",
                systemImage: "doc.text",
                message: "学校暂未返回成绩单图片。"
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            transcriptScrollView
        }
    }
}
///
/// 已出分和未出分课程共用两行列布局，初始化器提供各自的显示字段。
private struct ScoreListRowCard: View {
    let courseName: String
    let creditText: String
    let termText: String
    let scoreText: String
    let averageScoreText: String
    let courseTypeText: String

    private init(
        courseName: String,
        creditText: String,
        termText: String,
        scoreText: String,
        averageScoreText: String,
        courseTypeText: String
    ) {
        self.courseName = courseName
        self.creditText = creditText
        self.termText = termText
        self.scoreText = scoreText
        self.averageScoreText = averageScoreText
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
            averageScoreText: formatScoreText(row.averageScore),
            courseTypeText: courseType.isEmpty ? "-" : courseType
        )
    }

    init(course: ScoreCourseSummary) {
        let courseName = Self.trimmed(course.name)
        let term = Self.trimmed(course.term)
        let courseType = Self.trimmed(course.type)
        self.init(
            courseName: courseName.isEmpty ? "未命名课程" : courseName,
            creditText: course.creditText != "-" ? "\(course.creditText)学分" : "-",
            termText: term.isEmpty ? "-" : term,
            scoreText: "-",
            averageScoreText: "-",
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
                        color: AppDesignSystem.Foreground.primaryColor,
                    ),
                    AppFixedColumnItem(
                        text: creditText,
                        ratio: 0.15,
                        font: AppDesignSystem.Typography.caption,
                        color: AppDesignSystem.Foreground.secondaryColor,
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
                        text: "均分 \(averageScoreText)",
                        ratio: 0.45,
                        font: AppDesignSystem.Typography.subheadlineEmphasis,
                        color: AppDesignSystem.Foreground.primaryColor,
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
        \(courseName)，\(creditText)，\(termText)，成绩 \(scoreText)，均分 \(averageScoreText)，\
        \(courseTypeText)
        """
    }

    private static func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// 未出分课程详情页。
///
/// 页面依据对应学期课表缓存展示课程信息；教务系统发布成绩前，成绩和均分显示为横杠。
private struct PendingScoreDetailView: View {
    let course: ScoreCourseSummary

    private var creditSummaryText: String {
        course.creditText != "-" ? "学分 \(course.creditText)" : "学分 -"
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
                Text("均分 -")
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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.section) {
                headerSection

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
/// 页面以分组列表展示成绩、课程评价、课程信息和其它字段。
private struct ScoreDetailView: View {
    let row: ScoreRow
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
                if remainingFields.isEmpty {
                    Text("暂无更多信息")
                } else {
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

private func formatScoreDecimal(_ value: Double) -> String {
    value.formatted(.number.precision(.fractionLength(2)))
}

private func formatOptionalScore(_ value: Double?) -> String {
    guard let value else { return "-" }
    return formatScoreDecimal(value)
}

private func formatScoreText(_ value: String) -> String {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "-" }
    guard let value = Double(trimmed) else { return trimmed }
    return formatScoreDecimal(value)
}

#endif

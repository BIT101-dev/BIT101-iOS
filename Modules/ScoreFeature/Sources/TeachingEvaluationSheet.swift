#if os(iOS)
import DesignSystemKit
import ScoreDomain
import SwiftUI

/// 刷新成绩遇到未评教课程时弹出的教务评教面板。
struct TeachingEvaluationSheet: View {
    @Bindable var viewModel: ScoreViewModel

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("课程评教")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    toolbarContent
                }
        }
        .interactiveDismissDisabled(viewModel.isSubmittingEvaluation)
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("不评教") {
                viewModel.dismissEvaluationSheet()
            }
            .disabled(viewModel.isSubmittingEvaluation)
            .accessibilityIdentifier("score.evaluation.dismiss")
        }
        if !viewModel.pendingEvaluations.isEmpty {
            ToolbarItem(placement: .confirmationAction) {
                submitAllToolbarButton
            }
        }
    }

    private var submitAllToolbarButton: some View {
        Button("评所有未评老师") {
            Task { await viewModel.submitAllPendingEvaluations() }
        }
        .disabled(
            viewModel.isSubmittingEvaluation || viewModel.isLoadingEvaluations)
        .accessibilityIdentifier("score.evaluation.submit-all")
    }

    @ViewBuilder
    private var content: some View {
        if viewModel.isLoadingEvaluations && viewModel.pendingEvaluations.isEmpty {
            AppLoadingState(title: "正在读取待评教课程")
                .background(AppDesignSystem.Palette.Background.grouped)
        } else if viewModel.pendingEvaluations.isEmpty {
            AppEmptyState(
                title: "当前没有待评教课程",
                systemImage: "checkmark.circle",
                message: viewModel.evaluationError ?? "所有已开放课程均已完成评教，可重新查询成绩。"
            )
            .safeAreaInset(edge: .bottom) {
                Button {
                    Task { await viewModel.finishEvaluationAndRefreshScores() }
                } label: {
                    Text("重新查询成绩")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .padding(AppDesignSystem.Spacing.section)
            }
        } else {
            List {
                summarySection
                if let error = viewModel.evaluationError {
                    Section {
                        Text(error)
                            .font(AppDesignSystem.Typography.subheadline)
                            .foregroundStyle(AppDesignSystem.Palette.Status.danger)
                            .appListRowInsets()
                    }
                    .appGroupedSectionStyle()
                }
                ForEach(viewModel.pendingEvaluations) { item in
                    teacherSection(for: item)
                }
            }
            .appGroupedListStyle()
            .safeAreaInset(edge: .bottom) {
                bottomActionBar
            }
        }
    }

    private var summarySection: some View {
        Section {
            VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.tiny) {
                Text("还有 \(viewModel.pendingEvaluations.count) 位任课教师未完成评教")
                    .font(AppDesignSystem.Typography.bodyEmphasis)
                    .foregroundStyle(AppDesignSystem.Foreground.primary)
                Text("为每位老师打星会自动应用到该问卷的全部评价项，默认满星且评语为“无”。")
                    .font(AppDesignSystem.Typography.caption)
                    .foregroundStyle(AppDesignSystem.Foreground.secondary)
                if let progress = viewModel.evaluationProgressText {
                    HStack(spacing: AppDesignSystem.Spacing.regular) {
                        ProgressView()
                        Text(progress)
                            .font(AppDesignSystem.Typography.caption)
                            .foregroundStyle(AppDesignSystem.Foreground.secondary)
                    }
                    .padding(.top, AppDesignSystem.Spacing.tiny)
                }
            }
            .appListRowInsets()
        }
        .appGroupedSectionStyle()
    }

    private func teacherSection(for item: TeachingEvaluationItem) -> some View {
        let draft = viewModel.evaluationDraft(for: item)
        let isSubmittingThis = viewModel.submittingEvaluationID == item.id
        return Section {
            VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.regular) {
                HStack(alignment: .firstTextBaseline, spacing: AppDesignSystem.Spacing.regular) {
                    Text(item.courseName)
                        .font(AppDesignSystem.Typography.bodyEmphasis)
                        .foregroundStyle(AppDesignSystem.Foreground.primary)
                    Spacer()
                    Text(item.teacherName)
                        .font(AppDesignSystem.Typography.subheadline)
                        .foregroundStyle(AppDesignSystem.Foreground.secondary)
                }
                if !item.term.isEmpty || !item.courseCode.isEmpty {
                    let meta = [item.term, item.courseCode]
                        .filter { !$0.isEmpty }
                        .joined(separator: " · ")
                    Text(meta)
                        .font(AppDesignSystem.Typography.caption)
                        .foregroundStyle(AppDesignSystem.Foreground.secondary)
                }
                HStack(spacing: AppDesignSystem.Spacing.regular) {
                    AppStarRatingRow(
                        rating: draft.stars,
                        supportsHalfStars: false,
                        onSelectStar: { star in
                            viewModel.setEvaluationStars(star, for: item)
                        }
                    )
                    .disabled(viewModel.isSubmittingEvaluation)
                    Spacer()
                    Text(starLevelLabel(for: draft.stars))
                        .font(AppDesignSystem.Typography.caption)
                        .foregroundStyle(AppDesignSystem.Course.accent)
                }
                .appSelectionFeedback(trigger: draft.stars)
            }
            .appListRowInsets()

            TextField(
                "",
                text: Binding(
                    get: { viewModel.evaluationDraft(for: item).comment },
                    set: { viewModel.setEvaluationComment($0, for: item) }
                ),
                prompt: AppInputPrompt.text("评语"),
                axis: .vertical
            )
            .lineLimit(1...3)
            .disabled(viewModel.isSubmittingEvaluation)
            .appListRowInsets()

            Button {
                Task { await viewModel.submitEvaluation(for: item) }
            } label: {
                HStack(spacing: AppDesignSystem.Spacing.regular) {
                    Spacer()
                    if isSubmittingThis {
                        ProgressView()
                    } else {
                        Text("评这位老师")
                    }
                    Spacer()
                }
            }
            .disabled(viewModel.isSubmittingEvaluation)
            .appInteractiveListRow()
            .accessibilityIdentifier("score.evaluation.submit.\(item.id)")
        }
        .appGroupedSectionStyle()
    }

    private var bottomActionBar: some View {
        VStack(spacing: AppDesignSystem.Spacing.regular) {
            Button {
                Task { await viewModel.submitAllPendingEvaluations() }
            } label: {
                HStack(spacing: AppDesignSystem.Spacing.regular) {
                    Spacer()
                    if viewModel.isSubmittingAllEvaluations {
                        ProgressView()
                    } else {
                        Text("评所有未评老师（\(viewModel.pendingEvaluations.count)）")
                    }
                    Spacer()
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(viewModel.isSubmittingEvaluation || viewModel.isLoadingEvaluations)

            Button("不评教", role: .cancel) {
                viewModel.dismissEvaluationSheet()
            }
            .buttonStyle(.bordered)
            .tint(AppDesignSystem.Foreground.primaryColor)
            .frame(maxWidth: .infinity)
            .disabled(viewModel.isSubmittingEvaluation)
        }
        .padding(.horizontal, AppDesignSystem.Spacing.section)
        .padding(.vertical, AppDesignSystem.Spacing.regular)
        .background(.bar)
    }

    private func starLevelLabel(for stars: Int) -> String {
        switch stars {
        case 5: "5 星 · 非常符合"
        case 4: "4 星 · 比较符合"
        case 3: "3 星 · 一般"
        case 2: "2 星 · 比较不符合"
        default: "1 星 · 非常不符合"
        }
    }
}
#endif

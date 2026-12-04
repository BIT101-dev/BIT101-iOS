#if os(iOS)
import CommunityUI
import TransportCore
import MediaKit
import CommunityCore
import DesignSystemKit

import SwiftUI

public struct CourseDetailView: View {
    private let scene: CourseDetailViewScene
    private let identity: [ObjectIdentifier]
    private let resourceID: Int

    public init(
        dependencies: CourseDependencies, media: MediaEnvironment,
        profiles: CommunityProfileDestination, initialCourse: CourseSummary,
        initialDetail: CourseDetail? = nil
    ) {
        scene = CourseDetailViewScene(
            dependencies: dependencies, media: media, profiles: profiles,
            initialCourse: initialCourse, initialDetail: initialDetail)
        identity = [ObjectIdentifier(dependencies), ObjectIdentifier(media)]
        resourceID = initialCourse.id
    }

    public var body: some View {
        scene.id(identity)
            .id(resourceID)
            .appReadableContent(fillsAvailableWidth: true)
    }
}

private struct CourseDetailViewScene: View {
    private let dependencies: CourseDependencies
    private let destinations: CommunityProfileDestination
    private let media: MediaEnvironment
    private struct UserRoute: Identifiable, Hashable {
        let userID: Int
        var id: Int { userID }
    }

    let initialCourse: CourseSummary

    @Environment(\.openURL) private var openURL
    @State private var viewModel: CourseDetailViewModel
    private var appSettings: CommunityPreferences
    @State private var composerTarget: CommunityCommentComposerTarget?
    @State private var imageViewer: ImagePreviewRequest?
    @State private var userRoute: UserRoute?

    init(
        dependencies: CourseDependencies, media: MediaEnvironment,
        profiles: CommunityProfileDestination, initialCourse: CourseSummary,
        initialDetail: CourseDetail?
    ) {
        self.dependencies = dependencies
        self.media = media
        self.destinations = profiles
        self.initialCourse = initialCourse
        self.appSettings = dependencies.preferences
        _viewModel = State(
            initialValue: CourseDetailViewModel(
                initialCourse: initialCourse, initialDetail: initialDetail,
                service: dependencies.detail, loadCourseCredits: dependencies.loadCourseCredits)
        )
    }

    var body: some View {
        content.environment(dependencies).environment(media).environment(destinations)
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.section) {
                summarySection
                metricsSection
                historyGradesSection
                Divider()

                CourseCommentsSection(
                    comments: viewModel.commentState.items,
                    totalCommentCount: viewModel.resolvedCommentNum,
                    status: viewModel.commentState.status,
                    isLoadingMore: viewModel.commentState.isLoadingMore,
                    paginationError: viewModel.commentState.paginationError,
                    likingCommentIDs: viewModel.likingCommentIDs,
                    deletingCommentIDs: viewModel.deletingCommentIDs,
                    onReply: { target in
                        composerTarget = target
                    },
                    onLikeComment: { comment in
                        viewModel.pendingOperations.enqueue {
                            await viewModel.likeComment(comment)
                        }
                    },
                    onDeleteComment: { comment in
                        viewModel.pendingOperations.enqueue {
                            await viewModel.deleteComment(comment)
                        }
                    },
                    onOpenImage: { index, images in
                        imageViewer = ImagePreviewRequest(
                            remoteImages: images.map(\.previewImage), initialIndex: index)
                    },
                    onOpenUser: { user in
                        guard user.id > 0 else { return }
                        userRoute = UserRoute(userID: user.id)
                    },
                    onLoadMore: { comment in
                        viewModel.pendingOperations.enqueue {
                            await viewModel.loadMoreCommentsIfNeeded(currentComment: comment)
                        }
                    },
                    onRetry: {
                        viewModel.pendingOperations.enqueue {
                            await viewModel.refreshComments()
                        }
                    }
                )
            }
            .padding(.horizontal, AppDesignSystem.Spacing.section)
            .padding(.top, AppDesignSystem.Spacing.section)
        }
        .accessibilityIdentifier("interaction.CourseDetailViewScene.scroll")
        .refreshable {
            await viewModel.refresh()
        }
        .background(AppDesignSystem.Palette.Background.grouped)
        .navigationTitle("课程详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                AppDetailShareLink(
                    item: courseShareURL,
                    subject: viewModel.resolvedName,
                    accessibilityLabel: "分享课程"
                )
            }
        }
        .navigationDestination(item: $userRoute) { route in
            destinations.profile(route.userID)
        }
        .task {
            await viewModel.bootstrapIfNeeded()
        }
        .task(id: viewModel.resolvedNumber) {
            await viewModel.loadHistoryGradesIfNeeded()
        }
        .sheet(item: $composerTarget) { target in
            CourseCommentComposerSheet(
                target: target,
                isSubmitting: viewModel.isSubmittingComment,
                review: viewModel.commentReview
            ) { text, anonymous, rate in
                await viewModel.submitComment(
                    text: text, anonymous: anonymous, rate: rate, target: target)
            }
            .id(target.id)
        }
        .systemImagePreview(item: $imageViewer)
        .communityReadRecovery(networkPath: dependencies.networkPath) {
            await retryDetailIfNeeded()
        }
        .onDisappear { viewModel.pendingOperations.cancel() }
        .diagnosticAlert(item: $viewModel.alert)
    }

    private func retryDetailIfNeeded() async {
        let detailFailed: Bool =
            if case .failed = viewModel.status { true } else { viewModel.needsContentRefresh }
        if detailFailed {
            await viewModel.refresh()
        } else {
            await viewModel.retryCommentsIfNeeded()
        }
        if case .failed = viewModel.historyGradeStatus {
            await viewModel.loadHistoryGradesIfNeeded()
        }
    }

    private var summarySection: some View {
        VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.content) {
            HStack(alignment: .top, spacing: AppDesignSystem.Spacing.content) {
                Text(viewModel.resolvedName)
                    .font(AppDesignSystem.Typography.titleEmphasis)
                    .foregroundStyle(AppDesignSystem.Foreground.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: AppDesignSystem.Spacing.regular) {
                    AppDetailCircleButton(accessibilityLabel: "评论课程") {
                        composerTarget = .course(courseID: initialCourse.id)
                    } label: {
                        Image(systemName: "bubble.right")
                            .font(AppDesignSystem.Typography.title)
                            .foregroundStyle(AppDesignSystem.Foreground.primary)
                    }

                    headerLikeButton
                }
            }

            VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.regular) {
                LabeledContent("课程号", value: viewModel.resolvedNumber)
                LabeledContent("学分", value: viewModel.resolvedCreditText)
                LabeledContent(
                    "教师",
                    value: viewModel.resolvedTeachersName.isEmpty
                        ? "-" : viewModel.resolvedTeachersName)
                LabeledContent(
                    "教师号",
                    value: viewModel.resolvedTeachersNumber.isEmpty
                        ? "-" : viewModel.resolvedTeachersNumber)
            }
            .font(AppDesignSystem.Typography.body)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var metricsSection: some View {
        HStack(spacing: AppDesignSystem.Spacing.section) {
            Text(CourseRatingText.text(from: viewModel.resolvedRate, empty: "暂无评分"))
            Text("\(viewModel.resolvedLikeNum)赞")
            Text("\(viewModel.resolvedCommentNum)评论")
        }
        .font(AppDesignSystem.Typography.subheadline)
        .foregroundStyle(AppDesignSystem.Foreground.secondary)
    }

    @ViewBuilder
    private var historyGradesSection: some View {
        VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.section) {
            if !viewModel.historyGrades.isEmpty {
                CourseHistoryGradesChart(
                    grades: viewModel.historyGrades,
                    courseNumber: viewModel.resolvedNumber,
                    hidesMakeupOutliers: appSettings.hidesCourseHistoryMakeupOutliers
                )
                .accessibilityIdentifier("course.history.chart")
            }
            switch viewModel.historyGradeStatus {
            case .idle, .loading:
                AppInlineLoadingState("正在加载历史成绩")

            case .failed(let message):
                AppFailureState(
                    title: "加载历史成绩失败",
                    systemImage: "chart.line.uptrend.xyaxis",
                    message: message,
                    allowsDiagnostics: viewModel.historyGradesAllowsDiagnostics,
                    onRetry: {
                        viewModel.pendingOperations.enqueue {
                            await viewModel.reloadHistoryGrades()
                        }
                    }
                )

            case .loaded:
                if viewModel.historyGrades.isEmpty {
                    AppEmptyState(
                        title: "暂无历史成绩",
                        systemImage: "chart.line.uptrend.xyaxis"
                    )
                }
            }
            courseResourceCards
        }
    }

    private var headerLikeAccessibilityLabel: String {
        if viewModel.hasKnownLikeState {
            return viewModel.isCourseLiked ? "取消课程点赞" : "点赞课程"
        }
        return "等待课程点赞状态"
    }

    private var headerLikeIconName: String {
        viewModel.isCourseLiked ? "hand.thumbsup.fill" : "hand.thumbsup"
    }

    private var isHeaderLikeLoading: Bool {
        viewModel.isLikingCourse
            || (!viewModel.hasKnownLikeState
                && (viewModel.status == .idle || viewModel.status == .loading))
    }

    @ViewBuilder
    private var headerLikeButton: some View {
        AppDetailCircleButton(accessibilityLabel: headerLikeAccessibilityLabel) {
            viewModel.pendingOperations.enqueue {
                await viewModel.likeCourse()
            }
        } label: {
            Group {
                if isHeaderLikeLoading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: headerLikeIconName)
                        .font(AppDesignSystem.Typography.title)
                }
            }
            .foregroundStyle(
                viewModel.isCourseLiked
                    ? AppDesignSystem.Course.accent
                    : AppDesignSystem.Foreground.primaryColor)
        }
        .disabled(viewModel.isLikingCourse || !viewModel.hasKnownLikeState)
    }

    private var dataCleaningStatusText: String {
        appSettings.hidesCourseHistoryMakeupOutliers ? "隐藏了疑似补考" : "现在是全部显示"
    }

    @ViewBuilder
    private var sharedMaterialsButton: some View {
        Button {
            if let url = viewModel.sharedMaterialsURL {
                openURL(url)
            } else {
                viewModel.alert = AppAlert.userInput(
                    title: "无法打开共享资料", message: "课程名称或课程号为空。")
            }
        } label: {
            AppCard(variant: .secondaryGrouped) {
                HStack(spacing: AppDesignSystem.Spacing.regular) {
                    Image(systemName: "folder")
                        .font(AppDesignSystem.Typography.title)
                        .foregroundStyle(AppDesignSystem.Course.accent)
                        .frame(
                            width: AppDesignSystem.Size.Control.detailActionButton,
                            height: AppDesignSystem.Size.Control.detailActionButton
                        )
                        .background(AppDesignSystem.Course.accentSurface, in: Circle())

                    VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.micro) {
                        Text("共享资料")
                            .font(AppDesignSystem.Typography.bodyEmphasis)
                            .foregroundStyle(AppDesignSystem.Foreground.primary)
                        Text("在浏览器打开")
                            .font(AppDesignSystem.Typography.caption)
                            .foregroundStyle(AppDesignSystem.Foreground.secondary)
                    }

                    Spacer(minLength: AppDesignSystem.Spacing.none)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var dataCleaningButton: some View {
        Button {
            appSettings.setHideMakeupOutliers(
                !appSettings.hidesCourseHistoryMakeupOutliers
            )
        } label: {
            AppCard(variant: .secondaryGrouped) {
                HStack(spacing: AppDesignSystem.Spacing.regular) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(AppDesignSystem.Typography.title)
                        .foregroundStyle(AppDesignSystem.Course.accent)
                        .frame(
                            width: AppDesignSystem.Size.Control.detailActionButton,
                            height: AppDesignSystem.Size.Control.detailActionButton
                        )
                        .background(AppDesignSystem.Course.accentSurface, in: Circle())

                    VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.micro) {
                        Text("数据清洗")
                            .font(AppDesignSystem.Typography.bodyEmphasis)
                            .foregroundStyle(AppDesignSystem.Foreground.primary)
                        Text(dataCleaningStatusText)
                            .font(AppDesignSystem.Typography.caption)
                            .foregroundStyle(AppDesignSystem.Foreground.secondary)
                    }

                    Spacer(minLength: AppDesignSystem.Spacing.none)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("数据清洗")
        .accessibilityValue(dataCleaningStatusText)
        .appSelectionFeedback(trigger: appSettings.hidesCourseHistoryMakeupOutliers)
    }

    private var courseResourceCards: some View {
        HStack(alignment: .top, spacing: AppDesignSystem.Spacing.content) {
            sharedMaterialsButton
            dataCleaningButton
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 使用稳定的 `/course/{id}` 路由作为课程分享地址。
    private var courseShareURL: URL {
        AppEndpoints.openLink("course/\(initialCourse.id)")
    }
}

#endif

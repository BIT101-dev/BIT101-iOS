#if os(iOS)
import CommunityUI
import MediaKit
import CommunityCore
import DesignSystemKit
import SwiftUI
import UIKit

struct CourseCommentsSection: View {
    let comments: [CommunityComment]
    let totalCommentCount: Int
    let status: CommunityLoadStatus
    let isLoadingMore: Bool
    let paginationError: String?
    let likingCommentIDs: Set<Int>
    let deletingCommentIDs: Set<Int>
    let onReply: (CommunityCommentComposerTarget) -> Void
    let onLikeComment: (CommunityComment) -> Void
    let onDeleteComment: (CommunityComment) -> Void
    let onOpenImage: (Int, [CommunityImage]) -> Void
    let onOpenUser: (CommunityUser) -> Void
    let onLoadMore: (CommunityComment?) -> Void
    let onRetry: () -> Void

    private var emptyCommentText: String {
        totalCommentCount == 0 ? "还没有评论" : "评论已根据社区规范隐藏"
    }

    @ViewBuilder
    private func commentItemView(index: Int, comment: CommunityComment) -> some View {
        VStack(spacing: AppDesignSystem.Spacing.none) {
            CourseCommentRow(
                comment: comment,
                likingCommentIDs: likingCommentIDs,
                deletingCommentIDs: deletingCommentIDs,
                onReply: onReply,
                onLikeComment: onLikeComment,
                onDeleteComment: onDeleteComment,
                onOpenImage: onOpenImage,
                onOpenUser: onOpenUser
            )

            if index != comments.count - 1 {
                Divider()
                    .padding(.leading, AppDesignSystem.Comment.replyInset)
            }
        }
        .onAppear {
            onLoadMore(comment)
        }
    }

    @ViewBuilder
    private var commentListView: some View {
        LazyVStack(spacing: AppDesignSystem.Spacing.none) {
            ForEach(Array(comments.enumerated()), id: \.element.id) { index, comment in
                commentItemView(index: index, comment: comment)
            }

            CommunityPaginationFooter(
                isLoading: isLoadingMore,
                errorMessage: paginationError
            ) { onLoadMore(comments.last) }
        }
        .appCommentSectionStyle()
    }

    @ViewBuilder
    private var commentListContent: some View {
        if comments.isEmpty {
            Text(emptyCommentText)
                .font(AppDesignSystem.Typography.body)
                .foregroundStyle(AppDesignSystem.Foreground.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, AppDesignSystem.Spacing.section)
        } else {
            commentListView
        }
    }

    @ViewBuilder
    private var commentContent: some View {
        switch status {
        case .idle where comments.isEmpty, .loading where comments.isEmpty:
            AppInlineLoadingState("正在加载评论")

        case .failed(let message) where comments.isEmpty:
            AppFailureState(
                title: "加载评论失败",
                systemImage: "bubble.right.fill",
                message: message,
                onRetry: onRetry
            )

        default:
            commentListContent
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.content) {
            AppCommentSectionHeader(count: totalCommentCount) { EmptyView() }

            commentContent
        }
    }
}

private struct CourseCommentRow: View {
    let comment: CommunityComment
    let likingCommentIDs: Set<Int>
    let deletingCommentIDs: Set<Int>
    let onReply: (CommunityCommentComposerTarget) -> Void
    let onLikeComment: (CommunityComment) -> Void
    let onDeleteComment: (CommunityComment) -> Void
    let onOpenImage: (Int, [CommunityImage]) -> Void
    let onOpenUser: (CommunityUser) -> Void
    @State private var pendingDeleteComment: CommunityComment?
    @State private var isShowingDeleteConfirmation = false

    var body: some View {
        AppCommentThread(comment: comment, subcomments: comment.flattenedReplies) {
            comment, isSubComment in
            commentBubble(comment, isSubComment: isSubComment)
        }
        .alert(
            "删除评论",
            isPresented: $isShowingDeleteConfirmation,
            presenting: pendingDeleteComment
        ) { comment in
            Button("取消", role: .cancel) {
                pendingDeleteComment = nil
            }
            .accessibilityIdentifier("ui.course-comment-row.cancel")
            Button("删除", role: .destructive) {
                pendingDeleteComment = nil
                onDeleteComment(comment)
            }
            .accessibilityIdentifier("ui.course-comment-row.delete")
        } message: { _ in
            Text("确定删除这条评论吗？删除后无法恢复。")
        }
    }
    @ViewBuilder
    private func commentBubble(_ comment: CommunityComment, isSubComment: Bool) -> some View {
        AppCommentBubble {
            AppAvatarView(
                imageURL: comment.anonymous
                    ? nil
                    : comment.user.avatar.thumbnailURL,
                fallbackImageURL: comment.anonymous ? nil : comment.user.avatar.originalURL,
                size: isSubComment
                    ? AppDesignSystem.Size.Control.compact
                    : AppDesignSystem.Size.Avatar.standard,
                tint: AppDesignSystem.Course.accent,
                anonymous: comment.anonymous
            )
        } content: {
            AppCommentIdentityHeader(
                nickname: comment.anonymous
                    ? AppUserPresentation.anonymousName : comment.user.nickname,
                isSubComment: isSubComment,
                timeText: AppDateText.relativeText(from: comment.createTime, fallback: "未知时间"),
                onOpenProfile: canOpenUserProfile(comment) ? { onOpenUser(comment.user) } : nil
            )

            if comment.rate > 0 {
                Label(CourseRatingText.text(from: comment.rate), systemImage: "star.fill")
                    .font(AppDesignSystem.Typography.captionEmphasis)
                    .foregroundStyle(AppDesignSystem.Course.accent)
            }

            CommunityCommentBody(comment: comment, onOpenImage: onOpenImage)

            AppCommentActionBar(
                likeCount: comment.likeNum,
                isLiked: comment.like,
                isLiking: likingCommentIDs.contains(comment.id),
                isDeleting: deletingCommentIDs.contains(comment.id),
                onReply: {
                    onReply(.comment(mainComment: self.comment, targetComment: comment))
                },
                onLike: {
                    onLikeComment(comment)
                },
                onDelete: comment.own
                    ? {
                        pendingDeleteComment = comment
                        isShowingDeleteConfirmation = true
                    } : nil
            )
        }
        .contextMenu {
            Button("复制评论", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = comment.text
            }
            if comment.own {
                Button("删除评论", systemImage: "trash", role: .destructive) {
                    pendingDeleteComment = comment
                    isShowingDeleteConfirmation = true
                }
            }
        }
        .accessibilityIdentifier("course.comment-menu.\(comment.id)")
    }

    private func canOpenUserProfile(_ comment: CommunityComment) -> Bool {
        !comment.anonymous && comment.user.id > 0
    }

}

struct CourseCommentComposerSheet: View {
    let target: CommunityCommentComposerTarget
    let isSubmitting: Bool
    let review: CommunityCommentReviewActions
    let onSubmit: (String, Bool, Int?) async -> Bool

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var anonymous = false
    @State private var isSubmissionRequested = false
    /// 评分状态使用后端 10 分制整数；奇数值表示半星。
    @State private var rating = 0
    private var hasDraftContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || anonymous || rating > 0
    }

    var body: some View {
        let submission = CommunityCommentSubmission(
            objectID: target.objectID,
            text: text.trimmingCharacters(in: .whitespacesAndNewlines),
            anonymous: anonymous, replyObjectID: target.replyObjectID,
            replyUID: target.replyUID, rate: rawRating)
        NavigationStack {
            Form {
                AppCommentComposerContentSection(anonymous: $anonymous) {
                    TextField(
                        "", text: $text, prompt: AppInputPrompt.text(target.placeholder),
                        axis: .vertical
                    )
                    .lineLimit(5, reservesSpace: true)
                    .accessibilityIdentifier("ui.course-comment-composer-sheet.input")
                }

                CommunityCommentReviewSection(submission: submission, actions: review) {
                    isSubmissionRequested = true
                }
                if supportsCourseRating {
                    ratingSection
                }
            }
            .disabled(isSubmitting || isSubmissionRequested)
            .appSelectionFeedback(trigger: rating)
            .navigationTitle(target.title)
            .navigationBarTitleDisplayMode(.inline)
            .task(id: isSubmissionRequested) {
                guard isSubmissionRequested else { return }
                let submitted = await onSubmit(text, anonymous, rawRating)
                guard !Task.isCancelled else { return }
                isSubmissionRequested = false
                if submitted { dismiss() }
            }
            .toolbar {
                AppComposerToolbar(
                    isSubmitting: isSubmitting || isSubmissionRequested,
                    submitTitle: "发送",
                    isSubmitDisabled: text.trimmingCharacters(in: .whitespacesAndNewlines)
                        .isEmpty || (supportsCourseRating && rating == 0),
                    confirmDiscard: hasDraftContent,
                    onCancel: {
                        dismiss()
                    },
                    onSubmit: {
                        isSubmissionRequested = true
                    }
                )
            }
        }
        .interactiveDismissDisabled(hasDraftContent || isSubmitting || isSubmissionRequested)
    }

    private var ratingDescription: String {
        rating == 0 ? "请选择评分" : CourseRatingText.text(from: rating, empty: "请选择评分")
    }

    private var ratingForegroundStyle: Color {
        rating == 0
            ? AppDesignSystem.Foreground.secondaryColor
            : AppDesignSystem.Course.accent
    }

    @ViewBuilder
    private var starRatingRow: some View {
        HStack(spacing: AppDesignSystem.Spacing.tiny) {
            ForEach(1...5, id: \.self) { value in
                Image(systemName: starSymbol(for: value))
                    .font(AppDesignSystem.Typography.title)
                    .foregroundStyle(AppDesignSystem.Course.accent)
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    private var ratingStepperLabel: some View {
        VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.tiny) {
            starRatingRow
            Text(ratingDescription)
                .font(AppDesignSystem.Typography.bodyEmphasis)
                .foregroundStyle(ratingForegroundStyle)
        }
    }

    @ViewBuilder
    private var ratingSection: some View {
        Section("评分") {
            Stepper(value: $rating, in: 0...10) {
                ratingStepperLabel
            }
            .accessibilityLabel("课程评分")
            .accessibilityValue(ratingDescription)
            .accessibilityIdentifier("ui.course-comment-composer-sheet.rating")
        }
    }

    private var supportsCourseRating: Bool {
        if case .course = target {
            return true
        }
        return false
    }

    private var rawRating: Int? {
        guard supportsCourseRating, rating > 0 else { return nil }
        return rating
    }

    private func starSymbol(for value: Int) -> String {
        let fullStarThreshold = value * 2
        if rating >= fullStarThreshold {
            return "star.fill"
        }
        if rating == fullStarThreshold - 1 {
            return "star.leadinghalf.filled"
        }
        return "star"
    }

}

#endif

#if os(iOS)
import CommunityUI
import MediaKit
import CommunityCore
import DesignSystemKit
import SwiftUI
import UIKit

struct PaperCommentsSection: View {
    let comments: [CommunityComment]
    let totalCommentCount: Int
    let status: CommunityLoadStatus
    let isLoadingMore: Bool
    let paginationError: String?
    let selectedOrder: CommunityCommentOrder
    let likingCommentIDs: Set<Int>
    let deletingCommentIDs: Set<Int>
    let onSelectOrder: @MainActor (CommunityCommentOrder) -> Void
    let onReply: (CommunityCommentComposerTarget) -> Void
    let onLikeComment: (CommunityComment) -> Void
    let onDeleteComment: (CommunityComment) -> Void
    let onOpenImage: (Int, [CommunityImage]) -> Void
    let onLoadMore: (CommunityComment?) -> Void
    let onRetry: () -> Void

    private var emptyCommentText: String {
        totalCommentCount == 0 ? "还没有评论" : "评论已根据社区规范隐藏"
    }

    @ViewBuilder
    private func commentItemView(index: Int, comment: CommunityComment) -> some View {
        VStack(spacing: AppDesignSystem.Spacing.none) {
            PaperCommentRow(
                comment: comment,
                likingCommentIDs: likingCommentIDs,
                deletingCommentIDs: deletingCommentIDs,
                onReply: onReply,
                onLikeComment: onLikeComment,
                onDeleteComment: onDeleteComment,
                onOpenImage: onOpenImage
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
            AppCommentSectionHeader(count: totalCommentCount) {
                CommunityCommentSortPicker(
                    order: Binding(get: { selectedOrder }, set: onSelectOrder))
            }

            commentContent
        }
    }
}

private struct PaperCommentRow: View {
    let comment: CommunityComment
    let likingCommentIDs: Set<Int>
    let deletingCommentIDs: Set<Int>
    let onReply: (CommunityCommentComposerTarget) -> Void
    let onLikeComment: (CommunityComment) -> Void
    let onDeleteComment: (CommunityComment) -> Void
    let onOpenImage: (Int, [CommunityImage]) -> Void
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
            .accessibilityIdentifier("ui.paper-comment-row.cancel")
            Button("删除", role: .destructive) {
                pendingDeleteComment = nil
                onDeleteComment(comment)
            }
            .accessibilityIdentifier("ui.paper-comment-row.delete")
        } message: { _ in
            Text("确定删除这条评论吗？删除后无法恢复。")
        }
    }

    @ViewBuilder
    private func commentBubble(_ comment: CommunityComment, isSubComment: Bool) -> some View {
        AppCommentBubble {
            AppAvatarView(
                imageURL: comment.anonymous ? nil : comment.user.avatar.thumbnailURL,
                fallbackImageURL: comment.anonymous ? nil : comment.user.avatar.originalURL,
                size: isSubComment
                    ? AppDesignSystem.Size.Control.compact
                    : AppDesignSystem.Size.Avatar.standard,
                anonymous: comment.anonymous
            )
        } content: {
            AppCommentIdentityHeader(
                nickname: comment.anonymous
                    ? AppUserPresentation.anonymousName : comment.user.nickname,
                isSubComment: isSubComment,
                timeText: AppDateText.timestampText(from: comment.updateTime),
                onOpenProfile: nil
            )

            CommunityCommentBody(comment: comment, onOpenImage: onOpenImage)

            AppCommentActionBar(
                likeCount: comment.likeNum,
                isLiked: comment.like,
                isLiking: likingCommentIDs.contains(comment.id),
                isLikeEnabled: comment.isViewerAuthenticated,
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
        .accessibilityIdentifier("paper.comment-menu.\(comment.id)")
    }
}

#endif

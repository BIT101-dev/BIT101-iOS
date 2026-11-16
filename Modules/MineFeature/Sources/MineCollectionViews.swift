#if os(iOS)
import CommunityUI
import MediaKit
import CommunityCore
import TransportCore
import DesignSystemKit
import SwiftUI

/// 个人信息卡片。
///
/// “我的主页”和“他人主页”共用这张卡片，组件负责纯展示，导航和页面状态由上层传入。
struct MineProfileCard: View {
    let info: MineUserInfo
    let posterCountText: String
    let onOpenFollowers: (() -> Void)?
    let onOpenFollowings: (() -> Void)?
    let onOpenPosters: (() -> Void)?
    let onOpenAvatar: (() -> Void)?
    let onFollow: (() -> Void)?
    let isFollowRequestInFlight: Bool

    init(
        info: MineUserInfo,
        posterCountText: String,
        onOpenFollowers: (() -> Void)? = nil,
        onOpenFollowings: (() -> Void)? = nil,
        onOpenPosters: (() -> Void)? = nil,
        onOpenAvatar: (() -> Void)? = nil,
        onFollow: (() -> Void)? = nil,
        isFollowRequestInFlight: Bool = false
    ) {
        self.info = info
        self.posterCountText = posterCountText
        self.onOpenFollowers = onOpenFollowers
        self.onOpenFollowings = onOpenFollowings
        self.onOpenPosters = onOpenPosters
        self.onOpenAvatar = onOpenAvatar
        self.onFollow = onFollow
        self.isFollowRequestInFlight = isFollowRequestInFlight
    }

    /// 资料卡主体。
    private var followTitle: String {
        guard info.isViewerAuthenticated else { return "获取关注状态" }
        guard info.following else { return "关注" }
        return info.follower ? "互相关注" : "已关注"
    }

    var body: some View {
        VStack(spacing: AppDesignSystem.Spacing.none) {
            if let onOpenAvatar {
                Button(action: onOpenAvatar) {
                    profileAvatar
                }
                .buttonStyle(.plain)
                .accessibilityLabel("查看头像")
            } else {
                profileAvatar
            }

            Spacer().frame(height: AppDesignSystem.Spacing.regular)

            HStack(spacing: AppDesignSystem.Spacing.regular) {
                Text(info.user.nickname)
                    .font(AppDesignSystem.Typography.titleEmphasis)

                CommunityIdentityBadge(info.user.identity)
            }

            Spacer().frame(height: AppDesignSystem.Spacing.tiny)

            Text(info.user.motto.isEmpty ? "空简介" : info.user.motto)
                .font(AppDesignSystem.Typography.body)

            Spacer().frame(height: AppDesignSystem.Spacing.regular)

            HStack(spacing: AppDesignSystem.Spacing.section) {
                MineStatButton(
                    number: "\(info.followerNum)", title: "粉丝", action: onOpenFollowers)
                MineStatButton(
                    number: "\(info.followingNum)", title: "关注", action: onOpenFollowings)
                MineStatButton(number: posterCountText, title: "帖子", action: onOpenPosters)
            }

            if let onFollow, !info.own {
                Button(action: onFollow) {
                    Text(followTitle)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isFollowRequestInFlight)
                .accessibilityLabel(
                    info.isViewerAuthenticated ? (info.following ? "取消关注" : "关注") : "获取关注状态"
                )
                .padding(.top, AppDesignSystem.Spacing.regular)
                .accessibilityIdentifier("ui.mine-profile-card.follow")
            }
        }
        .padding(.top, AppDesignSystem.Spacing.regular)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private var profileAvatar: some View {
        AppAvatarView(
            imageURL: info.user.avatar.thumbnailURL,
            fallbackImageURL: info.user.avatar.originalURL,
            size: AppDesignSystem.Size.Avatar.profile,
            tint: AppDesignSystem.Palette.Accent.primary
        )
        .contentShape(Circle())
    }

}

/// 粉丝 / 关注 列表页。
///
/// 页面展示一类用户数组，刷新和分页操作由上层 ViewModel 传入。
struct MineUserListView: View {
    @Environment(MineDependencies.self) private var dependencies
    let title: String
    let state: MinePagedState<CommunityUser>
    let onRefresh: () async -> Void
    let onLoadMore: (CommunityUser?) async -> Void
    let onOpenUser: (CommunityUser) -> Void
    @State private var isRefreshRequested = false
    @State private var pendingOperations = CommunityDetailTasks()
    private var users: [CommunityUser] { state.items }
    private var status: MineLoadStatus { state.status }
    private var needsRefresh: Bool { state.needsRefresh }
    private var nextPage: Int { state.nextPage }
    private var isLoadingMore: Bool { state.isLoadingMore }
    private var loadMoreError: String? { state.loadMoreError }

    private func userRow(_ user: CommunityUser) -> some View {
        Button {
            onOpenUser(user)
        } label: {
            HStack(spacing: AppDesignSystem.Spacing.content) {
                AppAvatarView(
                    imageURL: user.avatar.thumbnailURL,
                    fallbackImageURL: user.avatar.originalURL,
                    size: AppDesignSystem.Size.Avatar.standard,
                    tint: AppDesignSystem.Palette.Accent.primary
                )

                VStack(
                    alignment: .leading, spacing: AppDesignSystem.Spacing.tiny
                ) {
                    HStack(spacing: AppDesignSystem.Spacing.tiny) {
                        Text(user.nickname)
                            .font(AppDesignSystem.Typography.title)

                        CommunityIdentityBadge(user.identity)
                    }

                    Text("UID：\(user.id)")
                        .font(AppDesignSystem.Typography.caption)
                        .foregroundStyle(AppDesignSystem.Foreground.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(user.nickname.isEmpty ? "未命名用户" : user.nickname)
        .accessibilityValue("UID \(user.id)")
        .accessibilityHint("打开用户主页")
        .task(id: status == .loaded ? nextPage : nil) {
            await onLoadMore(user)
        }
        .appInteractiveListRow()
        .accessibilityIdentifier("ui.mine-user-list-view.user")
    }

    private var userList: some View {
        List {
            ForEach(users) { user in
                userRow(user)
            }

            if let loadMoreError {
                AppFailureState(
                    title: "加载更多失败", systemImage: "arrow.clockwise",
                    message: loadMoreError,
                    onRetry: {
                        pendingOperations.enqueue { await onLoadMore(users.last) }
                    })
            }
            if isLoadingMore {
                AppInlineLoadingState()
            }
        }
        .accessibilityIdentifier("interaction.MineUserListView.list")
        .appGroupedListStyle()
        .refreshable {
            await onRefresh()
        }
    }

    var body: some View {
        Group {
            if isInitialLoading {
                AppLoadingState(title: "正在加载")
            } else if case .failed(let message) = status, users.isEmpty {
                AppFailureState(
                    title: "用户列表加载失败",
                    systemImage: "person.2.slash",
                    message: message,
                    onRetry: {
                        isRefreshRequested = true
                    }
                )
            } else {
                userList
            }
        }
        .task(id: isRefreshRequested) {
            if status == .idle || isRefreshRequested {
                await onRefresh()
                guard !Task.isCancelled else { return }
                isRefreshRequested = false
            }
        }
        .communityReadRecovery(networkPath: dependencies.networkPath) {
            if needsRefresh {
                await onRefresh()
            } else if loadMoreError != nil {
                await onLoadMore(users.last)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { pendingOperations.cancel() }
    }

    private var isInitialLoading: Bool {
        if case .idle = status { return true }
        if case .loading = status { return users.isEmpty }
        return false
    }
}

/// 我的帖子列表页。
///
/// 复用话题卡片与详情实现，统一“我的帖子”和“话题详情”的视觉和交互逻辑。
struct MinePosterListView: View {
    @Environment(MineDependencies.self) private var dependencies
    @Environment(CommunityPosterDestination.self) private var destinations
    let state: MinePagedState<CommunityPoster>
    let onRefresh: () async -> Void
    let onLoadMore: (CommunityPoster?) async -> Void
    @State private var selectedPoster: CommunityPoster?
    @State private var imageViewer: ImagePreviewRequest?
    @State private var deletingPoster: CommunityPoster?
    @State private var alert: AppAlert?
    @State private var deletedPosterIDs: Set<Int> = []
    @State private var deletingPosterIDs: Set<Int> = []
    @State private var isRefreshRequested = false
    @State private var pendingOperations = CommunityDetailTasks()
    private var posters: [CommunityPoster] { state.items }
    private var status: MineLoadStatus { state.status }
    private var needsRefresh: Bool { state.needsRefresh }
    private var nextPage: Int { state.nextPage }
    private var isLoadingMore: Bool { state.isLoadingMore }
    private var loadMoreError: String? { state.loadMoreError }

    /// 当前真正可展示的帖子列表。
    ///
    /// 过滤服务端刷新前已删除的帖子，保持删除后的列表状态。
    private var visiblePosters: [CommunityPoster] {
        posters.filter { !deletedPosterIDs.contains($0.id) }
    }

    private func posterRow(index: Int, poster: CommunityPoster) -> some View {
        AppFeedRow(isLast: index == visiblePosters.count - 1) {
            CommunityPosterCard(
                poster: poster,
                onOpenPoster: { selectedPoster = poster },
                onOpenImage: { index, images in
                    imageViewer = ImagePreviewRequest(
                        remoteImages: images.map(\.previewImage),
                        initialIndex: index)
                },
                onDelete: { deletingPoster = poster },
                onReport: nil
            )
            .task(id: status == .loaded ? nextPage : nil) {
                await onLoadMore(poster)
            }
        }
    }

    private var posterList: some View {
        Group {
            LazyVStack(spacing: AppDesignSystem.Spacing.none) {
                ForEach(Array(visiblePosters.enumerated()), id: \.element.id) {
                    index, poster in
                    posterRow(index: index, poster: poster)
                }

                posterPageFailure
                if isLoadingMore {
                    AppInlineLoadingState()
                }
            }
        }
    }

    @ViewBuilder
    private var posterPageFailure: some View {
        if let loadMoreError {
            AppFailureState(
                title: "加载更多失败", systemImage: "arrow.clockwise",
                message: loadMoreError,
                onRetry: {
                    pendingOperations.enqueue {
                        await onLoadMore(visiblePosters.last)
                    }
                })
        }
    }

    var body: some View {
        ScrollView {
            if isInitialLoading {
                AppScrollStateContainer { AppLoadingState(title: "正在加载帖子") }
            } else if case .failed(let message) = status, visiblePosters.isEmpty {
                AppScrollStateContainer {
                    AppFailureState(
                        title: "帖子加载失败",
                        systemImage: "text.bubble",
                        message: message,
                        onRetry: {
                            isRefreshRequested = true
                        }
                    )
                }
            } else if visiblePosters.isEmpty {
                AppScrollStateContainer {
                    AppEmptyState(title: "暂无可显示的帖子", systemImage: "text.bubble")
                }
            } else {
                posterList
            }
        }
        .accessibilityIdentifier("interaction.MinePosterListView.scroll")
        .refreshable {
            await onRefresh()
        }
        .communityReadRecovery(
            networkPath: dependencies.networkPath,
            isEnabled: selectedPoster == nil && deletingPoster == nil
        ) {
            if needsRefresh {
                await onRefresh()
            } else if loadMoreError != nil {
                await onLoadMore(visiblePosters.last)
            }
        }
        .task(id: isRefreshRequested) {
            if status == .idle || isRefreshRequested {
                await onRefresh()
                guard !Task.isCancelled else { return }
                isRefreshRequested = false
            }
        }
        .background(AppDesignSystem.Palette.Background.grouped)
        .navigationTitle("我的帖子")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $selectedPoster) { poster in
            NavigationStack {
                destinations.poster(
                    .init(
                        poster: poster,
                        onUpdated: { isRefreshRequested = true },
                        onDeleted: {
                            deletedPosterIDs.insert(poster.id)
                            isRefreshRequested = true
                        }
                    ))
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.hidden)
        }
        .systemImagePreview(item: $imageViewer)
        .alert(
            "删除帖子",
            isPresented: Binding(
                get: { deletingPoster != nil },
                set: { if !$0 { deletingPoster = nil } }
            ),
            presenting: deletingPoster
        ) { poster in
            Button("取消", role: .cancel) {
                deletingPoster = nil
            }
            .accessibilityIdentifier("ui.mine-poster-list-view.cancel")
            Button("删除", role: .destructive) {
                deletingPoster = nil
                pendingOperations.enqueue {
                    await deletePoster(poster)
                }
            }
            .disabled(deletingPosterIDs.contains(poster.id))
            .accessibilityIdentifier("ui.mine-poster-list-view.delete")
        } message: { poster in
            Text("确定删除“\(poster.title.isEmpty ? "未命名帖子" : poster.title)”吗？删除后无法恢复。")
        }
        .diagnosticAlert(item: $alert)
        .onDisappear { pendingOperations.cancel() }
    }

    private var isInitialLoading: Bool {
        if case .idle = status { return true }
        if case .loading = status {
            return visiblePosters.isEmpty
        }
        return false
    }

    /// 删除帖子后先本地移除，再请求上层刷新列表。
    private func deletePoster(_ poster: CommunityPoster) async {
        guard !deletedPosterIDs.contains(poster.id),
            deletingPosterIDs.insert(poster.id).inserted
        else { return }
        defer { deletingPosterIDs.remove(poster.id) }
        do {
            try await dependencies.deletePoster(poster.id)
            deletedPosterIDs.insert(poster.id)
            if selectedPoster?.id == poster.id {
                selectedPoster = nil
            }
            guard !Task.isCancelled else { return }
            await onRefresh()
        } catch {
            if TaskCancellation.matches(error) { return }
            alert = AppAlert(title: "删除失败", error: error)
        }
    }
}

/// 我的页资料卡上的统计按钮。
///
/// action 存在时渲染按钮，缺少 action 时渲染静态文案。
struct MineStatButton: View {
    let number: String
    let title: String
    let action: (() -> Void)?

    var body: some View {
        Group {
            if let action {
                Button(action: action) {
                    content
                        .frame(
                            minWidth: AppDesignSystem.Size.Control.touchTarget,
                            minHeight: AppDesignSystem.Size.Control.touchTarget
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityValue(number)
                .accessibilityIdentifier("ui.mine-stat-button.destination")
            } else {
                content
                    .accessibilityElement(children: .combine)
            }
        }
    }

    private var content: some View {
        HStack(spacing: AppDesignSystem.Spacing.tiny) {
            Text(number)
                .font(AppDesignSystem.Typography.titleEmphasis)
                .foregroundStyle(AppDesignSystem.Foreground.primary)
            Text(title)
                .font(AppDesignSystem.Typography.subheadlineEmphasis)
                .foregroundStyle(AppDesignSystem.Foreground.secondary)
        }
    }
}

#endif

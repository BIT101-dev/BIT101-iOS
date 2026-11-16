#if os(iOS)
import CommunityUI
import MediaKit
import CommunityCore
import TransportCore
import DesignSystemKit
import SwiftUI

/// “我的”页内部导航。
///
/// 资料子列表和设置入口沿同一浏览层级呈现。
private enum MineRoute: Hashable, Identifiable {
    case followers
    case followings
    case posters
    case settings(CommunitySettingsEntry)

    /// 供导航绑定使用的稳定标识。
    var id: Self { self }
}

/// “我的”页根视图。
///
/// 页面包含资料卡、入口列表和子页面，交互使用 iOS 导航和列表样式。
public struct MineRootView: View {
    private let dependencies: MineDependencies
    private let media: MediaEnvironment
    private let posters: CommunityPosterDestination
    private let settings: CommunitySettingsDestinations
    private let fallbackStudentID: String
    private let onLogout: () -> Void
    private let requestedSettings: Binding<CommunitySettingsEntry?>
    private let identity: [ObjectIdentifier]

    public init(
        dependencies: MineDependencies, media: MediaEnvironment,
        posters: CommunityPosterDestination, settings: CommunitySettingsDestinations,
        fallbackStudentID: String, onLogout: @escaping () -> Void,
        requestedSettings: Binding<CommunitySettingsEntry?> = .constant(nil)
    ) {
        self.dependencies = dependencies
        self.media = media
        self.posters = posters
        self.settings = settings
        self.fallbackStudentID = fallbackStudentID
        self.onLogout = onLogout
        self.requestedSettings = requestedSettings
        identity = [ObjectIdentifier(dependencies), ObjectIdentifier(media)]
    }

    public var body: some View {
        MineRootViewScene(
            dependencies: dependencies, media: media, posters: posters, settings: settings,
            fallbackStudentID: fallbackStudentID, onLogout: onLogout,
            requestedSettings: requestedSettings
        ).id(identity)
    }
}

private struct MineRootViewScene: View {
    private let dependencies: MineDependencies
    private let destinations: CommunitySettingsDestinations
    private let posters: CommunityPosterDestination
    private let media: MediaEnvironment
    /// 设置页使用的备用学号。
    let fallbackStudentID: String
    let onLogout: () -> Void

    /// “我的”主页状态机。
    @State private var ownedViewModel: AppViewModelOwner<MineViewModel>
    private var viewModel: MineViewModel { ownedViewModel.model }

    init(
        dependencies: MineDependencies, media: MediaEnvironment,
        posters: CommunityPosterDestination, settings: CommunitySettingsDestinations,
        fallbackStudentID: String, onLogout: @escaping () -> Void,
        requestedSettings: Binding<CommunitySettingsEntry?>
    ) {
        self.dependencies = dependencies
        self.media = media
        self.posters = posters
        self.destinations = settings
        _ownedViewModel = State(
            initialValue: AppViewModelOwner(dependencies.sharedOverviewViewModel()))
        self.fallbackStudentID = fallbackStudentID
        self.onLogout = onLogout
        _requestedSettings = requestedSettings
    }
    /// 资料与设置的一级选择。
    @State private var route: MineRoute?
    @State private var selectedUserID: Int?
    @Binding private var requestedSettings: CommunitySettingsEntry?
    private var settingsRoute: CommunitySettingsEntry? {
        if case .settings(let entry)? = route { return entry }
        return nil
    }
    /// 建议入口通过独立 sheet 呈现，设置入口使用设置导航路由。
    @State private var isShowingSuggestion = false
    @State private var profileRefreshID = 0

    /// “我的”主页主体。
    ///
    /// 主页面展示资料卡和设置入口，列表内容进入子页面，保持主页层级清晰。
    var body: some View {
        content.environment(dependencies).environment(media).environment(posters)
    }

    private var content: some View {
        AppBrowserLayout(selection: $route, title: "选择一个入口", symbol: "person.crop.circle") {
            List {
                Section { profileSection }.appGroupedSectionStyle()
                Section { settingsSection }.appGroupedSectionStyle()
            }
            .accessibilityIdentifier("interaction.MineRootViewScene.list")
            .appGroupedListStyle()
            .refreshable {
                await viewModel.refreshAll()
            }
        } detail: { destination in
            Group {
                switch destination {
                case .followers:
                    MineUserListView(
                        title: "我的粉丝",
                        state: viewModel.followerState,
                        onRefresh: { await viewModel.refreshFollowers() },
                        onLoadMore: { user in
                            await viewModel.loadMoreFollowersIfNeeded(currentUser: user)
                        },
                        onOpenUser: { selectedUserID = $0.id }
                    )
                case .followings:
                    MineUserListView(
                        title: "我的关注",
                        state: viewModel.followingState,
                        onRefresh: { await viewModel.refreshFollowings() },
                        onLoadMore: { user in
                            await viewModel.loadMoreFollowings(currentUser: user)
                        },
                        onOpenUser: { selectedUserID = $0.id }
                    )
                case .posters:
                    MinePosterListView(
                        state: viewModel.posterState,
                        onRefresh: { await viewModel.refreshPosters() },
                        onLoadMore: { poster in
                            await viewModel.loadMorePostersIfNeeded(currentPoster: poster)
                        }
                    )
                case .settings(let entry):
                    destinations.settings(
                        CommunitySettingsRequest(
                            entry: entry, studentID: fallbackStudentID, onLogout: onLogout))
                }
            }
            .navigationDestination(item: $selectedUserID) { userID in
                UserProfileRootView(
                    dependencies: dependencies, media: media, posters: posters, userID: userID)
            }
            .environment(dependencies)
            .environment(media)
            .environment(posters)
        }
        .task(id: requestedSettings?.id) {
            guard let requestedSettings else { return }
            route = .settings(requestedSettings)
            self.requestedSettings = nil
        }
        .onChange(of: route) { _, _ in selectedUserID = nil }
        .sheet(isPresented: $isShowingSuggestion) {
            NavigationStack {
                destinations.suggestion()
            }
        }
        .task(id: settingsRoute == nil ? profileRefreshID : nil) {
            guard settingsRoute == nil else { return }
            await viewModel.enqueueOverviewRefresh().value
        }
        .communityReadRecovery(
            networkPath: dependencies.networkPath,
            isEnabled: route == nil && settingsRoute == nil && !isShowingSuggestion
                && selectedUserID == nil
        ) {
            if viewModel.profileNeedsRefresh { await viewModel.refreshProfile() }
            if viewModel.posterState.needsRefresh { await viewModel.refreshPosters() }
        }
        .diagnosticAlert(item: Bindable(viewModel).alert)
    }

    /// 资料卡区域，根据加载状态展示骨架、错误页或真实内容。
    @ViewBuilder
    private var profileSection: some View {
        switch viewModel.profileStatus {
        case .idle, .loading:
            AppInlineLoadingState("正在加载个人信息")
        case .failed(let message):
            AppFailureState(
                title: "个人信息加载失败",
                systemImage: "person.crop.circle.badge.exclamationmark",
                message: message,
                onRetry: {
                    profileRefreshID &+= 1
                }
            )
            .frame(maxWidth: .infinity)
        case .loaded:
            if let info = viewModel.userInfo {
                MineProfileCard(
                    info: info,
                    posterCountText: viewModel.posterCountText,
                    onOpenFollowers: { route = .followers },
                    onOpenFollowings: { route = .followings },
                    onOpenPosters: { route = .posters }
                )
            }
        }
    }

    /// 设置入口列表。
    ///
    /// 设置入口进入 `SettingsRootView`，建议入口使用独立 sheet 呈现。
    private var settingsSection: some View {
        ForEach(destinations.settingsEntries) { route in
            AppBrowserListRow(
                isSelected: self.route == .settings(route),
                action: {
                    if route.id == "suggestion" {
                        isShowingSuggestion = true
                    } else {
                        self.route = .settings(route)
                    }
                }
            ) {
                Text(route.title)
            }
            .accessibilityIdentifier("settings.route.\(route.id)")
        }
    }
}

/// 他人主页。
///
/// 复用“我的”页的资料卡和话题卡片样式，统一用户主页的视觉表现。
public struct UserProfileRootView: View {
    private let scene: UserProfileRootViewScene
    private let identity: [ObjectIdentifier]
    private let resourceID: Int

    public init(
        dependencies: MineDependencies, media: MediaEnvironment,
        posters: CommunityPosterDestination, userID: Int
    ) {
        scene = UserProfileRootViewScene(
            dependencies: dependencies, media: media, posters: posters, userID: userID)
        identity = [ObjectIdentifier(dependencies), ObjectIdentifier(media)]
        resourceID = userID
    }

    public var body: some View {
        scene.id(identity)
            .id(resourceID)
            .appReadableContent()
    }
}

private struct UserProfileRootViewScene: View {
    private let dependencies: MineDependencies
    private let destinations: CommunityPosterDestination
    private let media: MediaEnvironment
    let userID: Int

    /// 指定用户主页状态机。
    @State private var viewModel: UserProfileViewModel
    @State private var selectedPoster: CommunityPoster?
    @State private var imageViewer: ImagePreviewRequest?
    @State private var isProfileRetryRequested = false
    @State private var isPosterRetryRequested = false
    @State private var pendingOperations = CommunityDetailTasks()

    init(
        dependencies: MineDependencies, media: MediaEnvironment,
        posters: CommunityPosterDestination, userID: Int
    ) {
        self.dependencies = dependencies
        self.media = media
        self.destinations = posters
        self.userID = userID
        _viewModel = State(
            initialValue: UserProfileViewModel(userID: userID, service: dependencies.profile))
    }

    private func posterRow(index: Int, poster: CommunityPoster, count: Int) -> some View {
        AppFeedRow(isLast: index == count - 1) {
            CommunityPosterCard(
                poster: poster,
                onOpenPoster: { selectedPoster = poster },
                onOpenImage: { index, images in
                    imageViewer = ImagePreviewRequest(
                        remoteImages: images.map(\.previewImage),
                        initialIndex: index)
                },
                onDelete: nil,
                onReport: nil
            )
            .task(
                id: viewModel.posterState.status == .loaded
                    ? viewModel.posterState.nextPage : nil
            ) {
                await viewModel.loadMorePostersIfNeeded(currentPoster: poster)
            }
        }
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
        .appGroupedSectionStyle()
    }

    @ViewBuilder
    private var posterPageFailure: some View {
        if let message = viewModel.posterState.loadMoreError {
            AppFailureState(
                title: "加载更多失败", systemImage: "arrow.clockwise", message: message,
                onRetry: {
                    pendingOperations.enqueue {
                        await viewModel.loadMorePostersIfNeeded(
                            currentPoster: viewModel.posterState.items.last)
                    }
                })
        }
    }

    var body: some View {
        content.environment(dependencies).environment(media).environment(destinations)
    }

    private var content: some View {
        List {
            Section {
                profileSection
            }

            Section {
                posterSection
            }
        }
        .accessibilityIdentifier("interaction.UserProfileRootViewScene.list")
        .appGroupedListStyle()
        .refreshable {
            await viewModel.refreshAll()
        }
        .communityReadRecovery(networkPath: dependencies.networkPath) {
            if viewModel.profileNeedsRefresh { await viewModel.refreshProfile() }
            if viewModel.posterState.needsRefresh {
                await viewModel.refreshPosters()
            } else if viewModel.posterState.loadMoreError != nil {
                await viewModel.loadMorePostersIfNeeded(
                    currentPoster: viewModel.posterState.items.last)
            }
        }
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: isProfileRetryRequested) {
            if isProfileRetryRequested {
                await viewModel.refreshProfile()
                guard !Task.isCancelled else { return }
                isProfileRetryRequested = false
            } else {
                await viewModel.bootstrapIfNeeded()
            }
        }
        .task(id: isPosterRetryRequested) {
            guard isPosterRetryRequested else { return }
            await viewModel.refreshPosters()
            guard !Task.isCancelled else { return }
            isPosterRetryRequested = false
        }
        .sheet(item: $selectedPoster) { poster in
            NavigationStack {
                destinations.poster(
                    .init(
                        poster: poster,
                        onUpdated: { isPosterRetryRequested = true },
                        onDeleted: { isPosterRetryRequested = true }))
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.hidden)
        }
        .systemImagePreview(item: $imageViewer)
        .diagnosticAlert(item: $viewModel.alert)
        .onDisappear { pendingOperations.cancel() }
    }

    @ViewBuilder
    private var profileSection: some View {
        switch viewModel.profileStatus {
        case .idle, .loading:
            AppInlineLoadingState("正在加载主页")
        case .failed(let message):
            AppFailureState(
                title: "主页加载失败",
                systemImage: "person.crop.circle.badge.exclamationmark",
                message: message,
                onRetry: {
                    isProfileRetryRequested = true
                }
            )
            .frame(maxWidth: .infinity)
        case .loaded:
            if let info = viewModel.userInfo {
                MineProfileCard(
                    info: info,
                    posterCountText: viewModel.posterCountText,
                    onOpenAvatar: {
                        imageViewer = ImagePreviewRequest(
                            remoteImages: [info.user.avatar.previewImage], initialIndex: 0)
                    },
                    onFollow: {
                        pendingOperations.enqueue { await viewModel.followUser() }
                    },
                    isFollowRequestInFlight: viewModel.isFollowingUser
                )
            }
        }
    }

    @ViewBuilder
    private var posterSection: some View {
        let visiblePosters = viewModel.posterState.items

        if isInitialPosterLoading {
            AppInlineLoadingState("正在加载帖子")
        } else if case .failed(let message) = viewModel.posterState.status,
            visiblePosters.isEmpty
        {
            AppFailureState(
                title: "帖子加载失败",
                systemImage: "text.bubble",
                message: message,
                onRetry: {
                    isPosterRetryRequested = true
                }
            )
        } else {
            if visiblePosters.isEmpty {
                AppEmptyState(title: "暂无帖子", systemImage: "text.bubble")
            } else {
                ForEach(Array(visiblePosters.enumerated()), id: \.element.id) { index, poster in
                    posterRow(index: index, poster: poster, count: visiblePosters.count)
                }

                posterPageFailure
                if viewModel.posterState.isLoadingMore {
                    AppInlineLoadingState()
                        .listRowSeparator(.hidden)
                        .appGroupedSectionStyle()
                }
            }
        }
    }

    private var isInitialPosterLoading: Bool {
        guard viewModel.posterState.items.isEmpty else { return false }
        switch viewModel.posterState.status {
        case .idle, .loading:
            return true
        default:
            return false
        }
    }

    private var navigationTitle: String {
        let nickname =
            viewModel.userInfo?.user.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? ""
        return nickname.isEmpty ? "主页" : nickname
    }
}

#endif

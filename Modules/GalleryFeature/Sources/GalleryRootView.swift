#if os(iOS)
import MediaKit
import CommunityUI
import TransportCore
import CommunityCore
import DesignSystemKit
import SwiftUI
import Combine
import WebKit
import OSLog

/// “话廊”的一级内容分区。
///
/// 窄窗口通过模块切换栏选择“话题 / 文章”，宽幅窗口沿原生主导航进入。
public nonisolated enum GallerySurface: String, CaseIterable, Identifiable, Hashable, Sendable {
    case gallery
    case paper

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .gallery:
            return "话题"
        case .paper:
            return "文章"
        }
    }
}

public struct GallerySurfacePicker: View {
    @Binding private var selection: GallerySurface
    public init(selection: Binding<GallerySurface>) { _selection = selection }
    public var body: some View {
        AppTopSegmentedPicker(title: "话廊内容", selection: $selection) {
            ForEach(GallerySurface.allCases) { surface in Text(surface.title).tag(surface) }
        }
    }
}

// MARK: - Gallery Root

/// 话廊页根视图。
///
/// 顶部负责 feed 切换，下方负责承载当前选中的帖子流，并支持左右轻扫切换分区。
public struct GalleryRootView: View {
    private let dependencies: GalleryDependencies
    private let media: MediaEnvironment
    private let profiles: CommunityProfileDestination
    private let papers: CommunityPaperDestination
    private let courses: CommunityCourseDestination
    private let requestedPaperID: Binding<Int?>
    private let requestedPosterID: Binding<Int?>
    private let selection: Binding<GallerySurface>?
    private let includesPaperSurface: Bool
    private let identity: [ObjectIdentifier]

    public init(
        dependencies: GalleryDependencies,
        media: MediaEnvironment,
        profiles: CommunityProfileDestination,
        papers: CommunityPaperDestination,
        courses: CommunityCourseDestination,
        requestedPaperID: Binding<Int?> = .constant(nil),
        requestedPosterID: Binding<Int?> = .constant(nil),
        selection: Binding<GallerySurface>? = nil,
        includesPaperSurface: Bool = true
    ) {
        self.dependencies = dependencies
        self.media = media
        self.profiles = profiles
        self.papers = papers
        self.courses = courses
        self.requestedPaperID = requestedPaperID
        self.requestedPosterID = requestedPosterID
        self.selection = selection
        self.includesPaperSurface = includesPaperSurface
        identity = [ObjectIdentifier(dependencies), ObjectIdentifier(media)]
    }

    public var body: some View {
        GalleryRootViewScene(
            dependencies: dependencies, media: media, profiles: profiles, papers: papers,
            courses: courses, requestedPaperID: requestedPaperID,
            requestedPosterID: requestedPosterID, selection: selection,
            includesPaperSurface: includesPaperSurface
        ).id(identity)
    }
}

private struct GalleryRootViewScene: View {
    let includesPaperSurface: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let dependencies: GalleryDependencies
    private let destinations: CommunityPaperDestination
    private let courses: CommunityCourseDestination
    private let profiles: CommunityProfileDestination
    private let media: MediaEnvironment
    @Environment(\.scenePhase) private var scenePhase
    /// 主 feed 视图模型，负责帖子流、搜索和详情入口状态。
    @State private var ownedViewModel: AppViewModelOwner<GalleryViewModel>
    private var viewModel: GalleryViewModel { ownedViewModel.model }
    /// 消息中心独立维护视图模型和加载状态。
    @State private var ownedMessageViewModel: AppViewModelOwner<GalleryMessageViewModel>
    private var messageViewModel: GalleryMessageViewModel { ownedMessageViewModel.model }
    /// 监听网络从断开恢复为可用，帮助失败态自动重试。
    private var networkObserver: NetworkPathState { dependencies.networkPath }
    private var appSettings: CommunityPreferences
    private enum BrowserSelection: Hashable {
        case poster(CommunityPoster)
        case posterID(Int)
        case course(Int)
    }
    @State private var selectedContent: BrowserSelection?
    @State private var feedScrollPositions: [GalleryFeedKind: Int] = [:]
    @State private var feedImageViewer: ImagePreviewRequest?
    @State private var deletedFeedPosterIDs: Set<Int> = []
    @State private var isShowingComposer = false
    @State private var isShowingMessages = false
    @State private var isShowingSubscriptions = false
    @State private var unreadRefreshGeneration = 0
    @Binding private var requestedPaperID: Int?
    @Binding private var requestedPosterID: Int?
    @Environment(\.appExpandedNavigation) private var expandedNavigation
    @State private var localSurface: GallerySurface = .gallery
    @Binding private var externalSurface: GallerySurface
    private let hasExternalSelection: Bool
    private var selectedSurface: GallerySurface {
        get { hasExternalSelection ? externalSurface : localSurface }
        nonmutating set {
            if hasExternalSelection {
                externalSurface = newValue
            } else {
                localSurface = newValue
            }
        }
    }
    private var surfaceSelection: Binding<GallerySurface> {
        Binding(get: { selectedSurface }, set: { selectedSurface = $0 })
    }

    init(
        dependencies: GalleryDependencies,
        media: MediaEnvironment,
        profiles: CommunityProfileDestination,
        papers: CommunityPaperDestination,
        courses: CommunityCourseDestination,
        requestedPaperID: Binding<Int?> = .constant(nil),
        requestedPosterID: Binding<Int?> = .constant(nil),
        selection: Binding<GallerySurface>? = nil,
        includesPaperSurface: Bool = true
    ) {
        _requestedPaperID = requestedPaperID
        _requestedPosterID = requestedPosterID
        self.dependencies = dependencies
        self.includesPaperSurface = includesPaperSurface
        _externalSurface = selection ?? .constant(.gallery)
        hasExternalSelection = selection != nil
        self.media = media
        self.profiles = profiles
        self.destinations = papers
        self.courses = courses
        _ownedViewModel = State(
            initialValue: AppViewModelOwner(dependencies.sharedFeedViewModel()))
        _ownedMessageViewModel = State(
            initialValue: AppViewModelOwner(dependencies.sharedMessageViewModel()))
        self.appSettings = dependencies.preferences
    }

    var body: some View {
        content
            .environment(dependencies).environment(media).environment(profiles)
            .appBrowserHeader(
                isPresented: !expandedNavigation && !appSettings.galleryUseWebView
            ) {
                GallerySurfacePicker(selection: surfaceSelection)
            }
    }

    private var content: some View {
        Group {
            if includesPaperSurface {
                AppPairedPages(showsFirst: selectedSurface == .gallery, pairsInLandscape: false) {
                    topicSurface
                } second: {
                    paperSurface
                }
                .accessibilityIdentifier("gallery.surfaces")
            } else {
                topicSurface
            }
        }
        .task(id: requestedPaperID) {
            guard requestedPaperID != nil else { return }
            selectedSurface = .paper
        }
        .task(id: requestedPosterID) {
            openRequestedPoster()
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: UIApplication.didReceiveMemoryWarningNotification)
        ) { _ in
            viewModel.releaseInactiveFeeds()
        }
        .onChange(of: appSettings.snapshot) { previous, settings in
            if previous.galleryUseWebView != settings.galleryUseWebView {
                selectedContent = nil
                selectedSurface = .gallery
            }
            guard
                previous.galleryHideBotPosterInSearch != settings.galleryHideBotPosterInSearch
                    || previous.galleryHiddenUserIDs != settings.galleryHiddenUserIDs
                    || previous.galleryHideAnonymousContent
                        != settings.galleryHideAnonymousContent
            else { return }
            if settings.galleryHideBotPosterInSearch && viewModel.selectedFeed == .bot {
                viewModel.selectedFeed = .recommend
            }
            viewModel.contentPreferencesChanged()
        }
    }

    @ViewBuilder
    private var paperSurface: some View {
        if appSettings.galleryUseWebView {
            GalleryWebContentView(
                dependencies: dependencies, surface: .paper,
                requestedPaperID: $requestedPaperID)
        } else {
            destinations.papers($requestedPaperID, { selectedSurface = .gallery })
        }
    }

    @ViewBuilder
    private var topicSurface: some View {
        if appSettings.galleryUseWebView && selectedContent == nil {
            GalleryWebContentView(dependencies: dependencies, surface: .gallery)
        } else {
            galleryContent
        }
    }

    private func openRequestedPoster() {
        guard let posterID = requestedPosterID else { return }
        selectedSurface = .gallery
        selectedContent = .posterID(posterID)
        requestedPosterID = nil
    }

    private var galleryContent: some View {
        AppBrowserLayout(
            selection: $selectedContent, title: "选择一个话题", symbol: "bubble.left.and.bubble.right"
        ) {
            galleryListContent
        } detail: { selection in
            switch selection {
            case .poster(let poster):
                GalleryPosterDetailView(
                    dependencies: dependencies, media: media, profiles: profiles,
                    poster: poster,
                    onUpdated: { viewModel.enqueueRefresh(for: viewModel.selectedFeed) },
                    onDeleted: {
                        deletedFeedPosterIDs.insert(poster.id)
                        selectedContent = nil
                        viewModel.enqueueRefresh(for: viewModel.selectedFeed)
                    })
            case .posterID(let id):
                GalleryPosterDestination(
                    id: id, dependencies: dependencies, media: media, profiles: profiles,
                    onUpdated: { viewModel.enqueueRefresh(for: viewModel.selectedFeed) },
                    onDeleted: {
                        selectedContent = nil
                        deletedFeedPosterIDs.insert(id)
                    }
                )
                .id(id)
            case .course(let id): courses.course(id)
            }
        }
        .task {
            await viewModel.bootstrapIfNeeded()
        }
        .task(id: unreadRefreshGeneration) {
            await messageViewModel.refreshUnreadCounts()
        }
        .onChange(of: viewModel.selectedFeed) { _, newFeed in
            if viewModel.state(for: newFeed).status == .idle {
                viewModel.enqueueRefresh(for: newFeed)
            }
        }
        .onChange(of: networkObserver.snapshot.status) { _, newValue in
            guard newValue == .connected else { return }
            unreadRefreshGeneration &+= 1
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active else { return }
            guard networkObserver.isReachable else { return }
            unreadRefreshGeneration &+= 1
        }
        .communityReadRecovery(
            networkPath: networkObserver,
            isEnabled: selectedSurface == .gallery && !viewModel.isShowingSearch
                && !isShowingComposer
                && !isShowingMessages && !isShowingSubscriptions && selectedContent == nil
        ) {
            let state = viewModel.state(for: viewModel.selectedFeed)
            if state.needsRefresh {
                await viewModel.refresh(feed: viewModel.selectedFeed)
            } else if state.paginationError != nil {
                await viewModel.loadMoreIfNeeded(
                    for: viewModel.selectedFeed, currentPoster: state.posters.last)
            }
        }
        .sheet(isPresented: Bindable(viewModel).isShowingSearch) {
            NavigationStack {
                GallerySearchView(viewModel: viewModel)
            }
        }
        .sheet(isPresented: $isShowingMessages) {
            NavigationStack {
                GalleryMessagesView(
                    papers: destinations, courses: courses, viewModel: messageViewModel)
            }
            .presentationDragIndicator(.hidden)
        }
        .sheet(isPresented: $isShowingSubscriptions) {
            NavigationStack {
                GallerySubscriptionsView(service: dependencies.subscriptions) { kind, id in
                    if kind == "paper" {
                        isShowingSubscriptions = false
                        selectedSurface = .paper
                        requestedPaperID = id
                    } else if kind == "course" {
                        isShowingSubscriptions = false
                        selectedContent = .course(id)
                    }
                }
            }
        }
        .sheet(isPresented: $isShowingComposer) {
            GalleryComposerView {
                viewModel.enqueueComposerRefresh()
            }
        }
        .diagnosticAlert(item: Bindable(viewModel).alert)
    }

    private var selectedPosterID: Int? {
        switch selectedContent {
        case .poster(let poster): poster.id
        case .posterID(let id): id
        default: nil
        }
    }

    private var galleryListContent: some View {
        ZStack(alignment: .bottomTrailing) {
            AppDesignSystem.Palette.Background.grouped
                .ignoresSafeArea(edges: .bottom)

            GalleryFeedView(
                feedState: viewModel.state(for: viewModel.selectedFeed),
                feedIdentity: viewModel.selectedFeed.rawValue,
                prefetchTriggerThreshold: viewModel.selectedFeed == .recommend ? 10 : 0,
                onRefresh: {
                    media.retryFailedImages()
                    viewModel.enqueueRefresh(for: viewModel.selectedFeed)
                },
                onPullToRefresh: {
                    media.retryFailedImages()
                    await viewModel.enqueueRefresh(for: viewModel.selectedFeed).value
                },
                onPrefetch: { poster in
                    guard let poster else { return }
                    viewModel.enqueuePrefetch(
                        for: viewModel.selectedFeed, currentPoster: poster)
                },
                onLoadMore: { poster in
                    viewModel.enqueueLoadMore(
                        for: viewModel.selectedFeed, currentPoster: poster)
                },
                onSelectPoster: { selectedContent = .poster($0) },
                excludedPosterIDs: deletedFeedPosterIDs,
                selectedPosterID: selectedPosterID,
                scrollPosition: Binding(
                    get: { feedScrollPositions[viewModel.selectedFeed] },
                    set: {
                        if let value = $0 {
                            feedScrollPositions[viewModel.selectedFeed] = value
                        }
                    }),
                onPreview: { feedImageViewer = $0 }
            )
            .appPageSwitch(onStep: switchFeed)
            .appAccessibilitySurface()
            .accessibilityIdentifier("gallery.feed-surface")

        }
        .systemImagePreview(item: $feedImageViewer)
        .appBrowserActions {
            AppFloatingActionButton(systemImage: "bookmark", accessibilityLabel: "我的收藏") {
                isShowingSubscriptions = true
            }
            AppFloatingActionButton(
                systemImage: "bell.badge",
                badgeText: messageBadgeText,
                accessibilityLabel: "消息"
            ) {
                isShowingMessages = true
            }

            AppFloatingActionButton(
                systemImage: "square.and.pencil", accessibilityLabel: "发布话题"
            ) {
                isShowingComposer = true
            }

            AppFloatingActionButton(systemImage: "magnifyingglass", accessibilityLabel: "搜索话廊") {
                viewModel.isShowingSearch = true
            }
        }
        .safeAreaInset(edge: .top, spacing: AppDesignSystem.Spacing.none) {
            AppTopSegmentedPicker(
                title: "话廊分区",
                selection: Bindable(viewModel).selectedFeed,
                variant: .stacked
            ) {
                ForEach(visibleFeeds) { feed in
                    Text(feed.title).tag(feed)
                }
            }
        }

    }

    /// 右下角消息按钮上的红点文案。
    ///
    /// 入口数量超过 99 时显示 `99+`。
    private var messageBadgeText: String? {
        let count = messageViewModel.totalUnreadCount
        guard count > 0 else { return nil }
        return count > 99 ? "99+" : String(count)
    }

    private var visibleFeeds: [GalleryFeedKind] {
        GalleryFeedKind.allCases.filter {
            !appSettings.snapshot.galleryHideBotPosterInSearch || $0 != .bot
        }
    }

    /// 把当前 feed 切换到相邻分区。
    private func switchFeed(step: Int) -> Bool {
        let allFeeds = visibleFeeds
        guard let currentIndex = allFeeds.firstIndex(of: viewModel.selectedFeed) else {
            return false
        }
        let nextIndex = currentIndex + step
        if nextIndex == allFeeds.count {
            withAnimation(AppDesignSystem.Motion.transition(reduceMotion: reduceMotion)) {
                selectedSurface = .paper
            }
            return true
        }
        guard allFeeds.indices.contains(nextIndex) else { return false }

        withAnimation(AppDesignSystem.Motion.transition(reduceMotion: reduceMotion)) {
            viewModel.selectedFeed = allFeeds[nextIndex]
        }
        return true
    }

}

private struct GalleryPosterDestination: View {
    let id: Int
    let dependencies: GalleryDependencies
    let media: MediaEnvironment
    let profiles: CommunityProfileDestination
    let onUpdated: () -> Void
    let onDeleted: () -> Void
    @State private var detail: GalleryPosterDetail?
    @State private var loadError: (any Error)?
    @State private var attempt = 0

    var body: some View {
        Group {
            if let detail {
                GalleryPosterDetailView(
                    dependencies: dependencies, media: media, profiles: profiles,
                    poster: detail.asPoster, initialDetail: detail, onUpdated: onUpdated,
                    onDeleted: onDeleted)
            } else if let loadError {
                AppFailureState(
                    title: "无法打开话题", systemImage: "bubble.left.and.bubble.right",
                    message: loadError.localizedDescription, underlyingError: loadError,
                    onRetry: { attempt &+= 1 })
            } else {
                AppLoadingState(title: "正在加载话题")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("帖子详情")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: attempt) {
            loadError = nil
            do {
                let loaded = try await dependencies.posterDetail.fetchPoster(id: id)
                try Task.checkCancellation()
                detail = loaded
            } catch {
                guard !TaskCancellation.matches(error) else { return }
                loadError = error
            }
        }
        .communityReadRecovery(networkPath: dependencies.networkPath) {
            if loadError != nil { attempt &+= 1 }
        }
    }
}

#endif

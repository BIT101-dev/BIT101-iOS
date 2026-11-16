import ClientCore
import Combine
import CommunityCore
import CommunityPersistence
import CommunityTransport
import CommunityUI
import DesignSystemKit
import Foundation
import ScheduleDomain
import ScoreDomain
import ScoreInfrastructure
import StorageCore
import SwiftUI
import Testing
import TransportCore
import UIKit
import WebKit

@testable import BIT101_iOS
@testable import CourseFeature
@testable import GalleryFeature
@testable import MediaKit
@testable import MineFeature
@testable import PaperFeature
@testable import ScheduleFeature
@testable import ScoreFeature

@MainActor
extension FeatureCompositionTests {
    @Test(.timeLimit(.minutes(1)))
    func galleryRootRoutesExplicitPaperConsumer() async throws {
        var requestedPaperID: Int? = 42
        let galleryTransport = TraceTransport()
        let paperTransport = TraceTransport()
        let surroundingTransport = TraceTransport()
        let selectedMedia = media()
        var routedIDs: [Int] = []
        let paperRoute = CommunityPaperDestination(
            papers: { requestedID, onShowFeed in
                if let id = requestedID.wrappedValue { routedIDs.append(id) }
                return AnyView(
                    PaperRootView(
                        dependencies: paper(paperTransport), media: selectedMedia,
                        requestedPaperID: requestedID, onShowFeed: onShowFeed))
            }, detail: { AnyView(Text("paper \($0)")) })
        let view = GalleryRootView(
            dependencies: gallery(galleryTransport), media: selectedMedia,
            profiles: CommunityProfileDestination { AnyView(Text("profile \($0)")) },
            papers: paperRoute,
            courses: CommunityCourseDestination { AnyView(Text("course \($0)")) },
            requestedPaperID: Binding(get: { requestedPaperID }, set: { requestedPaperID = $0 })
        )
        .environment(gallery(surroundingTransport)).environment(media())
        try await host(view) { try await paperTransport.waitForRequest() }
        #expect(routedIDs.contains(42))
        #expect(surroundingTransport.requests.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func galleryWebPrefTakesEffect() async throws {
        let request = PaperRequest()
        let dependencies = gallery(TraceTransport())
        var paperAppearances = 0
        let papers = CommunityPaperDestination(
            papers: { _, _ in
                AnyView(Text("paper").onAppear { paperAppearances += 1 })
            }, detail: { _ in AnyView(Text("paper")) })
        let view = GalleryRootView(
            dependencies: dependencies, media: media(),
            profiles: CommunityProfileDestination { _ in AnyView(Text("profile")) }, papers: papers,
            courses: CommunityCourseDestination { _ in AnyView(Text("course")) },
            requestedPaperID: Binding(get: { request.id }, set: { request.id = $0 }),
            selection: Binding(get: { request.surface }, set: { request.surface = $0 }))
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame =
            previousWindow.flatMap { $0.bounds.isEmpty ? nil : $0.bounds }
            ?? CGRect(x: 0, y: 0, width: 1024, height: 768)
        let controller = UIHostingController(
            rootView: NavigationStack { view }.environment(\.scenePhase, .active))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
        }
        func webViews(in view: UIView) -> [WKWebView] {
            (view as? WKWebView).map { [$0] } ?? view.subviews.flatMap { webViews(in: $0) }
        }
        func flushWindow() {
            if !window.isKeyWindow { window.makeKeyAndVisible() }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.002))
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            window.layoutIfNeeded()
        }
        var step = "native"
        defer {
            let paths = webViews(in: controller.view).compactMap {
                ($0.navigationDelegate as? GalleryWebCoordinator)?.requestedURL?.path
            }
            #expect(step == "done", "step=\(step), surface=\(request.surface), paths=\(paths)")
        }
        flushWindow()
        try await waitForTestEvent {
            flushWindow()
            return paperAppearances > 0
        }
        request.id = nil
        #expect(webViews(in: controller.view).isEmpty)
        var snapshot = dependencies.preferences.snapshot
        snapshot.galleryUseWebView = true
        dependencies.preferences.apply(snapshot)
        step = "web-gallery"
        try await waitForTestEvent {
            flushWindow()
            return webViews(in: controller.view).contains {
                ($0.navigationDelegate as? GalleryWebCoordinator)?.requestedURL?.path
                    == "/gallery"
            }
        }
        let nativeAppearances = paperAppearances
        request.surface = .paper
        step = "web-paper"
        try await waitForTestEvent {
            flushWindow()
            return Set(
                webViews(in: controller.view).compactMap {
                    ($0.navigationDelegate as? GalleryWebCoordinator)?.requestedURL?.path
                }) == ["/gallery", "/paper"]
        }
        let paperWebView = try #require(
            webViews(in: controller.view).first {
                ($0.navigationDelegate as? GalleryWebCoordinator)?.requestedURL?.path == "/paper"
            })
        request.id = 17
        step = "paper-detail"
        try await waitForTestEvent {
            flushWindow()
            return (paperWebView.navigationDelegate as? GalleryWebCoordinator)?.requestedURL?.path
                == "/paper/17" && request.id == nil
        }
        #expect(paperAppearances == nativeAppearances)
        #expect(webViews(in: controller.view).contains { $0 === paperWebView })
        webViews(in: controller.view).forEach { $0.stopLoading() }
        snapshot.galleryUseWebView = false
        dependencies.preferences.apply(snapshot)
        step = "native-return"
        try await waitForTestEvent {
            flushWindow()
            return webViews(in: controller.view).isEmpty
        }
        step = "done"
    }

    @Test(.timeLimit(.minutes(1)))
    func paperRootLoadsUsingItsConstructorService() async throws {
        let selected = TraceTransport()
        let surrounding = TraceTransport()
        try await host(
            PaperRootView(dependencies: paper(selected), media: media())
                .environment(paper(surrounding)).environment(media())
        ) { try await selected.waitForRequest() }
        #expect(surrounding.requests.isEmpty)
    }

    final class PaperPreviewService: PaperListServicing {
        var resourcePublisherRequests = 0
        var resourceChanges: AnyPublisher<[CommunityResourceMetrics], Never> {
            resourcePublisherRequests += 1
            return Empty().eraseToAnyPublisher()
        }
        let summary = PaperSummary(
            id: 1, title: "页面返回验收", intro: "", likeNum: 0, commentNum: 0, updateTime: "")
        var pages: [Int] = []
        var previewRequests = 0
        var pending: CheckedContinuation<PaperPreviewMetadata, Never>?
        func fetchPapers(search: String?, order: PaperSortOrder, page: Int) async throws
            -> [PaperSummary]
        {
            pages.append(page)
            return page == 0 ? [summary] : []
        }
        func fetchPaper(id: Int) async throws -> PaperDetail { throw URLError(.unsupportedURL) }
        func fetchPreviewMetadata(id: Int) async throws -> PaperPreviewMetadata {
            previewRequests += 1
            if previewRequests == 1 { return await withCheckedContinuation { pending = $0 } }
            return PaperPreviewMetadata(authorName: "返回后的作者", avatarURL: nil, isAnonymous: false)
        }
    }

    @Observable final class PaperRequest {
        var id: Int? = 42
        var surface = GallerySurface.gallery
    }

    @Observable final class TabRoute {
        var selection = 0
        @ObservationIgnored var otherAppeared = false
        @ObservationIgnored var paperDisappeared = false
        @ObservationIgnored var visibleSelection: Int?
    }

    struct PaperTabs: View {
        @Bindable var route: TabRoute
        let dependencies: PaperDependencies
        let media: MediaEnvironment
        var body: some View {
            TabView(selection: $route.selection) {
                PaperRootView(dependencies: dependencies, media: media)
                    .onAppear { route.visibleSelection = 0 }
                    .onDisappear { route.paperDisappeared = true }
                    .tabItem { Text("文章") }.tag(0)
                Text("其他页面").onAppear {
                    route.otherAppeared = true
                    route.visibleSelection = 1
                }
                .tabItem { Text("其他") }.tag(1)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func paperTabReturnRetriesCancelledList() async throws {
        let service = PaperPreviewService()
        defer {
            service.pending?.resume(
                returning: PaperPreviewMetadata(
                    authorName: "迟到的作者", avatarURL: nil, isAnonymous: false))
            service.pending = nil
        }
        let routes = TabRoute()
        let paperSession = session(TraceTransport())
        let details = PaperService(session: paperSession)
        let dependencies = PaperDependencies(
            list: service, detail: details, composer: details,
            drafts: ComposerDraftStore(
                files: PreferenceMemoryFiles(),
                applicationSupport: URL(fileURLWithPath: "/paper-draft"),
                session: { AppStorageSession(accountIdentifier: "composition") },
                prepareImageData: { $0 }),
            networkPath: NetworkPathState(snapshot: NetworkPathSnapshot(status: .connected)),
            currentIdentity: { paperSession.currentCredentials.identity })
        var phase = "首屏"
        do {
            try await host(
                PaperTabs(route: routes, dependencies: dependencies, media: media()),
                navigation: false
            ) {
                try await waitForTestEvent { service.pending != nil && service.pages.count >= 2 }
                phase = "切出文章"
                routes.selection = 1
                try await waitForTestEvent { routes.otherAppeared && routes.paperDisappeared }
                phase = "返回文章"
                routes.selection = 0
                try await waitForTestEvent { service.previewRequests >= 2 }
                service.pending?.resume(
                    returning: PaperPreviewMetadata(
                        authorName: "迟到的作者", avatarURL: nil, isAnonymous: false))
                service.pending = nil
            }
        } catch {
            Issue.record(
                """
                文章恢复阶段：\(phase)，页面请求：\(service.pages)，作者请求：\(service.previewRequests)，其他页：\
                \(routes.otherAppeared)，文章离开：\(routes.paperDisappeared)。
                """
            )
            throw error
        }
        #expect(service.previewRequests == 2 && service.pages == [0, 1])
    }

    final class GalleryFeed: GalleryFeedServicing {
        var resourcePublisherRequests = 0
        var resourceChanges: AnyPublisher<[CommunityResourceMetrics], Never> {
            resourcePublisherRequests += 1
            return Empty().eraseToAnyPublisher()
        }
        var pages: [Int] = []
        var pending: CheckedContinuation<GalleryPageBatch<CommunityPoster>, Never>?
        var suspend = false
        func fetchFeed(kind: GalleryFeedKind, page: Int?) async throws -> GalleryPageBatch<
            CommunityPoster
        > {
            let page = page ?? 0
            pages.append(page)
            if suspend { return await withCheckedContinuation { pending = $0 } }
            let poster = CommunityPoster(
                anonymous: false, claim: .init(id: 0, text: ""), commentNum: 0,
                createTime: "", editTime: "", id: page + 1, images: [], likeNum: 0, public: true,
                tags: [], text: "", title: "分页验收", updateTime: "",
                user: .placeholder(id: 1, nickname: "作者"))
            return .init(
                items: page < 2 ? [poster] : [], nextSourcePage: page + 1, canLoadMore: page < 2)
        }
        func fetchRecommendPage(sourcePage: Int) async throws -> GalleryPageBatch<CommunityPoster> {
            try await fetchFeed(kind: .recommend, page: sourcePage)
        }
        func fetchBotFeed(startPage: Int) async throws -> GalleryPageBatch<CommunityPoster> {
            try await fetchFeed(kind: .bot, page: startPage)
        }
        func searchPosters(query: GallerySearchQuery, page: Int?) async throws -> GalleryPageBatch<
            CommunityPoster
        > { try await fetchFeed(kind: .newest, page: page) }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func galleryOwnerExitRestoresPaginationRefresh(exhausted: Bool) async throws {
        let service = GalleryFeed()
        let model = GalleryViewModel(service: service)
        await model.refresh(feed: .newest)
        await model.loadMoreIfNeeded(
            for: .newest, currentPoster: model.state(for: .newest).posters.last)
        if exhausted {
            await model.loadMoreIfNeeded(
                for: .newest, currentPoster: model.state(for: .newest).posters.last)
        }
        let previous = model.state(for: .newest)
        service.suspend = true
        let refresh = model.enqueueRefresh(for: .newest)
        defer {
            refresh.cancel()
            service.pending?.resume(
                returning: .init(items: [], nextSourcePage: 1, canLoadMore: false))
            service.pending = nil
        }
        try await waitForTestEvent { service.pending != nil }
        model.cancelPendingOperations()
        #expect(model.state(for: .newest).nextPage == previous.nextPage)
        #expect(model.state(for: .newest).canLoadMore == previous.canLoadMore)
        service.pending?.resume(returning: .init(items: [], nextSourcePage: 1, canLoadMore: false))
        service.pending = nil
        await refresh.value
        service.suspend = false
        await model.loadMoreIfNeeded(for: .newest, currentPoster: previous.posters.last)
        #expect(service.pages == (exhausted ? [0, 1, 2, 0] : [0, 1, 0, 2]))
        #expect(model.state(for: .newest).posters == previous.posters && model.alert == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func authedPaperReadsKeepTheirBusinessRoutes() async throws {
        let transport = TraceTransport()
        transport.response = { request in
            switch request.url?.path {
            case "/user/check": return Data("{}".utf8)
            case "/papers/17":
                return Data(
                    #"""
                    {"id":17,"title":"文章","intro":"","content":"","create_time":"","update_tim\#
                    e":"","update_user":{"id":1,"create_time":"","nickname":"作者","avatar":{"mi\#
                    d":"","url":"","low_url":""},"motto":"","identity":{"id":0,"color":"","tex\#
                    t":"","create_time":"","update_time":"","delete_time":null}},"anonymous":f\#
                    alse,"like_num":0,"comment_num":0,"public_edit":false,"like":false,"own":f\#
                    alse}
                    """#
                    .utf8)
            case "/reaction/comments": return Data("[]".utf8)
            default: throw URLError(.unsupportedURL)
            }
        }
        let service = PaperService(session: session(transport))
        _ = try await service.fetchPaper(id: 17)
        _ = try await service.fetchComments(paperID: 17, order: .newest, page: 0)
        _ = try await service.fetchComments(paperID: 17, order: .newest, page: 1)
        #expect(
            transport.requests.map { $0.url?.path } == [
                "/papers/17", "/reaction/comments", "/reaction/comments",
            ])
        let url = try #require(transport.requests.last?.url)
        let query = try #require(
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(
            Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") }) == [
                "obj": "paper17", "order": "new", "page": "1",
            ])
    }

    @Test(.timeLimit(.minutes(1)))
    func mineAnd() async throws {
        let selected = TraceTransport()
        let surrounding = TraceTransport()
        let poster = CommunityPosterDestination { _ in AnyView(Text("poster")) }
        let settings = CommunitySettingsDestinations(
            settingsEntries: [], settings: { _ in AnyView(Text("settings")) },
            suggestion: { AnyView(Text("suggestion")) })
        try await host(
            MineRootView(
                dependencies: mine(selected), media: media(), posters: poster, settings: settings,
                fallbackStudentID: "preset", onLogout: {}
            ).environment(mine(surrounding))
        ) { try await selected.waitForRequest() }
        #expect(surrounding.requests.isEmpty)
        let profile = TraceTransport()
        try await host(
            UserProfileRootView(
                dependencies: mine(profile), media: media(), posters: poster, userID: 42
            )
            .environment(mine(surrounding))
        ) { try await profile.waitForRequest() }
        #expect(surrounding.requests.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func profileFollowUsesInjectedCommunitySession() async throws {
        let transport = TraceTransport()
        var following = false
        transport.response = { request in
            #expect(request.value(forHTTPHeaderField: "fake-cookie") == "preset")
            if request.url?.path == "/user/info/42" {
                #expect(request.httpMethod == "GET")
                return Data(
                    #"""
                    {"user":{"id":42,"createTime":"","nickname":"profile","avatar":{"mid":"","\#
                    url":"","lowUrl":""},"motto":"","identity":{"id":0,"color":"","text":"","c\#
                    reateTime":"","updateTime":"","deleteTime":null}},"followingNum":2,"follow\#
                    erNum":3,"following":false,"follower":false,"own":false}
                    """#
                    .utf8)
            }
            #expect(request.url?.path == "/user/follow/42")
            #expect(request.httpMethod == "POST")
            following.toggle()
            return Data(
                #"""
                {"following":\#(following),"follower":true,"followingNum":4,"followerNum":\#
                \#(following ? 5 : 4)}
                """#
                .utf8)
        }
        let model = UserProfileViewModel(userID: 42, service: mine(transport).profile)
        await model.refreshProfile()
        #expect(model.profileStatus == .loaded)
        await model.followUser()
        #expect(model.userInfo?.user.id == 42)
        #expect(model.userInfo?.following == true && model.userInfo?.follower == true)
        #expect(model.userInfo?.followingNum == 4 && model.userInfo?.followerNum == 5)
        #expect(model.isFollowingUser == false && model.alert == nil)
        await model.followUser()
        #expect(
            transport.requests.count == 3 && model.userInfo?.following == false
                && model.userInfo?.followerNum == 4)
    }

    func replace<V: View>(
        _ first: V, with second: V, firstTransport: TraceTransport, secondTransport: TraceTransport,
        initialRequests: Int = 1
    ) async throws {
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame =
            previousWindow.flatMap { $0.bounds.isEmpty ? nil : $0.bounds }
            ?? CGRect(x: 0, y: 0, width: 1024, height: 768)
        let controller = UIHostingController(
            rootView: NavigationStack { first }.environment(\.scenePhase, .active))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
        }
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        window.layoutIfNeeded()
        try await firstTransport.waitForRequest(count: initialRequests)
        let firstCount = firstTransport.requests.count
        controller.rootView = NavigationStack { second }.environment(\.scenePhase, .active)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        window.layoutIfNeeded()
        try await secondTransport.waitForRequest(count: initialRequests)
        #expect(firstTransport.requests.count == firstCount)
        #expect(secondTransport.requests.count > 0)
    }

}

import ClientCore
import CommunityCore
import CommunityTransport
import Foundation
import Testing
import TransportCore

@testable import BIT101_iOS
@testable import GalleryFeature
@testable import PaperFeature

@MainActor
extension GalleryRecommendationPrefetchTests {
    @Test(
        .timeLimit(.minutes(1)), arguments: [false, true],
        [(false, false), (false, true), (true, false), (true, true)])
    func commentLikesConvergeWithConcurrentRefresh(paper: Bool, scenario: (Bool, Bool)) async throws
    {
        let (likeFinishesFirst, readFails) = scenario
        let service = DetailSortingService(poster: try makePoster(id: 1))
        let model = GalleryPosterDetailViewModel(
            initialPoster: try makePoster(id: 1), service: service)
        let article = PaperDetailViewModel(
            initialPaper: PaperSummary(
                id: 1, title: "initial", intro: "", likeNum: 0, commentNum: 0, updateTime: ""),
            service: service)
        let user = CommunityUser.placeholder(id: 7, nickname: "用户")
        let child = CommunityComment(
            id: 2, obj: "comment1", images: [], user: user, anonymous: false, createTime: "",
            updateTime: "", like: false, likeNum: 0, commentNum: 0, own: false, rate: 0,
            replyUser: user, replyObj: "", text: "回复", sub: [])
        let parent = CommunityComment(
            id: 1, obj: "poster1", images: [], user: user, anonymous: false, createTime: "",
            updateTime: "", like: false, likeNum: 0, commentNum: 1, own: false, rate: 0,
            replyUser: user, replyObj: "", text: "评论", sub: [child])
        func refresh() async {
            if paper { await article.refreshComments() } else { await model.refreshComments() }
        }
        service.commentHandler = { _ in [parent] }
        await refresh()
        var pendingRead: CheckedContinuation<Void, Never>?
        var pendingLike: CheckedContinuation<Void, Never>?
        service.commentHandler = { _ in
            await withCheckedContinuation { pendingRead = $0 }
            if readFails { throw URLError(.timedOut) }
            return [parent]
        }
        service.likeLatch = { await withCheckedContinuation { pendingLike = $0 } }
        let reading = Task { await refresh() }
        try await waitForTestEvent { pendingRead != nil }
        let liking = Task {
            if paper {
                await article.likeComment(child)
            } else {
                await model.likeComment(child)
            }
        }
        try await waitForTestEvent { pendingLike != nil }
        if likeFinishesFirst {
            pendingLike?.resume()
            await liking.value
            pendingRead?.resume()
            await reading.value
        } else {
            pendingRead?.resume()
            await reading.value
            pendingLike?.resume()
            await liking.value
        }
        let state = paper ? article.commentState : model.commentState
        #expect(
            state.items.first?.sub.first?.like == true
                && state.items.first?.sub.first?.likeNum == 17)
        #expect(
            state.status == .loaded
                && (paper ? article.likingCommentIDs.isEmpty : model.likingCommentIDs.isEmpty))
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false], ["all", "body", "comments"])
    func cancellingCommunityDetailCancelsRequests(paper: Bool, pending: String) async throws {
        let poster = try makePoster(id: 1)
        let service = DetailSortingService(poster: poster)
        let expected: Set<String> = pending == "all" ? ["body", "comments"] : [pending]
        service.suspendedRequestKeys = expected
        let galleryModel = GalleryPosterDetailViewModel(initialPoster: poster, service: service)
        let paperModel = PaperDetailViewModel(
            initialPaper: PaperSummary(
                id: 1, title: "initial", intro: "",
                likeNum: 0, commentNum: 0, updateTime: ""), service: service)
        func refresh() async {
            if paper {
                await paperModel.bootstrapIfNeeded()
            } else {
                await galleryModel.bootstrapIfNeeded()
            }
        }
        let entry = Task { await refresh() }
        try await waitForTestEvent {
            service.enteredRequests == expected
                && service.completedRequests.count == 2 - expected.count
        }
        entry.cancel()
        await entry.value
        #expect(service.cancelledRequests == expected)
        #expect(
            (paper ? paperModel.paperStatus : galleryModel.posterStatus)
                == (expected.contains("body") ? .idle : .loaded))
        #expect(
            (paper ? paperModel.commentState : galleryModel.commentState).status
                == (expected.contains("comments") ? .idle : .loaded))
        #expect(paper ? paperModel.alert == nil : galleryModel.alert == nil)
        service.suspendedRequestKeys = []
        let previousDetailCalls = service.detailCalls
        let retry = Task { await refresh() }
        if paper || expected.contains("body") {
            try await service.waitForDetail()
            service.finish()
        }
        await retry.value
        #expect(
            service.detailCalls == previousDetailCalls
                + (paper || expected.contains("body") ? 1 : 0))
        #expect((paper ? paperModel.paperStatus : galleryModel.posterStatus) == .loaded)
        #expect((paper ? paperModel.commentState : galleryModel.commentState).status == .loaded)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false], [true, false])
    func detailRefreshRetainsSuccessfulLikesOrders(paper: Bool, likeStartsFirst: Bool) async throws
    {
        let poster = try makePoster(id: 1)
        let service = DetailSortingService(poster: poster)
        let gallery = GalleryPosterDetailViewModel(initialPoster: poster, service: service)
        let article = PaperDetailViewModel(
            initialPaper: PaperSummary(
                id: 1, title: "initial", intro: "", likeNum: 0, commentNum: 0, updateTime: ""),
            service: service)
        service.pausesDetail = false
        if paper { await article.refreshAll() } else { await gallery.refreshAll() }
        service.pausesDetail = true
        var pendingLike: CheckedContinuation<Void, Never>?
        service.likeLatch = {
            if likeStartsFirst { await withCheckedContinuation { pendingLike = $0 } }
        }
        func like() async {
            if paper { await article.likePaper() } else { await gallery.likePoster() }
        }
        let mutation = likeStartsFirst ? Task { await like() } : nil
        if likeStartsFirst { try await waitForTestEvent { pendingLike != nil } }
        let refresh = Task {
            if paper { await article.refreshAll() } else { await gallery.refreshAll() }
        }
        try await service.waitForDetail()
        if let mutation {
            pendingLike?.resume()
            await mutation.value
        } else {
            await like()
        }
        #expect(paper ? article.isPaperLiked : gallery.poster.like)
        #expect(paper ? article.resolvedLikeNum == 17 : gallery.poster.likeNum == 17)
        service.finish()
        await refresh.value
        #expect(paper ? article.paper?.like == true : gallery.poster.like)
        #expect(paper ? article.paper?.likeNum == 17 : gallery.poster.likeNum == 17)
        #expect(paper ? article.paper?.title == "loaded" : gallery.poster.id == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func hydratedPosterKeepsResolvedDetailRefresh() async throws {
        let service = DetailSortingService(poster: try makePoster(id: 1))
        let detail = service.poster.updatingLike(true, likeNum: 17)
        service.pausesDetail = false
        let model = GalleryPosterDetailViewModel(
            initialPoster: detail.asPoster, initialDetail: detail, service: service)
        await model.bootstrapIfNeeded()
        #expect(model.poster == detail && model.hasKnownLikeState && service.detailCalls == 0)
        await model.refreshAll()
        #expect(service.detailCalls == 1)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func initialDetailLikesWaitUsersRead(paper: Bool) async throws {
        let poster = try makePoster(id: 1)
        let service = DetailSortingService(poster: poster)
        service.poster = service.poster.updatingLike(true, likeNum: 17)
        service.paperLiked = true
        let gallery = GalleryPosterDetailViewModel(initialPoster: poster, service: service)
        let article = PaperDetailViewModel(
            initialPaper: PaperSummary(
                id: 1, title: "initial", intro: "", likeNum: 0, commentNum: 0, updateTime: ""),
            service: service)
        func like() async {
            if paper { await article.likePaper() } else { await gallery.likePoster() }
        }
        await like()
        #expect(
            service.likeCalls == 0
                && !(paper ? article.hasKnownLikeState : gallery.hasKnownLikeState))
        let loading = Task {
            if paper { await article.refreshAll() } else { await gallery.refreshAll() }
        }
        defer {
            loading.cancel()
            service.finish()
        }
        try await service.waitForDetail()
        await like()
        #expect(service.likeCalls == 0)
        service.finish()
        await loading.value
        #expect(
            paper
                ? article.isPaperLiked && article.hasKnownLikeState
                : gallery.poster.like && gallery.hasKnownLikeState)
    }

    @Test(.timeLimit(.minutes(1)))
    func galleryCommentSortingRetainsInFlightResult() async throws {
        let poster = try makePoster(id: 1)
        let service = DetailSortingService(poster: poster)
        let model = GalleryPosterDetailViewModel(initialPoster: poster, service: service)
        let task = Task { await model.refreshAll() }
        try await service.waitForDetail()
        await model.setCommentOrder(.oldest)
        service.finish()
        await task.value
        #expect(model.posterStatus == .loaded)
        #expect(model.commentState.status == .loaded)
        #expect(model.commentOrder == .oldest)
    }

    @Test(.timeLimit(.minutes(1)))
    func paperCommentSortingRetainsInFlightResult() async throws {
        let service = DetailSortingService(poster: try makePoster(id: 1))
        let model = PaperDetailViewModel(
            initialPaper: PaperSummary(
                id: 1, title: "initial", intro: "",
                likeNum: 0, commentNum: 0, updateTime: ""), service: service)
        let task = Task { await model.refreshAll() }
        try await service.waitForDetail()
        await model.setCommentOrder(.oldest)
        service.finish()
        await task.value
        #expect(model.paperStatus == .loaded)
        #expect(model.paper?.title == "loaded")
        #expect(model.commentState.status == .loaded)
        #expect(model.commentOrder == .oldest)
    }

    final class FeedServiceStub: GalleryFeedServicing {
        private let batches: [Int: GalleryPageBatch<CommunityPoster>]
        private let requestLog = RequestLog()
        private let beforeResponse: (@MainActor (Int) async throws -> Void)?

        init(
            batches: [Int: GalleryPageBatch<CommunityPoster>] = [:],
            beforeResponse: (@MainActor (Int) async throws -> Void)? = nil
        ) {
            self.batches = batches
            self.beforeResponse = beforeResponse
        }

        func requestedPages() async -> [Int] {
            await requestLog.snapshot()
        }

        func fetchFeed(kind: GalleryFeedKind, page: Int?) async throws -> GalleryPageBatch<
            CommunityPoster
        > {
            .init(items: [], nextSourcePage: (page ?? 0) + 1, canLoadMore: false)
        }

        func fetchRecommendPage(sourcePage: Int) async throws -> GalleryPageBatch<CommunityPoster> {
            await requestLog.append(sourcePage)
            try await beforeResponse?(sourcePage)
            await Task.yield()
            guard let batch = batches[sourcePage] else {
                throw URLError(.resourceUnavailable)
            }
            return batch
        }

        func fetchBotFeed(startPage: Int) async throws -> GalleryPageBatch<CommunityPoster> {
            GalleryPageBatch<CommunityPoster>(
                items: [], nextSourcePage: startPage + 1, canLoadMore: false)
        }

        func searchPosters(query: GallerySearchQuery, page: Int?) async throws -> GalleryPageBatch<
            CommunityPoster
        > {
            .init(items: [], nextSourcePage: (page ?? 0) + 1, canLoadMore: false)
        }

        private actor RequestLog {
            private var pages: [Int] = []

            func append(_ page: Int) {
                pages.append(page)
            }

            func snapshot() -> [Int] {
                pages
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func recoveredNetworkReplacesFailedPrefetch() async throws {
        var requests = 0
        let service = FeedServiceStub(
            batches: [0: .init(items: [], nextSourcePage: 1, canLoadMore: false)],
            beforeResponse: { _ in
                requests += 1
                if requests == 1 { throw URLError(.notConnectedToInternet) }
            })
        let coordinator = GalleryRecommendPrefetchCoordinator(service: service)
        await coordinator.start(from: 0).value
        #expect(try await coordinator.takePage(for: 0).page == 0)
        #expect(await service.requestedPages() == [0, 0])
    }

    @Test(
        "A cancelled generation preserves the next generation's cached page",
        .timeLimit(.minutes(1)))
    func cancelledPagePreservesReplacementRequest() async throws {
        var requestCount = 0
        var firstResponse: CheckedContinuation<Void, Never>?
        let service = FeedServiceStub(
            batches: [
                0: GalleryPageBatch<CommunityPoster>(
                    items: [], nextSourcePage: 1, canLoadMore: false)
            ],
            beforeResponse: { _ in
                requestCount += 1
                if requestCount == 1 {
                    await withCheckedContinuation { continuation in
                        firstResponse = continuation
                    }
                }
            }
        )
        let coordinator = GalleryRecommendPrefetchCoordinator(service: service)
        let firstRequest = Task { @MainActor in try await coordinator.takePage(for: 0) }
        defer {
            firstRequest.cancel()
            firstResponse?.resume()
        }
        try await waitForTestEvent { firstResponse != nil }

        coordinator.reset()
        let replacement = try await coordinator.takePage(for: 0)
        firstResponse?.resume()
        firstResponse = nil
        await #expect(throws: CancellationError.self) { try await firstRequest.value }

        let cached = try await coordinator.takePage(for: 0)
        #expect(cached.page == replacement.page)
        #expect(await service.requestedPages() == [0, 0])
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingPageWaiterKeepsPrefetchAvailable() async throws {
        var response: CheckedContinuation<Void, Never>?
        let service = FeedServiceStub(
            batches: [0: .init(items: [], nextSourcePage: 1, canLoadMore: false)],
            beforeResponse: { _ in await withCheckedContinuation { response = $0 } })
        let coordinator = GalleryRecommendPrefetchCoordinator(service: service)
        let prefetch = coordinator.start(from: 0)
        defer {
            response?.resume()
            response = nil
            coordinator.reset()
        }
        try await waitForTestEvent { response != nil }
        var started = false
        var cancelled = false
        let waiter = Task {
            started = true
            do {
                _ = try await coordinator.takePage(for: 0)
                Issue.record("取消后的分页等待应结束。")
            } catch { cancelled = error is CancellationError }
        }
        try await waitForTestEvent { started }
        waiter.cancel()
        try await waitForTestEvent { cancelled }
        await waiter.value
        #expect(response != nil)
        #expect(await service.requestedPages() == [0])
        response?.resume()
        response = nil
        await prefetch.value
        #expect(try await coordinator.takePage(for: 0).page == 0)
        #expect(await service.requestedPages() == [0])
    }

    @Test(
        "Prefetched pages merge stably with deduplicated source requests", .timeLimit(.minutes(1)))
    func stablePrefetchMerge() async throws {
        let first = try makePoster(id: 1)
        let second = try makePoster(id: 2)
        let third = try makePoster(id: 3)
        let service = FeedServiceStub(batches: [
            0: GalleryPageBatch<CommunityPoster>(
                items: [first, first], nextSourcePage: 1, canLoadMore: true),
            1: GalleryPageBatch<CommunityPoster>(
                items: [first, second], nextSourcePage: 2, canLoadMore: true),
            2: GalleryPageBatch<CommunityPoster>(
                items: [second, third], nextSourcePage: 3, canLoadMore: true),
        ])
        let viewModel = GalleryViewModel(service: service)

        await viewModel.refresh(feed: .recommend)
        #expect(
            await waitUntil {
                await service.requestedPages().contains(2)
            })

        #expect(viewModel.state(for: .recommend).posters.map(\.id) == [1])
        await viewModel.loadMoreIfNeeded(for: .recommend, currentPoster: first)
        #expect(viewModel.state(for: .recommend).posters.map(\.id) == [1, 2])

        await viewModel.loadMoreIfNeeded(for: .recommend, currentPoster: second)
        #expect(viewModel.state(for: .recommend).posters.map(\.id) == [1, 2, 3])
        let requestedPages = await service.requestedPages()
        #expect(requestedPages.filter { $0 == 0 }.count == 1)
        #expect(requestedPages.filter { $0 == 1 }.count == 1)
        #expect(requestedPages.filter { $0 == 2 }.count == 1)
    }

    func waitUntil(_ condition: () async -> Bool) async -> Bool {
        do {
            try await waitForAsyncTestEvent { await condition() }
            return true
        } catch { return false }
    }

    func makePoster(id: Int) throws -> CommunityPoster {
        let json = """
            {
              "anonymous": false,
              "claim": { "id": 1, "text": "校园" },
              "comment_num": 0,
              "create_time": "2026-08-12T00:00:00Z",
              "edit_time": "2026-08-12T00:00:00Z",
              "id": \(id),
              "images": [],
              "like_num": 0,
              "public": true,
              "tags": [],
              "text": "内容 \(id)",
              "title": "标题 \(id)",
              "update_time": "2026-08-12T00:00:00Z",
              "user": {
                "id": 1,
                "create_time": "2026-08-12T00:00:00Z",
                "nickname": "测试用户",
                "avatar": { "mid": "avatar", "url": "", "low_url": "" },
                "motto": "",
                "identity": {
                  "id": 1,
                  "color": "#000000",
                  "text": "用户",
                  "create_time": "2026-08-12T00:00:00Z",
                  "update_time": "2026-08-12T00:00:00Z",
                  "delete_time": null
                }
              }
            }
            """
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(CommunityPoster.self, from: Data(json.utf8))
    }
}

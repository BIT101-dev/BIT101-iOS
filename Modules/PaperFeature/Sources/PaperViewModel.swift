import Combine
import CommunityCore
import CommunityTransport
import CommunityUI
import DesignSystemKit
import Foundation
import Observation
import TransportCore

private func normalizedPaperSearchText(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

@MainActor
/// 文章集合统一维护刷新、分页、取消恢复与预览元数据。
@Observable class PaperCollectionViewModel {
    private(set) var state = PaperListState()
    private(set) var needsRefresh = false
    private(set) var previewMetadataByPaperID: [Int: PaperPreviewMetadata] = [:]
    private(set) var previewFailedIDs: Set<Int> = []
    var selectedOrder: PaperSortOrder = .newest
    var searchText = ""
    var alert: AppAlert?

    private let service: any PaperListServicing
    @ObservationIgnored private var resourceSubscription: AnyCancellable?
    private let requiresSearchText: Bool
    @ObservationIgnored private var hasBootstrapped = false
    @ObservationIgnored private var pageQuery: (search: String?, order: PaperSortOrder)?
    var displayedQueryDescription: String? {
        guard let pageQuery,
            pageQuery.search != trimmedSearchText || pageQuery.order != selectedOrder
        else { return nil }
        return "\(pageQuery.search.map { "“\($0)”的文章" } ?? "全部文章") · \(pageQuery.order.title)"
    }
    @ObservationIgnored private var previewTasks: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var previewLoadGeneration = 0
    @ObservationIgnored private var previewRevalidationIDs: Set<Int> = []
    private(set) var refreshGeneration = 0
    private(set) var previewGeneration = 0
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshPreviousState:
        (state: PaperListState, metadata: [Int: PaperPreviewMetadata], failures: Set<Int>)?

    init(service: any PaperListServicing, requiresSearchText: Bool) {
        self.service = service
        self.requiresSearchText = requiresSearchText
        resourceSubscription = service.resourceChanges.sink { [weak self] metrics in
            guard let self else { return }
            let needsRefresh =
                self.state.items.needsCommunityRefresh(for: metrics)
                || self.refreshPreviousState?.state.items.needsCommunityRefresh(for: metrics)
                    == true
            if needsRefresh { self.cancelRefreshOperations() }
            var updated = self.state
            if updated.pagedItems.apply(metrics) { self.state = updated }
            if needsRefresh { self.needsRefresh = true }
        }
    }

    deinit {
        refreshTask?.cancel()
        for task in previewTasks.values { task.cancel() }
    }

    func cancelRefreshOperations() {
        refreshTask?.cancel()
        refreshTask = nil
        refreshGeneration &+= 1
        cancelPreviewLoads()
        if let refreshPreviousState {
            let items = refreshPreviousState.state.items.preservingMetrics(from: state.items)
            state = refreshPreviousState.state
            state.items = items
            previewMetadataByPaperID = refreshPreviousState.metadata
            previewFailedIDs = refreshPreviousState.failures
        }
        refreshPreviousState = nil
        if state.status == .loading { state.status = state.items.isEmpty ? .idle : .loaded }
        if state.status == .idle { hasBootstrapped = false }
        state.isLoadingMore = false
    }

    @discardableResult
    func enqueueRefresh() -> Task<Void, Never> {
        cancelRefreshOperations()
        hasBootstrapped = true
        let generation = refreshGeneration
        let task = Task { [weak self] in
            guard let self, self.refreshGeneration == generation, !Task.isCancelled else { return }
            await self.performRefresh()
            if self.refreshGeneration == generation { self.refreshTask = nil }
        }
        refreshTask = task
        return task
    }

    func bootstrapIfNeeded() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true
        await enqueueRefresh().value
        if state.status == .idle { hasBootstrapped = false }
    }

    func refresh() async {
        let task = enqueueRefresh()
        await withTaskCancellationHandler(
            operation: { await task.value }, onCancel: { task.cancel() })
    }

    private func performRefresh() async {
        let generation = refreshGeneration
        let query = (search: trimmedSearchText, order: selectedOrder)
        guard !requiresSearchText || query.search != nil else {
            reset()
            return
        }
        let previousState = state
        let previousMetadata = previewMetadataByPaperID
        let previousFailures = previewFailedIDs
        state.failureCause = nil
        refreshPreviousState = (previousState, previousMetadata, previousFailures)
        cancelPreviewLoads()
        defer {
            if refreshGeneration == generation {
                refreshPreviousState = nil
                previewGeneration &+= 1
            }
        }
        if state.items.isEmpty {
            state.prepareForRefresh()
        } else {
            state.status = .loading
            state.nextPage = 0
            state.isLoadingMore = false
            state.canLoadMore = true
        }

        do {
            let papers = try await service.fetchPapers(
                search: query.search,
                order: query.order,
                page: 0
            )
            try Task.checkCancellation()
            guard refreshGeneration == generation else { return }
            let previousVersions = Dictionary(
                uniqueKeysWithValues: previousState.items.map { ($0.id, $0.updateTime) })
            let unchanged = Set(
                papers.filter { !$0.updateTime.isEmpty && previousVersions[$0.id] == $0.updateTime }
                    .map(\.id))
            previewMetadataByPaperID = previousMetadata.filter { unchanged.contains($0.key) }
            previewRevalidationIDs = Set(previewMetadataByPaperID.keys)
            previewFailedIDs = []
            state.applyFirstPage(papers)
            pageQuery = query
            needsRefresh = false
            state.status = .loaded
            if let first = papers.first { previewMetadataTask(for: first) }
        } catch {
            guard refreshGeneration == generation else { return }
            if TaskCancellation.matches(error) {
                var restoredState = previousState
                restoredState.items = restoredState.items.preservingMetrics(from: state.items)
                restoredState.isLoadingMore = false
                if !restoredState.items.isEmpty {
                    restoredState.status = .loaded
                } else if case .loading = restoredState.status {
                    restoredState.status = .idle
                }
                state = restoredState
                previewMetadataByPaperID = previousMetadata
                previewFailedIDs = previousFailures
                return
            }
            needsRefresh = true
            let items = previousState.items.preservingMetrics(from: state.items)
            state = previousState
            state.items = items
            previewMetadataByPaperID = previousMetadata
            previewFailedIDs = previousFailures
            state.status =
                previousState.items.isEmpty ? .failed(error.localizedDescription) : .loaded
            state.failureCause = previousState.items.isEmpty ? error : nil
            state.isLoadingMore = false
            if previousState.items.isEmpty && !requiresSearchText { state.canLoadMore = false }
            let title =
                requiresSearchText ? "搜索文章失败" : previousState.items.isEmpty ? "加载文章失败" : "刷新文章失败"
            alert = AppAlert(title: title, error: error)
        }
    }

    func loadMoreIfNeeded(currentPaper: PaperSummary?) async {
        guard let currentPaper, let query = pageQuery else { return }
        let generation = refreshGeneration
        guard state.status == .loaded, state.shouldLoadMore(currentID: currentPaper.id) else {
            return
        }

        state.isLoadingMore = true
        defer {
            if refreshGeneration == generation {
                state.isLoadingMore = false
            }
        }

        var request = CommunityPageRequest<Int>(sourcePage: state.nextPage)
        do {
            guard
                let papers = try await request.next(
                    isCurrent: { self.refreshGeneration == generation },
                    knownIDs: { self.state.pagedItems.ids },
                    fetch: {
                        try await self.service.fetchPapers(
                            search: query.search, order: query.order, page: $0)
                    })
            else { return }
            var updated = state
            updated.nextPage = request.sourcePage
            updated.appendPage(papers)
            updated.paginationError = nil
            state = updated
        } catch {
            guard refreshGeneration == generation else { return }
            state.nextPage = request.sourcePage
            if TaskCancellation.matches(error) { return }
            state.paginationError = error.localizedDescription
            alert = AppAlert(title: "加载更多失败", error: error)
        }
    }

    /// 文章作者信息由详情接口提供；文章行展示前请求详情，并将成功返回的作者预览信息缓存在内存中。
    func loadPreviewMetadata(for paper: PaperSummary) async {
        await previewMetadataTask(for: paper)?.value
    }

    @discardableResult
    private func previewMetadataTask(for paper: PaperSummary) -> Task<Void, Never>? {
        guard state.status == .loaded else { return nil }
        guard previewMetadataByPaperID[paper.id] == nil || previewRevalidationIDs.contains(paper.id)
        else { return nil }
        guard !previewFailedIDs.contains(paper.id) else { return nil }
        if let pending = previewTasks[paper.id] { return pending }
        let generation = previewLoadGeneration
        let task = Task { [weak self, service] in
            defer {
                if self?.previewLoadGeneration == generation {
                    self?.previewTasks.removeValue(forKey: paper.id)
                }
            }
            do {
                let metadata = try await service.fetchPreviewMetadata(id: paper.id)
                try Task.checkCancellation()
                guard let self, self.previewLoadGeneration == generation else { return }
                self.previewMetadataByPaperID[paper.id] = metadata
                self.previewRevalidationIDs.remove(paper.id)
            } catch {
                guard let self, self.previewLoadGeneration == generation else { return }
                if TaskCancellation.matches(error) {
                    self.previewRevalidationIDs.insert(paper.id)
                } else {
                    self.previewFailedIDs.insert(paper.id)
                }
            }
        }
        previewTasks[paper.id] = task
        return task
    }

    func cancelPreviewOperations() {
        cancelPreviewLoads()
    }

    private func cancelPreviewLoads() {
        previewRevalidationIDs.formUnion(previewTasks.keys)
        for task in previewTasks.values { task.cancel() }
        previewTasks.removeAll()
        previewLoadGeneration &+= 1
    }

    func previewMetadata(for paperID: Int) -> PaperPreviewMetadata? {
        previewMetadataByPaperID[paperID]
    }

    func retryFailedPreviews() {
        if !previewFailedIDs.isEmpty || !previewRevalidationIDs.isEmpty {
            previewFailedIDs.removeAll()
            previewGeneration &+= 1
        }
    }

    func reset() {
        cancelRefreshOperations()
        previewMetadataByPaperID = [:]
        previewFailedIDs = []
        previewRevalidationIDs = []
        state = PaperListState()
        needsRefresh = false
        pageQuery = nil
    }

    func useInitialContent(from previous: PaperCollectionViewModel) {
        guard !hasBootstrapped, state.items.isEmpty, !previous.state.items.isEmpty else { return }
        state = previous.state
        state.status = .idle
        state.isLoadingMore = false
        state.paginationError = nil
        previewMetadataByPaperID = previous.previewMetadataByPaperID
        previewFailedIDs = previous.previewFailedIDs
        pageQuery = previous.pageQuery
    }

    private var trimmedSearchText: String? {
        normalizedPaperSearchText(searchText)
    }
}

@MainActor
@Observable final class PaperSortFeeds {
    let models: [PaperListViewModel]
    private(set) var current: PaperListViewModel

    init(service: any PaperListServicing) {
        let newest = PaperListViewModel(service: service)
        current = newest
        models = PaperSortOrder.allCases.map { order in
            if order == .newest { return newest }
            let model = PaperListViewModel(service: service)
            model.selectedOrder = order
            return model
        }
    }

    func select(_ order: PaperSortOrder) {
        guard let next = models.first(where: { $0.selectedOrder == order }), next !== current else {
            return
        }
        next.useInitialContent(from: current)
        current = next
    }
}

@MainActor
final class PaperListViewModel: PaperCollectionViewModel {
    init(service: any PaperListServicing) {
        super.init(service: service, requiresSearchText: false)
    }
}

@MainActor
/// 搜索页持有独立集合，空查询沿搜索含义清空结果。
final class PaperSearchViewModel: PaperCollectionViewModel {

    init(service: any PaperListServicing) {
        super.init(service: service, requiresSearchText: true)
    }

    func cancelSearchOperations() { cancelRefreshOperations() }
    @discardableResult func enqueueSearch() -> Task<Void, Never> { enqueueRefresh() }
    func performSearch() async { await refresh() }
}

#if os(iOS)
@MainActor
/// 文章详情状态机。
@Observable final class PaperDetailViewModel {
    let pendingOperations = CommunityDetailTasks()
    private(set) var paper: PaperDetail?
    private(set) var contentBlocks: [PaperContentBlock] = []
    private(set) var paperStatus: CommunityLoadStatus = .idle
    private(set) var commentState = CommunityCommentState()
    var commentOrder: CommunityCommentOrder = .newest
    private(set) var isLikingPaper = false
    private(set) var isDeletingPaper = false
    private(set) var likingCommentIDs: Set<Int> = []
    private(set) var deletingCommentIDs: Set<Int> = []
    private(set) var isSubmittingComment = false
    var alert: AppAlert?

    let initialPaper: PaperSummary

    private let service: any PaperDetailServicing
    @ObservationIgnored private var likeRevision = 0
    @ObservationIgnored private var likeResultNeedsReview = false
    private var latestLikeResult: CommunityLikeResult?
    @ObservationIgnored private var refreshGeneration = 0
    @ObservationIgnored private var commentRefreshGeneration = 0

    init(initialPaper: PaperSummary, service: any PaperDetailServicing) {
        self.initialPaper = initialPaper
        self.service = service
    }

    func bootstrapIfNeeded() async {
        await pendingOperations.bootstrapIfNeeded {
            let restoredGeneration = refreshGeneration
            if paper == nil, let cached = await service.cachedPaper(id: initialPaper.id),
                !Task.isCancelled,
                refreshGeneration == restoredGeneration
            {
                await handlePaperResult(
                    .success(cached), previousStatus: .idle, likeRevisionAtStart: likeRevision,
                    generation: refreshGeneration)
            }
            guard refreshGeneration == restoredGeneration, !Task.isCancelled else {
                return false
            }
            await refreshAll()
            return !Task.isCancelled && paperStatus != .idle && commentState.status != .idle
        }
    }

    func cancelPendingOperations() {
        pendingOperations.cancel()
        refreshGeneration &+= 1
        commentRefreshGeneration &+= 1
        if paperStatus == .loading { paperStatus = paper == nil ? .idle : .loaded }
        if commentState.status == .loading {
            commentState.status = commentState.items.isEmpty ? .idle : .loaded
        }
        commentState.isLoadingMore = false
        commentOrder = commentState.order
    }

    func refreshAll() async {
        let likeRevisionAtStart = likeRevision
        refreshGeneration &+= 1
        commentRefreshGeneration &+= 1
        let generation = refreshGeneration
        let commentsGeneration = commentRefreshGeneration
        let previousPaperStatus = paperStatus
        let previousCommentState = commentState
        paperStatus = .loading
        resetCommentsForRefresh()

        async let paperRefresh: Void = { @MainActor [self] in
            let result = await CommunityDetailTasks.loadResult { [self] in
                try await service.fetchPaper(id: initialPaper.id)
            }
            guard refreshGeneration == generation else { return }
            await handlePaperResult(
                result, previousStatus: previousPaperStatus,
                likeRevisionAtStart: likeRevisionAtStart, generation: generation)
        }()
        async let commentRefresh: Void = { @MainActor [self, commentOrder] in
            let result = await CommunityDetailTasks.loadResult { [self] in
                try await service.fetchComments(
                    paperID: initialPaper.id, order: commentOrder, page: nil)
            }
            guard commentRefreshGeneration == commentsGeneration else { return }
            handleCommentRefresh(result, previousState: previousCommentState)
        }()
        _ = await (paperRefresh, commentRefresh)
    }

    func refreshComments() async {
        commentRefreshGeneration &+= 1
        let generation = commentRefreshGeneration
        let previousState = commentState
        resetCommentsForRefresh()
        let result = await CommunityDetailTasks.loadResult { [self] in
            try await self.service.fetchComments(
                paperID: self.initialPaper.id, order: self.commentOrder, page: nil)
        }
        guard commentRefreshGeneration == generation else { return }
        handleCommentRefresh(result, previousState: previousState)
    }

    func loadMoreCommentsIfNeeded(currentComment: CommunityComment?) async {
        guard let currentComment, commentState.shouldLoadMore(currentID: currentComment.id)
        else { return }
        await loadMoreComments()
    }

    func retryCommentsIfNeeded() async {
        await CommunityDetailTasks.recoverComments(
            commentState, refresh: { await refreshComments() },
            loadMore: { await loadMoreComments() })
    }

    private func loadMoreComments() async {
        let generation = commentRefreshGeneration
        guard commentState.status == .loaded,
            !commentState.isLoadingMore, commentState.canLoadMore
        else { return }

        let order = commentOrder
        let likeRevisionAtStart = commentState.likeRevision
        commentState.isLoadingMore = true
        defer {
            if commentRefreshGeneration == generation {
                commentState.isLoadingMore = false
            }
        }

        var request = CommunityPageRequest<Int>(sourcePage: commentState.nextPage)
        let result = await CommunityDetailTasks.loadResult { [self] in
            guard
                let comments = try await request.next(
                    isCurrent: { self.commentRefreshGeneration == generation },
                    knownIDs: { self.commentState.pagedItems.ids },
                    fetch: {
                        try await self.service.fetchComments(
                            paperID: self.initialPaper.id, order: order, page: $0)
                    }
                )
            else { throw CancellationError() }
            return comments
        }
        guard commentRefreshGeneration == generation else { return }
        commentState.nextPage = request.sourcePage

        switch result {
        case .success(let comments):
            commentState.confirmRead(in: comments)
            commentState.appendPage(
                commentState.applyingLocalChanges(to: comments, since: likeRevisionAtStart))
            commentState.canLoadMore = !comments.isEmpty
            commentState.paginationError = nil
        case .failure(let error):
            if TaskCancellation.matches(error) { return }
            commentState.paginationError = error.localizedDescription
            alert = AppAlert(title: "加载更多失败", error: error)
        }
    }

    /// 切换评论排序时刷新评论区，文章正文保持当前内容。
    func setCommentOrder(_ order: CommunityCommentOrder) async {
        guard commentOrder != order else { return }
        commentOrder = order
        await refreshComments()
    }

    var isPaperLiked: Bool { latestLikeResult?.like ?? paper?.like ?? false }
    var hasPublicContent: Bool {
        paper?.isViewerAuthenticated == false
            || commentState.items.contains {
                !$0.isViewerAuthenticated
                    || $0.flattenedReplies.contains { !$0.isViewerAuthenticated }
            }
    }
    var hasKnownLikeState: Bool {
        paper?.isViewerAuthenticated == true || latestLikeResult != nil
    }
    var likeStateMessage: String {
        paper?.isViewerAuthenticated == false ? "社区认证后可点赞" : "点赞状态待获取"
    }
    var resolvedLikeNum: Int {
        latestLikeResult?.likeNum ?? paper?.likeNum ?? initialPaper.likeNum
    }

    func likePaper() async {
        guard hasKnownLikeState else { return }
        guard !likeResultNeedsReview else {
            alert = AppAlert(
                title: "点赞结果待确认", message: CommunityToggleOutcomeUnknown.reviewMessage)
            return
        }
        guard !isLikingPaper else { return }
        isLikingPaper = true
        defer { isLikingPaper = false }

        do {
            let result = try await service.likePaper(id: initialPaper.id)
            likeRevision &+= 1
            latestLikeResult = result
            if let paper {
                self.paper = paper.updatingLike(result.like, likeNum: result.likeNum)
            }
        } catch {
            if error is CommunityToggleOutcomeUnknown {
                likeResultNeedsReview = true
                await refreshAll()
                if likeResultNeedsReview {
                    alert = AppAlert(
                        title: "点赞结果待确认", message: CommunityToggleOutcomeUnknown.reviewMessage)
                }
                return
            }
            if TaskCancellation.matches(error) { return }
            alert = AppAlert(title: "点赞失败", error: error)
        }
    }

    func deletePaper() async -> Bool {
        guard paper?.own == true, !isDeletingPaper else { return false }
        isDeletingPaper = true
        defer { isDeletingPaper = false }
        do {
            try Task.checkCancellation()
            try await service.deletePaper(id: initialPaper.id)
            try Task.checkCancellation()
            return true
        } catch {
            if TaskCancellation.matches(error) { return false }
            alert = AppAlert(title: "删除失败", error: error)
            return false
        }
    }

    func likeComment(_ comment: CommunityComment) async {
        guard comment.isViewerAuthenticated else { return }
        guard !commentState.likesNeedingReview.contains(comment.id) else {
            alert = AppAlert(
                title: "点赞结果待确认", message: CommunityToggleOutcomeUnknown.reviewMessage)
            return
        }
        guard !likingCommentIDs.contains(comment.id) else { return }
        likingCommentIDs.insert(comment.id)
        defer { likingCommentIDs.remove(comment.id) }

        do {
            let result = try await service.sendLike(objectID: "comment\(comment.id)")
            commentState.recordLike(result, for: comment.id)
        } catch {
            if error is CommunityToggleOutcomeUnknown {
                commentState.recordUncertainLike(for: comment.id)
                await refreshComments()
                if commentState.likesNeedingReview.contains(comment.id) {
                    alert = AppAlert(
                        title: "点赞结果待确认", message: CommunityToggleOutcomeUnknown.reviewMessage)
                }
                return
            }
            if TaskCancellation.matches(error) { return }
            alert = AppAlert(title: "点赞失败", error: error)
        }
    }

    var commentReview: CommunityCommentReviewActions {
        .init(
            needsReview: { self.commentState.needsReview($0) },
            acknowledge: { self.commentState.confirmSubmissionReview($0) })
    }

    func submitComment(text: String, anonymous: Bool, target: CommunityCommentComposerTarget)
        async -> Bool
    {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            alert = AppAlert.userInput(title: "发送失败", message: "请输入评论内容。")
            return false
        }
        guard !isSubmittingComment else { return false }
        let submission = CommunityCommentSubmission(
            objectID: target.objectID, text: trimmed,
            anonymous: anonymous, replyObjectID: target.replyObjectID, replyUID: target.replyUID
        )
        guard !commentState.needsReview(submission) else {
            alert = AppAlert(
                title: "发送结果待确认", message: CommunityCreateOutcomeUnknown.commentReviewMessage)
            return false
        }

        isSubmittingComment = true
        defer { isSubmittingComment = false }

        do {
            try Task.checkCancellation()
            let created = try await service.createComment(
                objectID: target.objectID,
                text: trimmed,
                replyObjectID: target.replyObjectID,
                replyUID: target.replyUID,
                anonymous: anonymous
            )
            let parent: CommunityComment?
            if case .comment(let mainComment, _) = target {
                parent = mainComment
            } else {
                parent = nil
            }
            commentState.recordCreated(created, replyingTo: parent)
            pendingOperations.enqueue { [weak self] in await self?.refreshAll() }
            return true
        } catch {
            if error is CommunityCreateOutcomeUnknown {
                commentState.recordUncertainSubmission(submission)
                alert = AppAlert(
                    title: "发送结果待确认",
                    message: CommunityCreateOutcomeUnknown.commentReviewMessage)
                return false
            }
            if Task.isCancelled || TaskCancellation.matches(error) { return false }
            alert = AppAlert(title: "发送失败", error: error)
            return false
        }
    }

    func deleteComment(_ comment: CommunityComment) async {
        guard comment.own, !deletingCommentIDs.contains(comment.id) else { return }
        deletingCommentIDs.insert(comment.id)
        defer { deletingCommentIDs.remove(comment.id) }

        do {
            try await service.deleteComment(id: comment.id)
            commentState.recordDeleted(comment.id)
            pendingOperations.enqueue { [weak self] in await self?.refreshAll() }
        } catch {
            if TaskCancellation.matches(error) { return }
            alert = AppAlert(title: "删除评论失败", error: error)
        }
    }

    private func handlePaperResult(
        _ result: Result<PaperDetail, Error>, previousStatus: CommunityLoadStatus,
        likeRevisionAtStart: Int, generation: Int
    ) async {
        guard refreshGeneration == generation else { return }
        switch result {
        case .success(let paper):
            let prepared: [PaperContentBlock]
            do {
                prepared = try await PaperContentRenderer.blocksForDisplay(from: paper.content)
                try Task.checkCancellation()
            } catch {
                await handlePaperResult(
                    .failure(error), previousStatus: previousStatus,
                    likeRevisionAtStart: likeRevisionAtStart, generation: generation)
                return
            }
            guard refreshGeneration == generation else { return }
            likeResultNeedsReview = false
            if likeRevision != likeRevisionAtStart, let latestLikeResult {
                self.paper = paper.updatingLike(
                    latestLikeResult.like, likeNum: latestLikeResult.likeNum)
            } else {
                self.paper = paper
                latestLikeResult = nil
            }
            contentBlocks = prepared
            paperStatus = .loaded
        case .failure(let error):
            if TaskCancellation.matches(error) {
                if paper == nil {
                    paperStatus = previousStatus
                    if case .loading = previousStatus {
                        paperStatus = .idle
                    }
                } else {
                    paperStatus = .loaded
                }
                return
            }
            paperStatus = .failed(error.localizedDescription)
            alert = AppAlert(title: "加载文章失败", error: error)
        }
    }

    private func handleCommentRefresh(
        _ result: Result<[CommunityComment], Error>,
        previousState: CommunityCommentState
    ) {
        switch result {
        case .success(let comments):
            commentState.order = commentOrder
            commentState.confirmRead(in: comments)
            commentState.applyFirstPage(
                commentState.applyingLocalChanges(
                    to: comments, since: previousState.likeRevision))
            commentState.canLoadMore = !comments.isEmpty
            commentState.finishRefresh()
        case .failure(let error):
            let cancelled = TaskCancellation.matches(error)
            commentState.restoreFailedRefresh(
                previousState,
                failureStatus: cancelled ? nil : .failed(error.localizedDescription))
            if commentState.status == .loaded { commentOrder = commentState.order }
            if cancelled { return }
            alert = AppAlert(title: "加载评论失败", error: error)
        }
    }

    private func resetCommentsForRefresh() {
        commentState.status = .loading
        commentState.isLoadingMore = false
    }

}

#endif

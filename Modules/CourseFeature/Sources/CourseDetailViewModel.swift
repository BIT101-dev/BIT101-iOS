import CommunityCore
import CommunityTransport
import CommunityUI
import DesignSystemKit
import Foundation
import Observation
import TransportCore

@MainActor
@Observable final class CourseDetailViewModel {
    let pendingOperations = CommunityDetailTasks()
    @ObservationIgnored private(set) var needsContentRefresh = false
    private(set) var course: CourseDetail?
    private(set) var status: CourseDetailLoadStatus = .idle
    private(set) var isLikingCourse = false
    private(set) var commentState = CommunityCommentState()
    private(set) var historyGrades: [CourseHistoryGrade] = []
    private(set) var historyGradeStatus: CourseHistoryGradeLoadStatus = .idle
    private(set) var historyGradesAllowsDiagnostics = true
    private(set) var likingCommentIDs: Set<Int> = []
    private(set) var deletingCommentIDs: Set<Int> = []
    private(set) var isSubmittingComment = false
    var alert: AppAlert?

    let initialCourse: CourseSummary

    private let service: any CourseDetailServicing
    @ObservationIgnored private var likeRevision = 0
    @ObservationIgnored private var likeResultNeedsReview = false
    @ObservationIgnored private var latestLikeResult: CommunityLikeResult?
    @ObservationIgnored private var refreshGeneration = 0
    @ObservationIgnored private var commentRefreshGeneration = 0
    @ObservationIgnored private var historyGeneration = 0
    @ObservationIgnored private var historyGradeNumber: String?
    @ObservationIgnored private var cachedCourseCredits: [CommunityCourseCredit] = []
    private let loadCourseCredits: @MainActor () async -> [CommunityCourseCredit]

    init(
        initialCourse: CourseSummary, initialDetail: CourseDetail? = nil,
        service: any CourseDetailServicing,
        loadCourseCredits: @escaping @MainActor () async -> [CommunityCourseCredit]
    ) {
        self.initialCourse = initialCourse
        self.service = service
        self.loadCourseCredits = loadCourseCredits
        course = initialDetail
        if initialDetail != nil { status = .loaded }
    }

    var resolvedName: String {
        course?.name ?? initialCourse.name
    }

    var resolvedNumber: String {
        course?.number ?? initialCourse.number
    }

    var resolvedCreditText: String {
        guard let credit = localScheduleCredit ?? course?.credit ?? initialCourse.credit else {
            return "-"
        }
        if credit.rounded() == credit {
            return String(format: "%.0f", credit)
        }
        return String(format: "%.1f", credit)
    }

    private var localScheduleCredit: Double? {
        let number = resolvedNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = resolvedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let courses = cachedCourseCredits

        if !number.isEmpty,
            let course = courses.first(where: {
                $0.number.trimmingCharacters(in: .whitespacesAndNewlines) == number && $0.credit > 0
            })
        {
            return Double(course.credit)
        }

        if !name.isEmpty,
            let course = courses.first(where: {
                let candidateNumber = $0.number.trimmingCharacters(in: .whitespacesAndNewlines)
                return (number.isEmpty || candidateNumber.isEmpty)
                    && $0.name.trimmingCharacters(in: .whitespacesAndNewlines) == name
                    && $0.credit > 0
            })
        {
            return Double(course.credit)
        }

        return nil
    }

    var resolvedTeachersName: String {
        let value = course?.teachersName ?? initialCourse.teachersName
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var resolvedTeachersNumber: String {
        let value = course?.teachersNumber ?? initialCourse.teachersNumber
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var resolvedRate: Double {
        course?.rate ?? initialCourse.rate
    }

    var resolvedLikeNum: Int {
        course?.likeNum ?? initialCourse.likeNum
    }

    var resolvedCommentNum: Int {
        course?.commentNum ?? initialCourse.commentNum
    }

    var isCourseLiked: Bool {
        course?.like ?? false
    }
    var hasKnownLikeState: Bool { course != nil }

    var sharedMaterialsURL: URL? {
        courseExternalURL()
    }

    func bootstrapIfNeeded() async {
        await pendingOperations.bootstrapIfNeeded {
            cachedCourseCredits = await loadCourseCredits()
            guard !Task.isCancelled else { return false }
            if course != nil { await refreshComments() } else { await refresh() }
            return !Task.isCancelled && status != .idle && commentState.status != .idle
        }
    }

    /// 并行刷新课程详情和评论首屏。
    func refresh() async {
        let likeRevisionAtStart = likeRevision
        refreshGeneration &+= 1
        commentRefreshGeneration &+= 1
        let generation = refreshGeneration
        let commentsGeneration = commentRefreshGeneration
        let hadCourse = course != nil
        let previousStatus = status
        let previousCommentState = commentState
        if !hadCourse {
            status = .loading
        }
        resetCommentsForRefresh()

        async let courseRefresh: Void = { @MainActor [self] in
            let result = await CommunityDetailTasks.loadResult { [self] in
                try await service.fetchCourse(id: initialCourse.id)
            }
            guard refreshGeneration == generation else { return }
            handleCourseResult(
                result, previousStatus: previousStatus, likeRevisionAtStart: likeRevisionAtStart)
        }()
        async let commentRefresh: Void = { @MainActor [self] in
            let result = await CommunityDetailTasks.loadResult { [self] in
                try await service.fetchComments(courseID: initialCourse.id, page: nil)
            }
            guard commentRefreshGeneration == commentsGeneration else { return }
            handleCommentRefresh(result, previousState: previousCommentState)
        }()
        _ = await (courseRefresh, commentRefresh)
    }

    func refreshComments() async {
        commentRefreshGeneration &+= 1
        let generation = commentRefreshGeneration
        let previousState = commentState
        resetCommentsForRefresh()
        let result = await CommunityDetailTasks.loadResult { [self] in
            try await service.fetchComments(courseID: initialCourse.id, page: nil)
        }
        guard generation == commentRefreshGeneration else { return }
        handleCommentRefresh(result, previousState: previousState)
    }

    func loadMoreCommentsIfNeeded(currentComment: CommunityComment?) async {
        guard let currentComment, commentState.shouldLoadMore(currentID: currentComment.id) else {
            return
        }
        await loadMoreComments()
    }

    func retryCommentsIfNeeded() async {
        await CommunityDetailTasks.recoverComments(
            commentState, refresh: { await refreshComments() },
            loadMore: { await loadMoreComments() })
    }

    private func loadMoreComments() async {
        let generation = commentRefreshGeneration
        guard
            commentState.status == .loaded,
            !commentState.isLoadingMore,
            commentState.canLoadMore
        else {
            return
        }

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
                            courseID: self.initialCourse.id, page: $0)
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
            alert = AppAlert(title: "加载更多评论失败", error: error)
        }
    }

    func loadHistoryGradesIfNeeded() async {
        if historyGradeNumber != resolvedNumber.trimmingCharacters(in: .whitespacesAndNewlines) {
            await reloadHistoryGrades()
            return
        }
        switch historyGradeStatus {
        case .idle, .failed:
            break
        case .loading, .loaded:
            return
        }
        await reloadHistoryGrades()
    }

    func reloadHistoryGrades() async {
        historyGeneration &+= 1
        let generation = historyGeneration
        let number = resolvedNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        historyGradeNumber = number
        guard !number.isEmpty else {
            historyGradesAllowsDiagnostics = false
            historyGradeStatus = .failed("课程号为空，无法加载历史成绩。")
            return
        }

        historyGradesAllowsDiagnostics = true
        historyGradeStatus = .loading
        let result = await CommunityDetailTasks.loadResult { [self] in
            try await self.service.fetchCourseHistories(number: number)
        }

        guard historyGeneration == generation else { return }
        switch result {
        case .success(let grades):
            historyGrades = grades.sorted { lhs, rhs in
                lhs.term.localizedStandardCompare(rhs.term) == .orderedDescending
            }
            historyGradeStatus = .loaded
        case .failure(let error):
            if TaskCancellation.matches(error) {
                historyGradeStatus = historyGrades.isEmpty ? .idle : .loaded
                return
            }
            historyGradeStatus = .failed(error.localizedDescription)
        }
    }

    func likeCourse() async {
        guard hasKnownLikeState else { return }
        guard !likeResultNeedsReview else {
            alert = AppAlert(title: "点赞结果待确认", message: CommunityToggleOutcomeUnknown.reviewMessage)
            return
        }
        guard !isLikingCourse else { return }
        isLikingCourse = true
        defer { isLikingCourse = false }

        do {
            let result = try await service.like(objectID: "course\(initialCourse.id)")
            likeRevision &+= 1
            latestLikeResult = result
            if let course {
                self.course = course.updatingLike(result.like, likeNum: result.likeNum)
            }
        } catch {
            if error is CommunityToggleOutcomeUnknown {
                likeResultNeedsReview = true
                await refresh()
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

    func likeComment(_ comment: CommunityComment) async {
        guard !commentState.likesNeedingReview.contains(comment.id) else {
            alert = AppAlert(title: "点赞结果待确认", message: CommunityToggleOutcomeUnknown.reviewMessage)
            return
        }
        guard !likingCommentIDs.contains(comment.id) else { return }
        likingCommentIDs.insert(comment.id)
        defer { likingCommentIDs.remove(comment.id) }

        do {
            let result = try await service.like(objectID: "comment\(comment.id)")
            commentState.recordLike(result, for: comment.id)
        } catch {
            if error is CommunityToggleOutcomeUnknown {
                commentState.recordUncertainLike(for: comment.id)
                await refresh()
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

    func submitComment(
        text: String, anonymous: Bool, rate: Int?, target: CommunityCommentComposerTarget
    ) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            alert = AppAlert.userInput(title: "发送失败", message: "请输入评论内容。")
            return false
        }
        guard !isSubmittingComment else { return false }
        let submission = CommunityCommentSubmission(
            objectID: target.objectID, text: trimmed,
            anonymous: anonymous, replyObjectID: target.replyObjectID, replyUID: target.replyUID,
            rate: rate)
        guard !commentState.needsReview(submission) else {
            alert = AppAlert(
                title: "发送结果待确认", message: CommunityCreateOutcomeUnknown.commentReviewMessage)
            return false
        }
        if case .course = target, !(1...10).contains(rate ?? 0) {
            alert = AppAlert.userInput(title: "请选择评分", message: "课程评价需要选择 0.5 至 5 星评分。")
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
                anonymous: anonymous,
                rate: rate
            )
            let parent: CommunityComment?
            if case .comment(let mainComment, _) = target {
                parent = mainComment
            } else {
                parent = nil
            }
            commentState.recordCreated(created, replyingTo: parent)
            pendingOperations.enqueue { [weak self] in await self?.refresh() }
            return true
        } catch {
            if error is CommunityCreateOutcomeUnknown {
                commentState.recordUncertainSubmission(submission)
                alert = AppAlert(
                    title: "发送结果待确认", message: CommunityCreateOutcomeUnknown.commentReviewMessage)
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
            pendingOperations.enqueue { [weak self] in await self?.refresh() }
        } catch {
            if TaskCancellation.matches(error) { return }
            alert = AppAlert(title: "删除评论失败", error: error)
        }
    }

    /// 首屏详情与已确认的点赞结果共同更新当前课程状态。
    private func handleCourseResult(
        _ result: Result<CourseDetail, Error>, previousStatus: CourseDetailLoadStatus,
        likeRevisionAtStart: Int
    ) {
        switch result {
        case .success(let course):
            needsContentRefresh = false
            likeResultNeedsReview = false
            if likeRevision != likeRevisionAtStart, let latestLikeResult {
                self.course = course.updatingLike(
                    latestLikeResult.like, likeNum: latestLikeResult.likeNum)
            } else {
                self.course = course
                latestLikeResult = nil
            }
            status = .loaded
        case .failure(let error):
            if TaskCancellation.matches(error) {
                if course == nil {
                    status = previousStatus
                    if case .loading = previousStatus {
                        status = .idle
                    }
                } else {
                    status = .loaded
                }
                return
            }

            needsContentRefresh = true
            if course != nil {
                status = .loaded
                alert = AppAlert(title: "刷新课程详情失败", error: error)
                return
            }

            status = .failed(error.localizedDescription)
            alert = AppAlert(title: "加载课程详情失败", error: error)
        }
    }

    private func handleCommentRefresh(
        _ result: Result<[CommunityComment], Error>,
        previousState: CommunityCommentState
    ) {
        switch result {
        case .success(let comments):
            commentState.confirmRead(in: comments)
            commentState.applyFirstPage(
                commentState.applyingLocalChanges(to: comments, since: previousState.likeRevision))
            commentState.canLoadMore = !comments.isEmpty
            commentState.finishRefresh()
        case .failure(let error):
            let cancelled = TaskCancellation.matches(error)
            commentState.restoreFailedRefresh(
                previousState, failureStatus: cancelled ? nil : .failed(error.localizedDescription))
            if cancelled { return }
            alert = AppAlert(title: "加载评论失败", error: error)
        }
    }

    private func resetCommentsForRefresh() {
        commentState.status = .loading
        commentState.isLoadingMore = false
    }

    private func courseExternalURL() -> URL? {
        let name = resolvedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = resolvedNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !number.isEmpty else { return nil }

        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#[]@!$&'()*+,;=")

        guard
            let pathComponent = "\(name)-\(number)".addingPercentEncoding(
                withAllowedCharacters: allowed)
        else {
            return nil
        }

        let base = AppEndpoints.bit101OneDrive.absoluteString
        return URL(string: "\(base)/zh-CN/course/\(pathComponent)")
    }

}

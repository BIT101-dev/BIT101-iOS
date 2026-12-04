import BIT101TestSupport
import CommunityCore
import CommunityTransport
import Foundation
import Testing
import TransportCore

@testable import CourseFeature

@MainActor
struct CourseDetailTests {
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func courseLikeWaitsUsersConfirmedState(readFails: Bool) async throws {
        let service = Service()
        let latch = Latch()
        let viewModel = model(service)
        service.detailResult =
            readFails
            ? .failure(URLError(.timedOut)) : .success(Self.detail.updatingLike(true, likeNum: 9))
        service.firstDetailLatch = latch
        await viewModel.likeCourse()
        #expect(!viewModel.hasKnownLikeState && service.likedObjects.isEmpty)
        let loading = Task { await viewModel.refresh() }
        defer {
            loading.cancel()
            latch.resume()
        }
        try await latch.waitForEntry()
        await viewModel.likeCourse()
        #expect(service.likedObjects.isEmpty)
        latch.resume()
        await loading.value
        if readFails {
            await viewModel.likeCourse()
            #expect(!viewModel.hasKnownLikeState && service.likedObjects.isEmpty)
            service.detailResult = .success(Self.detail.updatingLike(true, likeNum: 9))
            await viewModel.refresh()
        }
        #expect(
            viewModel.hasKnownLikeState && viewModel.isCourseLiked && service.likedObjects.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func hydratedCourseStartsIndependentHistory() async throws {
        let service = Service()
        let latch = Latch()
        service.commentReadLatch = latch
        let resolved = try await CourseEvaluationRouteResolver(
            listService: service, detailService: service
        )
        .resolve(CourseNavigationRequest(courseID: Self.detail.id))
        let detail = try #require(resolved.preparedDetail)
        let viewModel = CourseDetailViewModel(
            initialCourse: try #require(resolved.preparedCourse), initialDetail: detail,
            service: service, loadCourseCredits: { [] })
        let loading = Task { await viewModel.bootstrapIfNeeded() }
        defer {
            loading.cancel()
            latch.resume()
        }
        try await latch.waitForEntry()
        await viewModel.loadHistoryGradesIfNeeded()
        #expect(service.detailCalls == 1 && service.historyNumbers == ["CS101"])
        #expect(
            viewModel.historyGradeStatus == .loaded && viewModel.commentState.status == .loading)
        latch.resume()
        await loading.value
        service.commentResult = .failure(URLError(.networkConnectionLost))
        await viewModel.refreshComments()
        #expect(viewModel.commentState.status != .loaded && service.detailCalls == 1)
        service.commentResult = .success([Self.comment(8)])
        await viewModel.refreshComments()
        #expect(viewModel.commentState.items.map(\.id) == [8] && service.detailCalls == 1)
        await viewModel.refresh()
        #expect(service.detailCalls == 2)
    }

    @Test(.timeLimit(.minutes(1))) func commentsAppearWhileCourseDetailsArePending() async throws {
        let service = Service()
        let latch = Latch()
        service.firstDetailLatch = latch
        service.commentResult = .success([Self.comment(1)])
        let viewModel = model(service)
        let loading = Task { await viewModel.refresh() }
        defer {
            loading.cancel()
            latch.resume()
        }
        try await latch.waitForEntry()
        try await waitForTestEvent { !service.commentRequests.isEmpty }
        #expect(
            viewModel.commentState.status == .loaded
                && viewModel.commentState.items.map(\.id) == [1])
        latch.resume()
        await loading.value
        #expect(viewModel.status == .loaded)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func uncertainLikesReadCommittedState(comment: Bool, readFails: Bool) async {
        let service = Service()
        let viewModel = model(service)
        let original = Self.comment(1)
        service.commentResult = .success([original])
        await viewModel.bootstrapIfNeeded()
        service.likeError = CommunityToggleOutcomeUnknown(
            underlying: URLError(.networkConnectionLost))
        service.detailResult = .success(Self.detail.updatingLike(true, likeNum: 9))
        service.commentResult = .success([original.updatingLike(true, likeNum: 9)])
        if readFails {
            if comment {
                service.commentResult = .failure(URLError(.timedOut))
            } else {
                service.detailResult = .failure(URLError(.timedOut))
            }
        }
        func toggle() async {
            if comment {
                await viewModel.likeComment(original)
            } else {
                await viewModel.likeCourse()
            }
        }
        await toggle()
        #expect(service.likedObjects.count == 1)
        if readFails {
            await toggle()
            #expect(service.likedObjects.count == 1)
            service.detailResult = .success(Self.detail.updatingLike(true, likeNum: 9))
            service.commentResult = .success([original.updatingLike(true, likeNum: 9)])
            await viewModel.refresh()
        }
        #expect(
            comment ? viewModel.commentState.items.first?.like == true : viewModel.isCourseLiked)
        service.likeError = nil
        await toggle()
        #expect(service.likedObjects.count == 2)
    }
    @Test(.timeLimit(.minutes(1)), arguments: ["CS101", "CS102", ""])
    func courseCreditsRespectKnownNumbers(number: String) async {
        let viewModel = CourseDetailViewModel(
            initialCourse: CourseSummary(detail: Self.detail), service: Service(),
            loadCourseCredits: { [CommunityCourseCredit(number: number, name: "操作系统", credit: 4)] })
        await viewModel.bootstrapIfNeeded()
        #expect(viewModel.resolvedCreditText == (number == "CS102" ? "3.5" : "4"))
    }
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func repeatedCommentPagesPreserveRetryCursor(stalled: Bool) async {
        let service = Service()
        service.commentResult = .success([Self.comment(1)])
        service.pages = [
            1: [Self.comment(1)], 2: [Self.comment(1)], 3: [Self.comment(stalled ? 1 : 2)],
        ]
        let viewModel = model(service)
        await viewModel.refresh()
        await viewModel.loadMoreCommentsIfNeeded(currentComment: viewModel.commentState.items.last)
        #expect(viewModel.commentState.items.map(\.id) == (stalled ? [1] : [1, 2]))
        #expect(viewModel.commentState.nextPage == 4 && !viewModel.commentState.isLoadingMore)
        #expect((viewModel.alert != nil) == stalled)
        if stalled {
            service.pages[4] = [Self.comment(2)]
            await viewModel.loadMoreCommentsIfNeeded(
                currentComment: viewModel.commentState.items.last)
            #expect(viewModel.commentState.items.map(\.id) == [1, 2])
        }
    }

    private static let detail = CourseDetail(
        id: 42, name: "操作系统", number: "CS101", credit: 3.5,
        likeNum: 1, commentNum: 2, rate: 8, teachersName: " 教师 ", teachersNumber: " T1 ",
        like: false)

    private final class Latch {
        var pending: CheckedContinuation<Void, Never>?
        func pause() async {
            await withCheckedContinuation { pending = $0 }
        }
        func waitForEntry() async throws {
            try await waitForTestEvent { pending != nil }
        }
        func resume() {
            pending?.resume()
            pending = nil
        }
    }

    private final class Service: CourseDetailServicing, CourseListServicing {
        func fetchCourses(search: String, page: Int) async throws -> [CourseSummary] {
            throw URLError(.unsupportedURL)
        }
        var detailResult: Result<CourseDetail, Error> = .success(CourseDetailTests.detail)
        var commentResult: Result<[CommunityComment], Error> = .success([])
        var historyResult: Result<[CourseHistoryGrade], Error> = .success([])
        var pages: [Int: [CommunityComment]] = [:]
        var detailCalls = 0
        var historyNumbers: [String] = []
        var commentRequests: [Int?] = []
        var likedObjects: [String] = []
        var submitted: (String, String, String?, Int?, Bool, Int?)?
        var submissionError: (any Error)?
        var submissionCount = 0
        var deletedCommentIDs: [Int] = []
        var deleteCommentError: (any Error)?
        var firstDetailLatch: Latch?
        var commentLatch: Latch?
        var commentReadLatch: Latch?
        var likeLatch: Latch?
        var likeError: (any Error)?
        var suspendRequests = false
        var enteredRequests: Set<String> = []
        var cancelledRequests: Set<String> = []
        private func pauseIfRequested(_ key: String) async throws {
            guard suspendRequests else { return }
            enteredRequests.insert(key)
            do { try await Task.sleep(for: .seconds(30)) } catch {
                cancelledRequests.insert(key)
                throw error
            }
        }
        func fetchCourse(id: Int) async throws -> CourseDetail {
            detailCalls += 1
            try await pauseIfRequested("body")
            let captured = detailResult
            if let latch = firstDetailLatch {
                firstDetailLatch = nil
                await latch.pause()
            }
            return try captured.get()
        }
        func fetchCourseHistories(number: String) async throws -> [CourseHistoryGrade] {
            historyNumbers.append(number)
            return try historyResult.get()
        }
        func fetchComments(courseID: Int, page: Int?) async throws -> [CommunityComment] {
            commentRequests.append(page)
            try await pauseIfRequested("comments")
            let captured =
                page.flatMap { pages[$0] }.map { Result<[CommunityComment], Error>.success($0) }
                ?? commentResult
            if let latch = commentReadLatch {
                commentReadLatch = nil
                await latch.pause()
            }
            return try captured.get()
        }
        func like(objectID: String) async throws -> CommunityLikeResult {
            likedObjects.append(objectID)
            if let latch = likeLatch {
                likeLatch = nil
                await latch.pause()
            }
            if let likeError { throw likeError }
            return CommunityLikeResult(like: true, likeNum: 9)
        }
        func createComment(
            objectID: String, text: String, replyObjectID: String?, replyUID: Int?, anonymous: Bool,
            rate: Int?
        ) async throws -> CommunityComment {
            submissionCount += 1
            submitted = (objectID, text, replyObjectID, replyUID, anonymous, rate)
            if let latch = commentLatch {
                commentLatch = nil
                await latch.pause()
            }
            try Task.checkCancellation()
            if let submissionError { throw submissionError }
            return CourseDetailTests.comment(9)
        }
        func deleteComment(id: Int) async throws {
            deletedCommentIDs.append(id)
            if let deleteCommentError { throw deleteCommentError }
        }
    }

    private static func comment(_ id: Int, sub: [CommunityComment] = [], userID: Int = 7)
        -> CommunityComment
    {
        let user = CommunityUser.placeholder(id: userID, nickname: userID == -1 ? "匿名用户" : "用户")
        return CommunityComment(
            id: id, obj: "course42", images: [], user: user, anonymous: userID == -1,
            createTime: "", updateTime: "", like: false, likeNum: 0, commentNum: sub.count,
            own: true,
            rate: 0, replyUser: user, replyObj: "", text: "评论", sub: sub)
    }

    private func model(_ service: Service) -> CourseDetailViewModel {
        CourseDetailViewModel(
            initialCourse: CourseSummary(detail: Self.detail), service: service,
            loadCourseCredits: { [CommunityCourseCredit(number: "CS101", name: "操作系统", credit: 4)] }
        )
    }

    @Test(.timeLimit(.minutes(1))) func confirmedCommentAppearsFailure() async throws {
        let service = Service()
        let failure = URLError(.notConnectedToInternet)
        service.detailResult = .failure(failure)
        service.commentResult = .failure(failure)
        let viewModel = model(service)
        #expect(
            await viewModel.submitComment(
                text: "评论", anonymous: false, rate: 6,
                target: .course(courseID: 42)))
        #expect(viewModel.commentState.items.count == 1 && viewModel.isSubmittingComment == false)
        try await waitForTestEvent { viewModel.commentState.needsRefresh }
        #expect(viewModel.commentState.items.count == 1 && viewModel.commentState.status == .loaded)
    }

    @Test(.timeLimit(.minutes(1))) func uncertainCommentStopsSubmission() async {
        let service = Service()
        service.submissionError = CommunityCreateOutcomeUnknown(
            underlying: URLError(.networkConnectionLost))
        let viewModel = model(service)
        #expect(
            await viewModel.submitComment(
                text: "评论", anonymous: false, rate: 6, target: .course(courseID: 42)) == false)
        service.submissionError = nil
        #expect(
            await viewModel.submitComment(
                text: "评论", anonymous: false, rate: 6, target: .course(courseID: 42)) == false)
        #expect(service.submissionCount == 1 && viewModel.alert?.title == "发送结果待确认")
        #expect(viewModel.alert?.message == CommunityCreateOutcomeUnknown.commentReviewMessage)
        await viewModel.refresh()
        #expect(
            await viewModel.submitComment(
                text: "评论", anonymous: false, rate: 6, target: .course(courseID: 42)) == false)
        #expect(
            await viewModel.submitComment(
                text: "新的评论", anonymous: false, rate: 6, target: .course(courseID: 42)))
        #expect(service.submissionCount == 2)
        viewModel.commentReview.acknowledge(
            .init(
                objectID: "course42", text: "评论", anonymous: false,
                replyObjectID: nil, replyUID: nil, rate: 6))
        #expect(
            await viewModel.submitComment(
                text: "评论", anonymous: false, rate: 6, target: .course(courseID: 42)))
        #expect(service.submissionCount == 3)
    }

    @Test(.timeLimit(.minutes(1))) func cancelledCommentSubmissionRetainsNewEditor() async throws {
        let service = Service()
        let latch = Latch()
        service.commentLatch = latch
        let viewModel = model(service)
        var editor = "first"
        let submission = Task {
            if await viewModel.submitComment(
                text: "first", anonymous: false, rate: 6, target: .course(courseID: 42))
            {
                editor = ""
            }
        }
        try await latch.waitForEntry()
        submission.cancel()
        editor = "reopened"
        latch.resume()
        await submission.value
        #expect(
            editor == "reopened" && viewModel.alert == nil && viewModel.isSubmittingComment == false
        )
        #expect(service.detailCalls == 0 && service.commentRequests.isEmpty)
        #expect(
            await viewModel.submitComment(
                text: "retry", anonymous: false, rate: 6, target: .course(courseID: 42)))
        try await waitForTestEvent { service.detailCalls == 1 }
        #expect(service.submitted?.1 == "retry" && service.detailCalls == 1)
    }

    @Test(.timeLimit(.minutes(1))) func cancellingCourseEntryCancelsRequests() async throws {
        let service = Service()
        service.suspendRequests = true
        let viewModel = model(service)
        let entry = Task { await viewModel.bootstrapIfNeeded() }
        try await waitForTestEvent { service.enteredRequests.count >= 2 }
        entry.cancel()
        await entry.value
        #expect(service.cancelledRequests == ["body", "comments"])
        #expect(
            viewModel.status == .idle && viewModel.commentState.status == .idle
                && viewModel.alert == nil)
        service.suspendRequests = false
        await viewModel.bootstrapIfNeeded()
        #expect(viewModel.status == .loaded && viewModel.commentState.status == .loaded)
        #expect(service.detailCalls == 2 && service.commentRequests.count == 2)
    }

    @Test(.timeLimit(.minutes(1))) func courseBootstrapRestoresCreditSource() async {
        let service = Service()
        service.commentResult = .success([Self.comment(1)])
        let viewModel = model(service)
        #expect(viewModel.resolvedCreditText == "3.5")
        await viewModel.bootstrapIfNeeded()
        await viewModel.bootstrapIfNeeded()
        #expect(service.detailCalls == 1 && service.commentRequests.count == 1)
        #expect(viewModel.status == .loaded && viewModel.commentState.status == .loaded)
        #expect(viewModel.resolvedCreditText == "4")
        #expect(viewModel.resolvedTeachersName == "教师" && viewModel.resolvedTeachersNumber == "T1")
        #expect(viewModel.resolvedRate == 8 && viewModel.sharedMaterialsURL != nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func commentRecoveryKeepsLoadedRows(pagination: Bool) async {
        let service = Service()
        let viewModel = model(service)
        service.commentResult = .success([Self.comment(1)])
        await viewModel.refreshComments()
        service.commentResult = .failure(URLError(.notConnectedToInternet))
        if pagination {
            await viewModel.loadMoreCommentsIfNeeded(
                currentComment: viewModel.commentState.items.last)
        } else {
            await viewModel.refreshComments()
        }
        #expect(
            viewModel.commentState.items.map(\.id) == [1]
                && viewModel.commentState.needsRefresh == !pagination)
        #expect((viewModel.commentState.paginationError != nil) == pagination)
        service.commentResult = .success([Self.comment(2)])
        await viewModel.retryCommentsIfNeeded()
        #expect(viewModel.commentState.items.map(\.id) == (pagination ? [1, 2] : [2]))
        #expect(
            !viewModel.commentState.needsRefresh && viewModel.commentState.paginationError == nil
                && service.detailCalls == 0)
        let requests = service.commentRequests.count
        await viewModel.retryCommentsIfNeeded()
        #expect(service.commentRequests.count == requests)
    }

    @Test(.timeLimit(.minutes(1))) func courseRefreshPreservesLoadedDataFailures() async {
        let service = Service()
        service.commentResult = .success([Self.comment(1)])
        let viewModel = model(service)
        await viewModel.refresh()
        service.detailResult = .failure(URLError(.notConnectedToInternet))
        service.commentResult = .failure(URLError(.notConnectedToInternet))
        await viewModel.refresh()
        #expect(viewModel.course == Self.detail)
        #expect(viewModel.status == .loaded)
        #expect(viewModel.alert != nil)
        #expect(viewModel.commentState.items == [Self.comment(1)])
        #expect(
            viewModel.commentState.status == .loaded && viewModel.commentState.nextPage == 1
                && viewModel.commentState.canLoadMore)
        #expect(viewModel.commentState.needsRefresh)
        viewModel.alert = nil
        service.detailResult = .failure(CancellationError())
        service.commentResult = .failure(CancellationError())
        await viewModel.refresh()
        #expect(viewModel.course == Self.detail)
        #expect(viewModel.alert == nil)
        #expect(viewModel.commentState.isLoadingMore == false)
        #expect(
            viewModel.commentState.items == [Self.comment(1)] && viewModel.commentState.canLoadMore)
        #expect(viewModel.commentState.needsRefresh)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func commentLikesConvergeReads(likeFinishesFirst: Bool, readFails: Bool) async throws {
        let service = Service()
        let comment = Self.comment(1, sub: [Self.comment(2)])
        service.commentResult = .success([comment])
        let viewModel = model(service)
        await viewModel.refresh()
        let readLatch = Latch()
        let likeLatch = Latch()
        service.commentReadLatch = readLatch
        service.likeLatch = likeLatch
        if readFails { service.commentResult = .failure(URLError(.timedOut)) }
        let refresh = Task { await viewModel.refresh() }
        try await readLatch.waitForEntry()
        let like = Task { await viewModel.likeComment(comment.sub[0]) }
        try await likeLatch.waitForEntry()
        if likeFinishesFirst {
            likeLatch.resume()
            await like.value
            readLatch.resume()
            await refresh.value
        } else {
            readLatch.resume()
            await refresh.value
            likeLatch.resume()
            await like.value
        }
        #expect(viewModel.commentState.items.first?.sub.first?.like == true)
        #expect(viewModel.commentState.items.first?.sub.first?.likeNum == 9)
        #expect(viewModel.commentState.status == .loaded && viewModel.likingCommentIDs.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func supersededCourseRefreshKeepsTheNewerDetail() async throws {
        let service = Service()
        let latch = Latch()
        service.firstDetailLatch = latch
        let viewModel = model(service)
        let old = Task { await viewModel.refresh() }
        try await latch.waitForEntry()
        service.detailResult = .success(Self.detail.updatingLike(true, likeNum: 77))
        await viewModel.refresh()
        latch.resume()
        await old.value
        #expect(viewModel.resolvedLikeNum == 77 && viewModel.isCourseLiked)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func successfulCourseLikeSurvivesOlderRead(likeStartsFirst: Bool) async throws {
        let service = Service()
        let detailLatch = Latch()
        let likeLatch = Latch()
        let viewModel = model(service)
        await viewModel.refresh()
        service.firstDetailLatch = detailLatch
        var like: Task<Void, Never>?
        if likeStartsFirst {
            service.likeLatch = likeLatch
            like = Task { await viewModel.likeCourse() }
            try await likeLatch.waitForEntry()
        }
        let refresh = Task { await viewModel.refresh() }
        try await detailLatch.waitForEntry()
        if let like {
            likeLatch.resume()
            await like.value
        } else {
            await viewModel.likeCourse()
        }
        #expect(viewModel.isCourseLiked && viewModel.resolvedLikeNum == 9)
        detailLatch.resume()
        await refresh.value
        #expect(viewModel.isCourseLiked && viewModel.resolvedLikeNum == 9)
        #expect(viewModel.resolvedName == Self.detail.name)
    }

    @Test(.timeLimit(.minutes(1))) func coursePagingDeduplicatesRetainsRetryPath() async {
        let service = Service()
        service.commentResult = .success([Self.comment(1), Self.comment(2)])
        service.pages[1] = [Self.comment(2), Self.comment(3)]
        service.pages[2] = []
        let viewModel = model(service)
        await viewModel.refresh()
        await viewModel.loadMoreCommentsIfNeeded(currentComment: viewModel.commentState.items.last)
        #expect(viewModel.commentState.items.map(\.id) == [1, 2, 3])
        await viewModel.loadMoreCommentsIfNeeded(currentComment: viewModel.commentState.items.last)
        #expect(viewModel.commentState.canLoadMore == false)
        service.historyResult = .failure(URLError(.timedOut))
        await viewModel.loadHistoryGradesIfNeeded()
        service.historyResult = .success([
            CourseHistoryGrade(term: "2025-2026-2", avgScore: 80, maxScore: 90, studentNum: 10),
            CourseHistoryGrade(term: "2026-2027-1", avgScore: 85, maxScore: 95, studentNum: 20),
        ])
        await viewModel.loadHistoryGradesIfNeeded()
        #expect(viewModel.historyGradeStatus == .loaded)
        #expect(viewModel.historyGrades.map(\.term) == ["2026-2027-1", "2025-2026-2"])
        service.historyResult = .failure(CancellationError())
        await viewModel.reloadHistoryGrades()
        #expect(viewModel.historyGradeStatus == .loaded && viewModel.historyGrades.count == 2)
        service.historyResult = .failure(URLError(.timedOut))
        await viewModel.reloadHistoryGrades()
        #expect(viewModel.historyGrades.count == 2 && viewModel.sharedMaterialsURL != nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [-1, 0, 7])
    func courseLikes(userID: Int) async {
        let service = Service()
        let child = Self.comment(2, userID: userID)
        let main = Self.comment(1, sub: [child])
        service.commentResult = .success([main])
        let viewModel = model(service)
        await viewModel.refresh()
        await viewModel.likeCourse()
        await viewModel.likeComment(child)
        #expect(viewModel.isCourseLiked && viewModel.resolvedLikeNum == 9)
        #expect(viewModel.commentState.items.first?.sub.first?.like == true)
        #expect(service.likedObjects == ["course42", "comment2"])
        #expect(
            await viewModel.submitComment(
                text: "  ", anonymous: false, rate: nil, target: .course(courseID: 42)) == false)
        #expect(service.submitted == nil)
        #expect(
            await viewModel.submitComment(
                text: " 回复 ", anonymous: true, rate: 8,
                target: .comment(mainComment: main, targetComment: child)))
        #expect(service.submitted?.0 == "comment1" && service.submitted?.1 == "回复")
        #expect(
            service.submitted?.2 == "comment2"
                && service.submitted?.3 == (userID == 0 ? nil : userID))
        #expect(service.submitted?.4 == true && service.submitted?.5 == 8)
        #expect(viewModel.isSubmittingComment == false)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [nil, 0, -1, 11] as [Int?])
    func courseReviewsRequireAnExplicitValidRating(_ rate: Int?) async {
        let service = Service()
        let viewModel = model(service)
        #expect(
            await viewModel.submitComment(
                text: "功能验收", anonymous: false, rate: rate, target: .course(courseID: 42)) == false)
        #expect(service.submitted == nil && viewModel.alert?.title == "请选择评分")
    }

    @Test(.timeLimit(.minutes(1)))
    func deleteOwnCourseCommentRemovesItem() async throws {
        let service = Service()
        let own = Self.comment(11)
        let other = CommunityComment(
            id: 12, obj: "course42", images: [], user: .placeholder(id: 9, nickname: "他人"),
            anonymous: false, createTime: "", updateTime: "", like: false, likeNum: 0,
            commentNum: 0, own: false, rate: 8, replyUser: .placeholder(id: 0, nickname: ""),
            replyObj: "", text: "他人评价", sub: [])
        service.commentResult = .success([own, other])
        let viewModel = model(service)
        await viewModel.refresh()
        await viewModel.deleteComment(other)
        #expect(service.deletedCommentIDs.isEmpty)
        service.commentResult = .success([other])
        await viewModel.deleteComment(own)
        #expect(service.deletedCommentIDs == [11])
        #expect(viewModel.commentState.items.map(\.id) == [12])
        #expect(viewModel.deletingCommentIDs.isEmpty)
    }
}

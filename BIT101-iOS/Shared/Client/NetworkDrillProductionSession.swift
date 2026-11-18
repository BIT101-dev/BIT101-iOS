#if DEBUG
import ClientCore
import CommunityCore
import CommunityTransport
import CourseFeature
import Foundation
import GalleryFeature
import MineFeature
import PaperFeature
import ScheduleInfrastructure
import TransportCore

@MainActor
enum NetworkDrillProductionSession {
    static func prepareReport(runID: String, dependencies: ReleaseNetworkDrillDependencies)
        async -> ReleaseNetworkDrillReport
    {
        let started = Date()
        var configuration: NetworkDrillCommunityConfiguration?
        var failures: [String] = []
        var stage: NetworkDrillPing = .myProfile
        do {
            let owner = dependencies.communityIdentity()
            let mine = dependencies.makeMine()
            let account = try await mine.fetchMyInfo()
            guard account.own, account.user.id > 0 else {
                throw URLError(.userAuthenticationRequired)
            }
            stage = .myFollowing
            let following = try await mine.fetchFollowings(page: 0)
            guard let target = following.first(where: { $0.id > 0 && $0.id != account.user.id })
            else { throw configurationError("关注验收需要一个已关注的用户") }
            let gallery = dependencies.makeGallery()
            var selectedPoster: CommunityPoster?
            var checkedPosters = Set<Int>()
            for kind in [GalleryFeedKind.hot, .newest] where selectedPoster == nil {
                stage = kind == .hot ? .galleryHot : .galleryNewest
                let feed = try await gallery.fetchFeed(kind: kind, page: nil)
                for candidate in feed.items.sorted(by: { $0.commentNum > $1.commentNum })
                where candidate.id > 0 && candidate.commentNum > 1
                    && checkedPosters.insert(candidate.id).inserted
                    && !NetworkDrillPaging.imageURLs(in: candidate.images).isEmpty
                {
                    do {
                        stage = .galleryComments
                        try await Self.verifyPosterComments(
                            gallery: gallery,
                            candidateID: candidate.id,
                            identity: dependencies.communityIdentity
                        )
                        selectedPoster = candidate
                        break
                    } catch is NetworkDrillPaging.SamplingError { continue }
                }
            }
            guard let poster = selectedPoster else {
                throw configurationError("帖子验收需要带图片和评论排序差异的对象")
            }
            let courses = dependencies.makeCourses()
            var selectedCourse: (id: Int, number: String)?
            for coursePage in 0..<5 where selectedCourse == nil {
                stage = .courseList
                let courseRows = try await courses.fetchCourses(search: "", page: coursePage)
                if courseRows.isEmpty { break }
                for row in courseRows.sorted(by: { $0.commentNum > $1.commentNum })
                where row.id > 0 && !row.number.isEmpty && row.commentNum > 1 {
                    stage = .courseHistory
                    let grades = try await courses.fetchCourseHistories(number: row.number)
                    guard (try? NetworkDrillPaging.checkCourseHistories(grades)) != nil else {
                        continue
                    }
                    stage = .courseComments
                    guard
                        try await Self.verifyCourseCandidate(
                            courses: courses, courseID: row.id,
                            identity: dependencies.communityIdentity)
                    else { continue }
                    selectedCourse = (row.id, row.number)
                    break
                }
            }
            guard let course = selectedCourse else {
                throw configurationError("课程验收需要带历史成绩且当前账号尚未评价的对象")
            }
            let papers = dependencies.makePapers()
            stage = .paperList
            let paperRows = try await papers.fetchPapers(search: nil, order: .newest, page: 0)
            var selectedPaper: Int?
            for row in paperRows where row.id > 0 {
                stage = .paperDetail
                let detail = try await papers.fetchPaper(id: row.id)
                if (try? NetworkDrillPaging.checkPaperContent(detail.content)) != nil {
                    selectedPaper = row.id
                    break
                }
            }
            guard let paper = selectedPaper else {
                throw configurationError("文章验收需要带可读正文及图片的对象")
            }
            guard dependencies.communityIdentity() == owner else { throw CancellationError() }
            configuration = .init(
                accountID: account.user.id, followTarget: target.id,
                presets: .init(
                    posterID: poster.id, courseID: course.id, courseNumber: course.number,
                    paperID: paper))
        } catch { failures.append("\(stage.rawValue)：\(error.localizedDescription)") }
        let report = ReleaseNetworkDrillReport(
            runID: runID, scope: .bit101, startedAt: started, finishedAt: Date(),
            passed: configuration != nil, failures: failures, authenticationBlockers: [],
            scheduleCache: nil,
            executedPings: [], skippedPings: [], coverageGaps: [],
            schoolSMSCoverage: "not_run",
            communityConfiguration: configuration)
        return ReleaseNetworkDrillReportStore.complete(report, writer: dependencies.writeReport)
    }

    private static func configurationError(_ message: String) -> NSError {
        NSError(
            domain: "BIT101.NetworkDrill.Configuration", code: 1,
            userInfo: [NSLocalizedDescriptionKey: message])
    }

    static func run() async throws -> [String] {
        let original = AppAccountSession.storage.communityCredentials
        var selected = original
        let client = HTTPClient(transport: NetworkSessionPool.productionCommunity)
        let session = CommunitySession(
            httpClient: client, baseURL: AppEndpoints.bit101,
            credentials: { selected }, refresh: { _ in throw MineServiceError.notLoggedIn })
        let mine = MineService(
            session: session, preferences: { AppCommunityDependencies.preferenceSnapshot })
        let first = try await mine.fetchMyInfo()
        guard first.own, first.user.id > 0 else { throw URLError(.cannotParseResponse) }
        var evidence = ["初始账号资料 ID：\(first.user.id)"]
        selected = CommunityCredentials(
            identity: .init(accountIdentifier: "community-drill-invalid", generation: 1),
            cookie: "bit101-drill-invalid-session")
        do {
            _ = try await mine.fetchMyInfo()
            throw URLError(.userAuthenticationRequired)
        } catch MineServiceError.notLoggedIn { evidence.append("无效凭据切换：认证拒绝") }
        selected = CommunityCredentials(
            identity: .init(
                accountIdentifier: original.identity.accountIdentifier, generation: 2),
            cookie: original.cookie)
        let restored = try await MineService(
            session: session, preferences: { AppCommunityDependencies.preferenceSnapshot }
        ).fetchMyInfo()
        guard restored.own, first.user.id == restored.user.id,
            original.identity == AppAccountSession.storage.communityCredentials.identity
        else { throw URLError(.cannotParseResponse) }
        evidence.append("恢复账号资料 ID：\(restored.user.id)")
        return evidence
    }

    static func school() -> ScheduleService {
        let state = AppSchoolSession.teachingCenter
        let api = BIT101APIClient(
            httpClient: HTTPClient(transport: NetworkSessionPool.productionSchoolCAS),
            noRedirectHTTPClient: HTTPClient(
                transport: NetworkSessionPool.productionSchoolCASManualRedirects))
        return ScheduleService(
            credentials: AppAccountSession.storage, crypto: AppScheduleServiceCrypto(),
            schoolSessionRestorer: AppScheduleSchoolSessionRestorer {
                try await LoginService(storage: AppAccountSession.storage, apiClient: api)
                    .restoreSchoolSession()
            },
            teachingCenterState: state, rawCourseResponseHandler: nil,
            transport: NetworkSessionPool.productionTeachingCenter,
            observer: HTTPClient.appObserver,
            nativeAuthenticator: AppNativeSchoolAuthentication.make(
                state: state, productionGuide: true))
    }

    private static func verifyPosterComments(
        gallery: any NetworkDrillGalleryServicing,
        candidateID: Int,
        identity: @escaping () -> CommunitySessionIdentity
    ) async throws {
        for order in CommunityCommentOrder.allCases {
            _ = try await NetworkDrillPaging.commentBatch(
                for: "poster\(candidateID)", order: order,
                currentIdentity: identity
            ) {
                let page = $0 == 0 ? nil : $0
                return try await gallery.fetchComments(
                    objectID: "poster\(candidateID)", order: order, page: page
                )
            }
        }
    }

    private static func verifyCourseCandidate(
        courses: any NetworkDrillCourseServicing,
        courseID: Int,
        identity: @escaping () -> CommunitySessionIdentity
    ) async throws -> Bool {
        let sampled: [CommunityComment]
        do {
            sampled = try await NetworkDrillPaging.commentPage(
                for: "course\(courseID)", order: .newest,
                currentIdentity: identity
            ) {
                try await courses.fetchComments(courseID: courseID, page: $0 == 0 ? nil : $0)
            }
        } catch is NetworkDrillPaging.SamplingError {
            return false
        }
        if sampled.contains(where: \.own) { return false }
        var page = 1
        var seen = Set(sampled.map(\.id))
        while page < NetworkDrillPaging.maximumSamplePages {
            let rows = try await courses.fetchComments(courseID: courseID, page: page)
            if rows.isEmpty { return true }
            if rows.contains(where: \.own) { return false }
            let added = Set(rows.map(\.id)).subtracting(seen)
            if added.isEmpty { return true }
            seen.formUnion(added)
            page += 1
        }
        return false
    }
}
#endif

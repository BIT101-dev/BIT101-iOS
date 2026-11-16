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
@Suite(.serialized)
struct FeatureCompositionTests {

    @Test func fixedColumnRowsContainScaledBodyText() {
        let values = ["长课程名称与完整的课程信息", "12345.6789"]
        let items = values.map {
            AppFixedColumnItem(text: $0, ratio: 1, font: .body, color: .primary)
        }
        func measured(_ view: AnyView, size: DynamicTypeSize) -> CGFloat {
            UIHostingController(rootView: view.environment(\.dynamicTypeSize, size))
                .sizeThatFits(in: CGSize(width: 320, height: 10_000)).height
        }
        let row = AnyView(
            AppFixedColumnRow(items: items, height: AppDesignSystem.Size.CompactRow.primaryHeight))
        let expandedTextHeight = values.reduce(CGFloat.zero) {
            $0 + measured(AnyView(Text($1).font(.body)), size: .accessibility5)
        }
        #expect(measured(row, size: .accessibility5) >= expandedTextHeight)
        #expect(
            measured(row, size: .large)
                >= measured(AnyView(Text(values[0]).font(.body)), size: .large))
    }

    @Test(.timeLimit(.minutes(1))) func repeatedAnimationFramesBudget() throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1))
        let first = renderer.image {
            UIColor.systemRed.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        let last = renderer.image {
            UIColor.systemBlue.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        let image = try #require(
            UIImage.animatedImage(
                with: Array(repeating: first, count: 9_999) + [last], duration: 100))
        #expect(image.images?.count == 10_000)
        let pixels = MediaDisplayBudget.pixelBytes(image)
        let bytes = MediaDisplayBudget.decodedBytes(image)
        #expect(bytes >= pixels + 80_000)
        let owner = UUID()
        let insufficient = MediaDisplayBudget(maximumBytes: pixels)
        #expect(insufficient.retain(image, owner: owner) == false && insufficient.usedBytes == 0)
        let sufficient = MediaDisplayBudget(maximumBytes: bytes)
        #expect(sufficient.retain(image, owner: owner) && sufficient.usedBytes == bytes)
        sufficient.release(owner: owner)
        #expect(sufficient.usedBytes == 0)
    }

    @Test(.timeLimit(.minutes(1))) func defaultMediaStorageEnforcesQuotaOnce() async throws {
        let domain = "BIT101Tests.shared-media-quota"
        let files = PreferenceMemoryFiles()
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let client = HTTPClient(transport: TraceTransport(), observer: nil)
        let media = AppMedia.makeEnvironment(
            previewStorage: MediaPreviewStorage(files: files), defaults: defaults,
            imageHTTPClient: client, avatarHTTPClient: client)
        media.cacheLimitMB = 1
        let scans = files.metadataScanCount
        await media.enforceCurrentLimit()
        #expect(files.metadataScanCount == scans + media.cacheDirectories.count)
    }

    final class StreamingMessages: GalleryMessageServicing {
        var growing = true, unread = 5, identifiers = Array((1...6).reversed())
        var acknowledgementIDs: [Int]?
        var recoveryFailure: (any Error)?
        private var hasAcknowledged = false
        var cursors: [Int?] = []
        func fetchMessageUnreadCounts() async throws -> GalleryMessageUnreadCounts {
            if growing && !cursors.isEmpty {
                identifiers.insert((identifiers.first ?? 0) + 1, at: 0)
                unread += 1
            }
            return .init(comment: unread)
        }
        func fetchMessages(type: GalleryMessageType, lastID: Int?) async throws -> [GalleryMessage]
        {
            cursors.append(lastID)
            if lastID == nil {
                if let acknowledgementIDs { identifiers = acknowledgementIDs }
                unread = 0
                hasAcknowledged = true
            } else if hasAcknowledged, let recoveryFailure {
                throw recoveryFailure
            }
            let rows = identifiers.filter { $0 < (lastID ?? Int.max) }.prefix(2).map {
                """
                {\"from_user\":{},\"id\":\($0),\"link_obj\":\"\",\"obj\":\"\",\"text\":\"messag\
                e\",\"update_time\":\"\"}
                """
            }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(
                [GalleryMessage].self, from: Data(("[" + rows.joined(separator: ",") + "]").utf8))
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func messageRecoveryBatchesPersistentWrites(interrupted: Bool) async throws {
        let domain = "BIT101Tests.message-recovery-writes"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defaults.removePersistentDomain(forName: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        let files = PreferenceMemoryFiles()
        let root = URL(fileURLWithPath: "/message-recovery-writes")
        let session = AppStorageSession(accountIdentifier: domain)
        let store = GalleryMessageReadStore(
            files: files, storageRoot: root, defaults: defaults, session: { session })
        let service = StreamingMessages()
        service.growing = false
        service.acknowledgementIDs = Array((1...2_000).reversed())
        if interrupted { service.recoveryFailure = URLError(.timedOut) }
        var saves = 0
        let observation = store.localSaves.sink { _ in saves += 1 }
        defer { withExtendedLifetime(observation) {} }
        let model = GalleryMessageViewModel(service: service, readStore: store)
        await model.refreshUnreadCounts()
        await model.refresh(type: .comment)
        if interrupted {
            #expect(store.pendingUnreadAfterID(for: .comment) == 6 && service.unread == 0)
            service.recoveryFailure = nil
            let reopened = GalleryMessageReadStore(
                files: files, storageRoot: root, defaults: defaults, session: { session })
            let retry = GalleryMessageViewModel(service: service, readStore: reopened)
            await retry.bootstrapIfNeeded()
            #expect(
                reopened.pendingUnreadAfterID(for: .comment) == nil
                    && reopened.unreadCount(for: .comment) == 1_999)
            #expect(
                reopened.isUnread(id: 7, for: .comment) && reopened.isUnread(id: 2, for: .comment))
        } else {
            #expect(
                model.state(for: .comment).status == .loaded
                    && store.pendingUnreadAfterID(for: .comment) == nil)
            #expect(store.unreadCount(for: .comment) == 1_999 && saves == 5)
        }
    }

    @Test(.timeLimit(.minutes(1))) func continuouslyGrowingMessagesRetainState() async throws {
        let domain = "BIT101Tests.streaming-messages"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defaults.removePersistentDomain(forName: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = GalleryMessageReadStore(
            files: PreferenceMemoryFiles(),
            storageRoot: URL(fileURLWithPath: "/streaming-messages"),
            defaults: defaults,
            session: { AppStorageSession(accountIdentifier: "streaming-messages") })
        let service = StreamingMessages()
        let model = GalleryMessageViewModel(service: service, readStore: store)
        await model.refreshUnreadCounts()
        await model.refresh(type: .comment)
        #expect(service.cursors == [Int.max, Int.max] && service.unread == 7)
        #expect(model.alert?.title == "消息状态同步受阻" && store.unreadCount(for: .comment) == 0)
        #expect(store.pendingUnreadAfterID(for: .comment) == nil)
        service.growing = false
        model.alert = nil
        await model.refreshSelectedType()
        #expect(model.state(for: .comment).status == .loaded && model.alert == nil)
        #expect(service.unread == 0 && store.unreadCount(for: .comment) == 7)
    }

    final class ScoreCache: ScoreCaching {
        func recover(rows: [ScoreRow], for session: AppStorageSession) async -> Date? { nil }
        var changes: AnyPublisher<AppStorageSession, Never> { Empty().eraseToAnyPublisher() }
        var loads = 0
        var rows = [
            ScoreRow(
                index: 0, headers: ["课程名称", "成绩", "开课学期", "课程性质"],
                values: ["composition-score", "90", "preset", "专业教育"])
        ]
        func loadSnapshot(for session: AppStorageSession?) async -> ScoreCacheSnapshot? {
            loads += 1
            return ScoreCacheSnapshot(rows: rows, updatedAt: Date(), detailedUpdatedAt: Date())
        }
        func save(rows: [ScoreRow], for session: AppStorageSession?) async -> Date? { nil }
        func saveDetailed(rows: [ScoreRow], for session: AppStorageSession?) async -> Date? { nil }
    }
    final class ScorePreferences: ScoreFilterPreferencesStoring {
        func reset() {}
        var changes: AnyPublisher<AppStorageSession, Never> { Empty().eraseToAnyPublisher() }
        var hasUnreadableSnapshot: Bool { false }
        func load() -> ScoreFilterPreferenceSnapshot? { nil }
        func save(
            selectedTerms: Set<String>, selectedCourseTypes: Set<String>, sortIndex: ScoreSortIndex,
            sortOrder: ScoreSortOrder
        ) -> Bool { true }
    }
    final class Scores: ScoreListServicing, TrustedTranscriptServicing {
        var schoolRequests = 0
        func startScoreChallenge() async throws -> BITLoginAuthenticationChallenge {
            schoolRequests += 1
            throw URLError(.notConnectedToInternet)
        }
        func fetchScores(detail: Bool, authenticatedBy challenge: BITLoginAuthenticationChallenge)
            async throws -> [ScoreRow]
        {
            schoolRequests += 1
            return []
        }
        func submitScoreCode(_ code: String, for challenge: BITLoginAuthenticationChallenge)
            async throws -> BITLoginAuthenticationChallenge
        {
            schoolRequests += 1
            return challenge
        }
        func fetchTrustedPages(onPage: TrustedTranscriptPageDelivery?) async throws
            -> TrustedTranscriptPages
        {
            schoolRequests += 1
            return .init([])
        }
        func submitTranscriptCode(_ code: String, for challenge: BITLoginAuthenticationChallenge)
            async throws -> BITLoginAuthenticationChallenge
        {
            schoolRequests += 1
            return challenge
        }
        func fetchTrustedPages(
            authenticatedBy challenge: BITLoginAuthenticationChallenge,
            onPage: TrustedTranscriptPageDelivery?
        ) async throws -> TrustedTranscriptPages {
            schoolRequests += 1
            return .init([])
        }
    }

    @Test(.timeLimit(.minutes(1))) func scoreFiltersInitializePreserveSelection() async throws {
        let suite = "BIT101.ScoreFilterInitialization"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = AppStorageSession(accountIdentifier: "composition-score")
        let preferences = ScoreFilterPreferenceStore(defaults: defaults, session: { session })
        let cache = ScoreCache()
        let rows = cache.rows
        cache.rows = []
        let course = ScoreCourseSummary(
            id: "pending", term: "preset", name: "pending", number: "pending", type: "必修",
            teacher: "", classroom: "", campus: "", description: "", creditText: "3",
            scheduleText: "", weeksText: "", hourText: "")
        let model = ScoreViewModel(
            service: Scores(), cacheStore: cache, preferenceStore: preferences,
            currentScoreCacheSession: { session },
            scheduleCoursesChanges: Empty().eraseToAnyPublisher(),
            loadScheduleCourses: { _ in ["preset": [course]] })
        await model.restoreCachedDataIfNeeded()
        model.setSortIndex(.score)
        #expect(model.selectedTerms == ["preset"] && model.availableCourseTypes.isEmpty)
        #expect(model.selectedCourseTypes.isEmpty && preferences.load() == nil)
        cache.rows = rows
        await model.applySyncedScores()
        #expect(model.filteredRows == rows && model.selectedCourseTypes == ["专业教育"])
        #expect(preferences.load()?.sortIndex == ScoreSortIndex.score.rawValue)
        model.toggleAllCourseTypes()
        await model.applySyncedScores()
        #expect(model.filteredRows.isEmpty && preferences.load()?.selectedCourseTypes == [])
    }

    @Test(.timeLimit(.minutes(1)))
    func scoreEntryRestoresSelectedCache() async throws {
        let selected = ScoreCache()
        let service = Scores()
        let viewModel = ScoreViewModel(
            service: service, cacheStore: selected, preferenceStore: ScorePreferences(),
            currentScoreCacheSession: { AppStorageSession(accountIdentifier: "composition-score") },
            scheduleCoursesChanges: Empty().eraseToAnyPublisher(), loadScheduleCourses: { _ in [:] }
        )
        var notice: String?
        try await host(
            ScoreListPage(
                viewModel: viewModel, transcriptService: service, onSearchCourse: { _ in }
            )
            .environment(\.appDiagnosticAlert, { notice = $0.message })
        ) {
            try await waitForTestEvent { !viewModel.filteredRows.isEmpty }
            #expect(viewModel.filteredRows.first?.courseName == "composition-score")
            viewModel.alert = .informational(title: "成绩已是最新", message: "本次获取结果与本地成绩完全一致。")
            try await waitForTestEvent { notice != nil }
            #expect(notice == "本次获取结果与本地成绩完全一致。")
        }
        #expect(selected.loads == 1)
        #expect(service.schoolRequests == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func mountedTranscriptPageUsesService() async throws {
        let first = Scores()
        let second = Scores()
        let selectedMedia = media()
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIHostingController(
            rootView: NavigationStack {
                TrustedTranscriptDestination(service: first).environment(selectedMedia)
            })
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await waitForTestEvent { first.schoolRequests != 0 }
        controller.rootView = NavigationStack {
            TrustedTranscriptDestination(service: second).environment(selectedMedia)
        }
        try await waitForTestEvent { second.schoolRequests != 0 }
        #expect(first.schoolRequests == 1)
        #expect(second.schoolRequests == 1)
        #expect(first.transcriptServiceIdentity != second.transcriptServiceIdentity)
    }

    final class CourseList: CourseListServicing {
        var requests: [String] = []

        func fetchCourses(search: String, page: Int) async throws -> [CourseSummary] {
            requests.append(search)
            return []
        }

        func waitForLookup() async throws {
            try await waitForTestEvent { requests.count >= 2 }
        }
    }

    struct OfflineTransport: HTTPTransport {
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            throw URLError(.notConnectedToInternet)
        }
    }

    func media() -> MediaEnvironment {
        let files = PreferenceMemoryFiles()
        let client = HTTPClient(transport: OfflineTransport(), observer: nil)
        return AppMedia.makeEnvironment(
            files: files, previewStorage: MediaPreviewStorage(files: files),
            defaults: AppFileDirectories.defaults,
            imageHTTPClient: client, avatarHTTPClient: client)
    }

    func dependencies(list: CourseList) -> CourseDependencies {
        let session = CommunitySession(
            httpClient: HTTPClient(transport: OfflineTransport(), observer: nil),
            baseURL: AppURL.required("https://example.invalid"),
            credentials: {
                CommunityCredentials(
                    identity: CommunitySessionIdentity(accountIdentifier: "composition-test"),
                    cookie: "preset")
            }, refresh: { _ in })
        return CourseDependencies(
            list: list, detail: CourseService(session: session),
            preferences: CommunityPreferences(
                snapshot: CommunityPreferenceSnapshot(
                    hideBots: false, hiddenUserIDs: [], hideAnonymous: false, useWebView: false,
                    hideMakeupOutliers: false), saveMakeupFilter: { _ in }), networkPath: .init(),
            loadCourseCredits: { [] })
    }

    @Test(.timeLimit(.minutes(1)))
    func courseEntryUsesConstructorComposition() async throws {
        let selected = CourseList()
        let surrounding = CourseList()
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIHostingController(
            rootView: NavigationStack {
                CourseEvaluationDestination(
                    dependencies: dependencies(list: selected), media: media(),
                    profiles: CommunityProfileDestination { AnyView(Text("profile \($0)")) },
                    request: .lookup(courseName: "课程", courseNumber: "COURSE-1"))
            }.environment(dependencies(list: surrounding)))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await selected.waitForLookup()
        #expect(Set(selected.requests) == ["课程", "COURSE-1"])
        #expect(surrounding.requests.isEmpty)
    }
    final class TraceTransport: HTTPTransport {
        var requests: [URLRequest] = []
        var response: ((URLRequest) throws -> Data)?
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            requests.append(request)
            if let response {
                let url = try #require(request.url)
                return (
                    try response(request),
                    try #require(
                        HTTPURLResponse(
                            url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                )
            }
            throw URLError(.notConnectedToInternet)
        }
        func waitForRequest(count: Int = 1) async throws {
            try await waitForTestEvent { requests.count >= count }
        }
    }

    func session(_ transport: TraceTransport) -> CommunitySession {
        CommunitySession(
            httpClient: HTTPClient(transport: transport, observer: nil),
            baseURL: AppURL.required("https://example.invalid"),
            credentials: {
                CommunityCredentials(
                    identity: CommunitySessionIdentity(accountIdentifier: "composition"),
                    cookie: "preset")
            },
            refresh: { _ in })
    }

    func preferences() -> CommunityPreferences {
        CommunityPreferences(
            snapshot: CommunityPreferenceSnapshot(
                hideBots: false, hiddenUserIDs: [], hideAnonymous: false,
                useWebView: false, hideMakeupOutliers: false), saveMakeupFilter: { _ in })
    }

    func gallery(
        _ transport: TraceTransport, identity: (() -> CommunitySessionIdentity)? = nil,
        webViewProvider: ((WKWebViewConfiguration) -> WKWebView)? = nil
    ) -> GalleryDependencies {
        let session = session(transport)
        let preferences = preferences()
        let service = GalleryService(session: session, preferences: { preferences.snapshot })
        return GalleryDependencies(
            webCredentials: .init(
                cookie: { session.fakeCookie },
                changes: session.credentialsChanges.map { _ in () }.eraseToAnyPublisher()),
            currentIdentity: identity ?? { session.currentCredentials.identity },
            feed: service, messageService: service, posterDetail: service, subscriptions: service,
            reporting: service, composer: service, images: service, preferences: preferences,
            messages: GalleryMessageReadStore(
                files: PreferenceMemoryFiles(),
                storageRoot: URL(fileURLWithPath: "/preference-sync"),
                defaults: AppFileDirectories.defaults,
                session: { AppStorageSession(accountIdentifier: "composition") }),
            drafts: ComposerDraftStore(
                files: PreferenceMemoryFiles(),
                applicationSupport: URL(fileURLWithPath: "/preference-sync"),
                session: { AppStorageSession(accountIdentifier: "composition") },
                prepareImageData: ComposerDraftImageCompressor.compress),
            networkPath: NetworkPathState(snapshot: NetworkPathSnapshot(status: .connected)),
            webViewProvider: webViewProvider)
    }

    func paper(_ transport: TraceTransport) -> PaperDependencies {
        let paperSession = session(transport)
        let service = PaperService(session: paperSession)
        return PaperDependencies(
            list: service, detail: service, composer: service,
            drafts: ComposerDraftStore(
                files: PreferenceMemoryFiles(),
                applicationSupport: URL(fileURLWithPath: "/paper-draft"),
                session: { AppStorageSession(accountIdentifier: "composition") },
                prepareImageData: { $0 }),
            networkPath: NetworkPathState(snapshot: NetworkPathSnapshot(status: .connected)),
            currentIdentity: { paperSession.currentCredentials.identity })
    }

    func mine(_ transport: TraceTransport) -> MineDependencies {
        let preferences = preferences()
        let service = MineService(
            session: session(transport), preferences: { preferences.snapshot })
        return MineDependencies(
            overview: service, profile: service, deletePoster: { _ in },
            networkPath: .init(snapshot: .init(status: .connected)))
    }

    func host<V: View>(
        _ view: V, navigation: Bool = true, prepare: ((UIViewController) -> Void)? = nil,
        operation: () async throws -> Void
    ) async throws {
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame =
            previousWindow.flatMap { $0.bounds.isEmpty ? nil : $0.bounds }
            ?? CGRect(x: 0, y: 0, width: 1024, height: 768)
        let controller = UIHostingController(
            rootView: Group {
                if navigation { NavigationStack { view } } else { view }
            }.environment(\.scenePhase, .active))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        prepare?(controller)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKeyAndVisible()
        }
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        window.layoutIfNeeded()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        try await operation()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        window.layoutIfNeeded()
    }
}

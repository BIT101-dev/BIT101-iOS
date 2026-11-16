#if DEBUG
import ClientCore
import CommunityCore
import CommunityTransport
import CourseFeature
import Foundation
import GalleryFeature
import MediaKit
import MineFeature
import PaperFeature
import ScheduleModels
import ScheduleDomain
import ScheduleInfrastructure
import ScoreDomain
import ScoreFeature
import ScoreInfrastructure
import TransportCore

// MARK: - Release network drill

@MainActor
final class ReleaseNetworkDrillRunner {
    static let executionLatch = NetworkDrillExecutionLatch()
    let dependencies: ReleaseNetworkDrillDependencies
    var failures: [String] = []
    var communitySessionAvailable = true
    var communityWriteEvidence: [String] = []
    var productionSessionEvidence: [String] = []
    var authenticationBlockers: [String] = []
    var scheduleCache: ScheduleCacheAuditSnapshot?
    var eclassDDL: EclassDDLAudit?
    var executedPings: [String] = []
    var skippedPings: [String] = []
    var coverageGaps: [String] = []
    var schoolSMSHandler: SchoolSMSCodeHandler?
    var schoolSMSSchedule: (any NetworkDrillScheduleServicing)?
    var smsSubmissions = 0
    var submittedSMSPurposes: [String] = []
    var verifiedSMSPings: [SchoolSMSPingEvidence] = []
    var authenticatedSchoolPings: [SchoolSMSPingEvidence] = []
    var requestedSMSPurposes: [String] = []
    var requestedScheduleTerm: String?
    var currentScheduleTerm: String?
    var validatedScheduleTerm: String?

    init(dependencies: ReleaseNetworkDrillDependencies = .init()) {
        self.dependencies = dependencies
    }

    func emit(_ message: String) { print(message) }

    func run(
        scope: NetworkDrillScope,
        runID: String = UUID().uuidString,
        capture: NetworkDrillCapture = .none,
        term requestedTerm: String? = nil,
        communityFollowTarget: Int? = nil,
        communityExpectedAccount: Int? = nil,
        communityRecoveryConfirmation: CommunityWriteRecoveryConfirmation? = nil,
        presets: NetworkDrillPresets? = nil,
        schoolSMSCodeHandler: SchoolSMSCodeHandler? = nil
    ) async -> ReleaseNetworkDrillReport {
        let startedAt = Date()
        let acquired = await Self.executionLatch.acquire()
        guard acquired && !Task.isCancelled else {
            if acquired { Self.executionLatch.release() }
            return ReleaseNetworkDrillReport(
                runID: runID, scope: scope, startedAt: startedAt, finishedAt: Date(),
                passed: false, failures: ["网络 Drill 排队已取消"], authenticationBlockers: [],
                scheduleCache: nil,
                executedPings: [], skippedPings: [], coverageGaps: ["执行已取消"],
                schoolSMSCoverage: "not_run",
                requiredPings: scope.requiredPings)
        }
        defer { Self.executionLatch.release() }
        failures = []
        communitySessionAvailable = true
        communityWriteEvidence = []
        productionSessionEvidence = []
        authenticationBlockers = []
        scheduleCache = nil
        eclassDDL = nil
        executedPings = []
        skippedPings = []
        coverageGaps = []
        smsSubmissions = 0
        submittedSMSPurposes = []
        verifiedSMSPings = []
        authenticatedSchoolPings = []
        requestedSMSPurposes = []
        let normalizedTerm = requestedTerm?.trimmingCharacters(in: .whitespacesAndNewlines)
        requestedScheduleTerm = normalizedTerm?.isEmpty == false ? normalizedTerm : nil
        currentScheduleTerm = nil
        validatedScheduleTerm = nil
        if let handler = schoolSMSCodeHandler {
            schoolSMSHandler = { [weak self] request in
                self?.requestedSMSPurposes.append(request.purpose)
                print("NETWORK_DRILL_SMS_REQUIRED purpose=\(request.purpose)")
                let code = try await handler(request)
                self?.smsSubmissions += 1
                self?.submittedSMSPurposes.append(request.purpose)
                return code
            }
        } else {
            schoolSMSHandler = nil
        }
        if AppFileDirectories.isRunningNetworkDrill {
            AppNativeSchoolAuthentication.drillSMSCodeHandler = schoolSMSHandler
        }
        defer {
            if AppFileDirectories.isRunningNetworkDrill {
                AppNativeSchoolAuthentication.drillSMSCodeHandler = nil
            }
            schoolSMSHandler = nil
            schoolSMSSchedule = nil
        }
        if capture == .communityPresets {
            return await NetworkDrillProductionSession.prepareReport(
                runID: runID, dependencies: dependencies)
        }

        if scope != .communityCleanup && scope != .communityWrites {
            do { try dependencies.clearRawCourseResponse() } catch {
                let area = Self.failureArea(for: scope)
                recordFailure("原始课表采样清理", error.localizedDescription, area: area, scope: scope)
                return await finishReport(runID: runID, scope: scope, startedAt: startedAt)
            }
        }

        if scope.includes(.authentication) {
            executedPings.append("community.login")
            print("NETWORK_DRILL_START name=community.login")
            let loginStartedAt = Date()
            do {
                let loginResult = try await captureNetworkRequests(
                    "community.login", required: true
                ) {
                    try await self.dependencies.checkLogin()
                }
                if let signedInStudentID = loginResult, !signedInStudentID.isEmpty {
                    print(
                        """
                        NETWORK_DRILL_PASS name=community.login elapsed=\
                        \(Self.duration(Date().timeIntervalSince(loginStartedAt)))
                        """
                    )
                } else {
                    communitySessionAvailable = false
                    recordFailure(
                        "community.login", "社区登录状态验证失败", area: .authentication, scope: scope)
                }
            } catch {
                communitySessionAvailable = false
                recordFailure(
                    "community.login", error.localizedDescription, area: .authentication,
                    scope: scope, elapsed: Date().timeIntervalSince(loginStartedAt))
            }
        }

        if scope == .communityWrites || scope == .communityCleanup {
            communityWriteEvidence =
                await ping(.communityWrites, area: .communityWrites, scope: scope) {
                    try await self.dependencies.communityWritePing(
                        runID, scope == .communityCleanup, communityFollowTarget,
                        communityExpectedAccount, presets, communityRecoveryConfirmation,
                        { images in
                            let urls = NetworkDrillPaging.imageURLs(in: images)
                            guard !urls.isEmpty else { throw URLError(.cannotParseResponse) }
                            self.executedPings.append(NetworkDrillPing.galleryImage.rawValue)
                            try await self.captureNetworkRequests(
                                NetworkDrillPing.galleryImage.rawValue,
                                required: true,
                                expectedParameters: NetworkDrillPaging.imageResourceParameters(
                                    urls)
                            ) {
                                try await self.fetchAllImages(urls: urls)
                            }
                        })
                } ?? []
            return await finishReport(runID: runID, scope: scope, startedAt: startedAt)
        }

        let gallery = dependencies.makeGallery()
        let mine = dependencies.makeMine()
        let messageOwner = dependencies.communityIdentity()
        let myInfo = await ping(.myProfile, area: .bit101, scope: scope) {
            try await mine.fetchMyInfo()
        }
        let courses = dependencies.makeCourses()
        await runSharedResources(scope: scope, gallery: gallery)
        let validatedPresets = presets.flatMap { $0.isValid ? $0 : nil }
        let gallerySearchText = await runGalleryDetails(
            scope: scope, gallery: gallery, validatedPresets: validatedPresets)
        await runGalleryFeeds(
            scope: scope, gallery: gallery, validatedPresets: validatedPresets,
            gallerySearchText: gallerySearchText,
            communityExpectedAccount: communityExpectedAccount, myInfo: myInfo,
            messageOwner: messageOwner)

        await runCoursePages(scope: scope, courses: courses, validatedPresets: validatedPresets)

        await runPaperPages(scope: scope, validatedPresets: validatedPresets)

        await runProfiles(scope: scope, mine: mine, myInfo: myInfo)

        await runTranscript(scope: scope)

        await runScheduleAndDDL(scope: scope, capture: capture, runID: runID)

        await runScoresAndUpdates(scope: scope, runID: runID)

        return await finishReport(runID: runID, scope: scope, startedAt: startedAt)
    }

    func runSharedResources(
        scope: NetworkDrillScope, gallery: any NetworkDrillGalleryServicing
    ) async {
        await runInParallel([
            {
                _ = await self.ping(.appAssociation, area: .bit101, scope: scope) {
                    let request = URLRequest(
                        url: Self.aasaURL, cachePolicy: .reloadIgnoringLocalCacheData,
                        timeoutInterval: 30)
                    return try Self.validateAASA(
                        try await self.dependencies.aasaHTTPClient.send(request))
                }
            },
            {
                _ = await self.ping(.shareIcon, area: .bit101, scope: scope) {
                    try await self.fetchImageCount(
                        urlString: "https://open.aihelpme.dev/share-icon.jpg")
                }
            },
            {
                _ = await self.ping(.feedbackPreflight, area: .bit101, scope: scope) {
                    var request = URLRequest(
                        url: AppEndpoints.feedbackReports)
                    request.httpMethod = "OPTIONS"
                    request.setValue("https://bit101.cn", forHTTPHeaderField: "Origin")
                    request.setValue(
                        "POST", forHTTPHeaderField: "Access-Control-Request-Method")
                    request.setValue(
                        "content-type", forHTTPHeaderField: "Access-Control-Request-Headers")
                    let response = try await self.dependencies.externalHTTPClient.send(
                        request, accepting: 200..<300)
                    let methods = Set(
                        (response.response.value(
                            forHTTPHeaderField: "Access-Control-Allow-Methods") ?? "")
                            .split(separator: ",").map {
                                $0.trimmingCharacters(in: .whitespaces).uppercased()
                            })
                    let headers = Set(
                        (response.response.value(
                            forHTTPHeaderField: "Access-Control-Allow-Headers") ?? "")
                            .split(separator: ",").map {
                                $0.trimmingCharacters(in: .whitespaces).lowercased()
                            })
                    guard response.response.statusCode == 204, response.data.isEmpty,
                        response.response.value(
                            forHTTPHeaderField: "Access-Control-Allow-Origin") == "*",
                        methods.contains("POST"), headers.contains("content-type")
                    else { throw URLError(.badServerResponse) }
                    return true
                }
            },
        ])
        // The Worker root intentionally redirects to the public gallery landing page.
        _ = await ping(.homeRedirect, area: .bit101, scope: scope) {
            try await self.fetchHTMLCount(
                urlString: "https://open.aihelpme.dev",
                expectedHost: "bit101.cn",
                initialHost: "open.aihelpme.dev"
            )
        }
        _ = await ping(.galleryNewest, area: .bit101, scope: scope) {
            try await NetworkDrillPaging.posterPage(
                order: .newest, currentIdentity: self.dependencies.communityIdentity
            ) { try await gallery.fetchFeed(kind: .newest, page: $0 == 0 ? nil : $0) }.items
        }
    }

    func runGalleryDetails(
        scope: NetworkDrillScope, gallery: any NetworkDrillGalleryServicing,
        validatedPresets: NetworkDrillPresets?
    ) async -> String {
        var gallerySearchText = ""
        if let preset = validatedPresets {
            await runInParallel([
                {
                    let detail = await self.ping(
                        .galleryDetail, area: .bit101, scope: scope,
                        expectedParameters: ["path": "/posters/\(preset.posterID)"]
                    ) {
                        let detail = try await gallery.fetchPoster(id: preset.posterID)
                        try NetworkDrillPaging.validateEntityIdentity(
                            expected: preset.posterID, actual: detail.id)
                        return detail
                    }
                    if let detail {
                        gallerySearchText = (detail.title.isEmpty ? detail.text : detail.title)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let images = NetworkDrillPaging.imageURLs(in: detail.images)
                        _ = await self.ping(
                            .galleryImage, area: .bit101, scope: scope,
                            expectedParameters: NetworkDrillPaging.imageResourceParameters(
                                images)
                        ) {
                            try await self.verifyGalleryImages(images)
                        }
                    } else {
                        self.recordSkip(
                            "gallery.image", "维护帖子详情读取失败", area: .bit101, scope: scope)
                    }
                },
                {
                    let objectID = "poster\(preset.posterID)"
                    _ = await self.ping(
                        .galleryComments, area: .bit101, scope: scope,
                        expectedParameters: ["obj": objectID]
                    ) {
                        try await self.fetchAllComments(gallery: gallery, objectID: objectID)
                    }
                },
            ])
            _ = await ping(
                .galleryWeb, area: .bit101, scope: scope,
                expectedParameters: ["path": "/gallery/\(preset.posterID)"]
            ) {
                try await self.fetchHTMLCount(
                    urlString: "https://open.aihelpme.dev/gallery/\(preset.posterID)",
                    expectedHost: "open.aihelpme.dev")
            }
        } else {
            let reason = "社区详情验收需要有效的维护对象配置 BIT101_NETWORK_DRILL_PRESETS"
            recordSkip("gallery.detail", reason, area: .bit101, scope: scope)
            recordSkip("gallery.comments", reason, area: .bit101, scope: scope)
            recordSkip("gallery.web", reason, area: .bit101, scope: scope)
            recordSkip("gallery.image", reason, area: .bit101, scope: scope)
        }
        return gallerySearchText
    }

    func runGalleryFeeds(
        scope: NetworkDrillScope, gallery: any NetworkDrillGalleryServicing,
        validatedPresets: NetworkDrillPresets?, gallerySearchText: String,
        communityExpectedAccount: Int?, myInfo: MineUserInfo?,
        messageOwner: CommunitySessionIdentity
    ) async {
        var galleryOperations: [@MainActor () async -> Void] = [
            {
                _ = await self.ping(.galleryFollowing, area: .bit101, scope: scope) {
                    try await NetworkDrillPaging.posterPage(
                        order: .newest, currentIdentity: self.dependencies.communityIdentity
                    ) { try await gallery.fetchFeed(kind: .follow, page: $0 == 0 ? nil : $0) }
                }
            },
            {
                _ = await self.ping(.galleryHot, area: .bit101, scope: scope) {
                    try await NetworkDrillPaging.batch(
                        currentIdentity: self.dependencies.communityIdentity
                    ) { try await gallery.fetchFeed(kind: .hot, page: $0 == 0 ? nil : $0) }
                }
            },
            {
                _ = await self.ping(.galleryRecommend, area: .bit101, scope: scope) {
                    try await NetworkDrillPaging.batch(
                        currentIdentity: self.dependencies.communityIdentity
                    ) { try await gallery.fetchRecommendPage(sourcePage: $0) }
                }
            },
            {
                _ = await self.ping(.galleryBots, area: .bit101, scope: scope) {
                    let sampled = try await NetworkDrillPaging.batch(
                        requiresContent: true,
                        currentIdentity: self.dependencies.communityIdentity
                    ) {
                        let batch = try await gallery.fetchBotFeed(startPage: $0)
                        try NetworkDrillPaging.checkBotPosters(batch.items)
                        return batch
                    }
                    guard !sampled.items.isEmpty else {
                        throw NetworkDrillPaging.SamplingError.insufficientSample(
                            "机器人验收需要有效的分类样本。")
                    }
                    return sampled
                }
            },
            {
                _ = await self.ping(.reportTypes, area: .bit101, scope: scope) {
                    try NetworkDrillPaging.checkedReportTypes(
                        try await gallery.fetchReportTypes())
                }
            },
            {
                _ = await self.ping(.galleryClaims, area: .bit101, scope: scope) {
                    try await gallery.fetchClaims()
                }
            },
            {
                _ = await self.ping(.gallerySubscriptions, area: .bit101, scope: scope) {
                    try await NetworkDrillPaging.arrayPage(
                        currentIdentity: self.dependencies.communityIdentity
                    ) { try await gallery.fetchSubscriptions(page: $0) }
                }
            },
            {
                _ = await self.ping(
                    .gallerySearch, area: .bit101, scope: scope,
                    expectedParameters: [
                        "search": gallerySearchText,
                        "excludedSearch": NetworkDrillPaging.excludedSearchText,
                    ]
                ) {
                    try await NetworkDrillPaging.posterSearch(
                        matching: validatedPresets?.posterID ?? 0, keyword: gallerySearchText,
                        currentIdentity: self.dependencies.communityIdentity
                    ) { order, text, page in
                        try await gallery.searchPosters(
                            query: GallerySearchQuery(text: text, order: order), page: page)
                    }
                }
            },
            {
                _ = await self.ping(.messageUnread, area: .bit101, scope: scope) {
                    try await gallery.fetchMessageUnreadCounts()
                }
            },
        ]
        for messageType in GalleryMessageType.allCases {
            galleryOperations.append { [messageType] in
                _ = await self.ping(.message(messageType), area: .bit101, scope: scope) {
                    guard let communityExpectedAccount, communityExpectedAccount > 0,
                        myInfo?.user.id == communityExpectedAccount,
                        messageOwner == self.dependencies.communityIdentity()
                    else {
                        throw NSError(
                            domain: "BIT101.NetworkDrill", code: 1,
                            userInfo: [
                                NSLocalizedDescriptionKey: "消息验收需要与指定的专用账号一致。读取消息会更新服务端未读状态。"
                            ])
                    }
                    return try await NetworkDrillPaging.messages(
                        currentIdentity: self.dependencies.communityIdentity
                    ) { try await gallery.fetchMessages(type: messageType, lastID: $0) }
                }
            }
        }
        await runInParallel(galleryOperations)
    }
}
#endif

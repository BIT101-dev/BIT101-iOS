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
import SchedulePorts
import ScoreDomain
import ScoreFeature
import ScoreInfrastructure
import ScorePorts
import TransportCore

// MARK: - Release network drill

@MainActor
final class ReleaseNetworkDrillRunner {
    private static let executionLatch = NetworkDrillExecutionLatch()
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
    var requestEvidence: [NetworkDrillRequestEvidence] = []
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
        requestEvidence = []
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

    private func runSharedResources(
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

    private func runGalleryDetails(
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

    private func runGalleryFeeds(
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

    private func runCoursePages(
        scope: NetworkDrillScope, courses: any NetworkDrillCourseServicing,
        validatedPresets: NetworkDrillPresets?
    ) async {
        _ = await ping(.courseList, area: .bit101, scope: scope) {
            try await NetworkDrillPaging.arrayPage(
                requiresContent: validatedPresets != nil,
                currentIdentity: self.dependencies.communityIdentity
            ) { try await courses.fetchCourses(search: "", page: $0) }
        }
        if let preset = validatedPresets {
            await runInParallel([
                {
                    _ = await self.ping(
                        .courseSearch, area: .bit101, scope: scope,
                        expectedParameters: [
                            "search": preset.courseNumber,
                            "excludedSearch": NetworkDrillPaging.excludedSearchText,
                        ]
                    ) {
                        try await NetworkDrillPaging.searchPage(
                            matching: preset.courseID, keyword: preset.courseNumber,
                            currentIdentity: self.dependencies.communityIdentity
                        ) { try await courses.fetchCourses(search: $0, page: $1) }
                    }
                },
                {
                    _ = await self.ping(
                        .courseDetail, area: .bit101, scope: scope,
                        expectedParameters: ["path": "/courses/\(preset.courseID)"]
                    ) {
                        let detail = try await courses.fetchCourse(id: preset.courseID)
                        try NetworkDrillPaging.validateEntityIdentity(
                            expected: preset.courseID, actual: detail.id)
                        guard detail.number == preset.courseNumber else {
                            throw URLError(.badServerResponse)
                        }
                        return detail
                    }
                },
                {
                    let objectID = "course\(preset.courseID)"
                    _ = await self.ping(
                        .courseComments, area: .bit101, scope: scope,
                        expectedParameters: ["obj": objectID]
                    ) {
                        try await self.fetchCourseComments(
                            courses: courses, courseID: preset.courseID, objectID: objectID
                        )
                    }
                },
                {
                    _ = await self.ping(
                        .courseHistory, area: .bit101, scope: scope,
                        expectedParameters: [
                            "path": "/courses/histories/\(preset.courseNumber)"
                        ]
                    ) {
                        let grades = try await courses.fetchCourseHistories(
                            number: preset.courseNumber)
                        try NetworkDrillPaging.checkCourseHistories(grades)
                        return grades
                    }
                },
                {
                    _ = await self.ping(
                        .courseWeb, area: .bit101, scope: scope,
                        expectedParameters: ["path": "/course/\(preset.courseID)"]
                    ) {
                        try await self.fetchHTMLCount(
                            urlString: "https://open.aihelpme.dev/course/\(preset.courseID)",
                            expectedHost: "open.aihelpme.dev")
                    }
                },
            ])
        } else {
            let reason = "社区详情验收需要有效的维护对象配置 BIT101_NETWORK_DRILL_PRESETS"
            recordSkip("course.search", reason, area: .bit101, scope: scope)
            recordSkip("course.detail", reason, area: .bit101, scope: scope)
            recordSkip("course.comments", reason, area: .bit101, scope: scope)
            recordSkip("course.history", reason, area: .bit101, scope: scope)
            recordSkip("course.web", reason, area: .bit101, scope: scope)
        }
    }

    private func runPaperPages(scope: NetworkDrillScope, validatedPresets: NetworkDrillPresets?)
        async
    {
        let papers = dependencies.makePapers()
        _ = await ping(.paperList, area: .bit101, scope: scope) {
            try await NetworkDrillPaging.paperPage(
                order: .newest, requiresContent: validatedPresets != nil,
                currentIdentity: self.dependencies.communityIdentity
            ) { try await papers.fetchPapers(search: nil, order: .newest, page: $0) }
        }
        if let preset = validatedPresets {
            await runInParallel([
                {
                    let detail = await self.ping(
                        .paperDetail, area: .bit101, scope: scope,
                        expectedParameters: ["path": "/papers/\(preset.paperID)"]
                    ) {
                        _ = try await papers.fetchPreviewMetadata(id: preset.paperID)
                        let detail = try await papers.fetchPaper(id: preset.paperID)
                        try NetworkDrillPaging.validateEntityIdentity(
                            expected: preset.paperID, actual: detail.id)
                        return (
                            images: try NetworkDrillPaging.checkPaperContent(detail.content),
                            title: detail.title
                        )
                    }
                    if let detail {
                        let keyword = detail.title.trimmingCharacters(
                            in: .whitespacesAndNewlines)
                        _ = await self.ping(
                            .paperSearch, area: .bit101, scope: scope,
                            expectedParameters: [
                                "search": keyword,
                                "excludedSearch": NetworkDrillPaging.excludedSearchText,
                            ]
                        ) {
                            try await self.searchPaperPage(
                                papers: papers, paperID: preset.paperID, keyword: keyword
                            )
                        }
                        _ = await self.ping(
                            .paperImage, area: .bit101, scope: scope,
                            expectedParameters: NetworkDrillPaging.imageResourceParameters(
                                detail.images)
                        ) {
                            try await self.fetchAllImages(urls: detail.images)
                        }
                    } else {
                        self.recordSkip(
                            "paper.search", "文章搜索采样需要维护对象的标题", area: .bit101, scope: scope)
                        self.recordSkip(
                            "paper.image", "文章正文采样需要可渲染的维护对象", area: .bit101, scope: scope)
                    }
                },
                {
                    let objectID = "paper\(preset.paperID)"
                    _ = await self.ping(
                        .paperComments, area: .bit101, scope: scope,
                        expectedParameters: ["obj": objectID]
                    ) {
                        try await self.fetchAllPaperComments(
                            papers: papers, paperID: preset.paperID, objectID: objectID
                        )
                    }
                },
                {
                    _ = await self.ping(
                        .paperWeb, area: .bit101, scope: scope,
                        expectedParameters: ["path": "/paper/\(preset.paperID)"]
                    ) {
                        try await self.fetchHTMLCount(
                            urlString: "https://open.aihelpme.dev/paper/\(preset.paperID)",
                            expectedHost: "open.aihelpme.dev")
                    }
                },
            ])
        } else {
            let reason = "社区详情验收需要有效的维护对象配置 BIT101_NETWORK_DRILL_PRESETS"
            recordSkip("paper.search", reason, area: .bit101, scope: scope)
            recordSkip("paper.detail", reason, area: .bit101, scope: scope)
            recordSkip("paper.image", reason, area: .bit101, scope: scope)
            recordSkip("paper.comments", reason, area: .bit101, scope: scope)
            recordSkip("paper.web", reason, area: .bit101, scope: scope)
        }
        await runInParallel(
            PaperSortOrder.allCases.map { order in
                {
                    _ = await self.ping(.paperSort(order), area: .bit101, scope: scope) {
                        try await NetworkDrillPaging.paperPage(
                            order: order, requiresOrderingEvidence: true,
                            currentIdentity: self.dependencies.communityIdentity
                        ) {
                            try await papers.fetchPapers(search: nil, order: order, page: $0)
                        }
                    }
                }
            })
    }

    private func runProfiles(
        scope: NetworkDrillScope, mine: any NetworkDrillMineServicing, myInfo: MineUserInfo?
    ) async {
        productionSessionEvidence =
            await ping(.productionSession, area: .bit101, scope: scope) {
                try await self.dependencies.productionSessionPing()
            } ?? []
        await runInParallel([
            {
                _ = await self.ping(.myFollowing, area: .bit101, scope: scope) {
                    try await NetworkDrillPaging.arrayPage(
                        currentIdentity: self.dependencies.communityIdentity
                    ) { try await mine.fetchFollowings(page: $0) }
                }
            },
            {
                _ = await self.ping(.myFollowers, area: .bit101, scope: scope) {
                    try await NetworkDrillPaging.arrayPage(
                        currentIdentity: self.dependencies.communityIdentity
                    ) { try await mine.fetchFollowers(page: $0) }
                }
            },
        ])
        if let myInfo {
            await runInParallel([
                {
                    _ = await self.ping(
                        .myPosts, area: .bit101, scope: scope, expectedParameters: ["uid": "0"]
                    ) {
                        try await NetworkDrillPaging.arrayPage(
                            currentIdentity: self.dependencies.communityIdentity
                        ) {
                            let posters = try await mine.fetchMyPosters(page: $0)
                            try NetworkDrillPaging.checkPosters(posters, for: myInfo.user.id)
                            return posters
                        }
                    }
                },
                {
                    _ = await self.ping(
                        .userProfile, area: .bit101, scope: scope,
                        expectedParameters: ["path": "/user/info/\(myInfo.user.id)"]
                    ) {
                        let detail = try await mine.fetchUserInfo(id: myInfo.user.id)
                        try NetworkDrillPaging.validateEntityIdentity(
                            expected: myInfo.user.id, actual: detail.user.id)
                        return detail
                    }
                },
                {
                    _ = await self.ping(
                        .userPosts, area: .bit101, scope: scope,
                        expectedParameters: ["uid": String(myInfo.user.id)]
                    ) {
                        try await NetworkDrillPaging.arrayPage(
                            currentIdentity: self.dependencies.communityIdentity
                        ) {
                            let posters = try await mine.fetchUserPosters(
                                userID: myInfo.user.id, page: $0)
                            try NetworkDrillPaging.checkPosters(posters, for: myInfo.user.id)
                            return posters
                        }
                    }
                },
            ])
        } else {
            recordSkip("profile.posts", "资料采样没有可用数据", area: .bit101, scope: scope)
            recordSkip("user.profile", "资料采样没有可用数据", area: .bit101, scope: scope)
            recordSkip("user.posts", "资料采样没有可用数据", area: .bit101, scope: scope)
        }
    }

    private func runTranscript(scope: NetworkDrillScope) async {
        // 可信成绩单采样位于学校相关流程的首段，模拟用户手动点击“申请可信成绩单”的路径。
        let transcriptService = dependencies.makeScores()
        _ = await ping(.transcript, area: .transcript, scope: scope) {
            let result: TrustedTranscriptPages
            do {
                result = try await transcriptService.fetchTrustedPages(onPage: nil)
            } catch ScoreServiceError.secondFactorRequired(let challenge) {
                guard !challenge.isCaptcha, let handler = self.schoolSMSHandler else {
                    throw ScoreServiceError.secondFactorRequired(challenge)
                }
                let code = try await handler(
                    SchoolSMSCodeRequest(
                        maskedPhone: challenge.maskedPhone ?? "", purpose: "jwb_cjd"))
                let authenticated = try await transcriptService.submitTranscriptCode(
                    code, for: challenge)
                result = try await transcriptService.fetchTrustedPages(
                    authenticatedBy: authenticated, onPage: nil)
            }
            if let failure = result.failure { throw failure }
            if let report = result.report {
                let retry = try await report.loadPages(
                    excluding: Set(result.pages.dropFirst().map(\.number)),
                    maximumBytes: TrustedTranscriptResourceLimits().maximumEncodedBytes)
                if let failure = retry.failure { throw failure }
                guard retry.pages.map(\.number) == [1] else {
                    throw ScoreServiceError.invalidResponse
                }
                _ = try Self.validateTranscriptPages(retry.pages.map(\.data))
            }
            return try Self.validateTranscriptPages(result.pages.map(\.data))
        }
    }

    private func runScheduleAndDDL(
        scope: NetworkDrillScope, capture: NetworkDrillCapture, runID: String
    ) async {
        var rawCourseResponseHandler: ((Data) -> Void)?
        if capture == .rawCourseResponse {
            rawCourseResponseHandler = { data in
                do { try self.dependencies.writeRawCourseResponse(data, runID) } catch {
                    self.recordFailure(
                        "原始课表采样写入", error.localizedDescription, area: .schedule, scope: scope)
                }
            }
        }
        let schedule = dependencies.makeSchedule(rawCourseResponseHandler)
        let productionSchedule = dependencies.makeProductionSchedule()
        schoolSMSSchedule = productionSchedule
        _ = await ping(.schoolSession, area: .schedule, scope: scope) {
            try await productionSchedule.fetchCurrentTermOnly()
        }
        schoolSMSSchedule = schedule
        _ = await ping(.teachingCenter, area: .schedule, scope: scope) {
            try await schedule.prepareTeachingAccess()
        }
        let currentTerm = await ping(.currentTerm, area: .schedule, scope: scope) {
            try await schedule.fetchCurrentTermOnly()
        }
        currentScheduleTerm = currentTerm
        _ = await ping(.termList, area: .schedule, scope: scope) {
            try await schedule.fetchAvailableTerms()
        }
        let term = requestedScheduleTerm ?? currentTerm
        if let term {
            let syncPayload = await ping(
                .scheduleSync, area: .schedule, scope: scope,
                expectedParameters: ["XNXQDM": term]
            ) {
                let payload = try await schedule.syncCourses(term: term)
                guard payload.term == term else { throw URLError(.badServerResponse) }
                try Self.validateCourseSyncPayload(payload)
                guard payload.courses.contains(where: { !$0.weeks.isEmpty }) else {
                    throw NetworkDrillPaging.SamplingError.insufficientSample(
                        "课表验收需要包含已排课程及实际周次的学期样本，请维护验收数据。")
                }
                return payload
            }
            validatedScheduleTerm = syncPayload?.term
            if capture == .scheduleCache, let syncPayload {
                scheduleCache = captureScheduleCache(from: syncPayload)
            }

            let campuses = await ping(.classroomCampuses, area: .schedule, scope: scope) {
                try await schedule.fetchCampuses()
            }
            if let campus = campuses?.sorted(by: { $0.code < $1.code }).first {
                let buildings = await ping(
                    .classroomBuildings, area: .schedule, scope: scope,
                    expectedParameters: ["XXXQDM": campus.code]
                ) {
                    let buildings = try await schedule.fetchBuildings(campusCode: campus.code)
                    try NetworkDrillPaging.checkBuildings(buildings, campusCode: campus.code)
                    return buildings
                }
                if let building = buildings?.sorted(by: { $0.id < $1.id }).first {
                    let termParts = term.split(separator: "-")
                    let queryDate = Date()
                    let selection = [
                        "XNXQDM": term, "JXLDM": building.id,
                        "RQ": ScheduleDateCodec.formatDate(queryDate),
                        "XQDM": termParts.last.map(String.init) ?? "",
                        "XNDM": termParts.dropLast().joined(separator: "-"),
                    ]
                    let classrooms = await ping(
                        .classroomOccupancy, area: .schedule, scope: scope,
                        expectedParameters: selection
                    ) {
                        try await self.fetchAndVerifyClassrooms(
                            schedule: schedule, buildingID: building.id,
                            term: term, queryDate: queryDate
                        )
                    }
                    if classrooms?.isEmpty == true {
                        coverageGaps.append("classroom.occupancy（所选教学楼返回空集合，空教室样本覆盖待补齐）")
                        print("NETWORK_DRILL_GAP name=classroom.occupancy reason=empty_sample")
                    }
                } else {
                    let reason = buildings == nil ? "教学楼采样没有可用数据" : "教学楼列表为空"
                    recordSkip("classroom.occupancy", reason, area: .schedule, scope: scope)
                }
            } else {
                let reason = campuses == nil ? "校区采样没有可用数据" : "校区列表为空"
                recordSkip("classroom.buildings", reason, area: .schedule, scope: scope)
                recordSkip("classroom.occupancy", reason, area: .schedule, scope: scope)
            }
        } else {
            let reason = "当前学期采样缺少可用学期"
            recordSkip("schedule.sync", reason, area: .schedule, scope: scope)
            recordSkip("classroom.campuses", reason, area: .schedule, scope: scope)
            recordSkip("classroom.buildings", reason, area: .schedule, scope: scope)
            recordSkip("classroom.occupancy", reason, area: .schedule, scope: scope)
        }
        let nativeEclass = await ping(.eclassAuthentication, area: .ddl, scope: scope) {
            let service = try self.dependencies.makeEclassSchedule()
            let result: EclassDDLResult
            if let handler = self.schoolSMSHandler {
                result = try await service.fetchEclassDDLEvents(schoolSMSCodeHandler: handler)
            } else {
                result = try await service.pingEclassEvents()
            }
            if let failure = result.failure { throw failure }
            return result
        }
        if let eclass = await ping(
            .eclassDDL, area: .ddl, scope: scope,
            operation: {
                let result: EclassDDLResult
                if let handler = self.schoolSMSHandler {
                    result = try await schedule.fetchEclassDDLEvents(
                        schoolSMSCodeHandler: handler)
                } else {
                    result = try await schedule.pingEclassEvents()
                }
                if let failure = result.failure { throw failure }
                return result
            })
        {
            let now = Date()
            let cache = await dependencies.loadScheduleCache()
            let retentionDays = min(max(cache.ddlAfterDay, 0), 30)
            let threshold = now.addingTimeInterval(TimeInterval(-retentionDays * 24 * 3600))
            eclassDDL = EclassDDLAudit(
                nativeAuthenticationVerified: nativeEclass != nil,
                courseCount: eclass.courseCount, activityCount: eclass.activityCount,
                activityTypes: eclass.activityTypes, deadlineCount: eclass.events.count,
                upcomingDeadlineCount: eclass.events.filter { $0.dueAt >= now }.count,
                recentDeadlineCount: eclass.events.filter {
                    $0.dueAt >= now.addingTimeInterval(-7 * 24 * 3600)
                }.count,
                homeworkWithoutDeadlineCount: eclass.homeworkWithoutDeadlineCount,
                retentionDays: retentionDays,
                visibleDeadlineCount: eclass.events.filter { $0.dueAt >= threshold }.count,
                cachedEclassCount: cache.ddlEvents.filter { $0.group == "eclass" }.count,
                earliestDeadline: eclass.events.first?.dueAt,
                latestDeadline: eclass.events.last?.dueAt)
        }
        let calendarURL = await ping(.lexueCalendar, area: .ddl, scope: scope) {
            if let handler = self.schoolSMSHandler {
                return try await schedule.refreshLexueCalendarURL(schoolSMSCodeHandler: handler)
            }
            return try await schedule.pingLexueCalendarURL()
        }
        if let calendarURL {
            _ = await ping(.lexueDDL, area: .ddl, scope: scope) {
                try await schedule.syncDDLEventsForPreflight(
                    existingEvents: [],
                    storedURL: calendarURL
                )
            }
        } else {
            recordSkip("lexue.ddl", "日历订阅地址采样没有可用数据", area: .ddl, scope: scope)
        }
    }

    private func runScoresAndUpdates(scope: NetworkDrillScope, runID: String) async {
        // 成绩页与可信成绩单同属学校网络链路；短信二次验证时记录为 AUTH_BLOCKED，
        // 区分认证阻塞与网络故障。
        let scoreService = dependencies.makeScores()
        let scoreChallenge = await ping(.scoreAuthentication, area: .school, scope: scope) {
            do {
                return try await scoreService.startScoreChallenge()
            } catch ScoreServiceError.secondFactorRequired(let challenge) {
                guard !challenge.isCaptcha, let handler = self.schoolSMSHandler else {
                    throw ScoreServiceError.secondFactorRequired(challenge)
                }
                let code = try await handler(
                    SchoolSMSCodeRequest(
                        maskedPhone: challenge.maskedPhone ?? "", purpose: "jwb"))
                return try await scoreService.submitScoreCode(code, for: challenge)
            }
        }
        if let scoreChallenge {
            let briefScores = await ping(.scoreBrief, area: .school, scope: scope) {
                try await scoreService.fetchScores(
                    detail: false, authenticatedBy: scoreChallenge)
            }
            _ = await ping(.scoreDetail, area: .school, scope: scope) {
                let detailed = try await scoreService.fetchScores(
                    detail: true, authenticatedBy: scoreChallenge)
                guard let briefScores else { throw URLError(.cannotParseResponse) }
                try NetworkDrillPaging.checkScores(brief: briefScores, detailed: detailed)
                return detailed
            }
        }

        await runInParallel([
            {
                _ = await self.ping(.appStoreUpdate, area: .bit101, scope: scope) {
                    try await self.fetchAppStoreLookup()
                }
            },
            {
                _ = await self.ping(.emergencyUpdate, area: .bit101, scope: scope) {
                    try await self.fetchEmergencyUpdate()
                }
            },
            {
                _ = await self.ping(.feedbackRecovery, area: .bit101, scope: scope) {
                    try await self.dependencies.feedbackPing(runID)
                }
            },
        ])
    }

}

#endif

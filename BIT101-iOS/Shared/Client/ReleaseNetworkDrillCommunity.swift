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

@MainActor
extension ReleaseNetworkDrillRunner {
    func runCoursePages(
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

    func runPaperPages(scope: NetworkDrillScope, validatedPresets: NetworkDrillPresets?)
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

    func runProfiles(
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

    func runTranscript(scope: NetworkDrillScope) async {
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

    func runScheduleAndDDL(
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
                _ = try await schedule.fetchTermCourses(term: term)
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

    func runScoresAndUpdates(scope: NetworkDrillScope, runID: String) async {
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
        _ = await ping(.scoreLab, area: .school, scope: scope) {
            try await scoreService.fetchLabScores()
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

import BIT101TestSupport
import ClientCore
import Combine
import Foundation
import ScoreDomain
import StorageCore
import Testing
import TransportCore

@testable import ScoreFeature
@testable import ScoreInfrastructure

@MainActor
struct ScoreLabGradesTests {
    private final class LabTransport: HTTPTransport {
        var requests: [URLRequest] = []
        var pages: [[String: Any]] = []
        var totalSize = 0

        func data(for request: URLRequest, maximumBytes: Int?) async throws -> (Data, URLResponse) {
            _ = maximumBytes
            return try await data(for: request)
        }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            requests.append(request)
            let url = try #require(request.url)
            if url.path.hasSuffix("/api/jxzxehall/cookies") {
                let data = try JSONSerialization.data(withJSONObject: [
                    "data": ["wengine_vpn_ticketwebvpn_bit_edu_cn": "vpn-ticket"]
                ])
                let http = try #require(
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (data, http)
            }
            if url.path.contains("/getAppConfig/sykpk-5516777468571471.do") {
                let data = try JSONSerialization.data(withJSONObject: ["MODULES": []])
                let http = try #require(
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
                return (data, http)
            }
            let bodyText = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let pageIndex = bodyText.contains("pageNumber=2") ? 1 : 0
            let rows = pageIndex < pages.count ? pages[pageIndex] : [:]
            let payload: [String: Any] = [
                "code": "0",
                "datas": [
                    "cxzdxsdsycjlb": [
                        "totalSize": totalSize,
                        "extParams": ["code": 1, "msg": "查询成功"],
                        "rows": rows["rows"] ?? [],
                    ]
                ],
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let http = try #require(
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (data, http)
        }
    }

    private final class FixedCredentials: SchoolCredentialsProviding {
        var currentStudentID = "1120241495"
        var currentPassword = "secret"
        var schoolSessionIdentity: SchoolSessionIdentity {
            SchoolSessionIdentity(accountIdentifier: currentStudentID, generation: 1)
        }
        func prepareSchoolCredentials() async throws {}
    }

    private struct FixedAuthenticator: SchoolServiceAuthenticating {
        let session: SchoolAuthenticatedSession
        func authenticate(_ target: SchoolServiceTarget) async throws -> SchoolAuthenticatedSession
        {
            #expect(target == .teachingCenter)
            return session
        }
    }

    private final class LabScoreServiceStub: ScoreListServicing {
        var detailedRows: [ScoreRow]
        var labItems: [ScoreLabItem]
        var failLabs = false

        init(detailedRows: [ScoreRow], labItems: [ScoreLabItem]) {
            self.detailedRows = detailedRows
            self.labItems = labItems
        }

        func startScoreChallenge() async throws -> BITLoginAuthenticationChallenge {
            BITLoginAuthenticationChallenge(
                challengeID: "lab-test", accessToken: "token", status: "authenticated",
                maskedPhone: nil, expiresIn: 300)
        }

        func fetchScores(
            detail: Bool, authenticatedBy challenge: BITLoginAuthenticationChallenge
        ) async throws -> [ScoreRow] {
            _ = (detail, challenge)
            return detailedRows
        }

        func fetchLabScores() async throws -> [ScoreLabItem] {
            if failLabs { throw URLError(.cannotConnectToHost) }
            return labItems
        }

        func submitScoreCode(
            _ code: String, for challenge: BITLoginAuthenticationChallenge
        ) async throws -> BITLoginAuthenticationChallenge {
            _ = code
            return challenge
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func labReaderFetchesDirectAndRelay(native: Bool) async throws {
        let credentials = FixedCredentials()
        let transport = LabTransport()
        transport.totalSize = 201
        let pageOneRows: [[String: Any]] = (0..<200).map { index in
            [
                "WID": "wid-\(index)",
                "XNXQDM": "2025-2026-1",
                "KCH": "100180061",
                "KCM": "大学物理实验 Ⅱ",
                "SYXMMC": index == 0 ? "雷达智能手势识别实验" : "实验项目\(index)",
                "ZCJ": index == 0 ? 97 : 94.5,
                "CJBZ": index == 0 ? "补做" : NSNull(),
            ]
        }
        transport.pages = [
            ["rows": pageOneRows],
            [
                "rows": [
                    [
                        "WID": "wid-200",
                        "XNXQDM": "2024-2025-2",
                        "KCH": "100180060",
                        "KCM": "大学物理实验Ⅰ",
                        "SYXMMC": "光的干涉 大物1",
                        "ZCJ": 0,
                        "CJBZ": NSNull(),
                    ]
                ]
            ],
        ]
        let client = HTTPClient(transport: transport, observer: nil)
        let authenticator: (any SchoolServiceAuthenticating)? =
            native
            ? FixedAuthenticator(
                session: SchoolAuthenticatedSession(
                    baseURL: SchoolServiceTarget.teachingCenter.baseURL,
                    cookieHeader: "route=1",
                    owner: credentials.schoolSessionIdentity))
            : nil
        let service = ScoreService(
            credentials: credentials,
            httpClient: client,
            sensitiveHTTPClient: client,
            endpointBaseURL: AppURL.required("https://login.preset.invalid"),
            nativeAuthenticator: authenticator,
            nativeHTTPClient: client,
            teachingCenterHTTPClient: client
        )
        let items = try await service.fetchLabScores()
        #expect(items.count == 201)
        #expect(items.first?.projectName == "雷达智能手势识别实验")
        #expect(items.first?.scoreText == "97" && items.first?.remark == "补做")
        #expect(items[1].scoreText == "94.5" && items[1].remark.isEmpty)
        #expect(items.last?.courseNumber == "100180060" && items.last?.scoreText == "0")
        if !native {
            let listRequest = try #require(transport.requests.last)
            #expect(
                listRequest.value(forHTTPHeaderField: "Cookie")
                    == "wengine_vpn_ticketwebvpn_bit_edu_cn=vpn-ticket")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func labItemsAttachWithoutDuplication() async throws {
        let domain = "BIT101ModulesTests.score.lab-integration"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defaults.removePersistentDomain(forName: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = AppStorageSession(accountIdentifier: "1120241495")
        let cache = ScoreCacheStore(
            files: ModuleScoreFiles(), storageRoot: URL(fileURLWithPath: "/score-lab"),
            defaults: defaults, session: { session })
        let preferences = ScoreFilterPreferenceStore(defaults: defaults, session: { session })

        let headers = ["课程编号", "课程名称", "成绩", "学分", "开课学期", "课程性质", "平均分"]
        let scoredPhysicsLab1 = ScoreRow(
            index: 0, headers: headers,
            values: ["100180080", "大学物理实验I", "85", "1", "2024-2025-2", "公共基础课程", "87.71"])
        let labItems = [
            ScoreLabItem(
                id: "1", term: "2024-2025-2", courseNumber: "100180060",
                courseName: "大学物理实验Ⅰ", projectName: "热机循环实验 大物1", scoreText: "94"),
            ScoreLabItem(
                id: "2", term: "2025-2026-1", courseNumber: "100180061",
                courseName: "大学物理实验 Ⅱ", projectName: "雷达智能手势识别实验", scoreText: "97"),
            ScoreLabItem(
                id: "3", term: "2025-2026-1", courseNumber: "100180061",
                courseName: "大学物理实验 Ⅱ", projectName: "弗兰克 赫兹实验 大物2", scoreText: "91"),
        ]
        let service = LabScoreServiceStub(detailedRows: [scoredPhysicsLab1], labItems: labItems)
        let scheduleByTerm: [String: [ScoreCourseSummary]] = [
            "2025-2026-1": [
                ScoreCourseSummary(
                    id: "sub-1", term: "2025-2026-1", name: "弗兰克 赫兹实验 大物2[28]", number: "",
                    type: "", teacher: "张力达", classroom: "物理实验203-204", campus: "良乡校区",
                    description: "", creditText: "-", scheduleText: "-", weeksText: "-",
                    hourText: "-"),
                ScoreCourseSummary(
                    id: "sub-2", term: "2025-2026-1", name: "光的偏振 大物2[25]", number: "",
                    type: "", teacher: "教师", classroom: "物理实验", campus: "良乡校区",
                    description: "", creditText: "-", scheduleText: "-", weeksText: "-",
                    hourText: "-"),
            ],
            "2026-2027-1": [
                ScoreCourseSummary(
                    id: "pending-normal", term: "2026-2027-1", name: "具身智能基础",
                    number: "100063181", type: "必修", teacher: "周志强", classroom: "理教楼",
                    campus: "良乡校区", description: "", creditText: "2", scheduleText: "-",
                    weeksText: "-", hourText: "32")
            ],
        ]

        let model = ScoreViewModel(
            service: service, cacheStore: cache, preferenceStore: preferences,
            currentScoreCacheSession: { session },
            scheduleCoursesChanges: Empty().eraseToAnyPublisher(),
            loadScheduleCourses: { _ in scheduleByTerm })
        #expect(await cache.saveDetailed(rows: [scoredPhysicsLab1]) != nil)
        await model.syncInitialScoresIfNeeded()

        #expect(model.summary.selectedCourseCount == 1)
        #expect(model.summary.totalCredit == 1)
        #expect(model.summary.weightedAverageScore == 85)
        #expect(model.labItems(for: scoredPhysicsLab1).map(\.projectName) == ["热机循环实验 大物1"])

        let pending = try #require(model.pendingCourses)
        #expect(pending.map(\.name) == ["具身智能基础", "大学物理实验 Ⅱ"])
        let partialLab = try #require(pending.first(where: { $0.number == "100180061" }))
        #expect(partialLab.labItems.count == 2)

        service.failLabs = true
        await model.refresh()
        #expect(model.labItems.count == 3)
        let cached = try #require(await cache.loadSnapshot(for: session))
        #expect(cached.labItems?.count == 3)
    }
}

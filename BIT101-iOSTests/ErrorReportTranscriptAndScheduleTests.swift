import ClientCore
import CommunityCore
import CommunityTransport
import CoreLocation
import DesignSystemKit
import GalleryFeature
import PaperFeature
import ScheduleDomain
import ScoreDomain
import SwiftUI
import TransportCore
import UIKit
import XCTest

@testable import BIT101_iOS
@testable import MapFeature
@testable import ScheduleFeature
@testable import ScheduleInfrastructure
@testable import ScoreFeature

extension ErrorReportAndScheduleGuideTests {
    @objc func testAutomaticWeekPositioningWeeks() {
        XCTAssertEqual(ScheduleAutomaticWeekGuide.clamped(-20), -12)
        XCTAssertEqual(ScheduleAutomaticWeekGuide.clamped(-12), -12)
        XCTAssertEqual(ScheduleAutomaticWeekGuide.clamped(8), 8)
        XCTAssertEqual(ScheduleAutomaticWeekGuide.clamped(20), 20)
        XCTAssertEqual(ScheduleAutomaticWeekGuide.clamped(25), 20)

        // 手动翻页支持超出学期与课程周数范围的周次。
    }

    @MainActor
    @objc func testUnpublishedSchedulePreservesMessage() throws {
        let data = Data(
            #"{"datas":{"cxxszhxqkb":{"extParams":{"code":3,"msg":"此学年学期的课表未发布"},"rows":[]}}}"#.utf8
        )
        let response = try JSONDecoder().decode(CourseResponse.self, from: data)
        XCTAssertTrue(response.datas.cxxszhxqkb.rows.isEmpty)
        XCTAssertEqual(response.datas.cxxszhxqkb.extParams?.code, 3)
        XCTAssertEqual(response.datas.cxxszhxqkb.extParams?.msg, "此学年学期的课表未发布")
        XCTAssertEqual(ScheduleService.schoolBusinessError(from: data), "此学年学期的课表未发布")
        XCTAssertTrue(
            ScheduleServiceError.schoolResponse("此学年学期的课表未发布").isUnpublishedCourseSchedule)
        XCTAssertFalse(
            ScheduleNotice.userInput(title: "课表暂未发布", message: "此学年学期的课表未发布").allowsDiagnostics)
    }

    @objc func testSecondFactorNoticeReporting() {
        let notice = ScheduleNotice.userInput(
            title: "需要短信验证",
            message: ScheduleServiceError.schoolSecondFactorRequired.localizedDescription
        )

        XCTAssertFalse(notice.allowsDiagnostics)
    }

    @objc func testCredentialFailureDoesReporting() {
        let alert = AppAlert.userInput(
            title: "学号或密码错误",
            message: LoginServiceError.invalidCredentials.localizedDescription
        )

        XCTAssertFalse(alert.allowsDiagnostics)
    }

    @objc func testUserInputAlertReporting() {
        let alert = AppAlert.userInput(title: "发布失败", message: "请至少添加 2 个标签。")

        XCTAssertFalse(alert.allowsDiagnostics)
    }

    @objc func testUserInputScheduleReporting() {
        let notice = ScheduleNotice.userInput(title: "验证码错误", message: "验证码不正确，请重试。")

        XCTAssertFalse(notice.allowsDiagnostics)
    }

    @objc func testDeniedLocationFailureReporting() {
        let denied = NSError(domain: kCLErrorDomain, code: CLError.Code.denied.rawValue)
        let wrapped = NSError(domain: "MapKit", code: 1, userInfo: [NSUnderlyingErrorKey: denied])
        let notice = CampusLocationFailureGuide.notice(for: wrapped)

        XCTAssertFalse(notice.allowsDiagnostics)
        XCTAssertEqual(notice.recoveryAction, .openAppSettings)
        let deep = (0..<20).reduce(denied) { underlying, _ in
            NSError(domain: "MapKit", code: 1, userInfo: [NSUnderlyingErrorKey: underlying])
        }
        XCTAssertEqual(
            CampusLocationFailureGuide.notice(for: deep).recoveryAction, .openAppSettings)
    }

    @MainActor
    @objc func testNetworkDiagnosisStopsAtCapturedAccount() async throws {
        for interruption in ["account", "community-generation", "school-generation", "cancel"] {
            var owner = NetworkDiagnosisRunner.Identity(
                community: .init(accountIdentifier: "A"),
                school: .init(accountIdentifier: "A", generation: 0))
            var waiting: CheckedContinuation<Void, Never>?
            var shouldWait = true
            var executed: Set<NetworkDiagnosisRunner.Step> = []
            let client = HTTPClient(transport: DiagnosticFailureTransport(), observer: nil)
            let session = CommunitySession(
                httpClient: client, baseURL: AppURL.required("https://example.invalid"),
                credentials: { .init(identity: owner.community, cookie: "preset") },
                refresh: { _ in })
            let dependencies = NetworkDiagnosisDependencies(
                identity: { owner },
                path: NetworkConnectionDescription(
                    networkPath: NetworkPathState(snapshot: .init(status: .disconnected))),
                httpClient: client,
                gallery: GalleryService(
                    session: session,
                    preferences: {
                        .init(
                            hideBots: false, hiddenUserIDs: [], hideAnonymous: false,
                            useWebView: false, hideMakeupOutliers: false)
                    }),
                paper: PaperService(session: session),
                school: NetworkDiagnosisSchool(
                    identity: { owner.school }, currentTerm: { "preset" }, syncCourses: { _ in },
                    ddl: { DDLSyncPayload(url: "", events: []) }),
                transcript: StubTrustedTranscriptService())
            let runner = NetworkDiagnosisRunner(
                dependencies: dependencies,
                diagnose: { step in
                    executed.insert(step)
                    if step == .currentTerm, shouldWait {
                        shouldWait = false
                        await withCheckedContinuation { waiting = $0 }
                    }
                    return step.title + "：通过"
                })
            let work = Task { await runner.run() }
            try await waitForTestEvent { waiting != nil && runner.completedCount >= 4 }
            switch interruption {
            case "account":
                owner = .init(
                    community: .init(accountIdentifier: "B"),
                    school: .init(accountIdentifier: "B", generation: 0))
            case "community-generation":
                owner = .init(
                    community: .init(accountIdentifier: "A", generation: 1), school: owner.school)
            case "school-generation":
                owner = .init(
                    community: owner.community, school: .init(accountIdentifier: "A", generation: 1)
                )
            default: work.cancel()
            }
            try XCTUnwrap(waiting).resume()
            let interrupted = await work.value
            XCTAssertNil(interrupted)
            XCTAssertFalse(runner.isRunning)
            XCTAssertEqual(runner.completedCount, 4)
            XCTAssertTrue(executed.isDisjoint(with: [.schedule, .ddl, .transcript]))
            executed = []
            let next = await runner.run()
            let resumed = try XCTUnwrap(next)
            XCTAssertEqual(resumed.results.count, runner.totalCount)
            XCTAssertEqual(executed, Set(NetworkDiagnosisRunner.Step.allCases))
            XCTAssertEqual(runner.completedCount, runner.totalCount)
        }
    }

    @MainActor
    @objc func testUserCancelledTranscriptReporting() async {
        let viewModel = TrustedTranscriptViewModel(service: StubTrustedTranscriptService())
        await viewModel.apply()

        viewModel.dismissChallenge()

        XCTAssertFalse(viewModel.allowsDiagnostics)
    }

    @MainActor
    @objc func testTranscriptSheetDismissalPreservesPages() async {
        let viewModel = TrustedTranscriptViewModel(service: StubTrustedTranscriptService())
        await viewModel.apply()
        XCTAssertNotNil(viewModel.verificationChallenge)
        await viewModel.submitVerificationCode("123456")
        XCTAssertEqual(viewModel.state, .loaded)
        XCTAssertEqual(viewModel.images.count, 1)
        XCTAssertNil(viewModel.verificationChallenge)

        viewModel.dismissChallenge()
        viewModel.dismissChallenge()
        await viewModel.applyIfNeeded()

        XCTAssertEqual(viewModel.state, .loaded)
        XCTAssertEqual(viewModel.images.count, 1)
        XCTAssertNil(viewModel.verificationChallenge)
        XCTAssertTrue(viewModel.allowsDiagnostics)
    }

    @MainActor
    @objc func testTranscriptVerifyPreservesChallenge() async {
        let viewModel = TrustedTranscriptViewModel(service: StubTrustedTranscriptService())
        await viewModel.apply()
        let challengeID = viewModel.verificationChallenge?.challengeID
        XCTAssertNotNil(challengeID)
        await viewModel.submitVerificationCode("000000")
        XCTAssertEqual(viewModel.verificationChallenge?.challengeID, challengeID)
        XCTAssertEqual(viewModel.verificationError, "验证码错误")
        XCTAssertEqual(viewModel.state, .idle)
        XCTAssertTrue(viewModel.images.isEmpty)
        XCTAssertFalse(viewModel.isSubmittingVerificationCode)
        await viewModel.submitVerificationCode("123456")
        XCTAssertNil(viewModel.verificationChallenge)
        XCTAssertNil(viewModel.verificationError)
        XCTAssertEqual(viewModel.state, .loaded)
        XCTAssertEqual(viewModel.images.count, 1)
    }

    @MainActor
    final class RecoverableTranscriptService: TrustedTranscriptServicing {
        let page: Data
        let mode: String
        var submissions = 0
        var initialRequests = 0
        var downloads = 0
        init(page: Data, mode: String) {
            self.page = page
            self.mode = mode
        }
        func fetchTrustedPages(onPage: TrustedTranscriptPageDelivery?) async throws
            -> TrustedTranscriptPages
        {
            initialRequests += 1
            throw ScoreServiceError.secondFactorRequired(
                .init(
                    challengeID: "preset", accessToken: "token", status: "waiting_sms",
                    maskedPhone: nil, expiresIn: 600))
        }
        func submitTranscriptCode(_ code: String, for challenge: BITLoginAuthenticationChallenge)
            async throws -> BITLoginAuthenticationChallenge
        {
            submissions += 1
            return .init(
                challengeID: challenge.challengeID, accessToken: challenge.accessToken,
                status: "authenticated", maskedPhone: nil, expiresIn: 600)
        }
        func fetchTrustedPages(
            authenticatedBy challenge: BITLoginAuthenticationChallenge,
            onPage: TrustedTranscriptPageDelivery?
        ) async throws -> TrustedTranscriptPages {
            downloads += 1
            if downloads == 1 {
                if mode == "download" { throw URLError(.networkConnectionLost) }
                if mode == "decode" { return .init([page, Data("damaged".utf8)]) }
                return .init(
                    pages: [.init(number: 2, data: page)], expectedPageCount: 2,
                    failure: URLError(.networkConnectionLost))
            }
            return .init([page, page])
        }
    }

    @MainActor
    @objc func testTranscriptDownloadRetryConsumesSms() async {
        for mode in ["download", "decode", "partial"] {
            let page = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).pngData { _ in }
            let service = RecoverableTranscriptService(page: page, mode: mode)
            let model = TrustedTranscriptViewModel(service: service)
            await model.apply()
            await model.submitVerificationCode("123456")
            XCTAssertNil(model.verificationChallenge)
            XCTAssertNil(model.verificationError)
            if mode == "download" {
                if case .failed = model.state {} else { XCTFail("Expected download retry") }
            } else {
                XCTAssertEqual(model.state, .loaded)
                XCTAssertEqual(model.images.count, 1)
                XCTAssertNotNil(model.deliveryWarning)
                XCTAssertEqual(model.pageNumbers, mode == "decode" ? [1] : [2])
            }
            model.prepareRetry()
            await model.applyIfNeeded()
            XCTAssertEqual(model.state, .loaded)
            XCTAssertEqual(model.images.count, 2)
            XCTAssertNil(model.deliveryWarning)
            XCTAssertEqual(service.submissions, 1)
            XCTAssertEqual(service.initialRequests, 1)
            XCTAssertEqual(service.downloads, 2)
        }
    }

    @MainActor
    final class RetryingTranscriptService: TrustedTranscriptServicing {
        let transcriptServiceIdentity: AnyHashable = UUID()
        let page: Data
        let returnsChallenge: Bool
        var requests = 0
        var pending: CheckedContinuation<Void, Never>?
        var cancelled = false
        init(page: Data, returnsChallenge: Bool) {
            self.page = page
            self.returnsChallenge = returnsChallenge
        }
        func fetchTrustedPages(onPage: TrustedTranscriptPageDelivery?) async throws
            -> TrustedTranscriptPages
        {
            requests += 1
            if requests == 1 { throw ScoreServiceError.queryFailed("preset") }
            if requests == 2 {
                await withCheckedContinuation { pending = $0 }
                cancelled = Task.isCancelled
                if returnsChallenge {
                    throw ScoreServiceError.secondFactorRequired(
                        .init(
                            challengeID: "preset", accessToken: "preset",
                            status: "waiting_sms", maskedPhone: nil, expiresIn: 60))
                }
            }
            return .init([page])
        }
        func submitTranscriptCode(_ code: String, for challenge: BITLoginAuthenticationChallenge)
            async throws -> BITLoginAuthenticationChallenge
        { return challenge }
        func fetchTrustedPages(
            authenticatedBy challenge: BITLoginAuthenticationChallenge,
            onPage: TrustedTranscriptPageDelivery?
        ) async throws -> TrustedTranscriptPages { .init([page]) }
    }

    @MainActor
    @objc func testTranscriptRetryCancelRetiresImages() async throws {
        for returnsChallenge in [false, true] {
            let page = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).pngData { _ in }
            let service = RetryingTranscriptService(page: page, returnsChallenge: returnsChallenge)
            let model = TrustedTranscriptViewModel(service: service)
            await model.applyIfNeeded()
            guard case .failed = model.state else {
                XCTFail("Expected initial failure")
                continue
            }
            model.prepareRetry()
            let retry = Task { await model.applyIfNeeded() }
            try await waitForTestEvent { service.pending != nil }
            retry.cancel()
            service.pending?.resume()
            await retry.value
            XCTAssertTrue(service.cancelled)
            XCTAssertEqual(model.state, .idle)
            XCTAssertTrue(model.images.isEmpty)
            XCTAssertNil(model.verificationChallenge)
            await model.applyIfNeeded()
            XCTAssertEqual(model.state, .loaded)
            XCTAssertEqual(service.requests, 3)
        }
    }

    struct TranscriptPageService: TrustedTranscriptServicing {
        let transcriptServiceIdentity: AnyHashable = UUID()
        let pages: [Data]
        func fetchTrustedPages(onPage: TrustedTranscriptPageDelivery?) async throws
            -> TrustedTranscriptPages
        { .init(pages) }
        func submitTranscriptCode(_ code: String, for challenge: BITLoginAuthenticationChallenge)
            async throws -> BITLoginAuthenticationChallenge
        { return challenge }
        func fetchTrustedPages(
            authenticatedBy challenge: BITLoginAuthenticationChallenge,
            onPage: TrustedTranscriptPageDelivery?
        ) async throws -> TrustedTranscriptPages { .init(pages) }
    }

    struct StubTrustedTranscriptService: TrustedTranscriptServicing {
        let transcriptServiceIdentity: AnyHashable = UUID()
        func fetchTrustedPages(onPage: TrustedTranscriptPageDelivery?) async throws
            -> TrustedTranscriptPages
        {
            throw ScoreServiceError.secondFactorRequired(
                BITLoginAuthenticationChallenge(
                    challengeID: "test-transcript", accessToken: "test-token",
                    status: "sms_required",
                    maskedPhone: "138****0000", expiresIn: 600
                ))
        }

        func submitTranscriptCode(_ code: String, for challenge: BITLoginAuthenticationChallenge)
            async throws -> BITLoginAuthenticationChallenge
        {
            guard code == "123456" else { throw ScoreServiceError.queryFailed("验证码错误") }
            return challenge
        }
        func fetchTrustedPages(
            authenticatedBy challenge: BITLoginAuthenticationChallenge,
            onPage: TrustedTranscriptPageDelivery?
        ) async throws -> TrustedTranscriptPages {
            .init([UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).pngData { _ in }])
        }
    }

    func course(id: String, name: String) -> CourseRecord {
        CourseRecord(
            id: id, term: "2024-2025-1", name: name, teacher: "教师", classroom: "教室",
            description: "", weeks: [1, 2], weekday: 1, startSection: 1, endSection: 2,
            campus: "", number: id, credit: 1, hour: 16, type: "", category: "", department: "")
    }

    @MainActor
    @objc func testSanitizedReportRetainsSafeMetadata() async throws {
        let account = DiagnosticAccount()
        let store = NetworkDiagnosticStore(currentIdentity: { account.identity })
        let cases: [(String, String, [String: String], String?)] = [
            (
                "https://sso.bit.edu.cn/cas/login",
                "<span id='login-error-code'>1320007</span>",
                [
                    "content-type": "text/html; charset=utf-8",
                    "Location": "https://sso.bit.edu.cn/students/2026123456?ticket=SECRET_ST",
                    "Set-Cookie": "CASTGC=SECRET_COOKIE",
                ],
                "cas:1320007"
            ),
            (
                "https://sso.bit.edu.cn/cas/sms",
                "<form id='secondSmsLoginForm' action='/cas/login'><p id='login-page-flowkey'>"
                    + "flow</p><p id='user-object-id'>u1</p></form>",
                ["Server": "nginx"],
                "cas:second-factor"
            ),
            (
                "https://sso.bit.edu.cn/api/sms",
                #"{"code":412,"data":{"errorCode":8000068}}"#,
                ["X-Secret-Token": "SECRET_HEADER"],
                "json:412/8000068"
            ),
            (
                "https://sso.bit.edu.cn/api/bool",
                #"{"code":true}"#,
                [:],
                nil
            ),
        ]
        for (urlString, body, headers, expectedCode) in cases {
            let url = try XCTUnwrap(URL(string: urlString))
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: headers))
            await store.record(
                owner: account.identity, request: URLRequest(url: url), data: Data(body.utf8),
                response: response, error: nil, elapsed: 0.02)
            let recent = await store.recent()
            let recorded = try XCTUnwrap(recent.last)
            XCTAssertEqual(recorded.responseBytes, body.utf8.count)
            XCTAssertEqual(recorded.upstreamCode, expectedCode)
        }
        let rootError = NSError(
            domain: "InnerDomain", code: -1001,
            userInfo: [NSLocalizedDescriptionKey: "2026123456 个人隐私文本"])
        let wrappedError = NSError(
            domain: "OuterDomain", code: 401, userInfo: [NSUnderlyingErrorKey: rootError])
        var submitted: ErrorReportPayload?
        let viewModel = ErrorReportViewModel(
            alert: AppAlert(title: "请求失败", message: "请重试", underlyingError: wrappedError),
            submitReport: { submitted = $0 })
        viewModel.mode = .sanitized
        viewModel.diagnostics = await store.recent()
        let ok = await viewModel.submit()
        XCTAssertTrue(ok)
        let payload = try XCTUnwrap(submitted)
        XCTAssertEqual(payload.errorChain?.count, 2)
        XCTAssertEqual(payload.errorChain?.contains { $0.contains("OuterDomain:401") }, true)
        XCTAssertEqual(payload.errorChain?.contains { $0.contains("InnerDomain:-1001") }, true)
        XCTAssertEqual(payload.errorChain?.contains { $0.contains("2026123456") }, false)
        let first = try XCTUnwrap(payload.diagnostics.first)
        XCTAssertNil(first.responseBody)
        XCTAssertEqual(first.upstreamCode, "cas:1320007")
        XCTAssertEqual(first.responseHeaders["Content-Type"], "text/html; charset=utf-8")
        XCTAssertNil(first.responseHeaders["Set-Cookie"])
        let sanitizedLocation = try XCTUnwrap(first.responseHeaders["Location"])
        XCTAssertFalse(sanitizedLocation.contains("SECRET_ST"))
        XCTAssertFalse(sanitizedLocation.contains("2026123456"))
        XCTAssertEqual(FeedbackDeviceContext.orientationLabel(.portrait), "portrait")
        XCTAssertEqual(FeedbackDeviceContext.orientationLabel(.landscapeLeft), "landscapeLeft")
        let legacyText =
            #"{"locale":"zh_CN","timeZone":"Asia/Shanghai","#
            + #""interfaceStyle":"light","networkStatus":"Wi-Fi"}"#
        let decodedContext = try JSONDecoder().decode(
            FeedbackDeviceContext.self, from: Data(legacyText.utf8))
        XCTAssertEqual(decodedContext.orientation, "unknown")
        XCTAssertFalse(decodedContext.virtualNetworkLikely)
        for relativeLocation in [
            "//path?foo=bar#frag",
            "///path?2026123456=bar#frag",
            "/cas/login?foo=bar baz#frag",
        ] {
            let redacted = ErrorReportRedactor.sanitizedResponseHeaders(
                ["Location": relativeLocation], credentials: [], studentID: "2026123456")
            let value = try XCTUnwrap(redacted["Location"])
            XCTAssertFalse(value.contains("bar"))
            XCTAssertFalse(value.contains("frag"))
            XCTAssertFalse(value.contains("2026123456"))
        }
    }
}

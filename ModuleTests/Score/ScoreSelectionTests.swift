import BIT101TestSupport
import ClientCore
import Combine
import Foundation
import ScoreDomain
import ScoreInfrastructure
import StorageCore
import Testing

@testable import ScoreFeature

struct ScoreSelectionTests {
    private func row(
        _ index: Int, number: String = "CS1", score: String = "95", rank: String = "1",
        term: String = "term"
    ) -> ScoreRow {
        .init(
            index: index, headers: ["课程编号", "课程名称", "成绩", "学分", "开课学期", "排名"],
            values: [number, "课程", score, "3", term, rank])
    }

    @Test func selectedGradesFollowRefresh() {
        let selection = ScoreDetailSelection(row: row(0, score: "80", rank: ""))
        let updated = selection.row(in: [row(0, score: "98", rank: "2")])
        #expect(updated?.score == "98" && updated?["排名"] == "2")
        let reordered = selection.row(in: [row(0, number: "CS2"), row(1, score: "99")])
        #expect(reordered?.courseNumber == "CS1" && reordered?.score == "99")
        #expect(selection.row(in: [row(0, number: "CS2")]) == nil)
        #expect(selection.row(in: [row(1), row(2)]) == nil)
    }

    @Test func selectionsResolvePublishedGrades() {
        let course = ScoreCourseSummary(
            id: "course", term: "term", name: "课程", number: "CS1", type: "",
            teacher: "", classroom: "", campus: "", description: "", creditText: "3",
            scheduleText: "", weeksText: "", hourText: "")
        let selection = ScoreDetailSelection(course: course)
        #expect(selection.row(in: []) == nil && selection.pendingCourseID == course.id)
        #expect(selection.row(in: [row(0)])?.score == "95")
        #expect(selection.row(in: [row(0, term: ""), row(1, term: "other-term")]) == nil)
    }
}

@MainActor
struct ScoreTeachingEvaluationViewModelTests {
    private final class EvaluationServiceSpy: ScoreListServicing {
        var requiresEvaluation = true
        var pendingItems: [TeachingEvaluationItem] = []
        var submitted: [(id: String, stars: Int, comment: String)] = []
        var fetchPendingCount = 0
        var fetchScoresCount = 0

        func startScoreChallenge() async throws -> BITLoginAuthenticationChallenge {
            BITLoginAuthenticationChallenge(
                challengeID: "c1", accessToken: "t1", status: "authenticated",
                maskedPhone: nil, expiresIn: 300)
        }

        func fetchScores(
            detail: Bool,
            authenticatedBy challenge: BITLoginAuthenticationChallenge
        ) async throws -> [ScoreRow] {
            fetchScoresCount += 1
            if requiresEvaluation { throw ScoreServiceError.evaluationRequired }
            return [
                ScoreRow(
                    index: 0,
                    headers: ["课程编号", "课程名称", "成绩", "学分", "开课学期"],
                    values: ["10001", "高等数学", "95", "4", "2025-2026-2"])
            ]
        }

        func submitScoreCode(
            _ code: String,
            for challenge: BITLoginAuthenticationChallenge
        ) async throws -> BITLoginAuthenticationChallenge {
            try await startScoreChallenge()
        }

        func fetchPendingEvaluations() async throws -> [TeachingEvaluationItem] {
            fetchPendingCount += 1
            return pendingItems
        }

        func submitEvaluation(
            _ item: TeachingEvaluationItem,
            stars: Int,
            comment: String
        ) async throws {
            submitted.append((item.id, stars, comment))
            pendingItems.removeAll { $0.id == item.id }
            if pendingItems.isEmpty { requiresEvaluation = false }
        }
    }

    private func makeItem(code: String, teacher: String, rwh: String) -> TeachingEvaluationItem {
        TeachingEvaluationItem(
            term: "2025-2026-2", courseCode: code, courseName: "课程\(code)",
            teacherName: teacher, status: "未评", kcdldm: "01", yxdm: "YX",
            zydm: "ZY", njdm: "2025", jsdm: "JS", jszgh: "T\(code)",
            rwh: rwh, zc: "1", xqj: "1", jc: "1", skrq: "",
            kclbdm: "LB", wjid: "WJ1")
    }

    private func makeViewModel(
        service: EvaluationServiceSpy,
        suite: String
    ) throws -> (ScoreViewModel, UserDefaults) {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let session = AppStorageSession(accountIdentifier: suite)
        let cache = ScoreCacheStore(
            files: ModuleScoreFiles(),
            storageRoot: URL(fileURLWithPath: "/\(suite)"),
            defaults: defaults,
            session: { session })
        let model = ScoreViewModel(
            service: service,
            cacheStore: cache,
            preferenceStore: ScoreFilterPreferenceStore(
                defaults: defaults, session: { session }),
            currentScoreCacheSession: { session },
            scheduleCoursesChanges: Empty().eraseToAnyPublisher(),
            loadScheduleCourses: { _ in [:] })
        return (model, defaults)
    }

    @Test(.timeLimit(.minutes(1)))
    func refreshEvaluatesSingleThenAll() async throws {
        let suite = "BIT101ModulesTests.teaching-eval-flow"
        let service = EvaluationServiceSpy()
        let first = makeItem(code: "10001", teacher: "张老师", rwh: "9001")
        let second = makeItem(code: "10002", teacher: "李老师", rwh: "9002")
        service.pendingItems = [first, second]
        let (model, defaults) = try makeViewModel(service: service, suite: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        await model.refresh()
        #expect(model.isEvaluationSheetPresented)
        #expect(model.pendingEvaluations.count == 2)
        #expect(model.evaluationDraft(for: first) == TeachingEvaluationDraft())

        model.setEvaluationStars(4, for: first)
        model.setEvaluationComment("讲解清晰", for: first)
        await model.submitEvaluation(for: first)
        #expect(service.submitted.count == 1)
        #expect(service.submitted.first?.stars == 4 && service.submitted.first?.comment == "讲解清晰")
        #expect(model.pendingEvaluations.map(\.id) == [second.id])
        #expect(model.isEvaluationSheetPresented)

        await model.submitAllPendingEvaluations()
        #expect(service.submitted.count == 2)
        #expect(service.submitted.last?.stars == 5 && service.submitted.last?.comment == "无")
        #expect(!model.isEvaluationSheetPresented)
        #expect(model.rows.count == 1 && model.rows.first?.score == "95")
    }

    @Test(.timeLimit(.minutes(1)))
    func dismissAndInitialSyncSkipEval() async throws {
        let suite = "BIT101ModulesTests.teaching-eval-dismiss"
        let service = EvaluationServiceSpy()
        service.pendingItems = [makeItem(code: "10001", teacher: "张老师", rwh: "9001")]
        let (model, defaults) = try makeViewModel(service: service, suite: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        await model.syncInitialScoresIfNeeded()
        #expect(!model.isEvaluationSheetPresented && service.fetchPendingCount == 0)

        await model.refresh()
        #expect(model.isEvaluationSheetPresented && service.fetchPendingCount == 1)
        model.dismissEvaluationSheet()
        #expect(!model.isEvaluationSheetPresented && service.submitted.isEmpty)
    }
}

import ClientCore
import DesignSystemKit
import Foundation
import Observation
import ScheduleDomain
import TransportCore

enum ScheduleAuthenticationContinuation: Equatable {
    case courseSync(term: String?, showUnchangedNotice: Bool)
    case availableTerms
    case classroomRefresh
}

/// 学校请求、图形与短信验证续接及取消由同一阶段维护。
@MainActor
@Observable final class ScheduleCourseSyncCoordinator: ScheduleStateConsumer {
    enum Phase {
        case idle
        case syncing(term: String?)
        case loadingTerms
        case awaitingVerification(
            ScheduleAuthenticationContinuation, BITLoginAuthenticationChallenge)
        case submittingVerification(
            ScheduleAuthenticationContinuation, BITLoginAuthenticationChallenge)
    }

    private(set) var phase: Phase = .idle
    private(set) var verificationError: String?
    private(set) var completedVerificationCount = 0
    private(set) var availableTerms: [String] = []
    private(set) var hasLoadedAvailableTerms = false
    private(set) var notice: ScheduleNotice? {
        didSet { if let notice { onNotice?(notice) } }
    }
    /// 最新提示同步给所属日程页面。
    @ObservationIgnored var onNotice: ((ScheduleNotice) -> Void)?
    let repository: ScheduleRepository
    let virtualNetworkLikely: @MainActor () -> Bool
    private let service: any ScheduleCourseServicing
    @ObservationIgnored private var requestTask: Task<Void, Never>?
    @ObservationIgnored private var revision = 0

    init(
        service: any ScheduleCourseServicing, repository: ScheduleRepository,
        virtualNetworkLikely: @escaping @MainActor () -> Bool
    ) {
        self.service = service
        self.repository = repository
        self.virtualNetworkLikely = virtualNetworkLikely
    }

    deinit { requestTask?.cancel() }

    var isSyncingCourses: Bool { if case .syncing = phase { true } else { false } }
    var isLoadingTerms: Bool { if case .loadingTerms = phase { true } else { false } }
    var isSubmittingVerificationCode: Bool {
        if case .submittingVerification = phase { true } else { false }
    }
    var syncingTerm: String? { if case .syncing(let term) = phase { term } else { nil } }
    var verificationChallenge: BITLoginAuthenticationChallenge? {
        switch phase {
        case .awaitingVerification(_, let challenge), .submittingVerification(_, let challenge):
            challenge
        default: nil
        }
    }
    var continuation: ScheduleAuthenticationContinuation? {
        switch phase {
        case .awaitingVerification(let continuation, _),
            .submittingVerification(let continuation, _):
            continuation
        default: nil
        }
    }
    var courseSyncTerm: String? {
        guard case .courseSync(let term, _) = continuation else { return nil }
        return term
    }

    func reset() {
        revision &+= 1
        requestTask?.cancel()
        requestTask = nil
        phase = .idle
        verificationError = nil
        availableTerms = []
        hasLoadedAvailableTerms = false
        notice = nil
    }

    func waitForClassroomAuth(_ challenge: BITLoginAuthenticationChallenge) {
        guard case .idle = phase else { return }
        phase = .awaitingVerification(.classroomRefresh, challenge)
        verificationError = nil
    }

    func syncCourses(
        term: String?, showUnchangedNotice: Bool = true, selectTerm: (String) -> Void,
        applyPayload: @escaping (CourseSyncPayload, Bool) async -> Void,
        missingHistoricalTerms: @escaping (String) -> [String] = { _ in [] },
        applyArchivedCourses: @escaping ([(String, [CourseRecord])]) async -> Void = { _ in }
    ) async {
        guard case .idle = phase, !Task.isCancelled else { return }
        let requested = term?.trimmingCharacters(in: .whitespacesAndNewlines)
        let term = requested?.isEmpty == true ? nil : requested
        if let term { selectTerm(term) }
        await perform(phase: .syncing(term: term)) { [self] request, account in
            do {
                let payload = try await service.syncCourses(term: term)
                guard accepts(request, account: account) else { return }
                await applyPayload(payload, showUnchangedNotice)
                guard accepts(request, account: account) else { return }
                await fetchHistoricalTermBatch(
                    terms: missingHistoricalTerms(payload.term),
                    request: request,
                    account: account,
                    applyArchivedCourses: applyArchivedCourses
                )
                guard accepts(request, account: account) else { return }
                phase = .idle
            } catch {
                guard accepts(request, account: account) else { return }
                handle(
                    error,
                    continuing: .courseSync(term: term, showUnchangedNotice: showUnchangedNotice))
            }
        }
    }

    func backfillHistoricalTerms(
        _ terms: [String],
        applyArchivedCourses: @escaping ([(String, [CourseRecord])]) async -> Void
    ) async {
        guard !terms.isEmpty, case .idle = phase, !Task.isCancelled else { return }
        await perform(phase: .syncing(term: nil)) { [self] request, account in
            await fetchHistoricalTermBatch(
                terms: terms,
                request: request,
                account: account,
                applyArchivedCourses: applyArchivedCourses
            )
            guard accepts(request, account: account) else { return }
            phase = .idle
        }
    }

    private func fetchHistoricalTermBatch(
        terms: [String],
        request: Int,
        account: Int,
        applyArchivedCourses: @escaping ([(String, [CourseRecord])]) async -> Void
    ) async {
        guard !terms.isEmpty else { return }
        var fetched: [(String, [CourseRecord])] = []
        for historicalTerm in terms {
            guard accepts(request, account: account) else { break }
            do {
                guard let courses = try await service.fetchTermCourses(term: historicalTerm) else {
                    break
                }
                guard accepts(request, account: account) else { break }
                fetched.append((historicalTerm, courses))
            } catch {
                if TaskCancellation.matches(error) { break }
                continue
            }
        }
        guard !fetched.isEmpty, accepts(request, account: account) else { return }
        await applyArchivedCourses(fetched)
    }

    func loadAvailableTerms() async {
        guard case .idle = phase else { return }
        await perform(phase: .loadingTerms) { [self] request, account in
            do {
                let terms = try await service.fetchAvailableTerms()
                guard accepts(request, account: account) else { return }
                availableTerms = terms
                hasLoadedAvailableTerms = true
                phase = .idle
            } catch {
                guard accepts(request, account: account) else { return }
                handle(error, continuing: .availableTerms)
            }
        }
    }

    func submitVerificationCode(
        _ code: String, applyPayload: @escaping (CourseSyncPayload, Bool) async -> Void,
        refreshClassrooms: @escaping () async -> Void
    ) async {
        guard case .awaitingVerification(let continuation, let challenge) = phase else { return }
        let code = AppVerificationCode.normalize(code, isCaptcha: challenge.isCaptcha)
        guard AppVerificationCode.isValid(code, isCaptcha: challenge.isCaptcha) else {
            verificationError = AppVerificationCode.validationMessage(
                isCaptcha: challenge.isCaptcha)
            return
        }
        verificationError = nil
        await perform(phase: .submittingVerification(continuation, challenge)) {
            [self] request, account in
            do {
                try await service.submitTeachingCode(code, for: challenge)
                guard accepts(request, account: account) else { return }
                completedVerificationCount &+= 1
                phase = .idle
                switch continuation {
                case .availableTerms, .classroomRefresh:
                    if continuation == .classroomRefresh {
                        await refreshClassrooms()
                    } else {
                        await loadAvailableTerms()
                    }
                case .courseSync(let term, let showUnchangedNotice):
                    phase = .syncing(term: term)
                    let payload = try await service.syncCourses(term: term)
                    guard accepts(request, account: account) else { return }
                    await applyPayload(payload, showUnchangedNotice)
                    guard accepts(request, account: account) else { return }
                    phase = .idle
                }
            } catch {
                guard accepts(request, account: account) else { return }
                handle(error, continuing: continuation)
            }
        }
    }

    func dismissChallenge() {
        guard case .awaitingVerification = phase else { return }
        revision &+= 1
        phase = .idle
        verificationError = nil
    }

    func cancelSyncingForPeerVerification() {
        guard case .syncing = phase else { return }
        revision &+= 1
        requestTask?.cancel()
        requestTask = nil
        phase = .idle
    }

    private func accepts(_ request: Int, account: Int) -> Bool {
        revision == request && accountGeneration == account && !Task.isCancelled
    }

    private func perform(
        phase: Phase, cancelsWithCaller: Bool = false,
        operation: @escaping (Int, Int) async -> Void
    ) async {
        guard !Task.isCancelled else { return }
        revision &+= 1
        let request = revision
        let account = accountGeneration
        self.phase = phase
        let task = Task { [weak self] in
            await operation(request, account)
            guard let self, self.revision == request, self.accountGeneration == account else {
                return
            }
            self.requestTask = nil
            switch self.phase {
            case .syncing, .loadingTerms: self.phase = .idle
            case .submittingVerification(let continuation, let challenge):
                self.phase = .awaitingVerification(continuation, challenge)
            case .idle, .awaitingVerification: break
            }
        }
        requestTask = task
        if cancelsWithCaller {
            await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
        } else {
            await task.value
        }
    }

    private func handle(_ error: Error, continuing continuation: ScheduleAuthenticationContinuation)
    {
        guard !TaskCancellation.matches(error) else { return }
        switch error {
        case ScheduleServiceError.secondFactorRequired(let challenge):
            phase = .awaitingVerification(continuation, challenge)
            verificationError = nil
        case let error as ScheduleServiceError where error.isSchoolTransportFailure:
            phase = .idle
            verificationError = nil
            notice = schoolFailureNotice(
                title: "学校服务连接失败", message: error.schoolTransportFailureMessage,
                networkFailure: true, underlyingError: error)
        case let error where SchoolServiceFailure.from(error) != nil:
            phase = .idle
            verificationError = nil
            notice = schoolFailureNotice(
                title: "学校认证失败", message: error.localizedDescription, underlyingError: error)
        case ScheduleServiceError.challengeInvalid(let message):
            phase = .idle
            verificationError = nil
            notice = .userInput(title: "验证已失效", message: message, underlyingError: error)
        case ScheduleServiceError.authenticationFailed(let message)
        where isSubmittingVerificationCode:
            verificationError = "认证服务处理失败，请点击取消后重新同步课表。\n\(message)"
        case let error as ScheduleServiceError where error.isUnpublishedCourseSchedule:
            notice = .userInput(title: "课表暂未发布", message: error.localizedDescription)
        default:
            if isSubmittingVerificationCode {
                verificationError = error.localizedDescription
            } else {
                notice = schoolFailureNotice(
                    title: continuation == .availableTerms ? "学期列表加载失败" : "课表同步失败",
                    message: error.localizedDescription,
                    networkFailure: Self.isSchoolTransportError(error), underlyingError: error)
            }
        }
    }
}

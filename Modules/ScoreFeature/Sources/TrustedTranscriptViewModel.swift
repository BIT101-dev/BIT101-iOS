import DesignSystemKit
import MediaKit
import Observation
import ScoreDomain

#if os(iOS)
import TransportCore
import ClientCore
import Foundation
import UIKit

/// 成绩单页面持有报告来源与可用分页，认证和图片恢复各自推进。
@MainActor
@Observable final class TrustedTranscriptViewModel {
    enum State: Equatable {
        case idle, loading, loaded
        case failed(String)
    }
    private(set) var state: State = .idle
    private(set) var images: [UIImage] = []
    private(set) var pageNumbers: [Int] = []
    private(set) var expectedPageCount = 0
    private(set) var deliveryWarning: String?
    private(set) var verificationChallenge: BITLoginAuthenticationChallenge?
    private(set) var verificationError: String?
    private(set) var isSubmittingVerificationCode = false
    private(set) var isLoadingPages = false
    private(set) var allowsDiagnostics = true
    private(set) var failureCause: (any Error)?

    private let service: any TrustedTranscriptServicing
    private let limits: TrustedTranscriptResourceLimits
    @ObservationIgnored var onEvaluationRequired: (() -> Void)?
    @ObservationIgnored private var authenticatedChallenge: BITLoginAuthenticationChallenge?
    @ObservationIgnored private var report: TrustedTranscriptReport?
    @ObservationIgnored private var encodedBytesByPage: [Int: Int] = [:]
    @ObservationIgnored private var stagedImages: [Int: UIImage] = [:]
    @ObservationIgnored private var stagedBytes: [Int: Int] = [:]
    @ObservationIgnored private var stagedReport: TrustedTranscriptReport?
    @ObservationIgnored private var retryRequested = false
    @ObservationIgnored private var isRetryingAfterEvaluation = false
    @ObservationIgnored private var verificationContinuation: Task<Void, Never>?

    init(
        service: any TrustedTranscriptServicing,
        limits: TrustedTranscriptResourceLimits = .init()
    ) {
        self.service = service
        self.limits = limits
    }

    deinit { verificationContinuation?.cancel() }

    func cancelVerification() { verificationContinuation?.cancel() }

    var decodedImageBytes: Int {
        BoundedStillImageDecoder.decodedBytes(in: images + Array(stagedImages.values))
    }

    func applyIfNeeded(cancelsWithCaller: Bool = true) async {
        guard state == .idle || retryRequested else { return }
        retryRequested = false
        if cancelsWithCaller {
            await apply()
        } else {
            let task = Task { [weak self] in
                guard let self else { return }
                await self.apply()
            }
            verificationContinuation = task
            await task.value
        }
    }

    func prepareRetry() {
        guard !isLoadingPages, !isSubmittingVerificationCode else { return }
        if case .failed = state {
            retryRequested = true
            state = .idle
        } else if deliveryWarning != nil {
            retryRequested = true
        }
    }

    func retryAfterEvaluation(promptIfRequired: Bool) async {
        prepareRetry()
        let previousHandler = onEvaluationRequired
        isRetryingAfterEvaluation = true
        if !promptIfRequired {
            onEvaluationRequired = nil
        }
        defer {
            isRetryingAfterEvaluation = false
            if !promptIfRequired {
                onEvaluationRequired = previousHandler
            }
        }
        await applyIfNeeded()
    }

    private var evaluationRequiredMessage: String {
        if isRetryingAfterEvaluation {
            return "评教已提交，学校系统更新可能需要几分钟，请稍后再试。"
        }
        return "教务系统提示存在未完成的评教，请先完成评教后再申请可信成绩单。"
    }

    func prepareReapplication() {
        guard !isLoadingPages, !isSubmittingVerificationCode else { return }
        report = nil
        stagedReport = nil
        stagedImages = [:]
        stagedBytes = [:]
        retryRequested = true
        if case .failed = state { state = .idle }
    }

    func apply() async {
        guard !Task.isCancelled, state != .loading, !isLoadingPages,
            !isSubmittingVerificationCode, verificationChallenge == nil
        else { return }
        isLoadingPages = true
        defer {
            isLoadingPages = false
            if stagedReport == nil {
                stagedImages = [:]
                stagedBytes = [:]
            }
        }
        verificationError = nil
        allowsDiagnostics = true
        failureCause = nil
        if images.isEmpty { state = .loading }
        do {
            try await loadImages(from: fetchPages())
        } catch ScoreServiceError.evaluationRequired {
            guard !Task.isCancelled else {
                finishCancellation()
                return
            }
            allowsDiagnostics = false
            failureCause = ScoreServiceError.evaluationRequired
            state = .failed(evaluationRequiredMessage)
            onEvaluationRequired?()
        } catch ScoreServiceError.secondFactorRequired(let challenge) {
            guard !Task.isCancelled else {
                finishCancellation()
                return
            }
            verificationChallenge = challenge
            state = images.isEmpty ? .idle : .loaded
        } catch ScoreServiceError.challengeInvalid(let message) {
            guard !Task.isCancelled else {
                finishCancellation()
                return
            }
            authenticatedChallenge = nil
            report = nil
            verificationChallenge = nil
            allowsDiagnostics = false
            presentDeliveryFailure(ScoreServiceError.challengeInvalid(message))
        } catch {
            if TaskCancellation.matches(error) || Task.isCancelled {
                finishCancellation()
            } else {
                presentDeliveryFailure(error)
            }
        }
    }

    private func fetchPages() async throws -> TrustedTranscriptPages {
        let onPage: TrustedTranscriptPageDelivery = { [self] result in
            try await loadImages(from: result, isPartial: true)
        }
        if report?.isInvalid == true { report = nil }
        if stagedReport?.isInvalid == true {
            stagedReport = nil
            stagedImages = [:]
            stagedBytes = [:]
        }
        if let source = stagedReport ?? report {
            let completed = stagedReport == nil ? Set(pageNumbers) : Set(stagedImages.keys)
            let sizes = stagedReport == nil ? encodedBytesByPage : stagedBytes
            let remaining = limits.maximumEncodedBytes - sizes.values.reduce(0, +)
            let result = try await source.loadPages(
                excluding: completed, maximumBytes: max(0, remaining), onPage: onPage)
            if result.pages.isEmpty, let error = result.failure,
                case HTTPClientError.unacceptableStatus(let code, _) = error,
                [401, 403, 404].contains(code)
            {
                self.report = nil
                stagedReport = nil
                stagedImages = [:]
                stagedBytes = [:]
            } else {
                return result
            }
        }
        stagedImages = [:]
        stagedBytes = [:]
        if let challenge = authenticatedChallenge, !challenge.isExpired {
            return try await service.fetchTrustedPages(
                authenticatedBy: challenge, onPage: onPage)
        }
        authenticatedChallenge = nil
        return try await service.fetchTrustedPages(onPage: onPage)
    }

    func submitVerificationCode(_ code: String) async {
        guard !Task.isCancelled, let challenge = verificationChallenge,
            !isSubmittingVerificationCode
        else { return }
        let normalized = AppVerificationCode.normalize(code, isCaptcha: challenge.isCaptcha)
        guard AppVerificationCode.isValid(normalized, isCaptcha: challenge.isCaptcha) else {
            verificationError = AppVerificationCode.validationMessage(
                isCaptcha: challenge.isCaptcha)
            return
        }
        isSubmittingVerificationCode = true
        verificationError = nil
        let task = Task { [weak self] in
            guard let self else { return }
            await self.continueAfterVerification(normalized, challenge: challenge)
        }
        verificationContinuation = task
        await withTaskCancellationHandler(
            operation: { await task.value }, onCancel: { task.cancel() })
    }

    func startSubmitVerificationCode(_ code: String) async {
        guard let challenge = verificationChallenge, !isSubmittingVerificationCode else { return }
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            verificationError = challenge.isCaptcha ? "请输入图形验证码。" : "请输入收到的短信验证码。"
            return
        }
        isSubmittingVerificationCode = true
        verificationError = nil
        allowsDiagnostics = true
        failureCause = nil
        verificationContinuation?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.continueAfterVerification(normalized, challenge: challenge)
        }
        verificationContinuation = task
        await task.value
    }

    private func continueAfterVerification(
        _ normalized: String, challenge: BITLoginAuthenticationChallenge
    ) async {
        defer {
            isSubmittingVerificationCode = false
            isLoadingPages = false
            if stagedReport == nil {
                stagedImages = [:]
                stagedBytes = [:]
            }
            verificationContinuation = nil
        }
        do {
            authenticatedChallenge = try await service.submitTranscriptCode(
                normalized, for: challenge)
            verificationChallenge = nil
            report = nil
            try Task.checkCancellation()
            isLoadingPages = true
            if images.isEmpty { state = .loading }
            try await loadImages(from: fetchPages())
        } catch ScoreServiceError.challengeInvalid(let message) {
            guard !Task.isCancelled else {
                finishCancellation()
                return
            }
            verificationChallenge = nil
            authenticatedChallenge = nil
            report = nil
            allowsDiagnostics = false
            presentDeliveryFailure(ScoreServiceError.challengeInvalid(message))
        } catch ScoreServiceError.evaluationRequired {
            guard !Task.isCancelled else {
                finishCancellation()
                return
            }
            allowsDiagnostics = false
            failureCause = ScoreServiceError.evaluationRequired
            state = .failed(evaluationRequiredMessage)
            onEvaluationRequired?()
        } catch ScoreServiceError.secondFactorRequired(let challenge) {
            guard !Task.isCancelled else {
                finishCancellation()
                return
            }
            verificationChallenge = challenge
            state = images.isEmpty ? .idle : .loaded
            verificationError = nil
        } catch {
            if TaskCancellation.matches(error) || Task.isCancelled {
                finishCancellation()
            } else if verificationChallenge != nil, SchoolServiceFailure.from(error) == nil {
                verificationError = error.localizedDescription
            } else {
                verificationChallenge = nil
                presentDeliveryFailure(error)
            }
        }
    }

    func dismissChallenge() {
        guard verificationChallenge != nil, !isSubmittingVerificationCode else { return }
        verificationChallenge = nil
        verificationError = nil
        allowsDiagnostics = false
        failureCause = nil
        if images.isEmpty {
            state = .failed("已取消学校验证，未申请可信成绩单。")
        } else {
            state = .loaded
            deliveryWarning = "本次验证已取消，已加载的成绩单继续保留。"
        }
    }

    private func finishCancellation() {
        state = images.isEmpty ? .idle : .loaded
        if let stagedReport, !stagedImages.isEmpty {
            deliveryWarning =
                "新成绩单已加载 \(stagedImages.count) / \(stagedReport.pageCount) 页，可继续补全。当前成绩单继续保留。"
            return
        }
        if !images.isEmpty, images.count < expectedPageCount {
            deliveryWarning = "已加载 \(images.count) / \(expectedPageCount) 页，可继续补全。"
        }
    }
    private func presentDeliveryFailure(_ error: any Error) {
        failureCause = error
        if images.isEmpty {
            state = .failed(error.localizedDescription)
        } else {
            deliveryWarning = error.localizedDescription
            state = .loaded
        }
    }

    private func loadImages(from result: TrustedTranscriptPages, isPartial: Bool = false)
        async throws
    {
        guard result.expectedPageCount > 0, result.expectedPageCount <= limits.maximumPageCount,
            result.pages.count <= result.expectedPageCount,
            Set(result.pages.map(\.number)).count == result.pages.count,
            result.pages.allSatisfy({ (1...result.expectedPageCount).contains($0.number) })
        else {
            throw ScoreServiceError.invalidResponse
        }
        let sameReport = report != nil && report === result.report
        var retained =
            sameReport
            ? Dictionary(uniqueKeysWithValues: zip(pageNumbers, images)) : stagedImages
        var sizes = sameReport ? encodedBytesByPage : stagedBytes
        var failure = result.failure
        let pending = result.pages.filter { retained[$0.number] == nil }
        let remainingQuota = max(0, limits.maximumEncodedBytes - sizes.values.reduce(0, +))
        var remainingEncoded = remainingQuota
        for page in pending {
            guard page.data.count <= remainingEncoded else {
                throw HTTPClientError.responseTooLarge
            }
            remainingEncoded -= page.data.count
        }
        if !pending.isEmpty {
            try Task.checkCancellation()
            let prepared = try await Self.prepareImages(
                pending, expectedPageCount: result.expectedPageCount,
                remainingEncodedBytes: remainingQuota, limits: limits, initialFailure: failure)
            try Task.checkCancellation()
            for (number, image) in zip(prepared.numbers, prepared.images) {
                retained[number] = image
            }
            sizes.merge(prepared.bytes) { _, new in new }
            failure = failure ?? prepared.failure
        }
        try Task.checkCancellation()
        if !sameReport {
            stagedImages = retained
            stagedBytes = sizes
            stagedReport = result.report
        }
        if retained.isEmpty {
            if let failure { throw failure }
            throw ScoreServiceError.invalidResponse
        }
        if !sameReport, !images.isEmpty, retained.count <= images.count,
            retained.count < result.expectedPageCount
        {
            if !isPartial { deliveryWarning = failure?.localizedDescription ?? "部分页面待恢复。" }
            state = .loaded
            return
        }
        publishImages(
            retained, sizes: sizes, result: result, isPartial: isPartial, failure: failure)
    }

    private func publishImages(
        _ retained: [Int: UIImage], sizes: [Int: Int], result: TrustedTranscriptPages,
        isPartial: Bool, failure: (any Error)? = nil
    ) {
        encodedBytesByPage = sizes
        pageNumbers = retained.keys.sorted()
        images = pageNumbers.compactMap { retained[$0] }
        expectedPageCount = result.expectedPageCount
        report = result.report
        stagedReport = nil
        stagedImages = [:]
        stagedBytes = [:]
        deliveryWarning =
            isPartial || images.count == expectedPageCount
            ? nil
            : "已加载 \(images.count) / \(expectedPageCount) 页。\n"
                + (failure?.localizedDescription ?? "部分页面待恢复。")
        state = .loaded
    }

    @concurrent
    private nonisolated static func prepareImages(
        _ pages: [TrustedTranscriptPages.Page], expectedPageCount: Int, remainingEncodedBytes: Int,
        limits: TrustedTranscriptResourceLimits, initialFailure: (any Error)?
    ) async throws
        -> (images: [UIImage], numbers: [Int], bytes: [Int: Int], failure: (any Error)?)
    {
        guard expectedPageCount > 0, expectedPageCount <= limits.maximumPageCount,
            !pages.isEmpty, pages.count <= expectedPageCount
        else { throw ScoreServiceError.invalidResponse }
        var remainingBytes = remainingEncodedBytes
        for page in pages {
            guard page.data.count <= remainingBytes else {
                throw HTTPClientError.responseTooLarge
            }
            remainingBytes -= page.data.count
        }
        let perPageBudget = limits.maximumDecodedBytes / 2 / expectedPageCount
        var images: [UIImage] = []
        var numbers: [Int] = []
        var sizes: [Int: Int] = [:]
        var failure = initialFailure
        for page in pages {
            try Task.checkCancellation()
            guard BoundedStillImageDecoder.hasCompleteImage(in: page.data) else {
                if failure == nil { failure = ScoreServiceError.invalidResponse }
                continue
            }
            if let image = BoundedStillImageDecoder.image(
                from: page.data, maximumDecodedBytes: perPageBudget)
            {
                images.append(image)
                numbers.append(page.number)
                sizes[page.number] = page.data.count
            } else if failure == nil {
                failure = ScoreServiceError.queryFailed("部分成绩单图片读取失败，请重试。")
            }
        }
        return (images, numbers, sizes, failure)
    }
}
#endif

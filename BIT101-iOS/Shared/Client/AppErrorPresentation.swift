import DesignSystemKit
import Foundation
import SwiftUI
import UIKit

nonisolated struct AppErrorPresentation: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let allowsDiagnostics: Bool
    let showsRecoveryLinks: Bool
    let schoolServiceURL: URL?
    let recoveryAction: AppRecoveryAction?
    var underlyingError: (any Error)? = nil

    var allowsSchoolServiceLink: Bool { showsRecoveryLinks && schoolServiceURL != nil }
    var schoolServiceLinkTitle: String {
        SchoolServiceIssue(error: underlyingError)?.actionTitle
            ?? SchoolServiceIssue.serviceActionTitle
    }

    func sharesFailure(with other: Self) -> Bool {
        guard message == other.message, allowsDiagnostics == other.allowsDiagnostics,
            showsRecoveryLinks == other.showsRecoveryLinks,
            schoolServiceURL == other.schoolServiceURL,
            recoveryAction == other.recoveryAction
        else { return false }
        if let cause = underlyingError, let otherCause = other.underlyingError {
            let error = cause as NSError
            let otherError = otherCause as NSError
            return error.domain == otherError.domain && error.code == otherError.code
        }
        return title == other.title
    }

    static var versionText: String {
        let version =
            Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(version) (\(build))"
    }
}

extension AppErrorPresentation: DiagnosticAlertPresentable {}

extension AppErrorPresentation {
    init(alert: any DiagnosticAlertPresentable) {
        if let issue = SchoolServiceIssue(error: alert.underlyingError) {
            self.init(
                title: issue.title, message: issue.message, allowsDiagnostics: false,
                showsRecoveryLinks: true, schoolServiceURL: issue.serviceURL,
                recoveryAction: nil, underlyingError: alert.underlyingError)
        } else {
            self.init(
                title: alert.title, message: alert.message,
                allowsDiagnostics: alert.allowsDiagnostics,
                showsRecoveryLinks: alert.showsRecoveryLinks, schoolServiceURL: nil,
                recoveryAction: alert.recoveryAction, underlyingError: alert.underlyingError)
        }
    }
}

/// 统一从当前最顶层 UIViewController 呈现原生 Alert，让 Alert 在 Sheet 之上显示。
@MainActor
final class AppErrorPresenter {
    private struct DismissalWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Never>
    }

    static let shared = AppErrorPresenter()
    private var queue: [AppErrorPresentation] = []
    private var isPresenting = false
    private var activePresentation: AppErrorPresentation?
    private var activePresentationID: UUID? { activePresentation?.id }
    private weak var activeAlertController: UIAlertController?
    private var dismissalWaiters: [UUID: [DismissalWaiter]] = [:]
    private var reportDelegate: ReportPresentationDelegate?
    private weak var reportController: UIViewController?
    private var presentationGeneration = 0
    private var activeModals: Set<UUID> = []
    private(set) var retryTask: Task<Void, Never>?
    private let currentPresenter: @MainActor () -> UIViewController?
    private let retryDelay: @MainActor () async throws -> Void

    init(
        presenter: (@MainActor () -> UIViewController?)? = nil,
        retryDelay: @escaping @MainActor () async throws -> Void = {
            try await Task.sleep(for: .milliseconds(300))
        }
    ) {
        currentPresenter = presenter ?? Self.topViewController
        self.retryDelay = retryDelay
    }

    deinit { retryTask?.cancel() }

    /// 切换账号时清空关联错误提示，让登录页展示当前账号状态。
    func reset() {
        presentationGeneration += 1
        retryTask?.cancel()
        retryTask = nil
        queue.removeAll()
        activeModals.removeAll()
        reportController?.dismiss(animated: false)
        reportController = nil
        reportDelegate = nil
        isPresenting = false
        activePresentation = nil
        activeAlertController = nil
        let waiters = dismissalWaiters.values.flatMap { $0 }
        dismissalWaiters.removeAll()
        waiters.forEach { $0.continuation.resume() }

        if let presenter = currentPresenter(), let alert = presenter as? UIAlertController {
            alert.dismiss(animated: false)
        }
    }

    func present(_ alert: any DiagnosticAlertPresentable) {
        enqueue(AppErrorPresentation(alert: alert))
    }

    func setModalPresented(_ isPresented: Bool, id: UUID) {
        if isPresented {
            activeModals.insert(id)
        } else {
            activeModals.remove(id)
            if activeModals.isEmpty, !queue.isEmpty { retryPresentation() }
        }
    }

    private func enqueue(_ presentation: AppErrorPresentation) {
        if let activePresentation, dismissalWaiters[activePresentation.id] == nil,
            activePresentation.sharesFailure(with: presentation)
        {
            return
        }
        guard
            !queue.contains(where: {
                dismissalWaiters[$0.id] == nil && $0.sharesFailure(with: presentation)
            })
        else { return }
        queue.append(presentation)
        presentNextIfPossible()
    }

    func presentAndWait(_ alert: any DiagnosticAlertPresentable) async {
        let presentation = AppErrorPresentation(alert: alert)
        let presentationID = presentation.id
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                dismissalWaiters[presentation.id, default: []].append(
                    DismissalWaiter(id: waiterID, continuation: continuation)
                )
                queue.append(presentation)
                presentNextIfPossible()
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                self?.cancelWaiter(presentationID: presentationID, waiterID: waiterID)
            }
        }
    }

    private func cancelWaiter(presentationID: UUID, waiterID: UUID) {
        guard var waiters = dismissalWaiters[presentationID],
            let index = waiters.firstIndex(where: { $0.id == waiterID })
        else { return }
        let waiter = waiters.remove(at: index)
        if waiters.isEmpty {
            dismissalWaiters[presentationID] = nil
            queue.removeAll { $0.id == presentationID }
            if activePresentationID == presentationID {
                dismissActiveAlert(presentationID: presentationID)
            }
            if queue.isEmpty, !isPresenting {
                retryTask?.cancel()
                retryTask = nil
            }
        } else {
            dismissalWaiters[presentationID] = waiters
        }
        waiter.continuation.resume()
    }

    private func dismissActiveAlert(presentationID: UUID) {
        guard let controller = activeAlertController else {
            finishPresentedItem()
            return
        }
        controller.dismiss(animated: false) { [weak self] in
            guard self?.activePresentationID == presentationID else { return }
            self?.finishPresentedItem()
        }
    }

    private func presentNextIfPossible() {
        guard !isPresenting, !queue.isEmpty, activeModals.isEmpty else { return }
        guard let presenter = currentPresenter(), !presenter.isBeingDismissed else {
            retryPresentation()
            return
        }
        if presenter is UIAlertController {
            retryPresentation()
            return
        }

        retryTask?.cancel()
        retryTask = nil
        isPresenting = true
        let item = queue.removeFirst()
        activePresentation = item
        let message =
            item.allowsDiagnostics
            ? "\(item.message)\n\n版本 \(AppErrorPresentation.versionText)"
            : item.message
        let controller = UIAlertController(
            title: item.title, message: message, preferredStyle: .alert)
        activeAlertController = controller
        #if DEBUG
        if AppFileDirectories.isRunningUITest {
            controller.view.accessibilityIdentifier = "ui-test.scene"
            controller.view.accessibilityValue =
                """
                \(ProcessInfo.processInfo.processIdentifier):\
                \(UITestSceneConfiguration.shared.snapshot.revision)
                """
        }
        #endif
        var recoveryActionButton: UIAlertAction?

        if let recoveryAction = item.recoveryAction {
            let action = UIAlertAction(title: recoveryAction.title, style: .default) {
                [weak self] _ in
                switch recoveryAction {
                case .openAppSettings:
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                self?.finishAlert()
            }
            recoveryActionButton = action
            controller.addAction(action)
        }

        if item.allowsDiagnostics {
            if item.showsRecoveryLinks {
                controller.addAction(
                    UIAlertAction(title: "查看是否有更新", style: .default) { [weak self] _ in
                        UIApplication.shared.open(BIT101AppStore.url)
                        self?.finishAlert()
                    })
            }
            controller.addAction(
                UIAlertAction(title: "向开发者分享错误信息", style: .default) { [weak self] _ in
                    self?.presentReportSheet(for: item)
                })
        }
        if item.showsRecoveryLinks, item.allowsSchoolServiceLink {
            controller.addAction(
                UIAlertAction(title: item.schoolServiceLinkTitle, style: .default) {
                    [weak self] _ in
                    if let schoolServiceURL = item.schoolServiceURL {
                        UIApplication.shared.open(schoolServiceURL)
                    }
                    self?.finishAlert()
                })
        }
        let dismissAction = UIAlertAction(title: "知道了", style: .cancel) { [weak self] _ in
            self?.finishAlert()
        }
        controller.addAction(dismissAction)
        controller.preferredAction = recoveryActionButton ?? dismissAction
        presenter.present(controller, animated: true)
    }

    private func presentReportSheet(for item: AppErrorPresentation) {
        presentReportSheet(for: item, generation: presentationGeneration)
    }

    private func presentReportSheet(for item: AppErrorPresentation, generation: Int) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, self.presentationGeneration == generation else { return }
            guard let presenter = currentPresenter(), !(presenter is UIAlertController) else {
                retryReportSheet(for: item, generation: generation)
                return
            }
            let controller = UIHostingController(
                rootView: AppErrorReportSheet(alert: item) { [weak self] in
                    self?.finishReportSheet()
                })
            controller.modalPresentationStyle = .pageSheet
            let delegate = ReportPresentationDelegate { [weak self] in self?.finishReportSheet() }
            reportDelegate = delegate
            reportController = controller
            controller.presentationController?.delegate = delegate
            presenter.present(controller, animated: true)
        }
    }

    private func retryReportSheet(for item: AppErrorPresentation, generation: Int) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, self.presentationGeneration == generation else { return }
            self.presentReportSheet(for: item, generation: generation)
        }
    }

    private func finishAlert() {
        finishPresentedItem()
    }

    private func finishPresentedItem() {
        guard let presentationID = activePresentationID else {
            isPresenting = false
            presentNextIfPossible()
            return
        }
        activePresentation = nil
        activeAlertController = nil
        isPresenting = false
        let waiters = dismissalWaiters.removeValue(forKey: presentationID) ?? []
        waiters.forEach { $0.continuation.resume() }
        presentNextIfPossible()
    }

    private func finishReportSheet() {
        guard isPresenting, let presentationID = activePresentationID else { return }
        reportController = nil
        reportDelegate = nil
        let generation = presentationGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, self.presentationGeneration == generation,
                self.activePresentationID == presentationID
            else { return }
            self.finishPresentedItem()
        }
    }

    private func retryPresentation() {
        guard retryTask == nil else { return }
        let generation = presentationGeneration
        let delay = retryDelay
        retryTask = Task { @MainActor [weak self] in
            do { try await delay() } catch {
                if self?.presentationGeneration == generation { self?.retryTask = nil }
                return
            }
            guard let self, !Task.isCancelled, self.presentationGeneration == generation else {
                return
            }
            self.retryTask = nil
            self.presentNextIfPossible()
        }
    }

    static func availableViewController(using presenter: @MainActor () -> UIViewController?)
        async throws -> UIViewController?
    {
        try Task.checkCancellation()
        while let controller = presenter() {
            if !(controller is UIAlertController), !controller.isBeingDismissed,
                controller.presentedViewController == nil
            {
                return controller
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        return nil
    }

    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
        guard let root = scenes.flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController
        else { return nil }

        func descend(_ controller: UIViewController) -> UIViewController {
            if let presented = controller.presentedViewController, !presented.isBeingDismissed {
                return descend(presented)
            }
            if let navigation = controller as? UINavigationController,
                let visible = navigation.visibleViewController
            {
                return descend(visible)
            }
            if let tab = controller as? UITabBarController,
                let selected = tab.selectedViewController
            {
                return descend(selected)
            }
            return controller
        }
        return descend(root)
    }
}

private final class ReportPresentationDelegate: NSObject, UIAdaptivePresentationControllerDelegate {
    let onDismiss: () -> Void
    init(onDismiss: @escaping () -> Void) { self.onDismiss = onDismiss }
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        onDismiss()
    }
}

extension View {
    /// 向页面状态组件注入主 App 的诊断恢复操作，保持设计系统与错误基础设施解耦。
    func diagnosticRecoveryActions() -> some View {
        #if DEBUG
        let sceneRevision: Int? =
            AppFileDirectories.isRunningUITest
            ? UITestSceneConfiguration.shared.snapshot.revision : nil
        #endif
        return environment(\.appDiagnosticAlert) { alert in
            #if DEBUG
            if let sceneRevision {
                guard UITestSceneConfiguration.shared.snapshot.revision == sceneRevision else {
                    return
                }
            }
            #endif
            AppErrorPresenter.shared.present(alert)
        }
        .environment(\.appDiagnosticModalActivity) { id, isPresented in
            #if DEBUG
            if let sceneRevision {
                guard UITestSceneConfiguration.shared.snapshot.revision == sceneRevision else {
                    return
                }
            }
            #endif
            AppErrorPresenter.shared.setModalPresented(isPresented, id: id)
        }
        .environment(\.appFailureRecoveryActions) { title, message, allowsDiagnostics, error in
            AnyView(
                DiagnosticRecoveryActions(
                    title: title, message: message, allowsDiagnostics: allowsDiagnostics,
                    underlyingError: error))
        }
    }
}

struct DiagnosticRecoveryActions: View {
    @Environment(\.appInteractionEvidence) private var interactionEvidence
    let title: String
    let message: String
    let allowsDiagnostics: Bool
    var underlyingError: (any Error)? = nil
    @State private var reportAlert: AppAlert?

    var presentation: AppErrorPresentation {
        AppErrorPresentation(
            alert: AppAlert(
                title: title, message: message, allowsDiagnostics: allowsDiagnostics,
                underlyingError: underlyingError))
    }

    var body: some View {
        let presentation = presentation
        VStack(spacing: AppDesignSystem.Spacing.regular) {
            if SchoolServiceIssue(error: underlyingError) != nil {
                Text(presentation.message)
                    .font(AppDesignSystem.Typography.footnote)
                    .foregroundStyle(AppDesignSystem.Foreground.secondary)
            }
            if presentation.allowsSchoolServiceLink,
                let schoolServiceURL = presentation.schoolServiceURL
            {
                Link(presentation.schoolServiceLinkTitle, destination: schoolServiceURL)
                    .accessibilityIdentifier("diagnostic.school-service")
                    .foregroundStyle(AppDesignSystem.Foreground.secondary)
            }
            if presentation.allowsDiagnostics {
                Link("查看是否有更新", destination: BIT101AppStore.url)
                    .accessibilityIdentifier("ui.diagnostic-recovery-actions.update")
                Button("向开发者分享错误信息") {
                    interactionEvidence?("diagnostic.school-service", "tap")
                    interactionEvidence?("ui.diagnostic-recovery-actions.update", "tap")
                    reportAlert = AppAlert(
                        title: title, message: message, underlyingError: underlyingError)
                }
            }
        }
        .sheet(item: $reportAlert) { AppErrorReportSheet(alert: $0) }
    }
}

private enum ErrorReportConfirmation: String, Identifiable {
    case missingContact
    case rawResponse

    var id: String { rawValue }
}

private struct AppErrorReportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appInteractionEvidence) private var interactionEvidence
    @State private var viewModel: ErrorReportViewModel
    @State private var confirmation: ErrorReportConfirmation?
    @State private var submissionTask: Task<Void, Never>?
    @State private var confirmationTask: Task<Void, Never>?
    @FocusState private var isContactFocused: Bool
    let onClose: (() -> Void)?

    init(alert: any DiagnosticAlertPresentable, onClose: (() -> Void)? = nil) {
        _viewModel = State(initialValue: ErrorReportViewModel(alert: alert))
        self.onClose = onClose
    }

    var body: some View {
        NavigationStack {
            Form {
                modePickerSection
                errorSummarySection
                Section("留言（可选）") {
                    TextField(
                        "", text: $viewModel.comment, prompt: AppInputPrompt.text("可补充问题现象或复现步骤"),
                        axis: .vertical
                    )
                    .lineLimit(3...6)
                    .accessibilityIdentifier("error-report.comment")
                }
                Section("联系方式（可选）") {
                    TextField(
                        "", text: $viewModel.contact, prompt: AppInputPrompt.text("微信、QQ 或邮箱"),
                        axis: .vertical
                    )
                    .lineLimit(1...3)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($isContactFocused)
                    .accessibilityLabel("联系方式")
                    .accessibilityHint("可填写微信、QQ、邮箱或其他联系方式")
                    .accessibilityIdentifier("ui.app-error-report-sheet.联系方式")
                }
            }
            .navigationTitle("分享错误信息")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { close() }
                        .accessibilityIdentifier("ui.app-error-report-sheet.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(viewModel.isSubmitting ? "提交中" : "提交") {
                        requestSubmission()
                    }.disabled(viewModel.isSubmitting || !viewModel.allowsSubmission)
                        .accessibilityIdentifier("ui.app-error-report-sheet.submit")
                }
            }
            .task { await viewModel.load() }
            .onDisappear { cancelTasks() }
            .onReceive(AppAccountSession.storage.changes) { _ in
                if !viewModel.isCurrentAccount { cancelTasks() }
            }
            .alert(item: $confirmation) { item in
                switch item {
                case .missingContact:
                    Alert(
                        title: Text("你没有填写联系方式"),
                        message: Text("开发者非常希望与你沟通，向你反馈。"),
                        primaryButton: .default(Text("继续提交"), action: continueSubmission),
                        secondaryButton: .cancel(Text("返回补充"), action: { isContactFocused = true })
                    )
                case .rawResponse:
                    Alert(
                        title: Text("确认提交原始网络响应？"),
                        message: Text(
                            """
                            原始网络响应可能包含学号、姓名、课程、成绩等个人信息。密码、Cookie、Token 等认证信息会强制脱敏。\n\n报告由开发者私下用\
                            于排查本 App 的故障，排查完成后删除。信息使用咨询：systemd@linux.do。
                            """
                        ),
                        primaryButton: .default(Text("确认提交"), action: submitAndClose),
                        secondaryButton: .cancel(Text("取消"))
                    )
                }
            }
        }
        .interactiveDismissDisabled(viewModel.isSubmitting || hasUnsavedInput)
    }

    private var hasUnsavedInput: Bool {
        !viewModel.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !viewModel.contact.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || viewModel.mode != .sanitized
    }

    private var modePickerSection: some View {
        Section {
            Picker("内容", selection: $viewModel.mode) {
                ForEach(ErrorReportViewModel.Mode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            .appSelectionFeedback(trigger: viewModel.mode)
            .onChange(of: viewModel.mode) { _, _ in
                interactionEvidence?("ui.app-error-report-sheet.mode", "selection")
            }
            .accessibilityIdentifier("ui.app-error-report-sheet.mode")
            .appInteractiveListRow()
            modeExplanation
        } header: {
            AppListSectionHeader("选择提交内容")
        }
    }

    private var errorSummarySection: some View {
        Section("本次错误") {
            VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.regular) {
                Text(viewModel.alert.title)
                    .font(AppDesignSystem.Typography.title)
                    .foregroundStyle(AppDesignSystem.Foreground.primary)
                Text(viewModel.alert.message)
                    .font(AppDesignSystem.Typography.body)
                    .foregroundStyle(AppDesignSystem.Foreground.secondary)
                    .textSelection(.enabled)
                Text("包含最近 \(viewModel.diagnostics.count) 条网络记录")
                    .font(AppDesignSystem.Typography.footnote)
                    .foregroundStyle(AppDesignSystem.Foreground.tertiary)

                if let message = viewModel.resultMessage {
                    Text(message)
                        .font(AppDesignSystem.Typography.footnote)
                        .foregroundStyle(AppDesignSystem.Foreground.secondary)
                }
            }
        }
    }

    private func requestSubmission() {
        if viewModel.contact.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            confirmation = .missingContact
        } else {
            continueSubmission()
        }
    }

    private func continueSubmission() {
        if viewModel.mode == .raw {
            confirmationTask?.cancel()
            confirmationTask = Task { @MainActor in
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                guard !Task.isCancelled, viewModel.isCurrentAccount else { return }
                confirmation = .rawResponse
            }
        } else {
            submitAndClose()
        }
    }

    private func submitAndClose() {
        submissionTask?.cancel()
        submissionTask = Task { if await viewModel.submit(), !Task.isCancelled { close() } }
    }

    private func close() {
        cancelTasks()
        dismiss()
        onClose?()
    }

    private func cancelTasks() {
        submissionTask?.cancel()
        submissionTask = nil
        confirmationTask?.cancel()
        confirmationTask = nil
    }

    @ViewBuilder
    private var modeExplanation: some View {
        if viewModel.mode == .sanitized {
            (Text("仅包含 App 版本、设备与系统信息、网络状态、请求接口、状态码等；")
                .foregroundStyle(AppDesignSystem.Foreground.secondary)
                + Text("系统会自动隐藏密码、Cookie、Token、姓名、学号等敏感字段。")
                .font(AppDesignSystem.Typography.footnoteEmphasis)
                .foregroundStyle(AppDesignSystem.Palette.Accent.primary))
                .font(AppDesignSystem.Typography.footnote)
        } else {
            (Text("包含接口返回的原始内容，")
                .foregroundStyle(AppDesignSystem.Foreground.secondary)
                + Text("可能包含学号、姓名、课程、成绩等个人信息。")
                .font(AppDesignSystem.Typography.footnoteEmphasis)
                .foregroundStyle(AppDesignSystem.Palette.Accent.primary)
                + Text("密码、Cookie、Token 等认证信息仍会强制脱敏。")
                .font(AppDesignSystem.Typography.footnoteEmphasis)
                .foregroundStyle(AppDesignSystem.Foreground.secondary))
                .font(AppDesignSystem.Typography.footnote)
        }
    }

}

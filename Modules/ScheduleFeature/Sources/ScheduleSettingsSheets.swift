#if os(iOS)
import ScheduleDomain
import TransportCore
import DesignSystemKit
import SwiftUI

public struct ScheduleTermPickerPage: View {
    @Environment(\.appInteractionEvidence) private var interactionEvidence
    var viewModel: ScheduleViewModel
    @State private var selectionFeedbackToken = 0

    public init(viewModel: ScheduleViewModel) { self.viewModel = viewModel }

    public var body: some View {
        List {
            Section("选择学期") {
                termsSectionContent
            }
        }
        .accessibilityIdentifier("interaction.ScheduleTermPickerPage.list")
        .appGroupedListStyle()
        .appSelectionFeedback(trigger: selectionFeedbackToken)
        .navigationTitle("切换学期")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await viewModel.loadAvailableTerms()
        }
        .refreshable {
            interactionEvidence?("interaction.ScheduleTermPickerPage.refreshable", "refresh")

            await viewModel.loadAvailableTerms()
        }
    }

    @ViewBuilder
    private var termsSectionContent: some View {
        if viewModel.isLoadingTerms {
            loadingTermsRow
        } else if viewModel.availableTerms.isEmpty {
            emptyTermsView
        } else {
            termsList
        }
    }

    private var loadingTermsRow: some View {
        HStack(spacing: AppDesignSystem.Spacing.regular) {
            Spacer()
            ProgressView()
            Spacer()
        }
    }

    @ViewBuilder
    private var emptyTermsView: some View {
        if viewModel.verificationChallenge != nil {
            AppEmptyState(
                title: "等待短信验证",
                systemImage: "message",
                message: "完成短信验证后获取学期列表。"
            )
        } else {
            let title = viewModel.hasLoadedAvailableTerms ? "暂无可选学期" : "学期列表尚未加载"
            AppEmptyState(
                title: title,
                systemImage: "calendar",
                actionTitle: "重新加载"
            ) {
                Task { await viewModel.loadAvailableTerms() }
            }
        }
    }

    private var termsList: some View {
        ForEach(viewModel.availableTerms, id: \.self) { term in
            termRow(term)
        }
    }

    private func termRow(_ term: String) -> some View {
        let isCurrentTerm = viewModel.settingsSnapshot.currentTerm == term
        return Button {
            selectionFeedbackToken &+= 1
            Task { await viewModel.syncCourses(term: term) }
        } label: {
            HStack(spacing: AppDesignSystem.Spacing.regular) {
                Text(term)
                Spacer()
                termTrailingIndicator(term)
            }
            .contentShape(Rectangle())
        }
        .disabled(
            viewModel.isSyncingCourses || viewModel.isLoadingTerms || isCurrentTerm
        )
        .appInteractiveListRow()
        .accessibilityAddTraits(isCurrentTerm ? .isSelected : [])
        .accessibilityIdentifier("ui.schedule-term-picker-page.term")
    }

    @ViewBuilder
    private func termTrailingIndicator(_ term: String) -> some View {
        if viewModel.isSyncingCourses, viewModel.syncingTerm == term {
            ProgressView()
        } else if viewModel.settingsSnapshot.currentTerm == term {
            Image(systemName: "checkmark")
                .font(AppDesignSystem.Typography.bodyEmphasis)
        }
    }
}

/// 学期起始日期的滚轮选择页。
public struct ScheduleSemesterStartDatePickerPage: View {
    let schoolDate: Date?
    let onSubmit: (Date?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draftDate: Date
    @State private var usesSchoolDate = false

    public init(date: Date, schoolDate: Date?, onSubmit: @escaping (Date?) -> Void) {
        self.schoolDate = schoolDate
        self.onSubmit = onSubmit
        _draftDate = State(initialValue: date)
    }

    public var body: some View {
        VStack(spacing: AppDesignSystem.Spacing.section) {
            DatePicker(
                "学期起始日期",
                selection: Binding(
                    get: { draftDate },
                    set: {
                        draftDate = $0
                        usesSchoolDate = false
                    }
                ),
                displayedComponents: .date
            )
            .datePickerStyle(.wheel)
            .labelsHidden()
            .accessibilityLabel("学期起始日期")
            .environment(\.calendar, ScheduleDateCodec.calendar)
            .environment(\.timeZone, ScheduleDateCodec.calendar.timeZone)
            .appSelectionFeedback(trigger: draftDate)
            .accessibilityIdentifier("ui.schedule-semester-start-date-picker-page.学期起始日期")

            if let schoolDate {
                Button("使用学校日期") {
                    draftDate = schoolDate
                    usesSchoolDate = true
                }
            }
        }
        .navigationTitle("学期起始日期")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") {
                    dismiss()
                }
                .accessibilityIdentifier("ui.schedule-semester-start-date-picker-page.cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") {
                    onSubmit(usesSchoolDate ? nil : draftDate)
                    dismiss()
                }
                .accessibilityIdentifier("ui.schedule-semester-start-date-picker-page.done")
            }
        }
    }
}

/// 课程提醒提前显示阈值的滚轮选择页。
public struct CourseLiveActivityLeadMinutesPickerPage: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var value: Int
    @State private var draftValue: Int

    public init(value: Binding<Int>) {
        _value = value
        _draftValue = State(initialValue: value.wrappedValue)
    }

    /// 使用原生 wheel picker 提供 1...60 分钟的阈值选择。
    public var body: some View {
        Picker("提前显示阈值", selection: $draftValue) {
            ForEach(1...60, id: \.self) { minute in
                Text("\(minute) 分钟")
                    .tag(minute)
            }
        }
        .pickerStyle(.wheel)
        .labelsHidden()
        .accessibilityLabel("提前显示阈值")
        .appSelectionFeedback(trigger: draftValue)
        .navigationTitle("提前显示阈值")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") {
                    dismiss()
                }
                .accessibilityIdentifier(
                    "ui.course-live-activity-lead-minutes-picker-page.cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") {
                    value = draftValue
                    dismiss()
                }
                .accessibilityIdentifier(
                    "ui.course-live-activity-lead-minutes-picker-page.done")
            }
        }
        .accessibilityIdentifier("ui.course-live-activity-lead-minutes-picker-page.提前显示阈值")
    }
}

/// 导出的课表压缩编码预览页。
///
/// 文本区域显示完整编码，用户可复制、分享或手动导入。
public struct ScheduleExportCodeSheet: View {
    public init(code: String) { self.code = code }
    let code: String

    @Environment(\.dismiss) private var dismiss
    @State private var didCopy = false

    public var body: some View {
        NavigationStack {
            VStack(spacing: AppDesignSystem.Spacing.section) {
                Text("课表编码包含已排课程。")
                    .font(AppDesignSystem.Typography.footnote)
                    .foregroundStyle(AppDesignSystem.Foreground.secondary)
                ScrollView {
                    Text(code)
                        .font(AppDesignSystem.Typography.footnote.monospacedDigit())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(AppDesignSystem.Spacing.content)
                        .background(
                            AppDesignSystem.Palette.Background.secondaryGrouped,
                            in: AppDesignSystem.roundedRectangle(AppDesignSystem.Radius.card))
                }
                .accessibilityIdentifier("interaction.ScheduleExportCodeSheet.scroll")

                Button {
                    UIPasteboard.general.string = code
                    didCopy = true
                } label: {
                    Label("复制到剪贴板", systemImage: "doc.on.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(AppDesignSystem.Spacing.section)
            .navigationTitle("分享课表")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                    .accessibilityIdentifier("ui.schedule-export-code-sheet.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    ShareLink(item: code)
                        .accessibilityIdentifier("schedule.export.share")
                }
            }
            .alert("已复制", isPresented: $didCopy) {
                Button("知道了", role: .cancel) {}
                    .accessibilityIdentifier("ui.schedule-export-code-sheet.知道了")
            } message: {
                Text("课表已复制到剪贴板。")
            }
        }
    }
}

/// 导入课表压缩编码窗口。
///
/// 导入窗口提供两种入口：
/// - 手动粘贴/编辑编码
/// - 从剪贴板读取编码
public struct ScheduleImportCodeSheet: View {
    let appStoreURL: URL
    let onImport: (String) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var text: String
    @State private var localAlert: AppAlert?
    @State private var unsupportedFormatVersion: Int?
    @State private var importTask: Task<Void, Never>?
    @FocusState private var isEditingCode: Bool

    public init(
        initialText: String, appStoreURL: URL, onImport: @escaping (String) async throws -> Void
    ) {
        self.onImport = onImport
        self.appStoreURL = appStoreURL
        _text = State(initialValue: initialText)
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: AppDesignSystem.Spacing.section) {
                TextEditor(text: $text)
                    .focused($isEditingCode)
                    .font(AppDesignSystem.Typography.footnote.monospacedDigit())
                    .frame(minHeight: AppDesignSystem.Schedule.settingsPanelMinimumHeight)
                    .padding(AppDesignSystem.Spacing.regular)
                    .background(
                        AppDesignSystem.Palette.Background.secondaryGrouped,
                        in: AppDesignSystem.roundedRectangle(AppDesignSystem.Radius.card)
                    )
                    .accessibilityLabel("课表编码")
                    .accessibilityIdentifier("schedule.import.code")

                HStack(spacing: AppDesignSystem.Spacing.content) {
                    Button(action: handlePasteClipboard) {
                        Label("粘贴剪贴板", systemImage: "doc.on.clipboard")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(AppDesignSystem.Foreground.primaryColor)

                    Button(action: startImport) {
                        Label("导入", systemImage: "square.and.arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        importTask != nil
                            || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(AppDesignSystem.Spacing.section)
            .navigationTitle("导入课表")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                    .accessibilityIdentifier("schedule.import-code.cancel")
                }
            }
            .diagnosticAlert(item: $localAlert)
            .alert(
                "需要更新 BIT101",
                isPresented: Binding(
                    get: { unsupportedFormatVersion != nil },
                    set: { if !$0 { unsupportedFormatVersion = nil } }
                )
            ) {
                Button("前往 App Store") {
                    openURL(appStoreURL)
                }
                .keyboardShortcut(.defaultAction)
                Button("取消", role: .cancel) {}
                    .accessibilityIdentifier("schedule.import-upgrade.cancel")
            } message: {
                Text("该课表使用 BIT101SCH\(unsupportedFormatVersion ?? 0) 格式，请更新 BIT101 后再导入。")
            }
        }
        .interactiveDismissDisabled(
            importTask != nil || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )
        .onDisappear { importTask?.cancel() }
    }

    private func handlePasteClipboard() {
        guard let clipboard = UIPasteboard.general.string,
            !clipboard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            localAlert = AppAlert.userInput(
                title: "粘贴失败",
                message: "剪贴板中没有可用的课表编码。"
            )
            return
        }
        text = clipboard
    }

    private func startImport() {
        guard importTask == nil else { return }
        isEditingCode = false
        let code = text
        importTask = Task { @MainActor in
            defer { importTask = nil }
            await performImport(code: code)
        }
    }

    private func performImport(code: String) async {
        do {
            try await onImport(code)
            try Task.checkCancellation()
            dismiss()
        } catch  where TaskCancellation.matches(error) {
            return
        } catch let error as ScheduleShareCodeError {
            if case .unsupportedNewerFormat(let version) = error {
                unsupportedFormatVersion = version
            } else {
                localAlert = AppAlert.userInput(
                    title: "导入失败", message: error.localizedDescription)
            }
        } catch {
            localAlert = AppAlert.userInput(
                title: "导入失败", message: error.localizedDescription)
        }
    }
}

/// 课表重命名窗口。
///
/// 主课表和分享课表共用这个重命名编辑器。
public struct ScheduleRenameSheet: View {
    let title: String
    let initialName: String
    let onSubmit: (String) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var localAlert: AppAlert?
    private var hasChanges: Bool { text != initialName }

    public init(title: String, initialName: String, onSubmit: @escaping (String) throws -> Void) {
        self.title = title
        self.initialName = initialName
        self.onSubmit = onSubmit
        _text = State(initialValue: initialName)
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("", text: $text, prompt: AppInputPrompt.text("课表名称"))
                        .accessibilityIdentifier("schedule.rename.name")
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                    .accessibilityIdentifier("ui.schedule-rename-sheet.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确定", action: handleConfirm)
                        .accessibilityIdentifier("ui.schedule-rename-sheet.confirm")
                }
            }
            .diagnosticAlert(item: $localAlert)
        }
        .interactiveDismissDisabled(hasChanges)
    }

    private func handleConfirm() {
        do {
            try onSubmit(text)
            dismiss()
        } catch {
            localAlert = AppAlert.userInput(
                title: "保存失败", message: error.localizedDescription)
        }
    }
}

#endif

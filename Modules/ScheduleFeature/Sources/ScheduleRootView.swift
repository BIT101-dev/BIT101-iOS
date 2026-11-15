#if os(iOS)
import ClientCore
import DesignSystemKit
import ScheduleDomain
import SwiftUI

private struct ScheduleCurrentDateKey: EnvironmentKey {
    static var defaultValue: Date { .now }
}

extension EnvironmentValues {
    var scheduleCurrentDate: Date {
        get { self[ScheduleCurrentDateKey.self] }
        set { self[ScheduleCurrentDateKey.self] = newValue }
    }
}

struct ScheduleCourseSectionTracking: ViewModifier {
    let viewModel: ScheduleViewModel
    let showingClassrooms: Bool?
    @Binding var selection: ScheduleSection

    func body(content: Content) -> some View {
        content
            .onChange(of: viewModel.accountGeneration) { _, _ in
                if selection != .courses { selection = .courses }
            }
            .onChange(
                of: showingClassrooms == true ? nil : viewModel.selectedSection, initial: true
            ) { _, section in
                guard let section else { return }
                let next = showingClassrooms == false && section == .classroom ? .courses : section
                if next != .classroom, selection != next { selection = next }
            }
    }
}

// MARK: - Schedule Root

/// 日程页根视图。
///
/// 竖屏沿顶部公共 segmented 切换分区，横屏并排呈现课表与 DDL。
/// 页面正文保持独立布局，底部玻璃效果稳定，轻扫切换继续可用。
public struct ScheduleRootView: View {
    @Environment(\.appExpandedNavigation) private var expandedNavigation
    @Environment(\.appPageIsVisible) private var isPageVisible
    @Environment(\.appWindowLayout) private var layout
    /// 壳层深链请求的目标分栏，例如从小组件点进来直接落到课表。
    @Binding var requestedSection: ScheduleSection?
    let destinations: ScheduleDestinations
    private let showingClassrooms: Bool?
    private var displayedSection: ScheduleSection {
        guard let showingClassrooms else { return viewModel.selectedSection }
        if showingClassrooms { return .classroom }
        return lastCourseSection
    }
    @Bindable private var viewModel: ScheduleViewModel
    @State private var lastCourseSection: ScheduleSection = .courses
    @State private var courseTabResetSignal = 0

    private struct PagePresentation: View {
        @Environment(\.appPageIsVisible) private var isPageVisible
        @Environment(\.appWindowLayout) private var layout
        let viewModel: ScheduleViewModel
        let section: ScheduleSection
        private var isCoursesVisible: Bool {
            isPageVisible && section != .classroom && (section == .courses || layout.isLandscape)
        }
        private var isDDLVisible: Bool {
            isPageVisible && section != .classroom && (section == .ddl || layout.isLandscape)
        }
        private var isClassroomVisible: Bool {
            isPageVisible && section == .classroom && viewModel.selectedSection == .classroom
        }
        private var isScheduleSurfaceActive: Bool {
            isCoursesVisible || isDDLVisible || isClassroomVisible
        }
        private var automaticSyncTaskID: String {
            [
                "\(isCoursesVisible)", "\(isDDLVisible)", "\(viewModel.hasLoaded)",
                "\(viewModel.isLoadingCache)", "\(viewModel.isCacheWritable)",
                "\(viewModel.accountGeneration)", "\(viewModel.repository.recoveryGeneration)",
                "\(viewModel.activeCourseSchedule.isPrimary)",
                "\(viewModel.verificationChallenge == nil)",
            ].joined(separator: "|")
        }

        var body: some View {
            Color.clear
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .task(id: isClassroomVisible && !viewModel.isLoadingCache) {
                    guard isClassroomVisible, !viewModel.isLoadingCache else { return }
                    viewModel.classroom.startClassroomPageRefresh()
                }
                .task(id: automaticSyncTaskID) {
                    guard !viewModel.isLoadingCache else { return }
                    if isCoursesVisible {
                        await viewModel.syncInitialCoursesIfNeeded()
                    }
                    guard !Task.isCancelled, viewModel.verificationChallenge == nil else { return }
                    if isDDLVisible {
                        await viewModel.ddl.syncInitialDDLIfNeeded()
                    }
                }
                .sheet(
                    item: Binding(
                        get: { isScheduleSurfaceActive ? viewModel.verificationChallenge : nil },
                        set: { challenge in
                            if isScheduleSurfaceActive, challenge == nil {
                                viewModel.dismissChallenge()
                            }
                        })
                ) { challenge in
                    AppVerificationSheet(
                        maskedPhone: challenge.maskedPhone,
                        isSubmitting: viewModel.isSubmittingVerificationCode,
                        errorMessage: viewModel.verificationError,
                        submitTitle: "验证并继续",
                        onCancel: viewModel.dismissChallenge,
                        onSubmit: { code in await viewModel.submitVerificationCode(code) },
                        isCaptcha: challenge.isCaptcha, captchaImage: challenge.captchaImageData)
                }
                .verifySchoolChallengeStep(
                    viewModel: viewModel.ddl, isEnabled: isCoursesVisible || isDDLVisible)
        }
    }

    public init(
        viewModel: ScheduleViewModel, requestedSection: Binding<ScheduleSection?>,
        destinations: ScheduleDestinations,
        showingClassrooms: Bool? = nil
    ) {
        self.viewModel = viewModel
        _requestedSection = requestedSection
        self.destinations = destinations
        self.showingClassrooms = showingClassrooms
    }

    /// 日程主页主体。
    public var body: some View {
        ZStack {
            AppRetainedPage(isVisible: displayedSection != .classroom) {
                rootNavigationStack
            }
            AppRetainedPage(isVisible: displayedSection == .classroom) {
                content(showingClassroom: true)
            }
        }
        .modifier(ScheduleClock())
        .background(AppDesignSystem.Palette.Background.grouped)
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .task {
            await viewModel.loadIfNeeded()
        }
        .onAppear {
            consumeSectionRequest()
        }
        .onChange(of: requestedSection) { _, _ in
            consumeSectionRequest()
        }
        .background {
            PagePresentation(viewModel: viewModel, section: displayedSection)
        }
        .environment(viewModel)
        .environment(viewModel.ddl)
        .modifier(
            ScheduleCourseSectionTracking(
                viewModel: viewModel, showingClassrooms: showingClassrooms,
                selection: $lastCourseSection))
    }

    private var navigationContentTopPadding: CGFloat {
        expandedNavigation ? layout.contentTopInset : AppDesignSystem.Spacing.none
    }

    private var rootNavigationStack: some View {
        NavigationStack {
            content(showingClassroom: false)
                .padding(.top, navigationContentTopPadding)
                .appBrowserNavigationBar(isPresented: layout.usesSideToolbar)
                .appHostedNavigationVisibility(isPageVisible && displayedSection != .classroom)
                .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func content(showingClassroom: Bool) -> some View {
        Group {
            if showingClassroom {
                FreeClassroomTabView(viewModel: viewModel.classroom)
                    .appBrowserHeader(isPresented: !expandedNavigation) { sectionTabs }
            } else {
                GeometryReader { proxy in
                    pairedPages
                        .padding(.bottom, missingBottomTabBarInset(for: proxy))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
        .appPageSwitch(onStep: switchSection)
        .appAccessibilitySurface()
        .accessibilityIdentifier("schedule.section-surface")
        .background(AppDesignSystem.Palette.Background.grouped)
        .safeAreaInset(edge: .top, spacing: AppDesignSystem.Spacing.none) {
            if !expandedNavigation && !showingClassroom {
                sectionTabs.padding(.top, layout.contentTopInset)
                    .background(
                        AppDesignSystem.Palette.Background.grouped, ignoresSafeAreaEdges: .top)
            }
        }
        .allowsHitTesting(!viewModel.isLoadingCache)
        .overlay {
            if viewModel.isLoadingCache {
                AppLoadingState(title: "正在读取日程").background(.regularMaterial)
            }
        }
        .safeAreaInset(edge: .top, spacing: AppDesignSystem.Spacing.none) {
            if viewModel.hasPersistenceConflict {
                SchedulePersistenceConflictView(repository: viewModel.repository)
                    .padding(AppDesignSystem.Spacing.content)
                    .background(AppDesignSystem.Palette.Background.grouped)
            } else if viewModel.hasCacheReadFailure || viewModel.requiresRecoveryConfirmation {
                ScheduleCacheRecoveryView(repository: viewModel.repository)
                    .padding(AppDesignSystem.Spacing.content)
                    .background(AppDesignSystem.Palette.Background.grouped)
            }
        }
    }

    private var pairedPages: some View {
        AppPairedPages(
            showsFirst: (displayedSection == .classroom ? lastCourseSection : displayedSection)
                == .courses
        ) {
            coursePage
        } second: {
            ddlPage
        }
        .ignoresSafeArea(.container, edges: layout.usesBottomTabBar ? [] : .bottom)
    }

    private var coursePage: some View {
        CourseScheduleTabView(
            viewModel: viewModel, resetSignal: courseTabResetSignal,
            destinations: destinations)
    }

    private var ddlPage: some View {
        DDLScheduleTabView(viewModel: viewModel.ddl)
            .safeAreaPadding(
                .bottom,
                layout.usesBottomTabBar
                    ? AppDesignSystem.Spacing.none : layout.safeAreaInsets.bottom)
    }

    private func missingBottomTabBarInset(for proxy: GeometryProxy) -> CGFloat {
        guard layout.usesBottomTabBar, layout.size.height > 0
        else {
            return AppDesignSystem.Spacing.none
        }
        let actualBottomInset =
            layout.size.height - proxy.frame(in: .global).maxY
        return max(layout.safeAreaInsets.bottom + 49 - actualBottomInset, 0)
    }

    @ViewBuilder private var sectionTabs: some View {
        if layout.isLandscape {
            AppSegmentedPicker(
                title: "日程分区",
                selection: Binding(
                    get: { viewModel.selectedSection == .classroom },
                    set: { viewModel.selectedSection = $0 ? .classroom : .courses })
            ) {
                Text("课表与 DDL").tag(false)
                Text("空教室").tag(true)
            }
        } else {
            ScheduleSectionTabs(
                selectedSection: $viewModel.selectedSection,
                courseTitle: viewModel.activeCourseScheduleTitle)
        }
    }

    /// 根据方向切换一级分区。
    private func switchSection(step: Int) -> Bool {
        let allSections: [ScheduleSection] =
            layout.isLandscape ? [.courses, .classroom] : ScheduleSection.allCases
        let currentSection =
            layout.isLandscape && viewModel.selectedSection == .ddl
            ? ScheduleSection.courses : viewModel.selectedSection
        guard let currentIndex = allSections.firstIndex(of: currentSection) else { return false }

        let nextIndex = currentIndex + step
        guard allSections.indices.contains(nextIndex) else { return false }

        viewModel.selectedSection = allSections[nextIndex]
        return true
    }

    /// 消费来自 App 壳层的深链跳转请求。
    private func consumeSectionRequest() {
        guard let requestedSection else { return }

        viewModel.selectedSection = requestedSection
        if requestedSection == .courses {
            // 从小组件、锁屏组件或灵动岛回到课表时，发一个“回首页”信号，
            // 让课表分栏按正常 dismiss 路径收起当前 sheet。
            courseTabResetSignal &+= 1
            viewModel.showPrimarySchedule()
        }

        self.requestedSection = nil
    }
}

/// 页面与设置共用读取重试和部分恢复确认。
public struct ScheduleCacheRecoveryView: View {
    private var repository: ScheduleRepository
    @State private var isConfirmingRebuild = false
    @State private var rebuildGeneration = 0

    public init(repository: ScheduleRepository) { self.repository = repository }

    public var body: some View {
        VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.content) {
            Text(repository.hasReadFailure ? "日程读取受阻" : "日程已部分恢复")
                .font(AppDesignSystem.Typography.title)
            Text(
                repository.hasReadFailure
                    ? "原始数据已保留。请检查文件访问与 App 版本，再重试读取。" : "可用日程继续展示。请核对恢复结果，确认后保存并继续编辑。")
            Button("重试读取") { Task { await repository.reload() } }
                .accessibilityIdentifier("schedule.recovery.retry")
            if repository.canRebuildCache {
                Button("重建日程缓存", role: .destructive) {
                    rebuildGeneration = repository.accountGeneration
                    isConfirmingRebuild = true
                }
                .accessibilityIdentifier("schedule.recovery.rebuild")
            }
            if repository.requiresRecoveryConfirmation && !repository.hasReadFailure {
                Button("确认恢复结果") { Task { await repository.confirmRecovery() } }
                    .accessibilityIdentifier("schedule.recovery.confirm")
            }
        }
        .buttonStyle(.borderless)
        .disabled(repository.isConfirmingRecovery)
        .alert("重建日程缓存？", isPresented: $isConfirmingRebuild) {
            Button("重建", role: .destructive) {
                let generation = rebuildGeneration
                Task { await repository.rebuildCache(expectedGeneration: generation) }
            }
            .accessibilityIdentifier("schedule.recovery.rebuild.confirm")
            Button("取消", role: .cancel) {}
                .accessibilityIdentifier("schedule.recovery.rebuild.cancel")
        } message: {
            Text("将以当前可用日程覆盖该账号的损坏缓存，原文件内容会清除。学校日程可重新同步。")
        }
    }
}

/// 页面与设置共用版本选择，保留待处理编辑及独立同步修改。
public struct SchedulePersistenceConflictView: View {
    private var repository: ScheduleRepository

    public init(repository: ScheduleRepository) { self.repository = repository }

    public var body: some View {
        VStack(alignment: .leading, spacing: AppDesignSystem.Spacing.content) {
            Text("日程版本发生变化").font(AppDesignSystem.Typography.title)
            Text("本机与同步版本修改了相同内容。独立修改将共同保留，请选择冲突内容的版本。")
            Button("保留本机冲突内容") { Task { await repository.resolveStorageConflict(.keepLocal) } }
                .accessibilityIdentifier("schedule.conflict.keep-local")
            Button("采用同步冲突内容") { Task { await repository.resolveStorageConflict(.useCloud) } }
                .accessibilityIdentifier("schedule.conflict.use-cloud")
        }
        .buttonStyle(.borderless)
        .disabled(repository.isResolvingPersistenceConflict)
    }
}

/// 顶部公共分段切换条。
///
/// 根视图专注处理路由和副作用，segmented 样式细节由子视图承载。
private struct ScheduleSectionTabs: View {
    @Binding var selectedSection: ScheduleSection
    let courseTitle: String

    /// 日程页顶部公共分段控件。
    var body: some View {
        AppTopSegmentedPicker(title: "日程模块", selection: $selectedSection) {
            Text(courseTitle).tag(ScheduleSection.courses)
            Text(ScheduleSection.ddl.title).tag(ScheduleSection.ddl)
            Text(ScheduleSection.classroom.title).tag(ScheduleSection.classroom)
        }
    }
}

private struct ScheduleClock: ViewModifier {
    func body(content: Content) -> some View {
        TimelineView(.everyMinute) { context in
            content.environment(
                \.scheduleCurrentDate,
                ScheduleDateCodec.calendar.dateInterval(of: .minute, for: context.date)?.start
                    ?? context.date)
        }
    }
}

#endif

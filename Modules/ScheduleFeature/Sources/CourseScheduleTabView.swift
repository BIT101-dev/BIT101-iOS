#if os(iOS)
import ScheduleDomain
import DesignSystemKit
import SwiftUI

private struct ScheduleRefreshStatusHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

struct CourseScheduleRefreshStatusRow: View {
    var viewModel: ScheduleViewModel
    private var activeSchedule: ScheduleViewModel.CourseScheduleVariant {
        viewModel.activeCourseSchedule
    }
    var body: some View {
        refreshStatus
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("schedule.refresh-status")
    }
    @ViewBuilder private var refreshStatus: some View {
        if activeSchedule.isPrimary {
            AppRefreshStatusRow(
                isRefreshing: viewModel.isSyncingCourses,
                refreshingText: "正在刷新课表",
                lastUpdatedText: viewModel.coursesLastUpdatedText,
                actionTitle: "刷新",
                onRefresh: {
                    Task { await viewModel.syncSelectedTerm() }
                }
            )
        } else {
            AppRefreshStatusRow(
                isRefreshing: false,
                refreshingText: "",
                lastUpdatedText: activeSchedule.importedAt.map {
                    "导入时间：\($0.formatted(.dateTime.month().day().hour().minute()))"
                } ?? "分享课表",
                trailingText: "只读"
            )
        }
    }
}

struct CourseScheduleTabView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appWindowLayout) private var layout
    @Environment(\.scheduleCurrentDate) private var currentDate
    struct ScheduleCodePresentation: Identifiable {
        let id = UUID()
        let code: String
    }

    struct CourseSharePresentation: Identifiable {
        let id = UUID()
        let url: URL
        let subject: String
    }

    var viewModel: ScheduleViewModel
    let resetSignal: Int
    let destinations: ScheduleDestinations
    @State var selectedEntry: ScheduleCalendarEntry?
    @State var editingCustomScheduleID: String?
    @State var selectedDayAdjustmentContext: ScheduleDayAdjustmentContext?
    @State var customScheduleDraft = CustomScheduleDraft()
    @State var courseDraft = CourseDraft()
    @State var dayAdjustmentDraft = ScheduleDayAdjustmentDraft()
    @State var isShowingEditSchedule = false
    @State var isShowingCourseEditor = false
    @State var isShowingScheduleImport = false
    @State var exportedSchedule: ScheduleCodePresentation?
    @State var courseSharePresentation: CourseSharePresentation?
    @State var courseShareAlert: AppAlert?
    @State var isResolvingCourseShare = false
    @State var calendarMutationTask: Task<Void, Never>?
    @State var courseShareTask: Task<Void, Never>?
    @State var scheduleExportTask: Task<Void, Never>?
    @State var courseShareGeneration = 0
    @State var prefetchedCourseID: String?
    @State var prefetchedCourseResolution: ScheduleCourseShare?
    @State var refreshStatusRowHeight = AppDesignSystem.Schedule.refreshStatusRowHeight(
        contentHeight: AppDesignSystem.Size.Control.touchTarget)
    @AppStorage("schedule.calendar.axisMode") var storedCalendarAxisMode =
        ScheduleCalendarAxisMode.quantized.rawValue
    @State var calendarAxisZoomScale: CGFloat = AppDesignSystem.Schedule.timelineDefaultScale
    @State var calendarEntryProjection = ScheduleCalendarEntryProjection()
    @State private var timeColumnState = ScheduleTimeColumnState()

    var activeSchedule: ScheduleViewModel.CourseScheduleVariant {
        viewModel.activeCourseSchedule
    }

    var calendarAxisMode: ScheduleCalendarAxisMode {
        ScheduleCalendarAxisMode(rawValue: storedCalendarAxisMode) ?? .quantized
    }

    var supportsEditingDisplayedSchedule: Bool {
        activeSchedule.isPrimary && viewModel.isCacheWritable
    }

    @ViewBuilder private var addContentAction: some View {
        if supportsEditingDisplayedSchedule {
            Menu {
                Button("添加日程") {
                    editingCustomScheduleID = nil
                    customScheduleDraft = viewModel.customScheduleDraft(for: nil)
                    isShowingEditSchedule = true
                }
                .accessibilityIdentifier("schedule.add-custom")

                Button("添加课程") {
                    courseDraft = viewModel.courseDraft(for: viewModel.selectedWeek)
                    isShowingCourseEditor = true
                }
            } label: {
                AppFloatingActionButtonLabel(systemImage: "plus")
            }
            .buttonStyle(.plain)
            .tint(.primary)
            .accessibilityLabel("添加课表内容")
            .accessibilityIdentifier("schedule.add-content")
        }
    }

    @ViewBuilder
    private func entryDetailSheet(_ entry: ScheduleCalendarEntry) -> some View {
        ScheduleEntryDetailSheet(
            entry: entry,
            academicCourses: {
                let displayedCourses = entry.resolvedSourceIDs.compactMap { sourceID in
                    activeSchedule.courses.first(where: { $0.id == sourceID })
                }
                let identities = Set(displayedCourses.map(scheduleCourseIdentity))
                return activeSchedule.courses.filter {
                    identities.contains(scheduleCourseIdentity($0))
                }
            }(),
            currentWeek: viewModel.selectedWeek,
            currentTerm: activeSchedule.currentTerm,
            allowsCourseMutation: supportsEditingDisplayedSchedule,
            allowsCustomScheduleMutation: supportsEditingDisplayedSchedule,
            destinations: destinations,
            timeTable: viewModel.courseState.timeTable,
            buildings: viewModel.courseArrangementBuildings,
            courseArrangementDraftsForCourse: { courseID in
                viewModel.courseArrangementDrafts(forCourseID: courseID)
            },
            courseArrangementDraftForOccurrence: { courseID, week in
                guard
                    let course = activeSchedule.courses.first(where: { $0.id == courseID })
                else {
                    return nil
                }
                return viewModel.courseArrangementDraft(for: course, week: week)
            },
            onSaveCourseArrangements: saveCourseArrangements,
            onDeleteCourseOccurrence: { courseID, week in
                guard
                    let course = activeSchedule.courses.first(where: { $0.id == courseID })
                else { return }
                do {
                    try viewModel.deleteCourseOccurrence(id: course.id, week: week)
                    selectedEntry = nil
                } catch { presentSaveError(error) }
            },
            onDeleteCourse: { courseID in
                do {
                    try viewModel.deleteCourse(id: courseID)
                    selectedEntry = nil
                } catch { presentSaveError(error) }
            },
            onImportCourseOccurrence: { courseID, week in
                guard let content = calendarCourseContent(courseID: courseID, week: week)
                else { return }
                importCalendarEntries(content, term: activeSchedule.currentTerm)
            },
            onImportCourse: { courseID in
                guard let content = calendarCourseContent(courseID: courseID) else {
                    return
                }
                importCalendarEntries(content, term: activeSchedule.currentTerm)
            },
            onDeleteCalendarMarkers: { markerIDs, term in
                deleteCalendarEntries(markerIDs: markerIDs, term: term)
            },
            onDeleteCalendarCourse: { courseID, term in
                guard let content = calendarCourseContent(courseID: courseID) else {
                    return
                }
                deleteCalendarEntries(content, term: term)
            },
            onImportExam: { examID in
                guard let exam = activeSchedule.exams.first(where: { $0.id == examID })
                else { return }
                importCalendarEntries(.exam(exam), term: activeSchedule.currentTerm)
            },
            onImportCustomSchedule: { scheduleID in
                guard
                    let schedule = activeSchedule.customSchedules.first(where: {
                        $0.id == scheduleID
                    })
                else { return }
                importCalendarEntries(
                    .customSchedule(schedule), term: activeSchedule.currentTerm)
            },
            onDeleteCalendarEntry: { markerID, term in
                if entry.kind == .custom,
                    let schedule = activeSchedule.customSchedules.first(where: {
                        $0.id == entry.sourceID
                    })
                {
                    deleteCalendarEntries(.customSchedule(schedule), term: term)
                } else {
                    deleteCalendarEntries(markerIDs: Set([markerID]), term: term)
                }
            },
            onEditCustomSchedule: {
                if let schedule = viewModel.courseState.customSchedules.first(where: {
                    $0.id == entry.sourceID
                }) {
                    editingCustomScheduleID = schedule.id
                    customScheduleDraft = viewModel.customScheduleDraft(for: schedule)
                }
            },
            onDeleteCustomSchedule: {
                do {
                    try viewModel.deleteCustomSchedule(id: entry.sourceID)
                    selectedEntry = nil
                } catch { presentSaveError(error) }
            }
        )
    }

    private func calendarSurface(height: CGFloat) -> some View {
        Group {
            if activeSchedule.firstDay != nil || !activeSchedule.courses.isEmpty {
                CourseScheduleCalendarView(
                    entries: scheduleEntries,
                    week: viewModel.selectedWeek,
                    availableWeeks: weekPickerWeeks,
                    displayMode: viewModel.presentationPreferences.scheduleDisplayMode,
                    cardContentMode: viewModel.presentationPreferences.scheduleCardContentMode,
                    axisMode: calendarAxisMode,
                    axisZoomScale: $calendarAxisZoomScale,
                    firstDay: activeSchedule.firstDay,
                    timeTable: activeSchedule.timeTable,
                    timeColumnMode: timeColumnState.resolvedMode(
                        for: activeSchedule, now: currentDate),
                    currentWeek: activeSchedule.firstDay.map {
                        resolvedCurrentWeek(firstDay: $0, now: currentDate)
                    } ?? 0,
                    showSaturday: viewModel.presentationPreferences.showSaturday,
                    showSunday: viewModel.presentationPreferences.showSunday,
                    onSelect: { entry in
                        selectedEntry = entry
                    },
                    onSelectDay: { date, weekday in
                        guard viewModel.presentationPreferences.scheduleDisplayMode == .weekly
                        else { return }
                        guard supportsEditingDisplayedSchedule else {
                            viewModel.notice = ScheduleNotice.userInput(
                                title: "无法调整分享课表",
                                message: "分享课表是只读副本。调休 / 放假操作面向当前账号自己的课表，导入的分享课表保持原样。"
                            )
                            return
                        }
                        selectedDayAdjustmentContext = ScheduleDayAdjustmentContext(
                            date: date,
                            week: viewModel.selectedWeek,
                            weekday: weekday
                        )
                        dayAdjustmentDraft = ScheduleDayAdjustmentDraft(
                            targetDate: ScheduleDateCodec.calendar.date(
                                byAdding: .day, value: 1, to: date) ?? date
                        )
                    },
                    onSelectWeekValue: { week in
                        Binding(
                            get: { viewModel.selectedWeek }, set: { viewModel.selectedWeek = $0 }
                        )
                        .appSelectionAction().wrappedValue = week
                    },
                    onLongPressCourse: { entry in
                        shareCourse(from: entry)
                    },
                    onPrepareCourseShare: { entry in
                        prepareCourseShare(from: entry)
                    },
                    onToggleTimeColumnMode: toggleTimeColumnMode,
                    onShareSchedule: { exportScheduleCode() },
                    onImportSchedule: { isShowingScheduleImport = true }
                )
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("schedule.calendar")
            } else if activeSchedule.isPrimary && viewModel.isSyncingCourses {
                AppLoadingState(title: "正在获取学校课表")
                    .padding(.horizontal, AppDesignSystem.Spacing.content)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                AppEmptyState(
                    title: activeSchedule.isPrimary ? "暂无课表" : "分享课表缺少起始日期",
                    systemImage: "calendar",
                    message: activeSchedule.isPrimary
                        ? "点击上方刷新获取学校课表，也可手动添加日程。"
                        : "试试上下滑切换到别的课表，或重新导入一份分享课表。"
                )
                .padding(.horizontal, AppDesignSystem.Spacing.content)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .id(activeSchedule.id)
        .appPageTransition()
        .frame(height: height)
        .appBrowserFloatingActions(
            bottomInset: layout.usesBottomTabBar ? 0 : layout.safeAreaInsets.bottom
        ) {
            addContentAction
        }
    }

    private func landscapeCalendarContent(
        calendarHeight: CGFloat
    ) -> some View {
        VStack(spacing: AppDesignSystem.Spacing.content) {
            refreshStatusCard
                .accessibilityIdentifier("interaction.CourseScheduleTabView.refresh")
                .padding(.horizontal, AppDesignSystem.Spacing.regular)
            calendarSurface(height: calendarHeight)
                .clipShape(AppDesignSystem.roundedRectangle(AppDesignSystem.Radius.grouped))
                .padding(.horizontal, AppDesignSystem.Spacing.section)
        }
        .onPreferenceChange(ScheduleRefreshStatusHeightKey.self) { height in
            updateRefreshStatusRowHeight(height)
        }
    }

    private func portraitCalendarContent(
        listHeight: CGFloat,
        calendarHeight: CGFloat
    ) -> some View {
        ScrollView {
            VStack(spacing: AppDesignSystem.Spacing.content) {
                refreshStatusCard
                calendarSurface(height: calendarHeight)
                    .clipShape(AppDesignSystem.roundedRectangle(AppDesignSystem.Radius.grouped))
            }
            .padding(.horizontal, AppDesignSystem.Spacing.regular)
        }
        .accessibilityIdentifier("interaction.CourseScheduleTabView.list")
        .scrollDisabled(
            calendarAxisMode == .quantized || activeSchedule.firstDay != nil
                || !activeSchedule.courses.isEmpty
        )
        .frame(height: listHeight, alignment: .top)
        .zIndex(0)
        .onPreferenceChange(ScheduleRefreshStatusHeightKey.self) { height in
            updateRefreshStatusRowHeight(height)
        }
    }

    private func updateRefreshStatusRowHeight(_ height: CGFloat) {
        guard height > 0 else { return }
        refreshStatusRowHeight = max(height, AppDesignSystem.Size.Control.touchTarget)
    }

    private func saveCourseArrangements(
        _ arrangements: [CourseArrangementDraft],
        _ mode: CourseArrangementEditorMode
    ) -> Bool {
        do {
            switch mode {
            case .course:
                try viewModel.updateCourseArrangements(arrangements)
            case .occurrence:
                guard let arrangement = arrangements.first,
                    let weeks = try? ScheduleCourseEditor.parseWeeks(
                        arrangement.draft.weeksText)
                else {
                    throw viewModel.scheduleValidationError("至少选择一周课程。")
                }
                try viewModel.updateCourseOccurrences(
                    id: arrangement.id,
                    weeks: weeks,
                    draft: arrangement.draft
                )
            }
            return true
        } catch {
            presentSaveError(error)
            return false
        }
    }

    /// 课表分区主体。
    ///
    /// 更新时间沿模块分组行展示，横屏表格按所属分栏的可用高度铺开。
    var body: some View {
        GeometryReader { proxy in
            let listHeight = max(proxy.size.height, 1)
            let scheduleSectionGap = AppDesignSystem.Spacing.content
            let usesLandscapeCalendar =
                layout.isLandscapeWindow && !layout.usesAccessibilityText
            let refreshStatusHeight = refreshStatusRowHeight
            let calendarHeight = max(
                listHeight
                    - refreshStatusHeight
                    - scheduleSectionGap
                    - (usesLandscapeCalendar || !layout.usesBottomTabBar
                        ? AppDesignSystem.Spacing.none : scheduleSectionGap),
                1
            )

            ZStack(alignment: .bottomTrailing) {
                if usesLandscapeCalendar {
                    landscapeCalendarContent(
                        calendarHeight: calendarHeight
                    )
                } else {
                    portraitCalendarContent(
                        listHeight: listHeight,
                        calendarHeight: calendarHeight
                    )
                }

            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
        .appSideToolbarActions { addContentAction }
        .appPageSwitch(
            axis: .vertical,
            isEnabled: viewModel.presentationPreferences.scheduleDisplayMode == .weekly
                && calendarAxisMode == .quantized,
            onStep: { step in
                let previous = viewModel.selectedCourseScheduleIndex
                viewModel.cycleCourseSchedule(step: step)
                return previous != viewModel.selectedCourseScheduleIndex
            }
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("schedule.variant-surface")
        .sheet(
            item: $selectedEntry,
            onDismiss: {
                if editingCustomScheduleID != nil {
                    isShowingEditSchedule = true
                }
            }
        ) { entry in
            entryDetailSheet(entry)
        }
        .sheet(isPresented: $isShowingEditSchedule) {
            AddEditCustomScheduleSheet(
                draft: $customScheduleDraft,
                firstDay: activeSchedule.firstDay,
                isEditing: editingCustomScheduleID != nil,
                onSubmit: {
                    do {
                        if let editingCustomScheduleID {
                            try viewModel.updateCustomSchedule(
                                id: editingCustomScheduleID, draft: customScheduleDraft)
                        } else {
                            try viewModel.addCustomSchedule(customScheduleDraft)
                        }
                        editingCustomScheduleID = nil
                        isShowingEditSchedule = false
                    } catch {
                        presentSaveError(error)
                    }
                },
                onDismiss: {
                    editingCustomScheduleID = nil
                    isShowingEditSchedule = false
                }
            )
        }
        .sheet(isPresented: $isShowingCourseEditor) {
            AddCourseSheet(
                draft: $courseDraft,
                timeTable: viewModel.courseState.timeTable,
                onSubmit: {
                    do {
                        try viewModel.addCourse(courseDraft)
                        isShowingCourseEditor = false
                    } catch {
                        presentSaveError(error)
                    }
                },
                onDismiss: {
                    isShowingCourseEditor = false
                }
            )
        }
        .sheet(item: $selectedDayAdjustmentContext) { context in
            DayAdjustmentSheet(
                context: context,
                draft: $dayAdjustmentDraft,
                onSubmit: {
                    do {
                        switch dayAdjustmentDraft.mode {
                        case .holiday:
                            try viewModel.clearCourses(
                                week: context.week, weekday: context.weekday)
                        case .transfer:
                            try viewModel.transferCourses(
                                fromWeek: context.week,
                                fromWeekday: context.weekday,
                                to: dayAdjustmentDraft.targetDate
                            )
                        }
                        selectedDayAdjustmentContext = nil
                    } catch {
                        presentSaveError(error)
                    }
                },
                onDismiss: {
                    selectedDayAdjustmentContext = nil
                }
            )
        }
        .sheet(item: $courseSharePresentation) { presentation in
            CourseActivityShareSheet(url: presentation.url, subject: presentation.subject)
        }
        .sheet(item: $exportedSchedule) { presentation in
            ScheduleExportCodeSheet(code: presentation.code)
        }
        .sheet(isPresented: $isShowingScheduleImport) {
            ScheduleImportCodeSheet(
                initialText: "",
                appStoreURL: destinations.appStoreURL,
                onImport: { text in
                    try await importScheduleCode(text)
                }
            )
        }
        .diagnosticAlert(item: $courseShareAlert)
        .task(id: prefetchedCourseID) { await resolveCourseShare() }
        .onAppear {
            timeColumnState.observeTimeChange(
                schedules: viewModel.courseSchedules, now: currentDate)
            consumeCalendarRequest()
        }
        .onChange(of: currentDate) { _, newDate in
            withAnimation(AppDesignSystem.Motion.transition(reduceMotion: reduceMotion)) {
                timeColumnState.observeTimeChange(
                    schedules: viewModel.courseSchedules, now: newDate)
            }
        }
        .onChange(of: viewModel.requestedSystemCalendarEvent) { _, _ in consumeCalendarRequest()
        }
        .onDisappear { cancelPendingActions() }
        .onChange(of: viewModel.accountGeneration) { _, _ in
            timeColumnState.reset()
            dismissPresentedSheets()
        }
        .onChange(of: resetSignal) { _, _ in
            timeColumnState.reset()
            dismissPresentedSheets()
        }
    }

    private var refreshStatusCard: some View {
        CourseScheduleRefreshStatusRow(viewModel: viewModel)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: ScheduleRefreshStatusHeightKey.self, value: proxy.size.height)
                }
            }
    }

    private func toggleTimeColumnMode() {
        AppHapticFeedback.selection {
            withAnimation(AppDesignSystem.Motion.transition(reduceMotion: reduceMotion)) {
                timeColumnState.toggle(for: activeSchedule, now: currentDate)
            }
            return true
        }
    }

}

#endif

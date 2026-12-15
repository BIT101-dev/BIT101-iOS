import Foundation
import ScheduleDomain
import StorageCore

extension ScheduleViewModel {
    public var settingsSnapshot: ScheduleSettingsSnapshot {
        ScheduleSettingsSnapshot(
            courses: courseState, preferences: presentationPreferences, sync: syncState)
    }

    public func exportScheduleCode(courses: [CourseRecord]? = nil) async throws -> String {
        let generation = accountGeneration
        let code: String
        do {
            code = try await ScheduleShareCodeCodec.encodeForSharing(
                courses: courses ?? persistenceSnapshot.courses)
        } catch {
            try requireShareOperation(generation)
            throw error
        }
        try requireShareOperation(generation)
        return code
    }

    public func importScheduleCode(_ text: String) async throws {
        let generation = accountGeneration
        let payload: ScheduleExportPayload
        do {
            payload = try await ScheduleShareCodeCodec.decodeForImport(
                text, using: persistenceSnapshot)
        } catch {
            try requireShareOperation(generation)
            throw error
        }
        try requireShareOperation(generation)
        try importSharedSchedule(payload)
    }

    private func requireShareOperation(_ generation: Int) throws {
        try Task.checkCancellation()
        guard accountGeneration == generation else { throw CancellationError() }
    }

    public func importTermToCalendar() async throws -> Int {
        try await platformActions.importSystemCalendar(
            courses: courseSnapshot, term: persistenceSnapshot.currentTerm)
    }

    func importCalendarEntries(_ content: ScheduleSystemCalendarContent, term: String) async throws
        -> Int
    {
        try await platformActions.importCalendarEntries(content, term: term)
    }

    func deleteCalendarEntries(_ content: ScheduleSystemCalendarContent, term: String) async throws
        -> ScheduleSystemCalendarMutationResult
    {
        try await platformActions.deleteCalendarEntries(content, term: term)
    }

    func deleteCalendarEntries(markerIDs: Set<String>, term: String) async throws
        -> ScheduleSystemCalendarMutationResult
    {
        try await platformActions.deleteCalendarEntries(markerIDs: markerIDs, term: term)
    }

    public func deleteImportedEvents() async throws -> ScheduleSystemCalendarMutationResult {
        try await platformActions.deleteImportedEvents()
    }

    public func rebuildSystemHistory() async throws -> Int {
        try await platformActions.rebuildSystemHistory()
    }

    /// 从小组件入口显示主课表的当前周。
    func showPrimarySchedule() {
        selectedCourseScheduleIndex = 0
        selectedWeek = resolvedAutomaticWeek()
    }

    /// 按当前账号和学期保存首周周一；传入 nil 时恢复最近同步的学校日期。
    public func setSemesterStartDate(_ date: Date?) {
        let term = courseState.currentTerm
        guard isCacheWritable, !term.isEmpty else { return }
        if let date {
            let mondayString = ScheduleDateCodec.formatDate(
                ScheduleDateCodec.monday(containing: date))
            courseState.manualFirstDayStringsByTerm[term] =
                SmallTermWeekNormalizer.shiftingFirstDayString(
                    mondayString, byWeeks: courseState.smallTermWeekShift)
        } else {
            guard courseState.termSchedulesByTerm[term] != nil else { return }
            courseState.manualFirstDayStringsByTerm.removeValue(forKey: term)
        }
        selectedWeek = resolvedAutomaticWeek()
        persist(source: .localWithoutCloudPush)
    }

    /// 设置小学期负周次显示方式；关闭后小学期从第 1 周计数。
    public func setUseNegativeSmallTermWeeks(_ value: Bool) {
        guard courseState.useNegativeSmallTermWeeks != value else { return }
        let previousShift = courseState.smallTermWeekShift
        courseState.useNegativeSmallTermWeeks = value
        let nextShift = courseState.smallTermWeekShift
        if activeCourseSchedule.isPrimary, nextShift != previousShift {
            selectedWeek = SmallTermWeekNormalizer.shiftingWeek(
                selectedWeek, byWeekOffset: nextShift - previousShift)
        }
        persist()
    }

    private func validatedScheduleTitle(_ title: String) throws -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw scheduleValidationError("请输入课表名称。")
        }
        guard trimmed.count <= scheduleNameCharacterLimit else {
            throw scheduleValidationError("课表名称最多 8 个字符。")
        }
        return trimmed
    }

    /// 在“我的课表”和导入课表之间循环切换。
    ///
    /// 采用 loop 含义：向上或向下滑动到界限后回卷。
    func cycleCourseSchedule(step: Int) {
        let variants = courseSchedules
        guard variants.count > 1 else { return }

        let count = variants.count
        let nextIndex = (selectedCourseScheduleIndex + step).modulo(count)
        selectedCourseScheduleIndex = nextIndex
        let targetSchedule = variants[nextIndex]
        let targetHasSelectedWeek = targetSchedule.courses.contains {
            $0.weeks.contains(selectedWeek)
        }
        if !targetHasSelectedWeek {
            selectedWeek = resolvedAutomaticWeek(for: targetSchedule.firstDay)
        }
    }

    /// 重命名当前账号自己的课表。
    public func renamePrimarySchedule(to title: String) throws {
        try repository.requireWritable()
        let trimmed = try validatedScheduleTitle(title)
        courseState.primaryScheduleTitle = trimmed
        persist()
    }

    /// 重命名一份导入的分享课表。
    public func renameSharedSchedule(id: String, to title: String) throws {
        try repository.requireWritable()
        let trimmed = try validatedScheduleTitle(title)
        guard let index = courseState.sharedSchedules.firstIndex(where: { $0.id == id }) else {
            return
        }
        courseState.sharedSchedules[index].title = trimmed
        persist()
    }

    /// 删除一份导入的分享课表。
    public func deleteSharedSchedule(id: String) {
        courseState.sharedSchedules.removeAll { $0.id == id }
        selectedCourseScheduleIndex = min(
            selectedCourseScheduleIndex, max(courseSchedules.count - 1, 0))
        persist()
    }

    /// 设置周六课程显示。
    public func setShowSaturday(_ value: Bool) {
        guard presentationPreferences.showSaturday != value else { return }
        presentationPreferences.showSaturday = value
        persist()
    }

    /// 设置周日课程显示。
    public func setShowSunday(_ value: Bool) {
        guard presentationPreferences.showSunday != value else { return }
        presentationPreferences.showSunday = value
        persist()
    }

    /// 设置课表网格中的考试块显示。
    public func setShowExamInfo(_ value: Bool) {
        guard presentationPreferences.showExamInfo != value else { return }
        presentationPreferences.showExamInfo = value
        persist()
    }

    /// 设置课程在周视图中的排布方式。
    public func setScheduleDisplayMode(_ mode: ScheduleDisplayMode) {
        guard presentationPreferences.scheduleDisplayMode != mode else { return }
        presentationPreferences.scheduleDisplayMode = mode
        persist()
    }

    /// 设置课程卡片显示内容。
    public func setCardContentMode(_ mode: ScheduleCardContentMode) {
        guard presentationPreferences.scheduleCardContentMode != mode else { return }
        presentationPreferences.scheduleCardContentMode = mode
        persist()
    }

    public func setICloudSyncEnabled(_ value: Bool) {
        guard syncState.iCloudSyncEnabled != value else { return }
        cloudSyncEnableTask?.cancel()
        syncState.iCloudSyncEnabled = value

        if value {
            let session = repository.accountSession
            let generation = repository.accountGeneration
            cloudSyncEnableTask = Task { [repository, platformActions] in
                guard await repository.persistAndWait(source: .localWithoutCloudPush),
                    repository.accountGeneration == generation,
                    repository.accountSession == session,
                    repository.syncState.iCloudSyncEnabled, !Task.isCancelled
                else { return }
                await platformActions.enableCloudSync(session: session)
            }
        } else {
            persist(source: .localWithoutCloudPush)
        }
    }

    /// 设置课程提醒 Live Activity 启用状态。
    public func setActivityReminder(_ value: Bool) {
        guard presentationPreferences.showCourseLiveActivityReminder != value else { return }
        activityReminderEnableTask?.cancel()
        activityReminderEnableTask = nil
        presentationPreferences.showCourseLiveActivityReminder = value

        if value {
            let session = repository.accountSession
            let generation = repository.accountGeneration
            activityReminderEnableTask = Task { [repository, platformActions] in
                guard await repository.persistAndWait(),
                    repository.accountGeneration == generation,
                    repository.accountSession == session,
                    repository.presentationPreferences.showCourseLiveActivityReminder,
                    !Task.isCancelled
                else { return }
                await platformActions.enableCourseReminder(session: session)
            }
        } else {
            persist()
        }
    }

    /// 设置灵动岛/锁屏提醒的提前显示阈值。
    public func setActivityLeadMinutes(_ value: Int) {
        guard presentationPreferences.courseLiveActivityLeadMinutes != value else { return }
        presentationPreferences.courseLiveActivityLeadMinutes = value
        persist()
    }

    /// 从多行文本解析并替换整份时间表。
    ///
    /// 每行格式固定为 `开始时间,结束时间`；这里会同时校验顺序和重叠。
    public func setTimeTable(from text: String) throws {
        try repository.requireWritable()
        let lines =
            text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var timeTable: [TimeSlot] = []
        for (index, line) in lines.enumerated() {
            let parts = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else {
                throw scheduleValidationError("时间表格式错误。")
            }

            let start = parts[0]
            let end = parts[1]
            timeTable.append(TimeSlot(id: index + 1, start: start, end: end))
        }

        guard TimeSlot.isValidTable(timeTable) else {
            throw scheduleValidationError("时间表格式错误。")
        }

        var candidate = persistenceSnapshot
        candidate.timeTable = timeTable
        guard candidate.hasSupportedCourseSections, candidate.allActiveCoursesMatchTimeTable else {
            throw scheduleValidationError("已有课程使用了超出新时间表的节次，请先调整课程节次。")
        }
        courseState.timeTable = timeTable
        persist()
    }

}

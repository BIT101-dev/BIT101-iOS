import Foundation
import ScheduleDomain

extension ScheduleViewModel {
    public func syncCourses(term: String? = nil, showUnchangedNotice: Bool = true) async {
        await courseSyncCoordinator.syncCourses(
            term: term, showUnchangedNotice: showUnchangedNotice, selectTerm: selectTermForSync,
            applyPayload: applyCourseSyncPayload,
            missingHistoricalTerms: { [weak self] syncedTerm in
                guard let self else { return [] }
                let anchor = self.courseState.currentTerm.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                return self.missingEnrolledHistoricalTerms(
                    throughTerm: anchor.isEmpty ? syncedTerm : anchor)
            },
            applyArchivedCourses: applyArchivedTermCourses)
    }

    private var needsCurrentTermSync: Bool {
        let term = courseState.currentTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, let snapshot = courseState.data.schedulesByTerm[term] else {
            return true
        }
        if activeCourseSchedule.firstDay == nil || snapshot.updatedAt <= .distantPast {
            return true
        }
        return term.hasSuffix("-1") && !snapshot.smallTermOffsetVerified
    }

    public var needsAutomaticCourseSync: Bool {
        guard hasLoaded, !isLoadingCache, isCacheWritable, activeCourseSchedule.isPrimary else {
            return false
        }
        if needsCurrentTermSync { return true }
        let token = (accountGeneration, repository.recoveryGeneration)
        let unattempted =
            attemptedAutomaticCourseSyncToken?.0 != token.0
            || attemptedAutomaticCourseSyncToken?.1 != token.1
        guard unattempted else { return false }
        let term = courseState.currentTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        return !missingEnrolledHistoricalTerms(throughTerm: term).isEmpty
    }

    func missingEnrolledHistoricalTerms(throughTerm: String) -> [String] {
        let studentID = repository.accountSession.accountIdentifier
        return AcademicTermEnrollment.enrolledTerms(
            studentID: studentID, throughTerm: throughTerm
        ).filter { $0 != throughTerm && courseState.data.schedulesByTerm[$0] == nil }
    }

    /// 初次登录或主课表严重失效无法展示时，在可见页面自动尝试同步一次课表。
    public func syncInitialCoursesIfNeeded() async {
        guard !Task.isCancelled else { return }
        if let task = initialCourseSyncTask {
            await task.value
            return
        }
        let syncID = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.initialCourseSyncID == syncID {
                    self?.initialCourseSyncTask = nil
                    self?.initialCourseSyncID = nil
                }
            }
            await self?.runInitialCourseSyncIfNeeded()
        }
        initialCourseSyncID = syncID
        initialCourseSyncTask = task
        await task.value
    }

    private func runInitialCourseSyncIfNeeded() async {
        await loadIfNeeded()
        let token = (accountGeneration, repository.recoveryGeneration)
        guard needsAutomaticCourseSync, !isSyncingCourses, verificationChallenge == nil,
            ddl.schoolSMSCodeRequest == nil,
            attemptedAutomaticCourseSyncToken?.0 != token.0
                || attemptedAutomaticCourseSyncToken?.1 != token.1
        else { return }
        attemptedAutomaticCourseSyncToken = token
        let generation = accountGeneration
        let syncPrimaryTerm = needsCurrentTermSync
        await beforeSchoolRequest()
        guard !Task.isCancelled, accountGeneration == generation else { return }
        let term = courseState.currentTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        if syncPrimaryTerm {
            let targetTerm =
                !term.isEmpty && courseState.data.schedulesByTerm[term] != nil ? term : nil
            await syncCourses(term: targetTerm, showUnchangedNotice: false)
        } else {
            let missing = missingEnrolledHistoricalTerms(throughTerm: term)
            await courseSyncCoordinator.backfillHistoricalTerms(
                missing, applyArchivedCourses: applyArchivedTermCourses)
        }
    }

    public func loadAvailableTerms() async { await courseSyncCoordinator.loadAvailableTerms() }

    public func submitVerificationCode(_ code: String) async {
        await courseSyncCoordinator.submitVerificationCode(
            code, applyPayload: applyCourseSyncPayload,
            refreshClassrooms: { [classroom] in await classroom.refreshClassroomPage() })
    }

    public func dismissChallenge() { courseSyncCoordinator.dismissChallenge() }

    public func suspendCourseSyncForAuth() {
        guard verificationChallenge == nil, !isSubmittingVerificationCode else { return }
        guard initialCourseSyncTask != nil || isSyncingCourses else { return }
        initialCourseSyncTask?.cancel()
        initialCourseSyncTask = nil
        initialCourseSyncID = nil
        courseSyncCoordinator.cancelSyncingForPeerVerification()
        if needsAutomaticCourseSync {
            attemptedAutomaticCourseSyncToken = nil
        }
    }

    /// 先保存用户选择的学期，再独立请求课表。
    ///
    /// 已有快照会立即切换到对应内容；没有快照时清空当前课表数据，当前学期页面从空课表开始。
    /// 后续请求失败时通过 `notice` 提示并保留学期选择。
    private func selectTermForSync(_ term: String) {
        let normalizedTerm = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTerm.isEmpty, courseState.currentTerm != normalizedTerm else { return }

        courseState.currentTerm = normalizedTerm
        selectedWeek = resolvedAutomaticWeek()
        persist()
    }

    /// 重新获取当前正在显示的目标学期，首次同步使用学校的“当前学期”标记。
    ///
    /// 用户主动切到其它学期后，普通的“获取/重新同步”继续请求该学期；本地尚未保存
    /// 学期编码时传 `nil`，让学校返回当前学期。
    func syncSelectedTerm() async {
        let term = courseState.currentTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        await syncCourses(term: term.isEmpty ? nil : term)
    }

    /// 课表页面展示的最近一次成功同步时间。
    var coursesLastUpdatedText: String {
        guard courseState.coursesUpdatedAt != .distantPast else { return "更新时间：暂无记录" }
        return
            """
            更新时间：\
            \(courseState.coursesUpdatedAt.formatted(.dateTime.month().day().hour().minute()))
            """
    }

    private func applyCourseSyncPayload(
        _ payload: CourseSyncPayload, showUnchangedNotice: Bool
    ) async {
        let generation = accountGeneration
        let incomingCourses = payload.courses
        let now = Date()
        let existingSnapshot = courseState.data.schedulesByTerm[payload.term]
        let existingAnchor = existingSnapshot?.courses ?? []
        let rules = courseState.manualCourseRulesByTerm[payload.term] ?? []
        let reconciliation = ScheduleCourseEditor.reconcile(
            rules: rules,
            with: incomingCourses
        )
        let coursesAreIdentical =
            courseSourcesEqual(existingAnchor, incomingCourses)
            && (existingSnapshot == nil
                || existingSnapshot?.firstDayString == payload.firstDayString)

        let snapshot = makeTermSnapshot(from: payload, now: now)
        var candidate = persistenceSnapshot
        candidate.courseData.store(snapshot)
        var clearedConflictingRules = false
        if !candidate.hasSupportedCourseSections,
            !(candidate.manualCourseRulesByTerm[payload.term] ?? []).isEmpty
        {
            candidate.manualCourseRulesByTerm.removeValue(forKey: payload.term)
            if candidate.hasSupportedCourseSections {
                clearedConflictingRules = true
            }
        }
        guard candidate.hasSupportedCourseSections else {
            notice = .userInput(
                title: "课表同步失败",
                message: "学校返回的课程标识存在冲突，已有课表已保留，请稍后重试。")
            return
        }
        let hasSectionsOutsideTimeTable = !candidate.allActiveCoursesMatchTimeTable
        if clearedConflictingRules {
            courseState.manualCourseRulesByTerm.removeValue(forKey: payload.term)
        }
        if !candidate.isValidForPersistence {
            var withoutClassroomCache = candidate
            withoutClassroomCache.classroomData.cachedClassroomQueriesByBuildingID = nil
            withoutClassroomCache.classroomData.nextDayClassroomQueriesByBuildingID = nil
            if withoutClassroomCache.isValidForPersistence {
                repository.classroomState.cachedClassroomQueriesByBuildingID = nil
                repository.classroomState.nextDayClassroomQueriesByBuildingID = nil
            }
        }
        repository.resolveCurrentTerm(payload.term)
        if courseState.data.schedulesByTerm[courseState.currentTerm] == nil {
            courseState.currentTerm = payload.term
        }
        courseState.data.store(snapshot)

        if courseState.currentTerm == payload.term {
            selectedWeek = resolvedAutomaticWeek()
        }
        trimTermSnapshots(preserving: Set([payload.term]))
        let persisted = await persistAndWait()
        guard accountGeneration == generation else { return }

        var allWarnings = payload.warnings
        if !persisted {
            allWarnings.append("课表已展示，本地缓存暂未写入，请检查存储状态后重试。")
        }
        if clearedConflictingRules {
            allWarnings.append("部分手动调课与新课表标识冲突，已恢复为学校最新课程安排。")
        }
        if hasSectionsOutsideTimeTable {
            allWarnings.append(
                "部分课程超出当前节次时间表，已按节次展示；可在课表设置中补充对应节次时间。")
        }
        let warnings = allWarnings.joined(separator: "\n")
        if !reconciliation.invalidRules.isEmpty {
            let names = uniqueCourseNames(from: reconciliation.invalidRules)
            let courseText = names.isEmpty ? "相关课程" : names.joined(separator: "、")
            notice = ScheduleNotice(
                title: "手动调课已失效",
                message: "学校课表中的 \(courseText) 发生了变化，相关手动调课已移除，当前显示最新课程安排。"
                    + (warnings.isEmpty ? "" : "\n" + warnings),
                allowsDiagnostics: !warnings.isEmpty
            )
        } else if !warnings.isEmpty {
            notice = ScheduleNotice(title: "课表已更新", message: warnings)
        } else if showUnchangedNotice && coursesAreIdentical {
            notice = ScheduleNotice.informational(
                title: "课表已是最新",
                message: "本次获取结果与学校原始课表完全一致。"
            )
        }
    }

    private func makeTermSnapshot(from payload: CourseSyncPayload, now: Date)
        -> TermScheduleSnapshot
    {
        let hasSmallTerm =
            payload.normalizationOffset == SmallTermWeekNormalizer.correctionOffset
            || payload.courses.contains { $0.weeks.contains { $0 < 0 } }
        let resolvedFirstDay =
            payload.firstDayString.isEmpty
            ? (courseState.data.schedulesByTerm[payload.term]?.firstDayString ?? "")
            : payload.firstDayString
        return TermScheduleSnapshot(
            term: payload.term,
            firstDayString: resolvedFirstDay,
            courses: payload.courses,
            exams: payload.exams ?? courseState.data.schedulesByTerm[payload.term]?.exams ?? [],
            updatedAt: now,
            hasSmallTerm: hasSmallTerm,
            smallTermOffsetVerified: true
        )
    }

    /// 将学期快照数量限制为最多两个，并保留当前显示学期与显式同步的目标学期。
    private func trimTermSnapshots(preserving terms: Set<String>) {
        guard courseState.termSchedulesByTerm.count > 2 else { return }
        let removable = courseState.termSchedulesByTerm.values
            .filter { !terms.contains($0.term) && $0.term != courseState.currentTerm }
            .sorted { $0.updatedAt < $1.updatedAt }
        for snapshot in removable where courseState.termSchedulesByTerm.count > 2 {
            courseState.data.archive(term: snapshot.term)
        }
    }

    private func applyArchivedTermCourses(_ entries: [(String, [CourseRecord])]) async {
        guard isCacheWritable, !entries.isEmpty else { return }
        let now = Date()
        var candidate = persistenceSnapshot
        var storedTerms: [(String, [CourseRecord])] = []
        for (term, courses) in entries where candidate.courseData.schedulesByTerm[term] == nil {
            var next = candidate
            next.courseData.storeArchivedCourses(courses, for: term, updatedAt: now)
            guard next.hasSupportedCourseSections, next.isValidForPersistence else { continue }
            candidate = next
            storedTerms.append((term, courses))
        }
        guard !storedTerms.isEmpty else { return }
        for (term, courses) in storedTerms {
            courseState.data.storeArchivedCourses(courses, for: term, updatedAt: now)
        }
        _ = await persistAndWait()
    }

    private func uniqueCourseNames(from rules: [ScheduleCourseRule]) -> [String] {
        var names: [String] = []
        for rule in rules {
            for name in rule.sourceCourses.map(\.name) where !name.isEmpty {
                guard !names.contains(name) else { continue }
                names.append(name)
            }
        }
        return Array(names.prefix(3))
    }

}

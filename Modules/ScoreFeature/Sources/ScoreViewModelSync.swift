import ClientCore
import Combine
import DesignSystemKit
import Foundation
import Observation
import ScoreDomain
import StorageCore
import TransportCore

@MainActor
extension ScoreViewModel {
    /// 使用同一个认证会话依次获取简略列表和完整详细字段。
    ///
    /// 简略结果到达后立即更新页面，详细请求完成后保存完整缓存。
    /// 状态文案随实际请求阶段更新。
    func synchronizeScores(
        authenticatedBy challenge: BITLoginAuthenticationChallenge,
        session: AppStorageSession,
        generation: Int
    ) async throws {
        isSynchronizingScoreFields = true
        defer {
            if isCurrent(session, generation: generation) {
                isSynchronizingScoreFields = false
                if !Task.isCancelled { persistFilterPreferences() }
            }
        }
        refreshPhase = .summary
        let cachedSnapshot: ScoreCacheSnapshot?
        do {
            cachedSnapshot = try await cacheStore.loadSnapshot(for: session)
        } catch {
            if TaskCancellation.matches(error) { throw error }
            cachedSnapshot = nil
            needsStorageRecovery = true
        }
        guard isCurrent(session, generation: generation) else { return }
        let cachedRows = cachedSnapshot?.rows
        let cachedLabItems = cachedSnapshot?.labItems
        let comparisonRows = cachedRows ?? (hasCachedSnapshot ? rows : nil)
        let previousRows = rows.isEmpty ? cachedRows ?? [] : rows
        let previousLabItems = labItems.isEmpty ? cachedLabItems ?? [] : labItems
        let briefTask = Task { @MainActor [service = self.service] in
            try await service.fetchScores(detail: false, authenticatedBy: challenge)
        }
        let briefRows = try await awaitTrackedRequest(briefTask)
        guard isCurrent(session, generation: generation) else { return }
        let availableRows = ScoreRowComparison.retainingDetailedFields(
            briefRows, from: previousRows)
        applyRows(availableRows, labItems: previousLabItems)

        refreshPhase = .details
        syncStatusText = "同步详细信息中"
        let detailedRowsTask = Task { @MainActor [service = self.service] in
            let scoresTask = Task { @MainActor in
                try await service.fetchScores(detail: true, authenticatedBy: challenge)
            }
            let labsTask = Task { @MainActor () throws -> [ScoreLabItem]? in
                do { return try await service.fetchLabScores() } catch {
                    if TaskCancellation.matches(error) { throw error }
                    return nil
                }
            }
            defer {
                scoresTask.cancel()
                labsTask.cancel()
            }
            return try await withTaskCancellationHandler {
                let detailed = try await scoresTask.value
                let fetchedLabs = try await labsTask.value
                return (detailed, fetchedLabs)
            } onCancel: {
                scoresTask.cancel()
                labsTask.cancel()
            }
        }
        do {
            let (detailedRows, fetchedLabItems) = try await awaitTrackedRequest(detailedRowsTask)
            guard isCurrent(session, generation: generation) else { return }
            let resolvedLabItems = fetchedLabItems ?? previousLabItems
            let comparisonLabItems = cachedLabItems ?? (hasCachedSnapshot ? labItems : nil)
            let labsAreIdentical =
                fetchedLabItems == nil
                || (fetchedLabItems ?? []) == (comparisonLabItems ?? [])
            let scoresAreIdentical =
                (comparisonRows.map { ScoreRowComparison.rowsMatch(detailedRows, $0) } ?? false)
                && labsAreIdentical
            applyRows(detailedRows, labItems: resolvedLabItems)
            let updatedAt = try await saveCurrentRows(
                detailedRows, labItems: fetchedLabItems, detail: true,
                session: session, generation: generation)
            guard isCurrent(session, generation: generation) else { return }
            guard let updatedAt else {
                needsStorageRecovery = true
                throw ScorePersistenceError.saveFailed
            }
            lastUpdatedAt = updatedAt
            hasCachedSnapshot = true
            if fetchedLabItems != nil { hasCachedLabItems = true }
            if scoresAreIdentical {
                presentUnchangedNotice()
            }
        } catch {
            guard isCurrent(session, generation: generation) else { return }
            if TaskCancellation.matches(error) {
                if !previousRows.isEmpty || !previousLabItems.isEmpty {
                    applyRows(previousRows, labItems: previousLabItems)
                }
                throw error
            }
            if error is ScorePersistenceError { throw error }
            if let partial = error as? PartialScoreResult {
                let available = ScoreRowComparison.retainingDetailedFields(
                    partial.rows, from: previousRows)
                applyRows(available, labItems: previousLabItems)
                let updatedAt = try await saveCurrentRows(
                    available, labItems: nil, detail: false,
                    session: session, generation: generation)
                guard isCurrent(session, generation: generation) else { return }
                guard let updatedAt else {
                    needsStorageRecovery = true
                    throw ScorePersistenceError.saveFailed
                }
                lastUpdatedAt = updatedAt
                hasCachedSnapshot = true
                throw partial
            }
            if let cachedRows,
                ScoreRowComparison.briefRowsMatchCache(briefRows, cachedRows: cachedRows)
            {
                // 简略成绩保持一致时，详细刷新失败会继续使用缓存中的完整字段。
                applyRows(cachedRows, labItems: previousLabItems)
                lastUpdatedAt = cachedSnapshot?.updatedAt
                hasCachedSnapshot = true
            } else {
                let updatedAt = try await saveCurrentRows(
                    availableRows, labItems: nil, detail: false,
                    session: session, generation: generation)
                guard isCurrent(session, generation: generation) else { return }
                guard let updatedAt else {
                    needsStorageRecovery = true
                    throw ScorePersistenceError.saveFailed
                }
                lastUpdatedAt = updatedAt
                hasCachedSnapshot = true
            }
            throw error
        }
    }

    func presentUnchangedNotice() {
        alert = AppAlert.informational(
            title: "成绩已是最新",
            message: "本次获取结果与本地成绩完全一致。"
        )
    }

    /// 用户关闭验证码面板后释放内存中的短期令牌，服务端清理过期挑战。
    public func dismissChallenge() {
        guard !isSubmittingVerificationCode else { return }
        verificationChallenge = nil
        verificationError = nil
        allowsDiagnostics = false
        if rows.isEmpty {
            state = .failed("需要完成学校验证才能查询成绩。")
        }
    }

    /// 当前筛选条件下实际可见的成绩。
    ///
    /// 成绩列表和统计摘要均基于这份过滤结果，全量 `rows` 作为原始数据源。
    var filteredRows: [ScoreRow] {
        if let filteredProjection { return filteredProjection }
        let values = rows.filter { row in
            let matchesTerm = selectedTerms.contains(normalizedFilterValue(row.term))
            let matchesType = matchesSelectedCourseType(row.courseType)
            return matchesTerm && matchesType
        }
        filteredProjection = values
        return values
    }

    /// 当前筛选与排序条件下实际展示的成绩。
    var visibleRows: [ScoreRow] {
        if let visibleProjection { return visibleProjection }
        let values = sortIndex.sorted(filteredRows, order: sortOrder)
        visibleProjection = values
        return values
    }

    /// 当前筛选结果对应的统计摘要。
    var summary: ScoreSummary {
        if let summaryProjection { return summaryProjection }
        let value = ScoreSummary.make(from: filteredRows)
        summaryProjection = value
        return value
    }

    func invalidateProjection() {
        filteredProjection = nil
        visibleProjection = nil
        summaryProjection = nil
    }

    func labItems(for row: ScoreRow) -> [ScoreLabItem] {
        let rowTerm = normalizedFilterValue(row.term)
        let rowNumber = normalizedCourseIdentity(row.courseNumber)
        let rowName = normalizedCourseIdentity(row.courseName)
        return labItems.filter { item in
            guard normalizedFilterValue(item.term) == rowTerm else { return false }
            let itemNumber = normalizedCourseIdentity(item.courseNumber)
            if !rowNumber.isEmpty, rowNumber == itemNumber {
                return true
            }
            return !rowName.isEmpty && rowName == normalizedCourseIdentity(item.courseName)
        }
    }

    /// 根据本机已缓存课表与实验分项成绩，汇总尚未发布总评成绩的去重课程。
    ///
    /// 所选学期均缺少课表缓存且无实验分项记录时返回 `nil`，页面据此区分未知状态与 0。
    func calculatePendingCourses() -> [ScoreCourseSummary]? {
        let scoreTerms = selectedTerms
        guard !scoreTerms.isEmpty else { return nil }

        let cachedCoursesByTerm = self.cachedCoursesByTerm.reduce(
            into: [String: [ScoreCourseSummary]]()
        ) { result, entry in
            let normalizedTerm = normalizedFilterValue(entry.key)
            guard !normalizedTerm.isEmpty else { return }
            result[normalizedTerm, default: []].append(contentsOf: entry.value)
        }
        let coveredTerms = scoreTerms.filter { cachedCoursesByTerm[$0] != nil }
        guard availableCourseTypes.isEmpty || !selectedCourseTypes.isEmpty else {
            return coveredTerms.count == scoreTerms.count ? [] : nil
        }

        let scored = scoredCourseIdentities()
        let labProjectsByTerm = labProjectIdentitiesByTerm()
        var pendingByIdentity: [String: ScoreCourseSummary] = [:]

        for term in coveredTerms {
            let labProjects = labProjectsByTerm[term] ?? []
            for course in cachedCoursesByTerm[term] ?? [] {
                guard !isLabSubSession(course, labProjects: labProjects) else { continue }
                guard matchesSelectedCourseType(course.type) else { continue }
                let number = normalizedCourseIdentity(course.number)
                let name = normalizedCourseIdentity(course.name)
                guard !scored.containsCourse(term: term, number: number, name: name) else {
                    continue
                }
                guard !name.isEmpty || !number.isEmpty else { continue }
                let identity = !number.isEmpty ? "\(term)|n|\(number)" : "\(term)|t|\(name)"
                pendingByIdentity[identity] = pendingByIdentity[identity] ?? course
            }
        }

        appendUnscoredLabCourses(
            to: &pendingByIdentity, selectedTerms: scoreTerms, scored: scored)

        if pendingByIdentity.isEmpty, coveredTerms.count < scoreTerms.count {
            return nil
        }
        return pendingByIdentity.values.sorted { lhs, rhs in
            let termOrder = lhs.term.localizedStandardCompare(rhs.term)
            if termOrder != .orderedSame {
                return termOrder == .orderedDescending
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private struct ScoredIdentities {
        var numbers = Set<String>()
        var names = Set<String>()
        var namesWithoutNumbers = Set<String>()

        func containsCourse(term: String, number: String, name: String) -> Bool {
            if !number.isEmpty, numbers.contains("\(term)|\(number)") { return true }
            guard !name.isEmpty else { return false }
            let target = number.isEmpty ? names : namesWithoutNumbers
            return target.contains("\(term)|\(name)")
        }

        func containsLabCourse(term: String, number: String, name: String) -> Bool {
            if !number.isEmpty, numbers.contains("\(term)|\(number)") { return true }
            return !name.isEmpty && names.contains("\(term)|\(name)")
        }
    }

    private func scoredCourseIdentities() -> ScoredIdentities {
        var result = ScoredIdentities()
        for row in rows {
            let term = normalizedFilterValue(row.term)
            guard !term.isEmpty else { continue }
            let number = normalizedCourseIdentity(row.courseNumber)
            let name = normalizedCourseIdentity(row.courseName)
            if !number.isEmpty { result.numbers.insert("\(term)|\(number)") }
            if !name.isEmpty {
                let identity = "\(term)|\(name)"
                result.names.insert(identity)
                if number.isEmpty { result.namesWithoutNumbers.insert(identity) }
            }
        }
        return result
    }

    private func labProjectIdentitiesByTerm() -> [String: Set<String>] {
        var result: [String: Set<String>] = [:]
        for item in labItems {
            let term = normalizedFilterValue(item.term)
            let project = normalizedCourseIdentity(item.projectName)
            guard !term.isEmpty, !project.isEmpty else { continue }
            result[term, default: []].insert(project)
        }
        return result
    }

    private func appendUnscoredLabCourses(
        to pendingByIdentity: inout [String: ScoreCourseSummary],
        selectedTerms: Set<String>,
        scored: ScoredIdentities
    ) {
        var groupedOrder: [String] = []
        var groupedItems: [String: [ScoreLabItem]] = [:]
        for item in labItems {
            let term = normalizedFilterValue(item.term)
            guard selectedTerms.contains(term) else { continue }
            let number = normalizedCourseIdentity(item.courseNumber)
            let name = normalizedCourseIdentity(item.courseName)
            guard !number.isEmpty || !name.isEmpty else { continue }
            guard !scored.containsLabCourse(term: term, number: number, name: name) else {
                continue
            }
            let identity = !number.isEmpty ? "\(term)|n|\(number)" : "\(term)|t|\(name)"
            if groupedItems[identity] == nil { groupedOrder.append(identity) }
            groupedItems[identity, default: []].append(item)
        }
        for identity in groupedOrder {
            guard let items = groupedItems[identity], let first = items.first else { continue }
            if let existing = pendingByIdentity[identity] {
                pendingByIdentity[identity] = ScoreCourseSummary(
                    id: existing.id, term: existing.term, name: existing.name,
                    number: existing.number, type: existing.type, teacher: existing.teacher,
                    classroom: existing.classroom, campus: existing.campus,
                    description: existing.description, creditText: existing.creditText,
                    scheduleText: existing.scheduleText, weeksText: existing.weeksText,
                    hourText: existing.hourText, labItems: items)
            } else if matchesSelectedCourseType("") {
                pendingByIdentity[identity] = ScoreCourseSummary(
                    id: "lab:\(identity)", term: first.term, name: first.courseName,
                    number: first.courseNumber, type: "", teacher: "", classroom: "", campus: "",
                    description: "", creditText: "-", scheduleText: "-", weeksText: "-",
                    hourText: "-", labItems: items)
            }
        }
    }

    private func isLabSubSession(
        _ course: ScoreCourseSummary,
        labProjects: Set<String>
    ) -> Bool {
        guard course.number.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        let stripped = normalizedCourseIdentity(strippingTrailingGroupTag(course.name))
        if !stripped.isEmpty, labProjects.contains(stripped) {
            return true
        }
        let trimmedType = course.type.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedType.isEmpty && course.creditText == "-"
            && strippingTrailingGroupTag(course.name)
                != course.name.trimmingCharacters(
                    in: .whitespacesAndNewlines)
    }

    private func strippingTrailingGroupTag(_ rawName: String) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix("]"), let openIndex = trimmed.lastIndex(of: "["),
            openIndex > trimmed.startIndex
        else { return trimmed }
        let tagStart = trimmed.index(after: openIndex)
        let tagEnd = trimmed.index(before: trimmed.endIndex)
        guard tagStart <= tagEnd else { return trimmed }
        let tag = trimmed[tagStart..<tagEnd]
        guard (1...8).contains(tag.count),
            tag.allSatisfy({ $0.isNumber || $0.isASCII && $0.isLetter })
        else { return trimmed }
        return String(trimmed[..<openIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 所选学期尚未出分的课程数。
    var pendingCourseCount: Int? {
        pendingCourses?.count
    }

    /// 当前排序偏好的人类可读摘要。
    var sortDescription: String {
        "\(sortIndex.title) · \(sortOrder.title)"
    }

    /// 更新学期筛选结果，并保留现有选项中的有效值。
    func setSelectedTerms(_ values: Set<String>) {
        selectedTerms = values.intersection(Set(availableTerms))
        pendingCourses = calculatePendingCourses()
        persistFilterPreferences()
    }

    /// 更新课程性质筛选结果，并保留现有选项中的有效值。
    func setSelectedCourseTypes(_ values: Set<String>) {
        selectedCourseTypes = values.intersection(Set(availableCourseTypes))
        pendingCourses = calculatePendingCourses()
        persistFilterPreferences()
    }

    /// 在“全选学期”和“全不选学期”之间切换。
    func toggleAllTerms() {
        let allTerms = Set(availableTerms)
        selectedTerms = selectedTerms == allTerms ? [] : allTerms
        pendingCourses = calculatePendingCourses()
        persistFilterPreferences()
    }

    /// 在“全选课程性质”和“全不选课程性质”之间切换。
    func toggleAllCourseTypes() {
        let allCourseTypes = Set(availableCourseTypes)
        selectedCourseTypes = selectedCourseTypes == allCourseTypes ? [] : allCourseTypes
        pendingCourses = calculatePendingCourses()
        persistFilterPreferences()
    }

    /// 设置成绩列表排序索引。
    func setSortIndex(_ value: ScoreSortIndex) {
        sortIndex = value
        persistFilterPreferences()
    }

    /// 设置成绩列表排序方向。
    func setSortOrder(_ value: ScoreSortOrder) {
        sortOrder = value
        persistFilterPreferences()
    }

    /// 在升序和降序之间切换。
    func toggleSortOrder() {
        sortOrder = sortOrder.toggled
        persistFilterPreferences()
    }

    /// 恢复本机缓存的成绩列表。
    func restoreCachedRows(
        for session: AppStorageSession,
        generation: Int
    ) async {
        guard !didRestoreCachedRows else { return }
        presentationGeneration &+= 1
        let presentation = presentationGeneration
        let snapshot: ScoreCacheSnapshot?
        do { snapshot = try await cacheStore.loadSnapshot(for: session) } catch {
            guard isCurrent(session, generation: generation),
                presentation == presentationGeneration,
                !isRefreshing, !isSubmittingVerificationCode, verificationChallenge == nil
            else { return }
            presentCacheReadFailure(error)
            return
        }
        guard isCurrent(session, generation: generation), presentation == presentationGeneration,
            !isRefreshing, !isSubmittingVerificationCode, verificationChallenge == nil
        else { return }
        didRestoreCachedRows = true
        let cachedLabItems = snapshot?.labItems ?? []
        let cachedRows = snapshot?.rows ?? []
        guard let snapshot,
            snapshot.rows != nil || snapshot.labItems != nil,
            !cachedRows.isEmpty || !cachedLabItems.isEmpty || snapshot.updatedAt != nil
                || snapshot.detailedUpdatedAt != nil
        else {
            hasCachedSnapshot = false
            hasCachedLabItems = false
            state = .idle
            return
        }
        hasCachedSnapshot = true
        hasCachedLabItems = snapshot.labItems != nil
        lastUpdatedAt = snapshot.updatedAt
        applyRows(cachedRows, labItems: cachedLabItems)
    }

    /// iCloud 成绩缓存到达时立即刷新当前页面，页面继续使用本地缓存数据。
    func applySyncedScores() async {
        guard !isRefreshing, !isSubmittingVerificationCode, verificationChallenge == nil,
            !isRecoveringStorage
        else { return }
        presentationGeneration &+= 1
        let presentation = presentationGeneration
        let session = currentScoreCacheSession()
        let generation = accountGeneration
        let snapshot: ScoreCacheSnapshot?
        do { snapshot = try await cacheStore.loadSnapshot(for: session) } catch {
            guard isCurrent(session, generation: generation),
                presentation == presentationGeneration,
                !isRefreshing, !isSubmittingVerificationCode, verificationChallenge == nil
            else { return }
            didRestoreCachedRows = false
            presentCacheReadFailure(error)
            return
        }
        let cachedRows = snapshot?.rows ?? []
        let cachedLabItems = snapshot?.labItems ?? []
        guard let snapshot, isCurrent(session, generation: generation),
            presentation == presentationGeneration,
            !isRefreshing, !isSubmittingVerificationCode, verificationChallenge == nil,
            snapshot.rows != nil || snapshot.labItems != nil,
            !cachedRows.isEmpty || !cachedLabItems.isEmpty || snapshot.updatedAt != nil
                || snapshot.detailedUpdatedAt != nil
        else { return }
        didRestoreCachedRows = true
        hasCachedSnapshot = true
        hasCachedLabItems = snapshot.labItems != nil
        lastUpdatedAt = snapshot.updatedAt
        applyRows(cachedRows, labItems: cachedLabItems)
    }

    /// 本地已有总表缓存但尚未补齐实验分项成绩时，直接拉取教学中心实验分项记录并写回缓存。
    func backfillLabScoresIfNeeded() async {
        let session = currentScoreCacheSession()
        let generation = accountGeneration
        do {
            let fetched = try await service.fetchLabScores()
            guard isCurrent(session, generation: generation), !isRefreshing else { return }
            hasCachedLabItems = true
            applyRows(rows, labItems: fetched)
            _ = await cacheStore.saveLabItems(fetched, for: session)
        } catch {
            return
        }
    }

    func presentCacheReadFailure(_ error: Error) {
        guard !TaskCancellation.matches(error) else { return }
        needsStorageRecovery = true
        if hasContent {
            state = .loaded
            alert = AppAlert(title: "成绩缓存读取受阻", error: error)
        } else {
            failureCause = error
            state = .failed(error.localizedDescription)
        }
    }

    /// 非同步状态下常驻显示的最近更新时间。
    var lastUpdatedText: String {
        guard let lastUpdatedAt else { return "更新时间：暂无记录" }
        return "更新时间：\(lastUpdatedAt.formatted(.dateTime.month().day().hour().minute()))"
    }

    /// 应用一份成绩列表，并同步筛选项。
    func applyRows(_ newRows: [ScoreRow], labItems newLabItems: [ScoreLabItem]? = nil) {
        presentationGeneration &+= 1
        rows = newRows
        if let newLabItems { labItems = newLabItems }
        let previousTerms = Set(availableTerms)
        let previousTypes = Set(availableCourseTypes)
        updateFilterOptions()
        synchronizeFilters(previousTerms: previousTerms, previousTypes: previousTypes)
        pendingCourses = calculatePendingCourses()
        state = .loaded
    }

    func requestStorageRecovery() {
        guard !isSyncing, !isSubmittingVerificationCode, verificationChallenge == nil,
            !isRecoveringStorage
        else { return }
        recoverySession = currentScoreCacheSession()
        alert = nil
        isStorageRecoveryPresented = true
    }

    func cancelStorageRecovery() {
        recoverySession = nil
        isStorageRecoveryPresented = false
    }

    func recoverStorage() async {
        guard let session = recoverySession, session == currentScoreCacheSession(),
            !isSyncing, !isSubmittingVerificationCode, verificationChallenge == nil,
            !isRecoveringStorage
        else { return }
        recoverySession = nil
        isStorageRecoveryPresented = false
        let generation = accountGeneration
        presentationGeneration &+= 1
        let presentation = presentationGeneration
        let availableRows = rows
        let availableLabItems = labItems
        isRecoveringStorage = true
        defer { if isCurrent(session, generation: generation) { isRecoveringStorage = false } }
        let saved = await cacheStore.recover(
            rows: availableRows, labItems: availableLabItems, for: session)
        guard isCurrent(session, generation: generation), presentation == presentationGeneration
        else { return }
        guard let saved else {
            alert = AppAlert(title: "成绩存储恢复受阻", message: "原始缓存已保留，请稍后重试。")
            return
        }
        preferenceStore.reset()
        preferenceSnapshot = nil
        didInitializeTermSelection = false
        didInitializeCourseTypeSelection = false
        restoreSortPreferences()
        needsStorageRecovery = false
        didRestoreCachedRows = true
        isRecoveringStorage = false
        if availableRows.isEmpty && availableLabItems.isEmpty {
            lastUpdatedAt = nil
            hasCachedSnapshot = false
            hasCachedLabItems = false
            attemptedInitialSyncGeneration = nil
            state = .idle
            await syncInitialScoresIfNeeded()
        } else {
            lastUpdatedAt = saved
            hasCachedSnapshot = true
            hasCachedLabItems = !availableLabItems.isEmpty
            applyRows(availableRows, labItems: availableLabItems)
        }
    }

    func isCurrent(_ session: AppStorageSession, generation: Int) -> Bool {
        accountGeneration == generation && currentScoreCacheSession() == session
    }

    func saveCurrentRows(
        _ rows: [ScoreRow], labItems: [ScoreLabItem]?, detail: Bool,
        session: AppStorageSession, generation: Int
    ) async throws -> Date? {
        let task = Task { @MainActor in
            guard self.isCurrent(session, generation: generation) else { throw CancellationError() }
            if detail {
                return await self.cacheStore.saveDetailed(
                    rows: rows, labItems: labItems, for: session)
            }
            return await self.cacheStore.save(rows: rows, for: session)
        }
        return try await awaitTrackedRequest(task)
    }

    func awaitTrackedRequest<Value: Sendable>(
        _ task: Task<Value, Error>
    ) async throws -> Value {
        let requestID = UUID()
        activeRequestID = requestID
        cancelActiveRequest = { task.cancel() }
        defer {
            task.cancel()
            if activeRequestID == requestID {
                activeRequestID = nil
                cancelActiveRequest = nil
            }
        }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let value = try await task.value
            try Task.checkCancellation()
            return value
        } onCancel: {
            task.cancel()
        }
    }
}

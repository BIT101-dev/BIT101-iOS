#if os(iOS)
import ScheduleDomain
import DesignSystemKit
import SwiftUI
import UIKit

/// 线性时间轴视图。
struct LinearScheduleCalendarView: View {
    @ScaledMetric(relativeTo: .caption) private var captionLineHeight = AppDesignSystem.Schedule
        .WeekSlider.captionLineHeight
    @Environment(\.scheduleCurrentDate) private var currentDate
    let entries: [ScheduleCalendarEntry]
    let week: Int
    let availableWeeks: [Int]
    let displayMode: ScheduleDisplayMode
    let cardContentMode: ScheduleCardContentMode
    let firstDay: Date?
    let timeTable: [TimeSlot]
    let currentWeek: Int
    let showSaturday: Bool
    let showSunday: Bool
    @Binding var zoomScale: CGFloat
    let onSelect: (ScheduleCalendarEntry) -> Void
    let onSelectDay: (Date, Int) -> Void
    let onSelectWeekValue: (Int) -> Void
    let onLongPressCourse: (ScheduleCalendarEntry) -> Void
    let onPrepareCourseShare: (ScheduleCalendarEntry) -> Void
    let onShareSchedule: () -> Void
    let onImportSchedule: () -> Void

    var body: some View {
        GeometryReader { proxy in
            let metrics = ScheduleCalendarHeaderMetrics(captionLineHeight: captionLineHeight)
            let weekSliderHeight = metrics.weekSliderHeight
            let dateHeaderHeight = metrics.dateHeaderHeight
            let headerHeight =
                displayMode == .weekly
                ? weekSliderHeight + dateHeaderHeight
                : metrics.compactHeaderHeight

            VStack(spacing: AppDesignSystem.Spacing.none) {
                LinearScheduleHeader(
                    weekSliderHeight: weekSliderHeight, dateHeaderHeight: dateHeaderHeight,
                    compactHeaderHeight: metrics.compactHeaderHeight,
                    week: week,
                    currentWeek: currentWeek,
                    availableWeeks: availableWeeks,
                    displayMode: displayMode,
                    firstDay: firstDay,
                    showSaturday: showSaturday,
                    showSunday: showSunday,
                    onSelectDay: onSelectDay,
                    onSelectWeekValue: onSelectWeekValue
                )

                LinearTimelineScrollContainer(
                    configuration: LinearScheduleCalendarConfiguration(
                        currentDate: currentDate,
                        entries: entries,
                        timeTable: timeTable,
                        displayMode: displayMode,
                        cardContentMode: cardContentMode,
                        currentWeek: currentWeek,
                        week: week,
                        showSaturday: showSaturday,
                        showSunday: showSunday,
                        onSelect: onSelect,
                        onLongPressCourse: onLongPressCourse,
                        onPrepareCourseShare: onPrepareCourseShare,
                        onShareSchedule: onShareSchedule,
                        onImportSchedule: onImportSchedule
                    ),
                    zoomScale: $zoomScale
                )
                .frame(height: max(proxy.size.height - headerHeight, 1))
            }
            .background(AppDesignSystem.Palette.Background.system)
            .clipShape(AppDesignSystem.roundedRectangle(AppDesignSystem.Radius.grouped))
        }
    }
}

private struct LinearScheduleHeader: View {
    let weekSliderHeight: CGFloat
    let dateHeaderHeight: CGFloat
    let compactHeaderHeight: CGFloat
    let week: Int
    let currentWeek: Int
    let availableWeeks: [Int]
    let displayMode: ScheduleDisplayMode
    let firstDay: Date?
    let showSaturday: Bool
    let showSunday: Bool
    let onSelectDay: (Date, Int) -> Void
    let onSelectWeekValue: (Int) -> Void

    var body: some View {
        let visibleWeekdays = visibleWeekdayValues
        let weekDates: [Date] =
            firstDay.map { base in
                visibleWeekdays.compactMap {
                    ScheduleDateCodec.calendar.date(
                        byAdding: .day,
                        value: ($0 - 1) + ScheduleWeekCodec.weekOffset(forWeekNumber: week) * 7,
                        to: base
                    )
                }
            } ?? []
        VStack(spacing: AppDesignSystem.Spacing.none) {
            if displayMode == .weekly {
                ScheduleInlineWeekSlider(
                    weeks: availableWeeks,
                    currentWeek: week,
                    highlightedWeek: currentWeek,
                    onSelectWeek: onSelectWeekValue
                )
                .frame(maxWidth: .infinity)
                .frame(height: weekSliderHeight)
                .background(AppDesignSystem.Palette.Background.secondaryGrouped)

                weeklyDateHeader(visibleWeekdays: visibleWeekdays, weekDates: weekDates)
            } else {
                compactHeader(visibleWeekdays: visibleWeekdays)
            }
        }
    }

    private func weeklyDateHeader(
        visibleWeekdays: [Int],
        weekDates: [Date]
    ) -> some View {
        GeometryReader { proxy in
            let dayWidth = max(proxy.size.width / CGFloat(visibleWeekdays.count + 1), 1)
            HStack(spacing: AppDesignSystem.Spacing.none) {
                Text("第\(week)周")
                    .font(AppDesignSystem.Typography.captionEmphasis)
                    .foregroundStyle(AppDesignSystem.Foreground.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(
                        AppDesignSystem.Schedule.Grid.minimumScaleFactor
                    )
                    .frame(width: dayWidth, height: dateHeaderHeight)
                    .background(AppDesignSystem.Palette.Background.secondaryGrouped)

                if weekDates.count == visibleWeekdays.count {
                    ForEach(Array(weekDates.enumerated()), id: \.offset) { index, date in
                        dateHeaderCell(
                            date: date, weekday: visibleWeekdays[index], dayWidth: dayWidth)
                    }
                } else {
                    ForEach(visibleWeekdays, id: \.self) { weekday in
                        Text(weekdayTitle(weekday))
                            .font(AppDesignSystem.Typography.caption)
                            .foregroundStyle(AppDesignSystem.Foreground.primary)
                            .frame(width: dayWidth, height: dateHeaderHeight)
                            .background(AppDesignSystem.Palette.Background.secondaryGrouped)
                            .accessibilityLabel("第\(week)周，\(weekdayTitle(weekday))")
                    }
                }
            }
        }
        .frame(height: dateHeaderHeight)
    }

    private func dateHeaderCell(date: Date, weekday: Int, dayWidth: CGFloat) -> some View {
        let weekdayName = weekdayTitle(weekday)
        let dateText = ScheduleDateCodec.formatCompactDate(date)
        return Button {
            onSelectDay(date, weekday)
        } label: {
            Text(ScheduleDateCodec.formatCompactDate(date))
                .font(AppDesignSystem.Typography.caption)
                .foregroundStyle(AppDesignSystem.Foreground.primary)
                .frame(width: dayWidth, height: dateHeaderHeight)
                .background(AppDesignSystem.Palette.Background.secondaryGrouped)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("第\(week)周，\(weekdayName)，\(dateText)")
    }

    private func compactHeader(visibleWeekdays: [Int]) -> some View {
        GeometryReader { proxy in
            let dayWidth = max(proxy.size.width / CGFloat(visibleWeekdays.count + 1), 1)
            HStack(spacing: AppDesignSystem.Spacing.none) {
                Color.clear
                    .frame(width: dayWidth, height: compactHeaderHeight)
                    .background(AppDesignSystem.Palette.Background.secondaryGrouped)

                ForEach(visibleWeekdays, id: \.self) { weekday in
                    Text(weekdayTitle(weekday))
                        .font(AppDesignSystem.Typography.caption)
                        .foregroundStyle(AppDesignSystem.Foreground.primary)
                        .frame(width: dayWidth, height: compactHeaderHeight)
                        .background(AppDesignSystem.Palette.Background.secondaryGrouped)
                        .accessibilityLabel(weekdayTitle(weekday))
                }
            }
        }
        .frame(height: compactHeaderHeight)
    }

    private var visibleWeekdayValues: [Int] {
        (1...7).filter {
            if $0 == 6 { return showSaturday }
            if $0 == 7 { return showSunday }
            return true
        }
    }

    private func weekdayTitle(_ weekday: Int) -> String {
        "周\(ScheduleDateCodec.weekdaySymbol(weekday))"
    }
}

private struct LinearScheduleCalendarVisualState: Equatable {
    let currentDate: Date
    let entries: [ScheduleCalendarEntry]
    let timeTable: [TimeSlot]
    let displayMode: ScheduleDisplayMode
    let cardContentMode: ScheduleCardContentMode
    let currentWeek: Int
    let week: Int
    let showSaturday: Bool
    let showSunday: Bool
}

private struct LinearScheduleCalendarConfiguration {
    let currentDate: Date
    let entries: [ScheduleCalendarEntry]
    let timeTable: [TimeSlot]
    let displayMode: ScheduleDisplayMode
    let cardContentMode: ScheduleCardContentMode
    let currentWeek: Int
    let week: Int
    let showSaturday: Bool
    let showSunday: Bool
    let onSelect: (ScheduleCalendarEntry) -> Void
    let onLongPressCourse: (ScheduleCalendarEntry) -> Void
    let onPrepareCourseShare: (ScheduleCalendarEntry) -> Void
    let onShareSchedule: () -> Void
    let onImportSchedule: () -> Void

    var visualState: LinearScheduleCalendarVisualState {
        LinearScheduleCalendarVisualState(
            currentDate: currentDate,
            entries: entries,
            timeTable: timeTable,
            displayMode: displayMode,
            cardContentMode: cardContentMode,
            currentWeek: currentWeek,
            week: week,
            showSaturday: showSaturday,
            showSunday: showSunday
        )
    }
}

private struct LinearTimelineScrollContainer: UIViewRepresentable {
    let configuration: LinearScheduleCalendarConfiguration
    @Binding var zoomScale: CGFloat

    func makeCoordinator() -> Coordinator {
        Coordinator(configuration: configuration, zoomScale: $zoomScale)
    }

    func makeUIView(context: Context) -> LinearTimelineScrollView {
        let scrollView = LinearTimelineScrollView()
        context.coordinator.install(in: scrollView)
        scrollView.setScale(zoomScale, preserveVisibleCenter: false)
        return scrollView
    }

    func updateUIView(_ uiView: LinearTimelineScrollView, context: Context) {
        context.coordinator.updateContent(with: configuration)
        if !uiView.isZooming, !uiView.isPinchingTimeline,
            abs(uiView.timelineScale - zoomScale) > 0.001
        {
            uiView.setScale(zoomScale, preserveVisibleCenter: true)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var configuration: LinearScheduleCalendarConfiguration
        private var renderedVisualState: LinearScheduleCalendarVisualState?
        var zoomScale: Binding<CGFloat>
        var hostingController: UIHostingController<LinearScheduleCanvasView>?

        init(configuration: LinearScheduleCalendarConfiguration, zoomScale: Binding<CGFloat>) {
            self.configuration = configuration
            self.zoomScale = zoomScale
            super.init()
        }

        private func canvasConfiguration() -> LinearScheduleCalendarConfiguration {
            LinearScheduleCalendarConfiguration(
                currentDate: configuration.currentDate,
                entries: configuration.entries,
                timeTable: configuration.timeTable,
                displayMode: configuration.displayMode,
                cardContentMode: configuration.cardContentMode,
                currentWeek: configuration.currentWeek,
                week: configuration.week,
                showSaturday: configuration.showSaturday,
                showSunday: configuration.showSunday,
                onSelect: { [weak self] entry in self?.configuration.onSelect(entry) },
                onLongPressCourse: { [weak self] entry in
                    self?.configuration.onLongPressCourse(entry)
                },
                onPrepareCourseShare: { [weak self] entry in
                    self?.configuration.onPrepareCourseShare(entry)
                },
                onShareSchedule: { [weak self] in self?.configuration.onShareSchedule() },
                onImportSchedule: { [weak self] in self?.configuration.onImportSchedule() }
            )
        }

        func install(in scrollView: LinearTimelineScrollView) {
            renderedVisualState = configuration.visualState
            let controller = UIHostingController(
                rootView: LinearScheduleCanvasView(configuration: canvasConfiguration())
            )
            controller.view.backgroundColor = .clear
            controller.view.isOpaque = false
            hostingController = controller
            scrollView.installCanvas(controller.view)
            scrollView.timelinePinchGesture.delegate = self
            scrollView.onScaleChange = { [weak self] scale in
                guard let self, abs(self.zoomScale.wrappedValue - scale) > 0.001 else { return }
                self.zoomScale.wrappedValue = scale
            }
        }

        func updateContent(with nextConfiguration: LinearScheduleCalendarConfiguration) {
            configuration = nextConfiguration
            let nextVisualState = nextConfiguration.visualState
            guard renderedVisualState != nextVisualState else { return }
            renderedVisualState = nextVisualState
            hostingController?.rootView = LinearScheduleCanvasView(
                configuration: canvasConfiguration()
            )
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }
}

private final class LinearTimelineScrollView: UIScrollView, UIScrollViewDelegate {
    var onScaleChange: ((CGFloat) -> Void)?
    var timelineScale: CGFloat { zoomScale }
    private(set) var isPinchingTimeline = false

    private let zoomContainer = UIView()
    private weak var canvasView: UIView?
    private var viewportSize = CGSize.zero
    private var hasInitialPosition = false
    private var pendingScale = AppDesignSystem.Schedule.timelineDefaultScale
    lazy var timelinePinchGesture = UIPinchGestureRecognizer(
        target: self, action: #selector(zoomTimeline(_:)))
    private var pinchViewport: ScheduleTimelineViewport?
    private var pinchAnchorY: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = ScheduleTimelineViewport.minimumScale
        maximumZoomScale = ScheduleTimelineViewport.maximumScale
        bouncesZoom = false
        alwaysBounceVertical = true
        alwaysBounceHorizontal = false
        isDirectionalLockEnabled = true
        showsHorizontalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        accessibilityIdentifier = "schedule.linear.timeline"
        accessibilityLabel = "课表线性时间轴"
        accessibilityHint = "上下滑动浏览，双指缩放时间轴"
        backgroundColor = .clear
        zoomContainer.backgroundColor = .clear
        zoomContainer.clipsToBounds = false
        addSubview(zoomContainer)
        pinchGestureRecognizer?.isEnabled = false
        panGestureRecognizer.maximumNumberOfTouches = 1
        addGestureRecognizer(timelinePinchGesture)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func zoomTimeline(_ gesture: UIPinchGestureRecognizer) {
        let anchorY = gesture.location(in: self).y - contentOffset.y
        if gesture.state == .began {
            isPinchingTimeline = true
            pinchViewport = ScheduleTimelineViewport(
                viewportHeight: bounds.height, scale: zoomScale, offsetY: contentOffset.y)
            pinchAnchorY = anchorY
        }
        guard let initial = pinchViewport else {
            isPinchingTimeline = false
            return
        }
        let next = initial.zoomed(
            to: initial.scale * gesture.scale, initialAnchorY: pinchAnchorY,
            currentAnchorY: anchorY)
        pendingScale = next.scale
        applyZoomScale(next.scale)
        setVerticalOffset(next.offsetY)
        if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
            isPinchingTimeline = false
            pinchViewport = nil
            onScaleChange?(zoomScale)
        }
    }

    func installCanvas(_ view: UIView) {
        canvasView?.removeFromSuperview()
        canvasView = view
        view.layer.anchorPoint = .zero
        view.layer.position = .zero
        zoomContainer.addSubview(view)
        updateCanvasGeometry()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        if viewportSize != bounds.size {
            let previousHeight = viewportSize.height
            let centerRatio =
                previousHeight > 0
                ? (contentOffset.y + previousHeight / 2) / max(previousHeight * zoomScale, 1)
                : 0
            viewportSize = bounds.size
            zoomContainer.bounds = CGRect(origin: .zero, size: viewportSize)
            zoomContainer.center = CGPoint(
                x: viewportSize.width / 2, y: viewportSize.height / 2)
            updateCanvasGeometry()

            if previousHeight > 0 {
                let nextOffset =
                    centerRatio * viewportSize.height * zoomScale - viewportSize.height / 2
                setVerticalOffset(nextOffset)
            }
        }

        if !hasInitialPosition {
            hasInitialPosition = true
            applyZoomScale(ScheduleTimelineViewport.clampedScale(pendingScale))
            let initial = ScheduleTimelineViewport.initial(
                viewportHeight: viewportSize.height,
                scale: zoomScale,
                currentMinute: currentMinute()
            )
            setContentOffset(CGPoint(x: 0, y: initial.offsetY), animated: false)
            onScaleChange?(zoomScale)
        }
    }

    func setScale(_ value: CGFloat, preserveVisibleCenter: Bool) {
        let resolvedScale = ScheduleTimelineViewport.clampedScale(value)
        pendingScale = resolvedScale
        guard bounds.height > 0 else {
            setNeedsLayout()
            return
        }
        let currentViewport = ScheduleTimelineViewport(
            viewportHeight: bounds.height,
            scale: zoomScale,
            offsetY: contentOffset.y
        )
        let nextViewport = currentViewport.zoomed(
            to: resolvedScale,
            initialAnchorY: bounds.height / 2,
            currentAnchorY: bounds.height / 2
        )
        applyZoomScale(resolvedScale)
        if preserveVisibleCenter {
            setVerticalOffset(nextViewport.offsetY)
        }
        onScaleChange?(zoomScale)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        zoomContainer
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        updateCanvasGeometry()
        clampHorizontalOffset()
        if !isPinchingTimeline {
            onScaleChange?(zoomScale)
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        clampHorizontalOffset()
    }

    func scrollViewDidEndZooming(
        _ scrollView: UIScrollView,
        with view: UIView?,
        atScale scale: CGFloat
    ) {
        pendingScale = scale
        if !isPinchingTimeline {
            onScaleChange?(scale)
        }
    }

    private func applyZoomScale(_ scale: CGFloat) {
        let previousScale = zoomScale
        setZoomScale(scale, animated: false)
        if abs(zoomScale - previousScale) <= .ulpOfOne {
            updateCanvasGeometry()
        }
    }

    private func updateCanvasGeometry() {
        guard viewportSize.width > 0, viewportSize.height > 0 else { return }
        let scale = max(zoomScale, 0.001)
        zoomContainer.center = CGPoint(
            x: viewportSize.width * scale / 2, y: viewportSize.height * scale / 2)
        accessibilityValue = "缩放 \(Int((scale * 100).rounded()))%"
        let canvasSize = CGSize(
            width: viewportSize.width,
            height: viewportSize.height * scale
        )
        canvasView?.bounds = CGRect(origin: .zero, size: canvasSize)
        canvasView?.layer.position = .zero
        canvasView?.transform = CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)
        canvasView?.setNeedsLayout()
    }

    private func setVerticalOffset(_ value: CGFloat) {
        let maximumOffset = max(bounds.height * zoomScale - bounds.height, 0)
        contentOffset = CGPoint(x: 0, y: min(max(value, 0), maximumOffset))
    }

    private func clampHorizontalOffset() {
        if abs(contentOffset.x) > 0.5 {
            contentOffset.x = 0
        }
    }

    private func currentMinute() -> Int {
        let components = ScheduleDateCodec.calendar.dateComponents(
            [.hour, .minute], from: Date())
        return min(
            max((components.hour ?? 12) * 60 + (components.minute ?? 0), 0),
            24 * 60
        )
    }
}

private struct LinearScheduleCanvasView: View {
    @State private var contextMenuFeedbackToken = 0
    let configuration: LinearScheduleCalendarConfiguration

    var body: some View {
        GeometryReader { proxy in
            let visibleWeekdays = visibleWeekdayValues
            let columnWidth = max(proxy.size.width / CGFloat(visibleWeekdays.count + 1), 1)
            let contentHeight = proxy.size.height
            let timelineStart = 0
            let timelineEnd = 24 * 60

            ZStack(alignment: .topLeading) {
                timelineGrid(
                    visibleWeekdays: visibleWeekdays,
                    leftWidth: columnWidth,
                    dayWidth: columnWidth,
                    contentHeight: contentHeight,
                    timelineStart: timelineStart,
                    timelineEnd: timelineEnd
                )

                ScheduleBlankContextMenuView(
                    onShare: configuration.onShareSchedule,
                    onImport: configuration.onImportSchedule,
                    onMenuWillPresent: { contextMenuFeedbackToken &+= 1 }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(
                    .trailing,
                    AppDesignSystem.Size.Control.touchTarget + AppDesignSystem.Spacing.regular
                )
                .padding(
                    .bottom,
                    AppDesignSystem.Size.Control.touchTarget + AppDesignSystem.Spacing.regular
                )
                .frame(width: proxy.size.width, height: contentHeight, alignment: .topLeading)

                ScheduleCalendarCardsView(
                    cards: configuration.entries.filter {
                        visibleWeekdays.contains($0.dayOfWeek)
                    }.map { entry in
                        calendarCard(
                            entry, leftWidth: columnWidth, dayWidth: columnWidth,
                            contentHeight: contentHeight, timelineStart: timelineStart,
                            timelineEnd: timelineEnd)
                    },
                    contentMode: configuration.cardContentMode,
                    onSelect: configuration.onSelect,
                    onMenuWillPresent: { entry in
                        contextMenuFeedbackToken &+= 1
                        configuration.onPrepareCourseShare(entry)
                    },
                    onShare: configuration.onLongPressCourse,
                    touchContentBounds: CGRect(
                        x: columnWidth, y: 0,
                        width: proxy.size.width - columnWidth, height: contentHeight)
                )
                .frame(width: proxy.size.width, height: contentHeight)

                if configuration.currentWeek == configuration.week,
                    let index = visibleWeekdays.firstIndex(
                        of: ScheduleDateCodec.weekdayIndex(from: configuration.currentDate))
                {
                    Rectangle()
                        .fill(AppDesignSystem.Palette.Accent.primary)
                        .frame(
                            width: columnWidth,
                            height: AppDesignSystem.Schedule.Grid.currentTimeLineHeight
                        )
                        .offset(
                            x: columnWidth + columnWidth * CGFloat(index),
                            y: yPosition(
                                for: currentMinute,
                                contentHeight: contentHeight,
                                start: timelineStart,
                                end: timelineEnd
                            )
                        )
                        .allowsHitTesting(false)
                        .zIndex(AppDesignSystem.Schedule.Grid.currentTimeLineZIndex)
                }
            }
            .frame(width: proxy.size.width, height: contentHeight)
            .appImpactFeedback(trigger: contextMenuFeedbackToken)
        }
    }

    private var visibleWeekdayValues: [Int] {
        (1...7).filter {
            if $0 == 6 { return configuration.showSaturday }
            if $0 == 7 { return configuration.showSunday }
            return true
        }
    }

    private func timelineGrid(
        visibleWeekdays: [Int],
        leftWidth: CGFloat,
        dayWidth: CGFloat,
        contentHeight: CGFloat,
        timelineStart: Int,
        timelineEnd: Int
    ) -> some View {
        ZStack(alignment: .topLeading) {
            if configuration.currentWeek == configuration.week,
                let index = visibleWeekdays.firstIndex(
                    of: ScheduleDateCodec.weekdayIndex(from: configuration.currentDate))
            {
                Rectangle()
                    .fill(AppDesignSystem.Schedule.GridPalette.todayHighlight)
                    .frame(width: dayWidth, height: contentHeight)
                    .offset(x: leftWidth + dayWidth * CGFloat(index))
            }

            ForEach(
                Array(stride(from: timelineStart + 60, through: timelineEnd - 60, by: 60)),
                id: \.self
            ) { minute in
                let y = yPosition(
                    for: minute,
                    contentHeight: contentHeight,
                    start: timelineStart,
                    end: timelineEnd
                )
                Rectangle()
                    .fill(AppDesignSystem.Schedule.GridPalette.majorLine)
                    .frame(
                        width: leftWidth + dayWidth * CGFloat(visibleWeekdays.count),
                        height: AppDesignSystem.Schedule.Grid.lineWidth
                    )
                    .offset(y: y)

                Text(TimeSlot.formatMinutes(minute))
                    .font(AppDesignSystem.Typography.caption)
                    .foregroundStyle(AppDesignSystem.Foreground.secondary)
                    .frame(width: leftWidth, alignment: .center)
                    .offset(y: y - AppDesignSystem.Spacing.regular)
            }

            ForEach(0...visibleWeekdays.count, id: \.self) { column in
                Rectangle()
                    .fill(AppDesignSystem.Schedule.GridPalette.majorLine)
                    .frame(
                        width: AppDesignSystem.Schedule.Grid.lineWidth, height: contentHeight
                    )
                    .offset(x: leftWidth + dayWidth * CGFloat(column))
            }
        }
    }

    private func calendarCard(
        _ entry: ScheduleCalendarEntry,
        leftWidth: CGFloat,
        dayWidth: CGFloat,
        contentHeight: CGFloat,
        timelineStart: Int,
        timelineEnd: Int
    ) -> ScheduleCalendarCard {
        let start =
            entry.startMinutes
            ?? fallbackMinute(for: entry.startSection, start: timelineStart, end: timelineEnd)
        let end = max(
            entry.endMinutes
                ?? fallbackMinute(for: entry.endSection, start: timelineStart, end: timelineEnd),
            start + 1
        )
        let startY = yPosition(
            for: start,
            contentHeight: contentHeight,
            start: timelineStart,
            end: timelineEnd
        )
        let endY = yPosition(
            for: min(end, timelineEnd),
            contentHeight: contentHeight,
            start: timelineStart,
            end: timelineEnd
        )
        let cardWidth = max(dayWidth - AppDesignSystem.Schedule.Grid.courseCardTotalInset, 1)
        let cardHeight = max(
            endY - startY - AppDesignSystem.Schedule.Grid.courseCardTotalInset, 18)

        return ScheduleCalendarCard(
            entry: entry,
            frame: CGRect(
                x: leftWidth + dayWidth
                    * CGFloat(visibleWeekdayValues.firstIndex(of: entry.dayOfWeek) ?? 0)
                    + AppDesignSystem.Schedule.Grid.lineWidth,
                y: startY + AppDesignSystem.Schedule.Grid.lineWidth,
                width: cardWidth, height: cardHeight),
            backgrounds: [CGRect(x: 0, y: 0, width: cardWidth, height: cardHeight)],
            zIndex: entry.kind == .custom ? 1.5 : 1)
    }

    private func fallbackMinute(for section: CGFloat, start: Int, end: Int) -> Int {
        let sectionCount = max(
            configuration.timeTable.count,
            Int(ceil(configuration.entries.map(\.endSection).max() ?? 0)), 1)
        return start + Int((section / CGFloat(sectionCount)) * CGFloat(end - start))
    }

    private func yPosition(
        for minute: Int,
        contentHeight: CGFloat,
        start: Int,
        end: Int
    ) -> CGFloat {
        let ratio = CGFloat(min(max(minute, start), end) - start) / CGFloat(max(end - start, 1))
        return contentHeight * ratio
    }

    private var currentMinute: Int {
        let components = ScheduleDateCodec.calendar.dateComponents(
            [.hour, .minute], from: configuration.currentDate)
        return min(max((components.hour ?? 12) * 60 + (components.minute ?? 0), 0), 24 * 60)
    }
}

#endif

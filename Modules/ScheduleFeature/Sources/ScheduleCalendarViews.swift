#if os(iOS)
import ScheduleDomain
import DesignSystemKit
import SwiftUI
import UIKit

struct CourseScheduleCalendarView: View {
    @ScaledMetric(relativeTo: .caption) private var captionLineHeight = AppDesignSystem.Schedule
        .WeekSlider.captionLineHeight
    @Environment(\.scheduleCurrentDate) private var currentDate
    @State private var contextMenuFeedbackToken = 0

    let entries: [ScheduleCalendarEntry]
    let week: Int
    let availableWeeks: [Int]
    let displayMode: ScheduleDisplayMode
    let cardContentMode: ScheduleCardContentMode
    let axisMode: ScheduleCalendarAxisMode
    @Binding var axisZoomScale: CGFloat
    let firstDay: Date?
    let timeTable: [TimeSlot]
    let timeColumnMode: ScheduleTimeColumnMode
    let currentWeek: Int
    let showSaturday: Bool
    let showSunday: Bool
    @State private var placementProjection = ScheduleCalendarPlacementProjection()
    let onSelect: (ScheduleCalendarEntry) -> Void
    let onSelectDay: (Date, Int) -> Void
    let onSelectWeekValue: (Int) -> Void
    let onLongPressCourse: (ScheduleCalendarEntry) -> Void
    let onPrepareCourseShare: (ScheduleCalendarEntry) -> Void
    let onToggleTimeColumnMode: () -> Void
    let onShareSchedule: () -> Void
    let onImportSchedule: () -> Void

    @ViewBuilder
    var body: some View {
        if axisMode == .linear {
            LinearScheduleCalendarView(
                entries: entries,
                week: week,
                availableWeeks: availableWeeks,
                displayMode: displayMode,
                cardContentMode: cardContentMode,
                firstDay: firstDay,
                timeTable: timeTable,
                currentWeek: currentWeek,
                showSaturday: showSaturday,
                showSunday: showSunday,
                zoomScale: $axisZoomScale,
                onSelect: onSelect,
                onSelectDay: onSelectDay,
                onSelectWeekValue: onSelectWeekValue,
                onLongPressCourse: onLongPressCourse,
                onPrepareCourseShare: onPrepareCourseShare,
                onShareSchedule: onShareSchedule,
                onImportSchedule: onImportSchedule
            )
        } else {
            quantizedBody
        }
    }

    private var quantizedBody: some View {
        GeometryReader { proxy in
            let gridLineWidth = AppDesignSystem.Schedule.Grid.lineWidth
            let metrics = ScheduleCalendarHeaderMetrics(captionLineHeight: captionLineHeight)
            let weekSliderHeight = metrics.weekSliderHeight
            let dateHeaderHeight = metrics.dateHeaderHeight
            let headerHeight =
                displayMode == .weekly
                ? weekSliderHeight + dateHeaderHeight
                : metrics.compactHeaderHeight
            let groups = placementProjection.resolve(
                entries: entries, separateOverlaps: displayMode == .weekly)
            let outsideHeight =
                groups.outside.isEmpty ? 0 : AppDesignSystem.Size.Control.touchTarget
            let usableHeight = max(proxy.size.height - headerHeight - outsideHeight, 1)
            let sectionCount = max(
                timeTable.count, Int(ceil(entries.map(\.endSection).max() ?? 0)), 1)
            let rowHeight = usableHeight / CGFloat(sectionCount)
            let visibleWeekdays = (1...7).filter {
                if $0 == 6 { return showSaturday }
                if $0 == 7 { return showSunday }
                return true
            }
            let columnWidth = max(proxy.size.width / CGFloat(visibleWeekdays.count + 1), 1)
            let leftWidth = columnWidth
            let dayWidth = columnWidth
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
            let highlightWeekday =
                firstDay != nil && currentWeek == week
                ? ScheduleDateCodec.weekdayIndex(from: currentDate)
                : nil
            let timeLineSection =
                firstDay != nil && currentWeek == week
                ? convertMinutesToSection(
                    minutes: scheduleMinuteOfDay(for: currentDate), timeTable: timeTable)
                : nil

            ZStack(alignment: .topLeading) {
                if let highlightWeekday, visibleWeekdays.contains(highlightWeekday),
                    let index = visibleWeekdays.firstIndex(of: highlightWeekday)
                {
                    Rectangle()
                        .fill(AppDesignSystem.Schedule.GridPalette.todayHighlight)
                        .frame(width: dayWidth, height: usableHeight)
                        .offset(x: leftWidth + dayWidth * CGFloat(index), y: headerHeight)
                }

                VStack(spacing: AppDesignSystem.Spacing.none) {
                    quantizedHeader(
                        weekSliderHeight: weekSliderHeight,
                        dateHeaderHeight: dateHeaderHeight,
                        headerHeight: headerHeight,
                        leftWidth: leftWidth,
                        dayWidth: dayWidth,
                        weekDates: weekDates,
                        visibleWeekdays: visibleWeekdays
                    )

                    quantizedTimeGrid(
                        sectionCount: sectionCount,
                        leftWidth: leftWidth,
                        dayWidth: dayWidth,
                        rowHeight: rowHeight,
                        visibleWeekdays: visibleWeekdays
                    )
                }

                ForEach(0...sectionCount, id: \.self) { row in
                    Rectangle()
                        .fill(
                            row == 0
                                ? AppDesignSystem.Schedule.GridPalette.majorLine
                                : AppDesignSystem.Schedule.GridPalette.minorLine
                        )
                        .frame(height: gridLineWidth)
                        .offset(
                            y: headerHeight + rowHeight * CGFloat(row)
                                - AppDesignSystem.Schedule.Grid.lineOffset
                        )
                        .zIndex(-1)
                }

                ForEach(0...visibleWeekdays.count, id: \.self) { column in
                    Rectangle()
                        .fill(
                            column == 0
                                ? AppDesignSystem.Schedule.GridPalette.majorLine
                                : AppDesignSystem.Schedule.GridPalette.minorLine
                        )
                        .frame(
                            width: gridLineWidth,
                            height: proxy.size.height
                                - (displayMode == .weekly ? weekSliderHeight : 0)
                        )
                        .offset(
                            x: leftWidth + dayWidth * CGFloat(column) - gridLineWidth / 2,
                            y: displayMode == .weekly ? weekSliderHeight : 0
                        )
                        .zIndex(-1)
                }

                if let timeLineSection,
                    timeLineSection > 0,
                    timeLineSection < CGFloat(timeTable.count),
                    let highlightWeekday,
                    visibleWeekdays.contains(highlightWeekday),
                    let index = visibleWeekdays.firstIndex(of: highlightWeekday)
                {
                    Rectangle()
                        .fill(AppDesignSystem.Palette.Accent.primary)
                        .frame(
                            width: dayWidth,
                            height: AppDesignSystem.Schedule.Grid.currentTimeLineHeight
                        )
                        .offset(
                            x: leftWidth + dayWidth * CGFloat(index),
                            y: headerHeight + rowHeight * timeLineSection
                        )
                        .allowsHitTesting(false)
                        .zIndex(AppDesignSystem.Schedule.Grid.currentTimeLineZIndex)
                }

                VStack(spacing: AppDesignSystem.Spacing.none) {
                    Color.clear
                        .frame(height: headerHeight)
                        .allowsHitTesting(false)
                    ScheduleBlankContextMenuView(
                        onShare: onShareSchedule,
                        onImport: onImportSchedule,
                        onMenuWillPresent: { contextMenuFeedbackToken &+= 1 }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.leading, leftWidth)
                    .padding(
                        .trailing,
                        AppDesignSystem.Size.Control.touchTarget
                            + AppDesignSystem.Spacing.regular
                    )
                    .padding(
                        .bottom,
                        AppDesignSystem.Size.Control.touchTarget
                            + AppDesignSystem.Spacing.regular)
                }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)

                ScheduleCalendarCardsView(
                    cards: groups.placements.filter {
                        visibleWeekdays.contains($0.entry.dayOfWeek)
                    }.map { placement in
                        quantizedCard(
                            placement: placement, dayWidth: dayWidth, rowHeight: rowHeight,
                            gridLineWidth: gridLineWidth, leftWidth: leftWidth,
                            headerHeight: headerHeight, visibleWeekdays: visibleWeekdays)
                    },
                    contentMode: cardContentMode,
                    onSelect: onSelect,
                    onMenuWillPresent: { entry in
                        contextMenuFeedbackToken &+= 1
                        onPrepareCourseShare(entry)
                    },
                    onShare: onLongPressCourse,
                    touchContentBounds: CGRect(
                        x: leftWidth, y: headerHeight,
                        width: proxy.size.width - leftWidth,
                        height: rowHeight * CGFloat(sectionCount))
                )
                .frame(width: proxy.size.width, height: proxy.size.height)
                .zIndex(1)

                outsideEventsSection(
                    outside: groups.outside,
                    dayWidth: dayWidth,
                    outsideHeight: outsideHeight,
                    headerHeight: headerHeight,
                    usableHeight: usableHeight
                )

            }
            .clipped()
            .background(AppDesignSystem.Palette.Background.system)
            // 课表主体沿用 List 分组内容的圆角；其它卡片使用各自样式。
            .clipShape(AppDesignSystem.roundedRectangle(AppDesignSystem.Radius.grouped))
            .appImpactFeedback(trigger: contextMenuFeedbackToken)
        }
    }

    @ViewBuilder
    private func quantizedHeader(
        weekSliderHeight: CGFloat,
        dateHeaderHeight: CGFloat,
        headerHeight: CGFloat,
        leftWidth: CGFloat,
        dayWidth: CGFloat,
        weekDates: [Date],
        visibleWeekdays: [Int]
    ) -> some View {
        if displayMode == .weekly {
            quantizedWeeklyHeader(
                weekSliderHeight: weekSliderHeight,
                dateHeaderHeight: dateHeaderHeight,
                leftWidth: leftWidth,
                dayWidth: dayWidth,
                weekDates: weekDates,
                visibleWeekdays: visibleWeekdays
            )
        } else {
            quantizedCompactHeader(
                headerHeight: headerHeight,
                leftWidth: leftWidth,
                dayWidth: dayWidth,
                weekDates: weekDates,
                visibleWeekdays: visibleWeekdays
            )
        }
    }

    private func quantizedWeeklyHeader(
        weekSliderHeight: CGFloat,
        dateHeaderHeight: CGFloat,
        leftWidth: CGFloat,
        dayWidth: CGFloat,
        weekDates: [Date],
        visibleWeekdays: [Int]
    ) -> some View {
        VStack(spacing: AppDesignSystem.Spacing.none) {
            ScheduleInlineWeekSlider(
                weeks: availableWeeks,
                currentWeek: week,
                highlightedWeek: currentWeek,
                onSelectWeek: onSelectWeekValue
            )
            .frame(maxWidth: .infinity)
            .frame(height: weekSliderHeight)
            .background(AppDesignSystem.Palette.Background.secondaryGrouped)

            HStack(spacing: AppDesignSystem.Spacing.none) {
                Text("第\(week)周")
                    .font(AppDesignSystem.Typography.captionEmphasis)
                    .foregroundStyle(AppDesignSystem.Foreground.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(AppDesignSystem.Schedule.Grid.minimumScaleFactor)
                    .frame(width: leftWidth, height: dateHeaderHeight)
                    .background(AppDesignSystem.Palette.Background.secondaryGrouped)

                if weekDates.count == visibleWeekdays.count {
                    ForEach(Array(weekDates.enumerated()), id: \.offset) { index, date in
                        quantizedDayHeaderButton(
                            date: date,
                            weekday: visibleWeekdays[index],
                            dayWidth: dayWidth,
                            height: dateHeaderHeight
                        )
                    }
                } else {
                    ForEach(visibleWeekdays, id: \.self) { weekday in
                        Text("周\(weekdayText(for: weekday))")
                            .font(AppDesignSystem.Typography.caption)
                            .foregroundStyle(AppDesignSystem.Foreground.primary)
                            .frame(width: dayWidth, height: dateHeaderHeight)
                            .background(AppDesignSystem.Palette.Background.secondaryGrouped)
                            .accessibilityLabel("第\(week)周，周\(weekdayText(for: weekday))")
                    }
                }
            }
        }
    }

    private func quantizedDayHeaderButton(
        date: Date,
        weekday: Int,
        dayWidth: CGFloat,
        height: CGFloat
    ) -> some View {
        let weekdayName = weekdayText(for: weekday)
        let dateText = mmddText(for: date)
        return Button {
            onSelectDay(date, weekday)
        } label: {
            Text(dateText)
                .font(AppDesignSystem.Typography.caption)
                .foregroundStyle(AppDesignSystem.Foreground.primary)
                .frame(width: dayWidth, height: height)
                .background(AppDesignSystem.Palette.Background.secondaryGrouped)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("第\(week)周，周\(weekdayName)，\(dateText)")
    }

    private func quantizedCompactHeader(
        headerHeight: CGFloat,
        leftWidth: CGFloat,
        dayWidth: CGFloat,
        weekDates: [Date],
        visibleWeekdays: [Int]
    ) -> some View {
        HStack(spacing: AppDesignSystem.Spacing.none) {
            Color.clear
                .frame(width: leftWidth, height: headerHeight)
                .background(AppDesignSystem.Palette.Background.secondaryGrouped)

            ForEach(visibleWeekdays, id: \.self) { weekday in
                Text("周\(weekdayText(for: weekday))")
                    .font(AppDesignSystem.Typography.caption)
                    .foregroundStyle(AppDesignSystem.Foreground.primary)
                    .frame(width: dayWidth, height: headerHeight)
                    .background(AppDesignSystem.Palette.Background.secondaryGrouped)
                    .accessibilityLabel("周\(weekdayText(for: weekday))")
            }
        }
    }

    private func quantizedTimeGrid(
        sectionCount: Int,
        leftWidth: CGFloat,
        dayWidth: CGFloat,
        rowHeight: CGFloat,
        visibleWeekdays: [Int]
    ) -> some View {
        ForEach(0..<sectionCount, id: \.self) { index in
            quantizedTimeRow(
                index: index,
                slot: index < timeTable.count ? timeTable[index] : nil,
                leftWidth: leftWidth,
                dayWidth: dayWidth,
                rowHeight: rowHeight,
                visibleWeekdays: visibleWeekdays
            )
        }
    }

    private func quantizedTimeRow(
        index: Int,
        slot: TimeSlot?,
        leftWidth: CGFloat,
        dayWidth: CGFloat,
        rowHeight: CGFloat,
        visibleWeekdays: [Int]
    ) -> some View {
        let section = index + 1
        return HStack(spacing: AppDesignSystem.Spacing.none) {
            Button(action: onToggleTimeColumnMode) {
                quantizedTimeCellContent(section: section, slot: slot)
                    .frame(width: leftWidth, height: rowHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(ScheduleTimeSlotButtonStyle())
            .accessibilityIdentifier("schedule.calendar.time-slot-\(section)")
            .accessibilityLabel(
                slot.map { timeColumnMode.accessibilityLabel(section: section, slot: $0) }
                    ?? "第\(section)节"
            )

            Color.clear
                .frame(width: dayWidth * CGFloat(visibleWeekdays.count), height: rowHeight)
        }
    }

    @ViewBuilder
    private func quantizedTimeCellContent(section: Int, slot: TimeSlot?) -> some View {
        if let slot {
            ZStack {
                if timeColumnMode == .startTime {
                    VStack(spacing: AppDesignSystem.Schedule.Grid.cellSpacing) {
                        quantizedTimeValueLabel(slot.start, isEndTime: false)
                        quantizedSectionNumberLabel(section)
                    }
                } else {
                    VStack(spacing: AppDesignSystem.Schedule.Grid.cellSpacing) {
                        quantizedSectionNumberLabel(section)
                        quantizedTimeValueLabel(slot.end, isEndTime: true)
                    }
                }
            }
        } else {
            quantizedSectionNumberLabel(section)
        }
    }

    private func quantizedSectionNumberLabel(_ section: Int) -> some View {
        Text("\(section)")
            .font(AppDesignSystem.Typography.captionEmphasis)
            .foregroundStyle(AppDesignSystem.Foreground.primary)
            .lineLimit(1)
    }

    private func quantizedTimeValueLabel(_ text: String, isEndTime: Bool) -> some View {
        Text(text)
            .font(AppDesignSystem.Typography.caption.monospacedDigit())
            .foregroundStyle(
                isEndTime
                    ? AppDesignSystem.Palette.Status.danger
                    : AppDesignSystem.Palette.Accent.primary
            )
            .lineLimit(1)
            .minimumScaleFactor(AppDesignSystem.Schedule.Grid.minimumScaleFactor)
    }

    private func quantizedCard(
        placement: ScheduleCalendarPlacement, dayWidth: CGFloat, rowHeight: CGFloat,
        gridLineWidth: CGFloat, leftWidth: CGFloat, headerHeight: CGFloat,
        visibleWeekdays: [Int]
    ) -> ScheduleCalendarCard {
        let entry = placement.entry
        let laneWidth = dayWidth / CGFloat(placement.columnCount)
        let width = max(laneWidth - AppDesignSystem.Schedule.Grid.courseCardTotalInset, 1)
        let height = max(
            rowHeight * (entry.endSection - entry.startSection)
                - AppDesignSystem.Schedule.Grid.courseCardTotalInset, 1)
        let frame = CGRect(
            x: leftWidth + dayWidth
                * CGFloat(visibleWeekdays.firstIndex(of: entry.dayOfWeek) ?? 0)
                + laneWidth * CGFloat(placement.column) + gridLineWidth,
            y: headerHeight + rowHeight * entry.startSection + gridLineWidth,
            width: width, height: height)
        return ScheduleCalendarCard(
            entry: entry, frame: frame,
            backgrounds: entry.orderedBackgroundLayers.map { layer in
                CGRect(
                    x: 0, y: rowHeight * (layer.startSection - entry.startSection) + gridLineWidth,
                    width: width,
                    height: max(
                        rowHeight * (layer.endSection - layer.startSection)
                            - AppDesignSystem.Schedule.Grid.courseCardTotalInset, 1))
            })
    }

    @ViewBuilder
    private func outsideEventsSection(
        outside: [ScheduleCalendarEntry],
        dayWidth: CGFloat,
        outsideHeight: CGFloat,
        headerHeight: CGFloat,
        usableHeight: CGFloat
    ) -> some View {
        if !outside.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: AppDesignSystem.Spacing.regular) {
                    ForEach(outside) { entry in
                        outsideEventCard(
                            entry: entry,
                            dayWidth: dayWidth,
                            outsideHeight: outsideHeight
                        )
                    }
                }
            }
            .accessibilityIdentifier("schedule.calendar.outside-events")
            .frame(height: outsideHeight)
            .background { horizontalControlFramePreference }
            .offset(y: headerHeight + usableHeight)
            .zIndex(1)
        }
    }

    private func outsideEventCard(
        entry: ScheduleCalendarEntry,
        dayWidth: CGFloat,
        outsideHeight: CGFloat
    ) -> some View {
        ZStack {
            Text(entry.title)
                .font(AppDesignSystem.Typography.captionEmphasis)
                .lineLimit(2)
                .padding(.horizontal, AppDesignSystem.Spacing.regular)
            ScheduleEntryInteractionView(
                entry: entry, onTap: { onSelect(entry) })
        }
        .frame(width: dayWidth, height: outsideHeight)
        .background(AppDesignSystem.Palette.Accent.surface)
        .clipShape(
            AppDesignSystem.roundedRectangle(AppDesignSystem.Radius.card))
    }

    private var horizontalControlFramePreference: some View {
        GeometryReader { geometry in
            Color.clear.preference(
                key: AppHorizontalControlFramesKey.self,
                value: [geometry.frame(in: .global)])
        }
    }

    private func mmddText(for date: Date) -> String {
        ScheduleDateCodec.formatCompactDate(date)
    }

    private func weekdayText(for weekday: Int) -> String {
        ScheduleDateCodec.weekdaySymbol(weekday)
    }
}

private struct ScheduleTimeSlotButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

#endif

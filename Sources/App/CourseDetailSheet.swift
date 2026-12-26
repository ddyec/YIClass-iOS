import SwiftUI
import YIClassCore

struct CourseDetailSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var reminders = LessonReminderManager.shared
    @State private var editing = false
    @State private var cachedConflicts: [CourseConflict] = []

    let tableID: UUID
    let courseID: UUID
    let initialCourse: Course
    var focusedWeekday: Int? = nil
    var focusedPeriods: [Int]? = nil

    private var course: Course {
        store.data.timetables.first(where: { $0.id == tableID })?.courses.first(where: { $0.id == courseID })
            ?? store.table.courses.first(where: { $0.id == courseID })
            ?? initialCourse
    }

    private var currentTableCourses: [Course] {
        store.data.timetables.first(where: { $0.id == tableID })?.courses ?? store.table.courses
    }

    private func recomputeConflicts() {
        cachedConflicts = ScheduleEngine.conflicts(forCourseID: courseID, in: currentTableCourses)
    }

    private var accentColor: Color {
        Color(argb: course.color)
    }

    /// Picks the tapped schedule (matching weekday & periods) when available, otherwise the first schedule.
    private var primarySchedule: CourseSchedule? {
        if let focusedWeekday {
            if let focusedPeriods, !focusedPeriods.isEmpty,
               let exact = course.schedules.first(where: {
                   $0.weekday == focusedWeekday && !Set($0.periods).isDisjoint(with: focusedPeriods)
               }) {
                return exact
            }
            if let sameDay = course.schedules.first(where: { $0.weekday == focusedWeekday }) {
                return sameDay
            }
        }
        return course.schedules.first
    }

    private var kindBadgeText: String {
        if course.schedules.isEmpty { return "未排时间" }
        let totalWeeks = Set(course.schedules.flatMap(\.weekPattern)).count
        return (totalWeeks > 1 || course.schedules.count > 1) ? "循环课程" : "单次课程"
    }

    private var periodBadgeText: String? {
        let periods = (focusedPeriods?.isEmpty == false ? focusedPeriods : primarySchedule?.periods) ?? []
        guard !periods.isEmpty else { return nil }
        return "第 \(CourseConflictSlot.formatRanges(periods)) 节"
    }

    private var heroTimeLine: String {
        guard let schedule = primarySchedule else {
            if let unscheduled = course.unscheduledWeeks, !unscheduled.isEmpty {
                return "未固定时间 · \(Self.formatWeeks(unscheduled))"
            }
            return "暂未安排上课时间"
        }
        let dayIndex = max(0, min(weekdayNames.count - 1, schedule.weekday - 1))
        let day = weekdayNames[dayIndex]
        let periods = (focusedPeriods?.isEmpty == false ? focusedPeriods! : schedule.periods).sorted()
        guard let first = periods.first, let last = periods.last,
              first >= 1, last >= first, last <= store.profile.periods.count else {
            return day
        }
        let startMin = store.profile.periods[first - 1].start
        let endMin = store.profile.periods[last - 1].end
        let clock = "\(PeriodTime.clock(startMin))–\(PeriodTime.clock(endMin))"
        let duration = Self.formatDuration(minutes: max(0, endMin - startMin))
        return duration.isEmpty ? "\(day) · \(clock)" : "\(day) · \(clock) · \(duration)"
    }

    private var primaryWeeksText: String {
        if let schedule = primarySchedule {
            return Self.formatWeeks(schedule.weekPattern)
        }
        if let unscheduled = course.unscheduledWeeks, !unscheduled.isEmpty {
            return Self.formatWeeks(unscheduled)
        }
        return "未设置"
    }

    private var reminderText: String {
        guard reminders.enabled else { return "已关闭" }
        if reminders.leadMinutes <= 0 { return "上课时提醒" }
        return "提前 \(reminders.leadMinutes) 分钟"
    }

    private var otherSchedules: [CourseSchedule] {
        guard let primary = primarySchedule else { return [] }
        var skipped = false
        return course.schedules.filter { schedule in
            if !skipped && schedule == primary {
                skipped = true
                return false
            }
            return true
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                heroCard
                detailCard
                if !cachedConflicts.isEmpty {
                    conflictCard
                }
                Button {
                    editing = true
                } label: {
                    Label("编辑", systemImage: "pencil")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .padding(.top, 4)
            }
            .padding(.horizontal, 18)
            .padding(.top, 22)
            .padding(.bottom, 24)
        }
        .scrollContentBackground(.hidden)
        .presentationDetents([.fraction(0.75), .large])
        .presentationDragIndicator(.visible)
        .sheet(isPresented: $editing) {
            CourseEditor(tableID: tableID, course: course)
        }
        .onAppear { recomputeConflicts() }
        .onChange(of: currentTableCourses) { _, _ in recomputeConflicts() }
        .onChange(of: courseID) { _, _ in recomputeConflicts() }
        .onChange(of: tableID) { _, _ in recomputeConflicts() }
        .onChange(of: currentTableCourses.contains(where: { $0.id == courseID })) { _, stillExists in
            if !stillExists { dismiss() }
        }
    }

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Capsule()
                .fill(accentColor)
                .frame(width: 32, height: 4)

            HStack(spacing: 8) {
                Text(kindBadgeText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(colorScheme == .dark ? Color.white : accentColor)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(accentColor.opacity(colorScheme == .dark ? 0.55 : 0.2), in: Capsule())

                if let periodBadgeText {
                    Text(periodBadgeText)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary.opacity(0.85))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08), in: Capsule())
                }
            }

            Text(course.name)
                .font(.title2.weight(.bold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                Image(systemName: "clock")
                    .font(.subheadline)
                    .foregroundStyle(accentColor)
                Text(heroTimeLine)
                    .font(.subheadline.weight(.medium).monospacedDigit())
                    .foregroundStyle(.primary.opacity(0.88))
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(accentColor.opacity(colorScheme == .dark ? 0.24 : 0.15))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(accentColor.opacity(colorScheme == .dark ? 0.55 : 0.35), lineWidth: 1)
        )
    }

    private var detailCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            detailRow(
                icon: "calendar",
                label: "上课周次",
                value: primaryWeeksText,
                subtitle: otherSchedules.isEmpty ? nil : otherSchedulesSummary
            )
            detailRow(
                icon: "mappin.and.ellipse",
                label: "地点",
                value: course.location.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未设置" : course.location
            )
            detailRow(
                icon: "person",
                label: "任课教师",
                value: course.teacher.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未设置" : course.teacher
            )
            detailRow(
                icon: "bell.fill",
                label: "课前提醒",
                value: reminderText
            )
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground).opacity(colorScheme == .dark ? 0.65 : 0.72))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.1 : 0.06), lineWidth: 0.75)
        )
    }

    private var conflictCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("课程时间冲突（\(cachedConflicts.count) 组）", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            ForEach(cachedConflicts) { conflict in
                let otherName = conflict.firstCourseID == course.id ? conflict.secondCourseName : conflict.firstCourseName
                VStack(alignment: .leading, spacing: 3) {
                    Text("与「\(otherName)」冲突")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(conflict.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.orange.opacity(colorScheme == .dark ? 0.16 : 0.1))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }

    private var otherSchedulesSummary: String {
        otherSchedules.map { schedule in
            let day = weekdayNames[max(0, min(weekdayNames.count - 1, schedule.weekday - 1))]
            return "另有：\(day) 第\(CourseConflictSlot.formatRanges(schedule.periods))节（\(Self.formatWeeks(schedule.weekPattern))）"
        }.joined(separator: "\n")
    }

    private func detailRow(icon: String, label: String, value: String, subtitle: String? = nil) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 22, alignment: .center)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(label)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
            }
        }
    }

    static func formatWeeks(_ weeks: [Int]) -> String {
        let sorted = Array(Set(weeks)).sorted()
        guard !sorted.isEmpty else { return "未设置" }
        if sorted.count >= 2 {
            let isOdd = sorted.allSatisfy { $0 % 2 == 1 }
            let isEven = sorted.allSatisfy { $0 % 2 == 0 }
            let stepTwo = zip(sorted, sorted.dropFirst()).allSatisfy { $1 - $0 == 2 }
            if stepTwo && isOdd {
                return "\(sorted.first!)-\(sorted.last!)周（单周）"
            }
            if stepTwo && isEven {
                return "\(sorted.first!)-\(sorted.last!)周（双周）"
            }
        }
        return "\(CourseConflictSlot.formatRanges(sorted))周"
    }

    static func formatDuration(minutes: Int) -> String {
        guard minutes > 0 else { return "" }
        let hours = minutes / 60
        let rem = minutes % 60
        if hours > 0 && rem > 0 { return "\(hours)小时\(rem)分" }
        if hours > 0 { return "\(hours)小时" }
        return "\(rem)分钟"
    }
}

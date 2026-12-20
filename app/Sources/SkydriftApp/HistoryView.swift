import AppKit
import SkydriftClient
import SwiftUI

/// A task list paired with the request, response, and action timings.
struct HistoryView: View {
    @ObservedObject var state: AppState
    @State private var selection: String?
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var displayScale

    private var filtered: [TaskRecord] {
        query.isEmpty ? state.tasks : state.tasks.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }

    private var selectedTask: TaskRecord? {
        filtered.first(where: { $0.id == selection }) ?? filtered.first
    }

    private static func day(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        return calendar.isDateInYesterday(date) ? "Yesterday" : "Earlier"
    }

    private var groups: [(String, [TaskRecord])] {
        let byDay = Dictionary(grouping: filtered) { Self.day($0.started) }
        return ["Today", "Yesterday", "Earlier"].compactMap { day in byDay[day].map { (day, $0) } }
    }

    var body: some View {
        HStack(spacing: 6) {
            taskList
                .frame(width: 228)
                .overlayPanel()

            VStack(spacing: 0) {
                WorkspaceBreadcrumb(section: "Activity", title: selectedTask?.title ?? "History", symbol: "clock")
                Hairline()
                if let task = selectedTask {
                    detail(task)
                } else {
                    emptyDetail
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlayPanel()
        }
        .padding(6)
        .frame(width: 780, height: 520)
        .background(Sky.panel)
        .tint(Sky.live)
    }

    private var taskList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Sky.Space.s) {
                OverlayMark(size: 20).accessibilityHidden(true)
                Text("Tasks").font(Sky.strong).foregroundStyle(Sky.ink)
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.horizontal, Sky.Space.m)
            .frame(height: 48)
            Hairline()

            searchField.padding(Sky.Space.s)

            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Sky.Space.m) {
                        ForEach(groups, id: \.0) { day, tasks in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(day.uppercased())
                                    .font(.system(size: 10, weight: .semibold))
                                    .tracking(0.6)
                                    .foregroundStyle(Sky.ink2)
                                    .padding(.leading, Sky.Space.s)
                                    .accessibilityLabel(day)
                                    .accessibilityAddTraits(.isHeader)
                                ForEach(tasks) { task in
                                    HistoryTaskRow(task: task, selected: selectedTask?.id == task.id) {
                                        selection = task.id
                                    }
                                    .id(task.id)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, Sky.Space.s)
                    .padding(.bottom, Sky.Space.s)
                }
                .accessibilityLabel("Task list")
                .focusable()
                .onMoveCommand { direction in
                    let tasks = filtered
                    guard let current = tasks.firstIndex(where: { $0.id == selectedTask?.id }) else { return }
                    let next: Int
                    switch direction {
                    case .up: next = max(0, current - 1)
                    case .down: next = min(tasks.count - 1, current + 1)
                    default: return
                    }
                    selection = tasks[next].id
                    scroll.scrollTo(tasks[next].id, anchor: .center)
                }
            }
        }
    }

    private var searchField: some View {
        let shape = RoundedRectangle(cornerRadius: Sky.Radius.control, style: .continuous)
        return HStack(spacing: Sky.Space.s) {
            Image(systemName: "magnifyingglass").font(Sky.small).foregroundStyle(Sky.ink2).accessibilityHidden(true)
            TextField("Search tasks", text: $query)
                .textFieldStyle(.plain)
                .font(Sky.body)
                .focused($searchFocused)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Sky.ink2)
                }
                .buttonStyle(Pressable())
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, Sky.Space.s)
        .frame(height: 28)
        .background { shape.fill(Sky.composer) }
        .overlay {
            shape.strokeBorder(searchFocused ? Sky.live : Sky.hairline(increasedContrast: contrast == .increased),
                               lineWidth: searchFocused ? Sky.lineWidth : 1 / displayScale)
        }
    }

    private var emptyDetail: some View {
        VStack(spacing: Sky.Space.s) {
            Image(systemName: query.isEmpty ? "clock" : "magnifyingglass")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(Sky.ink2)
                .accessibilityHidden(true)
            Text(query.isEmpty ? "No tasks yet" : "No matching tasks")
                .font(Sky.strong).foregroundStyle(Sky.ink)
            Text(query.isEmpty ? "Your activity will appear here." : "Try a different search.")
                .font(Sky.body).foregroundStyle(Sky.ink2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    fileprivate static func seconds(_ s: Double) -> String { String(format: s < 10 ? "%.1f s" : "%.0f s", s) }

    private func detail(_ task: TaskRecord) -> some View {
        let longest = max(1, task.steps.map(\.totalMs).max() ?? 1)
        return ScrollView {
            VStack(alignment: .leading, spacing: Sky.Space.l) {
                HStack(spacing: Sky.Space.s) {
                    HistoryStatus(state: task.state)
                    Text(task.state.capitalized).font(Sky.strong).foregroundStyle(Sky.ink)
                    Text("·").accessibilityHidden(true)
                    Text("\(Self.day(task.started)) \(task.started.formatted(date: .omitted, time: .shortened))")
                    Text("·").accessibilityHidden(true)
                    Text(task.mode.capitalized).font(Sky.data)
                    Text("·").accessibilityHidden(true)
                    Text("\(task.steps.count) \(task.steps.count == 1 ? "action" : "actions")")
                    if let duration = task.duration {
                        Text("·").accessibilityHidden(true)
                        Text(Self.seconds(duration)).font(Sky.data)
                    }
                }
                .font(Sky.small)
                .foregroundStyle(Sky.ink2)
                .accessibilityElement(children: .combine)

                HStack {
                    Spacer(minLength: 24)
                    VStack(alignment: .leading, spacing: Sky.Space.xs) {
                        Text("You").font(Sky.small).foregroundStyle(Sky.ink2)
                        Text(task.title).font(Sky.body).foregroundStyle(Sky.ink).textSelection(.enabled)
                    }
                    .padding(.horizontal, Sky.Space.m)
                    .padding(.vertical, Sky.Space.s)
                    .background { RoundedRectangle(cornerRadius: Sky.Radius.panel).fill(Sky.composer) }
                }

                if !task.notes.isEmpty {
                    HStack(alignment: .top, spacing: Sky.Space.s) {
                        OverlayMark(size: 24).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: Sky.Space.xs) {
                            Text("OpenSkyDrive").font(Sky.strong).foregroundStyle(Sky.ink)
                            Text(task.notes.joined(separator: "\n")).font(Sky.body).foregroundStyle(Sky.ink)
                                .textSelection(.enabled)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(Sky.Space.m)
                    .overlayPanel()
                }

                if !task.steps.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text("Steps").font(Sky.strong).foregroundStyle(Sky.ink)
                                .accessibilityAddTraits(.isHeader)
                            Text("\(task.steps.count)").font(Sky.data).foregroundStyle(Sky.ink2)
                            Spacer()
                            CopyButton(text: task.steps.map { "\($0.line)\t\(String(format: "%.0f ms", $0.totalMs))" }.joined(separator: "\n"), title: "Copy log")
                                .buttonStyle(SkyButton(pill: true))
                        }
                        .padding(.bottom, Sky.Space.s)
                        ForEach(task.steps) { step in
                            Hairline()
                            StepRow(step: step, longest: longest)
                        }
                    }
                    .padding(Sky.Space.m)
                    .overlayPanel()
                }
            }
            .padding(Sky.Space.l)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(task.id)
    }
}

private struct HistoryTaskRow: View {
    let task: TaskRecord
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button(action: action) {
            HStack(spacing: Sky.Space.s) {
                HistoryStatus(state: task.state)
                VStack(alignment: .leading, spacing: 2) {
                    Text(task.title)
                        .font(selected ? Sky.strong : Sky.body)
                        .foregroundStyle(Sky.ink)
                        .lineLimit(1)
                    Text("\(task.started.formatted(date: .omitted, time: .shortened)) · \(task.state.capitalized)")
                        .font(Sky.small)
                        .foregroundStyle(Sky.ink2)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if let duration = task.duration {
                    Text(HistoryView.seconds(duration)).font(Sky.data).foregroundStyle(Sky.ink2)
                }
            }
            .padding(Sky.Space.s)
            .frame(minHeight: 44)
            .background { shape.fill(selected ? Sky.selected : hovering ? Sky.quiet : .clear) }
            .contentShape(shape)
        }
        .buttonStyle(Pressable())
        .onHover { hovering = $0 }
        .help(task.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct HistoryStatus: View {
    let state: String

    var body: some View {
        Group {
            if state == "active" {
                WorkingOrbView(size: 12)
            } else {
                Image(systemName: symbol).font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(state == "done" ? Sky.running : Sky.ink2)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }

    private var symbol: String {
        switch state {
        case "done": return "checkmark.circle"
        case "queued": return "clock"
        case "stopped": return "stop.circle"
        default: return "circle"
        }
    }
}

private struct StepRow: View {
    static let clocks = ["See", "Send", "Think", "Act", "App", "Check"]
    private static let width: CGFloat = 120
    let step: Step
    let longest: Double

    private var clockText: String { zip(Self.clocks, step.clocks).map { "\($0) \(Int($1)) ms" }.joined(separator: ", ") }

    private var statusLabel: String {
        if !step.ok || step.status == .failed { return "failed" }
        return step.status.rawValue
    }

    private var statusSymbol: String {
        switch statusLabel {
        case "failed": return "xmark"
        case "done": return "checkmark"
        case "waiting": return "clock"
        default: return "circle"
        }
    }

    var body: some View {
        HStack(spacing: Sky.Space.m) {
            Group {
                if step.ok && step.status == .active {
                    WorkingOrbView(size: 12)
                } else {
                    Image(systemName: statusSymbol)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(statusLabel == "failed" ? Sky.delete : statusLabel == "done" ? Sky.running : Sky.ink2)
                }
            }
            .frame(width: 24, height: 24)
            .background { Circle().fill(Sky.quiet) }

            VStack(alignment: .leading, spacing: 2) {
                Text(step.text).font(Sky.body).foregroundStyle(Sky.ink).lineLimit(1)
                Text(step.line).font(Sky.small.monospaced()).foregroundStyle(Sky.ink2).lineLimit(1)
            }
            Spacer(minLength: 0)
            // Show the fraction each clock contributes to the longest step.
            HStack(spacing: 1.5) {
                ForEach(Array(step.clocks.enumerated()), id: \.offset) { i, ms in
                    if ms > 0 {
                        Capsule().fill(i == 2 ? Sky.live : Sky.ink2.opacity(0.45))
                            .frame(width: max(1, ms / longest * Double(Self.width - 14)), height: 2)
                    }
                }
            }
            .frame(width: Self.width, alignment: .leading)
            Text("\(Int(step.totalMs)) ms").font(Sky.data).foregroundStyle(Sky.ink).frame(width: 60, alignment: .trailing)
        }
        .padding(.vertical, Sky.Space.s)
        .help(clockText)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(step.text), \(statusLabel). \(clockText)")
    }
}

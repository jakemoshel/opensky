import SkydriftClient
import SwiftUI

struct LogsPane: View {
    var isSample = false
    @State private var location: ModelCallLog.Location?
    @State private var entries: [ModelCallLog.Entry] = []
    @State private var loaded = false
    @State private var failed = false

    private var visible: [ModelCallLog.Entry] {
        entries.filter { location == nil || $0.location == location }
    }

    private var groups: [TaskTrace] {
        let grouped = Dictionary(grouping: entries, by: \.groupID)
        var seen = Set<String>()
        return visible.compactMap { entry in
            guard seen.insert(entry.groupID).inserted, let calls = grouped[entry.groupID] else { return nil }
            return TaskTrace(id: entry.groupID, calls: Array(calls.reversed()))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.m) {
            HStack {
                SkySegments("Model location", selection: $location,
                            options: [(nil, "All"), (.local, "Local"), (.cloud, "Cloud")])
                Spacer()
                if loaded, !failed {
                    Text("\(visible.count) recent").font(Sky.data).foregroundStyle(Sky.ink2)
                }
            }
            if failed {
                message("Model logs are unavailable", "OpenSkyDiver will retry while this view is open.", "exclamationmark.circle")
            } else if !loaded {
                ProgressView().controlSize(.small).accessibilityLabel("Loading activity")
            } else if visible.isEmpty {
                message("No \(location.map { $0.rawValue + " " } ?? "")activity",
                        "Run a task to see its steps.", "list.bullet.rectangle")
            } else {
                LazyVStack(spacing: 12) {
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 0) {
                            HStack {
                                Text(group.title).font(Sky.strong)
                                Spacer()
                                Text(group.route).font(Sky.small).foregroundStyle(Sky.ink2)
                            }
                            .padding(12).background(Sky.quiet)
                            ForEach(group.calls.filter { location == nil || $0.location == location }) { entry in
                                Hairline()
                                ModelCallRow(entry: entry)
                            }
                        }
                        .skyCard()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            if isSample {
                loaded = true
                return
            }
            while !Task.isCancelled {
                let read = Task.detached(priority: .utility) { try ModelCallLog.recent() }
                let result = await read.result
                guard !Task.isCancelled else { return }
                switch result {
                case .success(let recent):
                    if entries != recent { entries = recent }
                    failed = false
                case .failure:
                    failed = true
                }
                loaded = true
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func message(_ title: String, _ detail: String, _ symbol: String) -> some View {
        Label {
            RowLabel(title: title, note: detail)
        } icon: {
            Image(systemName: symbol).foregroundStyle(Sky.ink2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Sky.Space.l)
        .skyCard()
    }
}

private struct TaskTrace: Identifiable {
    let id: String
    let calls: [ModelCallLog.Entry]

    var title: String {
        guard let number = calls.first?.requestNumber else { return "Other activity" }
        let start = calls.first?.date?.formatted(date: .omitted, time: .standard) ?? ""
        return "Task \(number) · \(start)"
    }

    var route: String {
        guard id != "ungrouped" else { return "" }
        var stages: [String] = []
        for call in calls where stages.last != call.location.title { stages.append(call.location.title) }
        return stages.joined(separator: " → ")
    }
}

private struct ModelCallRow: View {
    let entry: ModelCallLog.Entry

    private var status: (text: String, icon: String, color: Color) {
        switch entry.outcome {
        case "ok": return ("Completed", "checkmark.circle", Sky.running)
        case "cancelled", "canceled": return ("Cancelled", "minus.circle", Sky.ink2)
        case nil: return ("Started", "clock", Sky.live)
        default: return ("Failed", "exclamationmark.circle", Sky.delete)
        }
    }

    private var metrics: [String] {
        [
            entry.firstTokenMilliseconds.map { "\($0.formatted(.number.precision(.fractionLength(0)))) ms first token" },
            entry.images.map { "\($0) frames" },
            entry.inputTokens.map { "\($0.formatted()) in" },
            entry.outputTokens.map { "\($0.formatted()) out" },
            entry.cachedInputTokens.map { "\($0.formatted()) cached" }
        ].compactMap { $0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.xs) {
            HStack(spacing: Sky.Space.s) {
                Image(systemName: status.icon).foregroundStyle(status.color)
                    .frame(width: 16).accessibilityHidden(true)
                Text(entry.modelTitle).font(Sky.strong).foregroundStyle(Sky.ink).lineLimit(1)
                    .truncationMode(.middle).help(entry.modelTitle)
                Spacer(minLength: Sky.Space.xs)
                Label(entry.location.title, systemImage: entry.location == .local ? "desktopcomputer" : "cloud")
                    .font(Sky.small).foregroundStyle(Sky.ink2).fixedSize()
                Text(entry.milliseconds.map { "\($0.formatted(.number.precision(.fractionLength(0)))) ms" } ?? "—")
                    .font(Sky.data).foregroundStyle(Sky.ink).frame(minWidth: 59, alignment: .trailing)
            }
            Text(([status.text, entry.operation.replacingOccurrences(of: "_", with: " ")]
                  + metrics).joined(separator: " · "))
                .font(Sky.small).foregroundStyle(Sky.ink2)
                .fixedSize(horizontal: false, vertical: true)
            if let date = entry.date {
                Text(date.formatted(date: .abbreviated, time: .standard))
                    .font(Sky.small).foregroundStyle(Sky.ink2)
            }
        }
        .padding(.horizontal, Sky.Space.m)
        .padding(.vertical, Sky.Space.s)
        .accessibilityElement(children: .combine)
    }
}

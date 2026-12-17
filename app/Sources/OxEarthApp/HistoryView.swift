import AppKit
import OxEarthClient
import OxEarthCore
import SwiftUI

@MainActor
public final class HistoryViewModel: ObservableObject {
    @Published private(set) var entries: [OrbitHistoryEntry] = []
    @Published var query = ""
    @Published private(set) var expandedIds: Set<String> = []
    @Published private(set) var copiedId: String?
    @Published private(set) var notice = ""
    @Published private(set) var isLoading = false

    private var loadGeneration = 0

    public init() {}

    var filtered: [OrbitHistoryEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return entries }
        return entries.filter { entry in
            [entry.title, entry.goal, entry.summary.prompt, entry.summary.statusText, entry.summary.state, entry.summary.answer ?? ""]
                .contains { $0.localizedCaseInsensitiveContains(needle) }
                || entry.summary.steps.contains { $0.label.localizedCaseInsensitiveContains(needle) }
        }
    }

    /// Reads `~/.oxearth/orbits.json` off the main thread.
    func reload() {
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        Task.detached(priority: .userInitiated) {
            let loaded = OrbitHistoryStore.load()
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                self.entries = loaded
                self.isLoading = false
            }
        }
    }

    func toggle(_ id: String) {
        if expandedIds.contains(id) { expandedIds.remove(id) } else { expandedIds.insert(id) }
    }

    func replayInDryRun(_ entry: OrbitHistoryEntry, brain: BrainBridge) {
        brain.replayOrbitInDryRun(entry.summary)
        notice = "Replaying “\(entry.title.prefix(48))” in dry-run. Nothing will be clicked or typed."
    }

    func copyLog(_ entry: OrbitHistoryEntry) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(Self.log(for: entry), forType: .string)
        copiedId = entry.id
        let id = entry.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            if self?.copiedId == id { self?.copiedId = nil }
        }
    }

    // MARK: Formatting

    static func elapsedText(_ ms: Int) -> String {
        if ms < 1000 { return "\(max(ms, 1)) ms" }
        let seconds = Double(ms) / 1000.0
        if seconds < 60 { return String(format: "%.1f s", seconds) }
        let whole = Int(seconds.rounded())
        return "\(whole / 60)m \(whole % 60)s"
    }

    static func statusLabel(_ state: String) -> String {
        switch state.lowercased() {
        case "done": return "Done"
        case "error", "failed": return "Failed"
        case "interrupted": return "Interrupted"
        case "cancelled", "canceled": return "Stopped"
        case "queued", "thinking", "working", "running", "listening": return "Running"
        case "confirm": return "Waiting for OK"
        case "paused": return "Paused"
        default: return state.isEmpty ? "Unknown" : state.capitalized
        }
    }

    static func stepStatusLabel(_ step: OrbitStepSummary) -> String {
        if step.verified { return "Verified" }
        switch step.status.lowercased() {
        case "verified": return "Verified"
        case "done": return "Done"
        case "failed", "error": return "Failed"
        case "running": return "Running"
        default: return step.status.capitalized
        }
    }

    static func log(for entry: OrbitHistoryEntry) -> String {
        let s = entry.summary
        var lines: [String] = ["OxEarth task log", "Title: \(entry.title)"]
        if entry.goal != entry.title { lines.append("Goal: \(entry.goal)") }
        lines.append("Prompt: \(s.prompt)")
        lines.append("Status: \(statusLabel(s.state)) · Lane: \(s.laneBadge) · Mode: \(s.mode)")
        if let created = entry.createdAt {
            lines.append("When: \(created.formatted(date: .abbreviated, time: .standard))")
        }
        lines.append("Elapsed: \(elapsedText(s.elapsedMs)) · Steps: \(s.steps.count) · Model calls: \(entry.llmCalls)")
        if !s.steps.isEmpty {
            lines.append("Steps:")
            for (index, step) in s.steps.enumerated() {
                var line = "  \(index + 1). [\(stepStatusLabel(step))] \(step.label)"
                if !step.command.isEmpty { line += " (\(step.command))" }
                line += " · \(step.formattedClock)"
                if let value = step.verifiedValue, !value.isEmpty { line += " · checked: \(value)" }
                lines.append(line)
            }
        }
        if let answer = s.answer, !answer.isEmpty {
            lines.append("Answer: \(answer)")
        } else if !s.statusText.isEmpty {
            lines.append("Result: \(s.statusText)")
        }
        return lines.joined(separator: "\n")
    }
}

/// Searchable list of past orbits from `~/.oxearth/orbits.json`.
public struct HistoryView: View {
    @ObservedObject var model: HistoryViewModel
    @ObservedObject var brain: BrainBridge
    @Environment(\.colorScheme) private var colorScheme

    public init(model: HistoryViewModel, brain: BrainBridge) {
        self.model = model
        self.brain = brain
    }

    public var body: some View {
        let p = OxAtlas.palette(for: colorScheme)
        let rows = model.filtered

        VStack(alignment: .leading, spacing: 14) {
            header(p)
            searchField(p)
            if !model.notice.isEmpty {
                Label(model.notice, systemImage: "play.circle.fill")
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.sapphire)
            }
            if rows.isEmpty {
                emptyState(p)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(rows) { entry in
                            row(p, entry)
                        }
                    }
                    .padding(.bottom, 4)
                }
            }
        }
        .padding(22)
        .frame(width: 760, height: 640)
        .background(p.paper)
        .onAppear { model.reload() }
        .onChange(of: brain.orbits) { _, _ in model.reload() }
    }

    // MARK: Pieces

    private func header(_ p: OxAtlas.Palette) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text("History")
                .font(.system(size: 24, weight: .semibold, design: .serif))
                .foregroundColor(p.ink)
            Text("\(model.entries.count) \(model.entries.count == 1 ? "task" : "tasks")")
                .font(OxTheme.Typography.monoSmall)
                .foregroundColor(p.inkTertiary)
            Spacer()
            AtlasButton(palette: p, title: "Reload", icon: "arrow.clockwise", action: { model.reload() })
        }
    }

    private func searchField(_ p: OxAtlas.Palette) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundColor(p.inkTertiary)
            TextField("Search prompts, steps and results", text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundColor(p.ink)
            if !model.query.isEmpty {
                Button(action: { model.query = "" }) {
                    Image(systemName: "xmark.circle.fill").foregroundColor(p.inkTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(p.raised)
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(p.strongHairline, lineWidth: 1))
        )
    }

    private func emptyState(_ p: OxAtlas.Palette) -> some View {
        VStack(spacing: 8) {
            Image(systemName: model.isLoading ? "hourglass" : "clock.arrow.circlepath")
                .font(.system(size: 28))
                .foregroundColor(p.inkTertiary)
            Text(model.isLoading ? "Loading…" : (model.query.isEmpty ? "No past tasks yet" : "Nothing matches “\(model.query)”"))
                .font(.system(size: 14, weight: .semibold, design: .serif))
                .foregroundColor(p.ink)
            if model.query.isEmpty && !model.isLoading {
                Text("Tasks you run appear here, with every step and whether it was checked.")
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.inkSecondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func statusColor(_ p: OxAtlas.Palette, _ state: String) -> (fg: Color, bg: Color) {
        switch state.lowercased() {
        case "done": return (p.emerald, p.emeraldWash)
        case "error", "failed": return (p.coral, p.coralWash)
        case "interrupted", "cancelled", "canceled", "paused", "confirm": return (p.amber, p.amberWash)
        default: return (p.sapphire, p.sapphireWash)
        }
    }

    private func row(_ p: OxAtlas.Palette, _ entry: OrbitHistoryEntry) -> some View {
        let s = entry.summary
        let expanded = model.expandedIds.contains(entry.id)
        let colors = statusColor(p, s.state)

        return VStack(alignment: .leading, spacing: 10) {
            Button(action: { model.toggle(entry.id) }) {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(entry.title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(p.ink)
                            .lineLimit(expanded ? nil : 2)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        if entry.goal != entry.title {
                            Text(entry.goal)
                                .font(OxTheme.Typography.caption)
                                .foregroundColor(p.inkSecondary)
                                .lineLimit(expanded ? nil : 1)
                                .multilineTextAlignment(.leading)
                        }
                        HStack(spacing: 8) {
                            Text(HistoryViewModel.statusLabel(s.state))
                                .font(OxTheme.Typography.micro)
                                .foregroundColor(colors.fg)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2.5)
                                .background(Capsule().fill(colors.bg))
                            Label("\(s.steps.count) \(s.steps.count == 1 ? "step" : "steps")", systemImage: "list.number")
                            Label(HistoryViewModel.elapsedText(s.elapsedMs), systemImage: "timer")
                            if let created = entry.createdAt {
                                Text(created.formatted(date: .abbreviated, time: .shortened))
                            }
                        }
                        .font(OxTheme.Typography.caption)
                        .foregroundColor(p.inkTertiary)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(p.inkTertiary)
                        .padding(.top, 3)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                details(p, entry)
            }

            HStack(spacing: 8) {
                AtlasButton(palette: p, title: "Replay in Dry-run", icon: "play.fill", action: { model.replayInDryRun(entry, brain: brain) })
                AtlasButton(palette: p, title: model.copiedId == entry.id ? "Copied" : "Copy Log", icon: "doc.on.doc", action: { model.copyLog(entry) })
                Spacer()
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(p.raised)
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(p.hairline, lineWidth: 1))
        )
    }

    @ViewBuilder
    private func details(_ p: OxAtlas.Palette, _ entry: OrbitHistoryEntry) -> some View {
        let s = entry.summary
        VStack(alignment: .leading, spacing: 8) {
            if s.steps.isEmpty {
                Text("No steps were recorded.")
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.inkTertiary)
            }
            ForEach(Array(s.steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(index + 1)")
                        .font(OxTheme.Typography.monoSmall)
                        .foregroundColor(p.inkTertiary)
                        .frame(width: 20, alignment: .trailing)
                    Text(step.label)
                        .font(OxTheme.Typography.caption)
                        .foregroundColor(p.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    stepBadge(p, step)
                    Text(step.formattedClock)
                        .font(OxTheme.Typography.clock)
                        .foregroundColor(p.inkTertiary)
                        .frame(minWidth: 40, alignment: .trailing)
                }
            }
            if let answer = s.answer, !answer.isEmpty {
                Text(answer)
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.ink)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(p.emeraldWash))
            } else if !s.statusText.isEmpty {
                Text(s.statusText)
                    .font(OxTheme.Typography.caption)
                    .foregroundColor(p.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(p.sunken))
    }

    private func stepBadge(_ p: OxAtlas.Palette, _ step: OrbitStepSummary) -> some View {
        let label = HistoryViewModel.stepStatusLabel(step)
        let verified = label == "Verified"
        let failed = label == "Failed"
        let fg = verified ? p.emerald : (failed ? p.coral : p.inkSecondary)
        let bg = verified ? p.emeraldWash : (failed ? p.coralWash : p.hairline)
        return HStack(spacing: 3) {
            Image(systemName: verified ? "checkmark.seal.fill" : (failed ? "xmark.circle.fill" : "checkmark.circle"))
                .font(.system(size: 9.5, weight: .semibold))
            Text(label)
        }
        .font(OxTheme.Typography.micro)
        .foregroundColor(fg)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Capsule().fill(bg))
    }
}

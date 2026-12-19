import Accessibility
import FastioRecs
import SwiftUI

struct TasteFeedback: View {
    let model: TasteModel
    let active: Bool

    var body: some View {
        HStack(spacing: 12) {
            if model.issue == .saveFailed {
                Text("Couldn’t save. Your previous setting is unchanged.").foregroundStyle(Theme.warn)
            } else {
                Text(model.status ?? "For You · Pin to prioritise, mute to exclude.")
                    .foregroundStyle(Theme.ink2)
            }
            Spacer(minLength: 0)
            Button { model.undo() } label: {
                Label("Undo", systemImage: "arrow.uturn.backward")
                    .frame(minHeight: 44).padding(.horizontal, 8).contentShape(Rectangle())
            }
            .fixedSize()
            .buttonStyle(.plain)
            .disabled(!model.canUndo || !active)
            .help("Undo the last change to your taste (⌘Z)")
            .keyboardShortcut(active && model.canUndo ? KeyboardShortcut("z", modifiers: .command) : nil)
        }
        .frame(minHeight: 48)
        .background(Theme.canvas)
        .overlay(alignment: .top) { Rectangle().fill(Theme.ink.opacity(0.1)).frame(height: 1) }
        .onChange(of: model.status) { _, value in
            if active, let value { AccessibilityNotification.Announcement(value).post() }
        }
    }
}

struct TasteLists: View {
    let model: TasteModel
    let report: TasteReport
    let width: CGFloat

    var body: some View {
        let layout = width >= 650 ? AnyLayout(HStackLayout(alignment: .top, spacing: width < 950 ? 32 : 64))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 28))
        layout {
            if model.mode == .wrapped, let annual = model.annual {
                languages(annual.languages)
            } else {
                rows("Groups", report.groups)
            }
            rows(model.mode == .wrapped ? "Top people" : "People", model.people)
        }
    }

    private func languages(_ values: [String]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            heading("Top languages", count: values.count, controls: false)
            if values.isEmpty { empty }
            ForEach(Array(values.enumerated()), id: \.offset) { index, value in
                HStack(spacing: 16) {
                    Text(String(format: "%02d", index + 1)).monospacedDigit().foregroundStyle(Theme.ink2)
                    Text(value).jbs(16, .semibold)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 52)
                .overlay(alignment: .top) { divider }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private func rows(_ title: String, _ entries: [TasteEntry]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            heading(title, count: entries.count, controls: !entries.isEmpty)
            if entries.isEmpty { empty }
            ForEach(entries) { entry in
                TasteRow(model: model, entry: entry)
                    .overlay(alignment: .top) { divider }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private var divider: some View { Rectangle().fill(Theme.ink.opacity(0.1)).frame(height: 1) }

    private var empty: some View {
        Text("No matches yet").foregroundStyle(Theme.ink2).padding(.vertical, 12)
    }

    private func heading(_ title: String, count: Int, controls: Bool) -> some View {
        HStack(spacing: 4) {
            HStack(alignment: .top, spacing: 4) {
                Text(title).font(FFont.section).foregroundStyle(Theme.ink)
                Text(count.formatted()).foregroundStyle(Theme.ink2)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if controls {
                Text("Pin").frame(width: 44).accessibilityHidden(true)
                Text("Mute").frame(width: 44).accessibilityHidden(true)
            }
        }
        .font(FFont.caption).foregroundStyle(Theme.ink2)
        .frame(minHeight: 44)
    }
}

private struct TasteRow: View {
    let model: TasteModel
    let entry: TasteEntry
    private var current: TasteControls.Action { model.choices[entry.id] ?? .clear }

    var body: some View {
        HStack(spacing: 4) {
            label
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 8)
                .padding(.vertical, 6)
            control(.pin)
            control(.mute)
        }
        .frame(minHeight: 52)
        .accessibilityElement(children: .contain)
    }

    private var label: some View {
        let inline: Bool
        if case .person = entry.id { inline = true } else { inline = false }
        let detail = entry.detail.isEmpty ? (current == .mute ? "Muted in For You" : "No saved examples") : entry.detail
        let name = Text(entry.name).jbs(14, .semibold).foregroundStyle(current == .mute ? Theme.ink2 : Theme.ink)
        let note = Text(detail).font(FFont.caption).foregroundStyle(Theme.ink2)
        return ViewThatFits(in: .horizontal) {
            if inline { HStack(alignment: .firstTextBaseline, spacing: 12) { name; note }.fixedSize() }
            VStack(alignment: .leading, spacing: 2) { name; note }
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func control(_ action: TasteControls.Action) -> some View {
        TasteControl(action: action, entry: entry, selected: current == action) {
            model.toggle(entry, action)
        }
        .disabled(model.saving)
    }
}

private struct TasteControl: View {
    let action: TasteControls.Action
    let entry: TasteEntry
    let selected: Bool
    let apply: () -> Void
    @State private var hovered = false
    @FocusState private var focused: Bool

    private var verb: String {
        if action == .pin { return selected ? "Unpin" : "Pin" }
        return selected ? "Unmute" : "Mute"
    }

    var body: some View {
        Button(action: apply) {
            Image(systemName: action == .pin ? "pin" : "speaker.slash")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(selected ? Theme.canvas : hovered ? Theme.ink : Theme.ink2)
                .frame(width: 32, height: 32)
                .background(selected ? Theme.ink : hovered ? Theme.fill2 : .clear, in: Circle())
                .fFocusRing(Circle(), isFocused: focused)
                .frame(width: 44, height: 44).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($focused)
        .onHover { hovered = $0 }
        .accessibilityLabel("\(verb) \(entry.name)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help("\(verb) \(entry.name) in For You")
    }
}

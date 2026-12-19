import SwiftUI

struct AddonActivityReview: Identifiable {
    let id = UUID()
    let addon: InstalledAddon
    let profile: UUID
    let kinds: Set<AddonActivityKind>
    let installing: Bool
}

struct AddonActivityReviewSheet: View {
    let review: AddonActivityReview
    let onCancel: () -> Void
    let onSave: (Set<AddonActivityKind>) -> Void
    @State private var kinds: Set<AddonActivityKind>

    init(review: AddonActivityReview, onCancel: @escaping () -> Void, onSave: @escaping (Set<AddonActivityKind>) -> Void) {
        self.review = review; self.onCancel = onCancel; self.onSave = onSave
        _kinds = State(initialValue: review.kinds)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Activity permissions").font(FFont.page).foregroundStyle(Theme.ink)
            Text("\(review.addon.name) · \(review.addon.makeClient()?.manifestURL.host ?? "")")
                .font(FFont.body.weight(.semibold)).foregroundStyle(Theme.ink)
            Text("Choose what this addon may receive from this profile. You can use its catalogs and streams with sharing off.")
                .font(FFont.caption).foregroundStyle(Theme.ink2).fixedSize(horizontal: false, vertical: true)
            ForEach(AddonActivityKind.allCases.filter(review.addon.activityKinds.contains), id: \.self) { kind in
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(kind == .player ? "Playback activity" : "Library activity", isOn: Binding(
                        get: { kinds.contains(kind) },
                        set: { enabled in if enabled { kinds.insert(kind) } else { kinds.remove(kind) } }))
                    Text(kind == .player ? "Title and episode IDs, play, pause, stop, position and runtime."
                                         : "Titles saved or removed and movies or episodes marked watched or unwatched.")
                        .font(FFont.caption).foregroundStyle(Theme.ink2)
                    let resourceTypes = Set((review.addon.manifest?.resources ?? []).filter { $0.name == kind.rawValue }
                        .flatMap { $0.types ?? review.addon.manifest?.types ?? [] })
                    if !resourceTypes.isEmpty {
                        Text("Media types: " + resourceTypes.sorted().joined(separator: ", "))
                            .font(FFont.caption).foregroundStyle(Theme.ink3)
                    }
                }
            }
            HStack {
                Spacer()
                PillButton(title: "Cancel", height: 32, action: onCancel)
                PillButton(title: review.installing ? "Install addon" : "Save permissions", height: 32, isOn: true) { onSave(kinds) }
            }
        }
        .padding(24).frame(width: 450).background(Theme.canvas)
        .onExitCommand(perform: onCancel)
    }
}

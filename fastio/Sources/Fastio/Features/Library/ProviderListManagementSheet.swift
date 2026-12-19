import SwiftUI

struct ProviderListManagementSheet: View {
    let identity: String
    let candidates: [LibraryItem]
    let onChanged: () -> Void
    @StateObject private var manager: ProviderListManager
    @Environment(\.dismiss) private var dismiss
    @State private var showingTracking = false
    @State private var membershipList: RemoteLibraryList?
    @State private var membershipOverrides: [String: Bool] = [:]
    @State private var titleQuery = ""
    @State private var editing = false
    @State private var selectedID: String?
    @State private var name = ""
    @State private var privacy = "private"
    @State private var deleting: RemoteLibraryList?
    @State private var operation: Task<Void, Never>?

    init(identity: String, profileID: UUID?, candidates: [LibraryItem], onChanged: @escaping () -> Void) {
        self.identity = identity; self.candidates = candidates; self.onChanged = onChanged
        _manager = StateObject(wrappedValue: ProviderListManager(isCurrent: {
            let state = TrackingCredentialStore.shared.state(for: .mdblist, profileID: profileID?.uuidString)
            return Settings.shared.activeProfileID == profileID && RemoteLibraryStore.identity(source: .mdblist, profileID: profileID, state: state) == identity
        }))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SectionTitle("Manage MDBList lists.")
            Text("Changes are saved to your MDBList account. Only your static lists can be edited here; dynamic and other providers’ lists remain read-only.").font(FFont.caption).foregroundStyle(Theme.ink2)
            if let list = membershipList {
                Text(list.title).font(FFont.body)
                TextField("Find a saved or loaded title", text: $titleQuery).textFieldStyle(.roundedBorder)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(candidates.filter { titleQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(titleQuery) }, id: \.displayKey) { item in
                            let key = list.id + ":" + item.displayKey
                            let member = membershipOverrides[key] ?? item.listKeys.contains(list.id)
                            HStack {
                                Text(item.name).font(FFont.body)
                                Spacer()
                                Button(member ? "Remove from list" : "Add to list") {
                                    operation = Task {
                                        if await manager.setMembership(listID: list.id, item: item, adding: !member) { membershipOverrides[key] = !member; onChanged() }
                                    }
                                }
                            }
                        }
                    }
                }
                PillButton(title: "Back to lists", height: 32) { membershipList = nil }
            } else if editing {
                TextField("List name", text: $name).textFieldStyle(.roundedBorder)
                Picker("Privacy", selection: $privacy) { Text("Private").tag("private"); Text("Public").tag("public") }
                Text("Public lists can be seen by other people.").font(FFont.caption).foregroundStyle(Theme.ink2)
                HStack {
                    PillButton(title: "Cancel edit", height: 32) { editing = false }
                    PillButton(title: "Save to MDBList", height: 32, isOn: true) {
                        operation = Task {
                            if await manager.submit(id: selectedID, name: name, privacy: privacy) { editing = false; onChanged() }
                        }
                    }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }.disabled(manager.busy)
            } else {
                ScrollView {
                    VStack(spacing: 14) {
                        ForEach(manager.lists) { list in
                            HStack {
                                VStack(alignment: .leading) { Text(list.title).font(FFont.body); Text(list.privacy ?? "").font(FFont.caption).foregroundStyle(Theme.ink2) }
                                Spacer()
                                Button("Titles") { membershipList = list }
                                Button("Edit") { selectedID = list.id; name = list.title; privacy = list.privacy ?? "private"; editing = true }
                                Button("Delete", role: .destructive) { deleting = list }
                            }
                        }
                    }
                }.frame(minHeight: 160)
                PillButton(title: "Create list", icon: "plus", height: 32) { selectedID = nil; name = ""; privacy = "private"; editing = true }
                    .disabled(!manager.loaded || manager.busy)
            }
            if manager.busy { ProgressView() }
            if let error = manager.error { Text(error).font(FFont.caption).foregroundStyle(Theme.ink2) }
            HStack {
                PillButton(title: "Refresh", height: 32) { operation = Task { await manager.refresh() } }.disabled(manager.busy)
                Button("Tracking settings") { showingTracking = true }
                Spacer()
                PillButton(title: "Done", height: 32) { dismiss() }
            }
        }.padding(24).frame(width: 600, height: 480).background(Theme.canvas)
        .disabled(manager.busy)
        .sheet(isPresented: $showingTracking) { TrackingSettingsView(onBack: { showingTracking = false }).frame(width: 680, height: 600) }
        .task { await manager.refresh() }
        .onDisappear { operation?.cancel() }
        .alert("Delete this MDBList list?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Cancel", role: .cancel) { deleting = nil }
            Button("Delete from MDBList", role: .destructive) {
                guard let list = deleting else { return }
                deleting = nil
                operation = Task { if await manager.submit(id: list.id, name: list.title, privacy: list.privacy ?? "private", deleting: true) { onChanged() } }
            }
        } message: { Text("This deletes the list from your MDBList account. Local saved titles are kept.") }
    }
}

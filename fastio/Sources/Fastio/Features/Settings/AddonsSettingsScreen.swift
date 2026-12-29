import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Addons (source features/addons/AddonsScreen.kt)
//
// Source layout: OVERVIEW, ADD ADDON, INSTALLED. Installed cards show the
// manifest logo/name/version, an enable switch, move up/down, refresh,
// configure and delete. Install validates the manifest before storing it.

struct AddonsSettingsScreen: View {
    let onBack: () -> Void
    /// Addons publish through their own store; mutations still go through
    /// `Settings` so the profile document remains authoritative (audit A1).
    @ObservedObject private var addonStore = AddonStore.shared
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var activity = AddonActivityCenter.shared
    @State private var review: AddonActivityReview?

    @State private var prioritizeInstall = false
    @State private var urlDraft = ""
    @State private var installState: InstallState = .idle
    @State private var draggingID: UUID?
    @State private var pendingRemoval: InstalledAddon?
    @State private var dragNamespace = UUID()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var refreshing: Set<UUID> = []
    @State private var refreshMessages: [UUID: String] = [:]
    @State private var installTask: Task<Void, Never>?

    enum InstallState: Equatable {
        case idle
        case checking
        case success(String)
        case failure(String)
    }

    var body: some View {
        SettingsPageChrome(title: "Addons", onBack: onBack) {
            if settings.inheritsPrimaryAddons { inheritedSection }
            if Theme.isNuvio {
                ServiceAddonOverview(addons: settings.addons)
                if !settings.inheritsPrimaryAddons { desktopInstall }
                desktopInstalled
            } else {
                if !settings.inheritsPrimaryAddons && prioritizeInstall { addSection }
                installedSection
                if !settings.inheritsPrimaryAddons && !prioritizeInstall { addSection }
                overviewSection
            }
        }
        .alert("Remove addon?", isPresented: Binding(
            get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
        ), presenting: pendingRemoval) { addon in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) {
                guard !settings.inheritsPrimaryAddons, settings.addons.contains(where: { $0.id == addon.id }) else { return }
                settings.removeAddon(id: addon.id)
            }
        } message: { addon in Text("Remove \(addon.name) and its catalogs from this profile?") }
        .sheet(item: $review) { request in
            AddonActivityReviewSheet(review: request, onCancel: { review = nil }) { kinds in
                guard settings.activeProfileID == request.profile else { review = nil; return }
                let addon: InstalledAddon
                if request.installing {
                    guard !settings.inheritsPrimaryAddons,
                          !settings.addons.contains(where: { $0.makeClient()?.manifestURL == request.addon.makeClient()?.manifestURL }) else {
                        review = nil; installState = .failure("This addon is already installed."); return
                    }
                    addon = settings.addAddon(name: request.addon.name, manifestURL: request.addon.manifestURL, manifest: request.addon.manifest)
                    if !prioritizeInstall { urlDraft = "" }
                    installState = .success(addon.name)
                } else { addon = request.addon }
                if !activity.set(kinds, addon: addon, profile: request.profile) {
                    installState = .failure(activity.storageError ?? "This addon changed. Review its new permissions.")
                }
                review = nil
            }
        }
        .onReceive(AppNavigator.shared.$addonInvitation) { invite in
            guard let invite, invite.profile == settings.activeProfileID else { return }
            AppNavigator.shared.addonInvitation = nil
            review = nil
            guard !settings.inheritsPrimaryAddons else { return }
            installTask?.cancel()
            installState = .idle
            urlDraft = invite.address.absoluteString
            prioritizeInstall = true
        }
        .onDisappear { installTask?.cancel() }
        .onChange(of: settings.activeProfileID) { _, _ in
            pendingRemoval = nil
            dragNamespace = UUID()
            prioritizeInstall = false
            urlDraft = ""
        }
        .task(id: settings.activeProfileID) {
            review = nil
            installTask?.cancel()
            installState = .idle
            if !prioritizeInstall { urlDraft = "" }
            refreshMessages = [:]

            guard !settings.inheritsPrimaryAddons, !SnapshotHarness.isActive else { return }
            await refreshMissingManifests()
        }
    }

    private var inheritedSection: some View {
        SettingsSection(title: "Profile") {
            SettingsGroup {
                Text("Using \(settings.profiles.first?.name ?? "the primary profile")'s addons. Switch to the primary profile to manage them.")
                    .font(FFont.caption)
                    .foregroundStyle(Theme.ink2)
                    .padding(16)
            }
        }
    }

    private var desktopInstall: some View {
        ServiceSection(title: "Add Addon", flush: true, uppercase: false) {
            ServiceInstallForm(placeholder: "Addon URL", actionTitle: "Install Addon", address: $urlDraft,
                               busy: installState == .checking, install: install) {
                installStatus
            }
        }
    }

    private var desktopInstalled: some View {
        ServiceSection(title: "Installed Addons", flush: true, uppercase: false) {
            if settings.addons.isEmpty {
                ServiceCard { ServiceNote(text: "No addons installed.") }
            } else {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(Array(settings.addons.enumerated()), id: \.element.id) { index, addon in
                        ServiceAddonCard(addon: addon, index: index, count: settings.addons.count,
                            namespace: dragNamespace, refreshing: refreshing.contains(addon.id),
                            message: refreshMessages[addon.id], refresh: { Task { await refresh(addon) } },
                            move: moveAddon, remove: { pendingRemoval = addon },
                            toggle: { settings.setAddonEnabled($0, id: addon.id) })
                            .disabled(settings.inheritsPrimaryAddons)
                        if !addon.activityKinds.isEmpty, let profile = settings.activeProfileID {
                            let allowed = activity.allowed(addon, profile: profile)
                            SettingsGroup {
                                SettingsNavigationRow(title: "Activity sharing",
                                    subtitle: allowed.isEmpty ? "Off for this profile" : allowed.map(\.rawValue).sorted().joined(separator: ", ")) {
                                    review = AddonActivityReview(addon: addon, profile: profile, kinds: allowed, installing: false)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func moveAddon(_ id: UUID, _ target: Int) {
        guard !settings.inheritsPrimaryAddons, settings.addons.indices.contains(target),
              let source = settings.addons.firstIndex(where: { $0.id == id }), source != target else { return }
        settings.moveAddon(from: source, to: target > source ? target + 1 : target)
    }

    // MARK: OVERVIEW

    private var overviewSection: some View {
        SettingsSection(title: "Overview") {
            SettingsGroup {
                HStack(spacing: 24) {
                    stat("Installed", "\(settings.addons.count)")
                    stat("Enabled", "\(settings.addons.filter(\.enabled).count)")
                    stat("Streams", "\(settings.addons.filter { $0.serves("stream") }.count)")
                    stat("Catalogs", "\(settings.addons.reduce(0) { $0 + $1.catalogIDs.count })")
                    Spacer()
                }
                .padding(16)
            }
        }
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(FFont.section.weight(.bold))
                .foregroundStyle(Theme.ink)
            Text(label)
                .font(FFont.caption.weight(.semibold))
                .foregroundStyle(Theme.ink3)
        }
    }

    // MARK: ADD

    private var addSection: some View {
        SettingsSection(title: "Add addon") {
            SettingsGroup {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Install from URL")
                        .font(FFont.body.weight(.semibold))
                        .foregroundStyle(Theme.ink)
                    HStack(spacing: 8) {
                        TextField("https://example.com/manifest.json", text: $urlDraft)
                            .textFieldStyle(.plain)
                            .font(FFont.body)
                            .padding(9)
                            .fGlass(Capsule(), style: .flat)
                            .accessibilityLabel("Install from URL")
                        PillButton(title: "Install", height: 32) { install() }
                            .disabled(urlDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                      || installState == .checking)
                    }
                    installStatus
                }
                .padding(16)
            }
        }
    }

    @ViewBuilder private var installStatus: some View {
        switch installState {
        case .idle:
            EmptyView()
        case .checking:
            HStack(spacing: 8) {
                FLoader()
                Text("Checking manifest…")
                    .font(FFont.caption)
                    .foregroundStyle(Theme.ink2)
            }
        case .success(let name):
            Label("Installed \(name)", systemImage: "checkmark.circle.fill")
                .font(FFont.caption)
                .foregroundStyle(Theme.ok)
        case .failure(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(FFont.caption)
                .foregroundStyle(Theme.lamp)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: INSTALLED

    private var installedSection: some View {
        SettingsSection(title: "Addons") {
            SettingsGroup {
                if settings.addons.isEmpty {
                    SettingsInfoRow(
                        text: "No addons installed.",
                        symbol: "puzzlepiece.extension"
                    )
                } else {
                    ForEach(Array(settings.addons.enumerated()), id: \.element.id) { index, addon in
                        addonRow(addon, index: index)
                            .disabled(settings.inheritsPrimaryAddons)
                            .onDrop(of: [.text], delegate: SettingsAddonDropDelegate(
                                targetID: addon.id, draggingID: $draggingID, settings: settings))
                        if !addon.activityKinds.isEmpty, let profile = settings.activeProfileID {
                            let allowed = activity.allowed(addon, profile: profile)
                            SettingsStaticRow(title: "Activity sharing", subtitle: allowed.isEmpty ? "Off for this profile" : allowed.map(\.rawValue).sorted().joined(separator: ", ")) {
                                PillButton(title: "Review permissions", height: 32) {
                                    review = AddonActivityReview(addon: addon, profile: profile, kinds: allowed, installing: false)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func addonRow(_ addon: InstalledAddon, index: Int) -> some View {
        let lastIndex = settings.addons.count - 1
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                logoView(addon)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(addon.manifest?.name ?? addon.name)
                            .font(FFont.body.weight(.semibold))
                            .foregroundStyle(Theme.ink)
                            .lineLimit(1)
                        if let version = addon.manifest?.version {
                            Text("v\(version)")
                                .font(FFont.caption.weight(.semibold))
                                .foregroundStyle(Theme.ink3)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    Capsule().fill(Theme.surface)
                                )
                        }
                    }
                    Text(addon.manifest?.resources.map(\.name).joined(separator: ", ") ?? "Streams and catalogs")
                        .font(FFont.caption)
                        .foregroundStyle(Theme.ink3)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let description = addon.manifest?.description, !description.isEmpty {
                        Text(description)
                            .font(FFont.caption)
                            .foregroundStyle(Theme.ink2)
                            .lineLimit(2)
                    }
                    if addon.manifest == nil {
                        Text(refreshing.contains(addon.id) ? "Loading manifest…" : "Manifest unavailable")
                            .font(FFont.caption)
                            .foregroundStyle(Theme.ink3)
                    }
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(
                    get: { addon.enabled },
                    set: { settings.setAddonEnabled($0, id: addon.id) }
                ))
                .labelsHidden()
                .toggleStyle(SettingsToggleStyle(showsLabel: false))
                .accessibilityLabel("Enable \(addon.name)")
            }

            HStack(spacing: 14) {
                Image(systemName: "line.3.horizontal")
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
                    .onDrag {
                        draggingID = addon.id
                        return NSItemProvider(object: addon.id.uuidString as NSString)
                    } preview: {
                        Text(addon.name).font(FFont.body.weight(.semibold))
                            .padding(16).fGlass(Capsule(), style: .flat)
                    }
                    .help("Drag to reorder addon")
                Droplet(icon: "arrow.up", size: 32, accessibilityTitle: "Move \(addon.name) up") {
                    settings.moveAddon(from: index, to: index - 1)
                }
                .disabled(index == 0)

                Droplet(icon: "arrow.down", size: 32, accessibilityTitle: "Move \(addon.name) down") {
                    settings.moveAddon(from: index, to: index + 2)
                }
                .disabled(index >= lastIndex)

                Droplet(icon: "arrow.clockwise", size: 32, accessibilityTitle: "Refresh \(addon.name)") {
                    Task { await refresh(addon) }
                }
                .disabled(refreshing.contains(addon.id))

                if addon.manifest?.supportsConfiguration == true,
                   let url = addon.makeClient()?.makeURL(path: "configure") {
                    PillButton(title: "Configure", height: 32) { NSWorkspace.shared.open(url) }
                }

                Spacer()

                SettingsDangerButton(title: "Remove") { settings.removeAddon(id: addon.id) }
            }
            .font(FFont.caption.weight(.semibold))
            if let message = refreshMessages[addon.id] {
                Text(message).font(FFont.caption).foregroundStyle(Theme.ink2)
            }
        }
        .padding(16)
        .opacity(addon.enabled ? 1 : 0.55)
        .offset(y: draggingID == addon.id && !reduceMotion ? -4 : 0)
        .fMotion(Motion.snap, value: draggingID)
        .modifier(SettingsRowHighlight(title: addon.name))
    }

    @ViewBuilder
    private func logoView(_ addon: InstalledAddon) -> some View {
        if let logo = addon.manifest?.logo, let url = URL(string: logo) {
            CachedImage(
                url: url,
                contentMode: .fit,
                targetSize: CGSize(width: 34, height: 34),
                placeholder: { fallbackLogo(addon) },
                failure: { fallbackLogo(addon) }
            )
            .frame(width: 34, height: 34)
            .clipShape(Circle())
        } else {
            fallbackLogo(addon)
        }
    }

    private func fallbackLogo(_ addon: InstalledAddon) -> some View {
        Text(String(addon.name.prefix(1)).uppercased())
            .font(FFont.body.weight(.semibold))
            .foregroundStyle(Theme.ink2)
            .frame(width: 34, height: 34)
            .background(Theme.fill2, in: Circle())
    }

    // MARK: Actions

    private func install() {
        let raw = urlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, let client = AddonClient(urlString: raw) else {
            installState = .failure("Enter a valid addon URL.")
            return
        }
        guard !settings.inheritsPrimaryAddons, let profile = settings.activeProfileID else { return }
        let transport = client.manifestURL.absoluteString
        func alreadyInstalled() -> Bool {
            settings.addons.contains { $0.makeClient()?.manifestURL == client.manifestURL }
        }
        guard !alreadyInstalled() else {
            installState = .failure("This addon is already installed.")
            return
        }
        installState = .checking
        installTask = Task { @MainActor in
            defer { if !Task.isCancelled && installState == .checking { installState = .idle } }
            do {
                let manifest = try await client.fetchManifest(forceRefresh: true)
                guard !Task.isCancelled, settings.activeProfileID == profile,
                      !settings.inheritsPrimaryAddons else { return }
                guard !alreadyInstalled() else {
                    installState = .failure("This addon is already installed.")
                    return
                }
                let pending = InstalledAddon(name: manifest.name, manifestURL: transport, manifest: manifest)
                if !pending.activityKinds.isEmpty {
                    review = AddonActivityReview(addon: pending, profile: profile, kinds: [], installing: true)
                    installState = .idle
                    return
                }
                settings.addAddon(name: manifest.name, manifestURL: transport, manifest: manifest)
                if !prioritizeInstall { urlDraft = "" }
                installState = .success(manifest.name)
            } catch {
                guard !Task.isCancelled, settings.activeProfileID == profile else { return }
                installState = .failure(Self.message(for: error))
            }
        }
    }

    private static func message(for error: Error) -> String {
        switch error as? AddonError {
        case .http(let status, _): return "The addon returned HTTP \(status). Check the address and retry."
        case .offline: return "You're offline. Reconnect and retry."
        case .decoding: return "The response was not a valid addon manifest."
        default: return "Could not reach the addon. Check the address and retry."
        }
    }

    @MainActor private func refresh(_ addon: InstalledAddon) async {
        guard let profile = settings.activeProfileID, !settings.inheritsPrimaryAddons,
              let client = addon.makeClient(), refreshing.insert(addon.id).inserted else { return }
        refreshMessages[addon.id] = nil
        defer { refreshing.remove(addon.id) }
        do {
            let manifest = try await client.fetchManifest(forceRefresh: true)
            guard !Task.isCancelled, settings.activeProfileID == profile,
                  !settings.inheritsPrimaryAddons else { return }
            settings.updateAddon(id: addon.id, manifest: manifest, name: manifest.name)
            refreshMessages[addon.id] = "Manifest refreshed."
        } catch {
            guard !Task.isCancelled, settings.activeProfileID == profile else { return }
            refreshMessages[addon.id] = Self.message(for: error)
        }
    }

    private func refreshMissingManifests() async {
        for addon in settings.addons where addon.manifest == nil {
            await refresh(addon)
        }
    }
}

private struct SettingsAddonDropDelegate: DropDelegate {
    let targetID: UUID
    @Binding var draggingID: UUID?
    let settings: Settings

    func dropEntered(info: DropInfo) {
        guard !settings.inheritsPrimaryAddons, let draggingID, draggingID != targetID,
              let source = settings.addons.firstIndex(where: { $0.id == draggingID }),
              let destination = settings.addons.firstIndex(where: { $0.id == targetID }) else { return }
        settings.moveAddon(from: source, to: destination > source ? destination + 1 : destination)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool {
        guard draggingID != nil else { return false }
        draggingID = nil
        return true
    }
}

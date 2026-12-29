import AppKit
import SwiftUI

struct ServiceInstallForm<Status: View>: View {
    let placeholder: String
    let actionTitle: String
    @Binding var address: String
    let busy: Bool
    let install: () -> Void
    @ViewBuilder var status: () -> Status

    private var allowed: Bool {
        !busy && !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ServiceCard(spacing: 18) {
            ServiceTextField(title: placeholder, text: $address)
                .disabled(busy).onSubmit { if allowed { install() } }
            ServicePrimaryButton(title: actionTitle, action: install).disabled(!allowed)
            status()
        }
    }
}

struct ServiceBadge: View {
    let title: String
    var body: some View {
        Text(NuvioText.string(title)).font(NuvioDesktop.font(12, .semibold))
            .tracking(0.4).foregroundStyle(Theme.ink3)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Theme.raised, in: Capsule())
    }
}

struct ServiceAddonOverview: View {
    let addons: [InstalledAddon]
    var body: some View {
        ServiceSection(title: "Overview", flush: true, uppercase: false) {
            ServiceCard {
                HStack(spacing: 0) {
                    metric("Addons", addons.count)
                    rule
                    metric("Active", addons.filter(\.enabled).count)
                    rule
                    metric("Catalogs", addons.reduce(0) { $0 + ($1.manifest?.catalogs.count ?? 0) })
                }
                .frame(minHeight: 64)
            }
        }
    }

    private var rule: some View {
        Rectangle().fill(Theme.ink.opacity(0.09)).frame(width: 1, height: 64).accessibilityHidden(true)
    }

    private func metric(_ title: String, _ count: Int) -> some View {
        VStack(spacing: 2) {
            Text(String(count)).font(NuvioDesktop.font(26, .semibold)).monospacedDigit()
            Text(NuvioText.string(title)).font(NuvioDesktop.font(15)).foregroundStyle(Theme.ink3)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

struct ServiceAddonCard: View {
    let addon: InstalledAddon
    let index: Int
    let count: Int
    let namespace: UUID
    let refreshing: Bool
    let message: String?
    let refresh: () -> Void
    let move: (UUID, Int) -> Void
    let remove: () -> Void
    let toggle: (Bool) -> Void
    @Environment(\.settingsContentWidth) private var width

    var body: some View {
        ServiceCard(spacing: 16) {
            HStack(spacing: 16) {
                logo
                VStack(alignment: .leading, spacing: 4) {
                    Text(addon.manifest?.name ?? addon.name)
                        .font(NuvioDesktop.font(width < 430 ? 19 : 26, .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    if let version = addon.manifest?.version, !version.isEmpty {
                        Text("Version \(version)").foregroundStyle(Theme.ink3)
                    } else if addon.manifest == nil {
                        Text(refreshing ? "Checking manifest…" : "Manifest unavailable").foregroundStyle(Theme.ink3)
                    }
                }
                Spacer(minLength: 0)
                NuvioToggle(enabled: Binding(get: { addon.enabled }, set: toggle))
                    .accessibilityLabel("Enable \(addon.name)")
            }
            HStack(spacing: 12) {
                Spacer(minLength: 0)
                if addon.manifest?.supportsConfiguration == true,
                   let url = addon.makeClient()?.makeURL(path: "configure") {
                    ServiceIconButton(symbol: "gearshape", title: "Configure \(addon.name)") { NSWorkspace.shared.open(url) }
                }
                ServiceMoveHandle(title: addon.name, token: namespace.uuidString + "/" + addon.id.uuidString,
                                  up: index > 0, down: index + 1 < count) { move(addon.id, index + $0) }
                    .disabled(count < 2)
                if refreshing { ProgressView().controlSize(.small).frame(width: 40, height: 40) }
                else { ServiceIconButton(symbol: "arrow.clockwise", title: "Refresh \(addon.name)", action: refresh) }
                ServiceIconButton(symbol: "trash.fill", title: "Remove \(addon.name)", destructive: true, action: remove)
            }
            Rectangle().fill(Theme.ink.opacity(0.09)).frame(height: 1)
            if let manifest = addon.manifest {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { badges(manifest) }.fixedSize()
                    VStack(alignment: .leading, spacing: 8) { badges(manifest) }
                }
                if let description = manifest.description, !description.isEmpty {
                    Text(description).foregroundStyle(Theme.ink3).fixedSize(horizontal: false, vertical: true)
                }
                let summary = Self.summary(manifest)
                if !summary.isEmpty {
                    Text(summary).font(NuvioDesktop.font(14)).foregroundStyle(Theme.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let message { ServiceNote(text: message) }
        }
        .modifier(SettingsRowHighlight(title: addon.name))
        .modifier(ServiceDropTarget(namespace: namespace) { value in
            guard let id = UUID(uuidString: value), id != addon.id else { return false }
            move(id, index)
            return true
        })
    }

    private var logo: some View {
        let size: CGFloat = width < 430 ? 44 : 64
        return Group {
            if !SnapshotHarness.isActive, let raw = addon.manifest?.logo, let url = URL(string: raw),
               ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                CachedImage(url: url, contentMode: .fit, targetSize: CGSize(width: size, height: size),
                            placeholder: { puzzle }, failure: { puzzle })
            } else { puzzle }
        }
        .frame(width: size, height: size)
        .background(Theme.raised).clipShape(RoundedRectangle(cornerRadius: 18))
        .accessibilityHidden(true)
    }

    private var puzzle: some View {
        Image(systemName: "puzzlepiece.extension.fill").font(.system(size: 28))
            .foregroundStyle(Color(hex: "80C6EB"))
    }

    @ViewBuilder private func badges(_ manifest: AddonManifest) -> some View {
        ServiceBadge(title: addon.enabled ? "Active" : "Disabled")
        ServiceBadge(title: "\(manifest.resources.count) " + (manifest.resources.count == 1 ? "resource" : "resources"))
        ServiceBadge(title: "\(manifest.catalogs.count) " + (manifest.catalogs.count == 1 ? "catalog" : "catalogs"))
    }

    static func summary(_ manifest: AddonManifest) -> String {
        let types = manifest.types.map { $0.capitalized }.joined(separator: " / ")
        let resources = manifest.resources.map(\.name).joined(separator: ", ")
        let rules = Set((manifest.idPrefixes ?? []) + manifest.resources.flatMap { $0.idPrefixes ?? [] }).count
        return [types, resources, rules == 0 ? "" : "\(rules) ID " + (rules == 1 ? "rule" : "rules")]
            .filter { !$0.isEmpty }.joined(separator: " • ")
    }
}

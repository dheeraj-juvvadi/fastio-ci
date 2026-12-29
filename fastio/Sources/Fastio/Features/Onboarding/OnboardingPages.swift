import SwiftUI

enum OnboardingPanel: String, Identifiable {
    case account, link, profiles, editor, addons, debrid, stremio, tracking
    case letterboxd = "Letterboxd"
    case moctale = "Moctale"
    var id: String { rawValue }
}

enum OnboardingAction {
    case show(OnboardingPanel)
    case guest, back, advance, skip
}

struct OnboardingAccountPage: View {
    let session: AuthState
    let busy: Bool
    let perform: (OnboardingAction) -> Void
    var returnToSignIn: (() -> Void)? = nil

    var body: some View {
        OnboardingPage(step: .account, back: {}) {
            if session.isLoggedIn {
                OnboardingRow(name: session.isAnonymous ? "Guest" : "Nuvio account",
                              fact: session.isAnonymous ? "On this Mac" : "Signed in",
                              action: "Manage…", primary: true) { perform(.show(.account)) }
                OnboardingActions(advance: { perform(.advance) }, skip: { perform(.skip) })
                    .disabled(busy)
            } else {
                VStack(spacing: 0) {
                    OnboardingRow(name: "Nuvio account", fact: "Profiles and progress",
                                  action: "Sign in…", primary: true) { perform(.show(.account)) }
                        .keyboardShortcut(.defaultAction)
                    OnboardingRow(name: "Link this Mac", fact: "Approve on another device",
                                  action: "Show code") { perform(.show(.link)) }
                    OnboardingRow(name: "Guest", fact: "Everything stays on this Mac",
                                  action: "Continue", plain: true) { perform(.guest) }
                }
                .disabled(busy)
                HStack(spacing: 12) {
                    HStack(spacing: 5) {
                        ProfilePickerKeycap(text: "↵")
                        Text("Sign in")
                    }
                    .accessibilityHidden(true)
                    if let returnToSignIn {
                        Spacer(minLength: 0)
                        Button(action: returnToSignIn) {
                            Label("Back to sign in", systemImage: "arrow.backward")
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut(.cancelAction)
                        .disabled(busy)
                    }
                }
                .foregroundStyle(OnboardingInk.secondary)
            }
        } outcome: { EmptyView() }
    }
}

struct OnboardingProfilePage: View {
    let profile: Profile?
    let count: Int
    let permitted: Bool
    let restoring: Bool
    let restoreFailed: Bool
    @Binding var remember: Bool
    let perform: (OnboardingAction) -> Void

    var body: some View {
        OnboardingPage(step: .profile, back: { perform(.back) }) {
            VStack(spacing: 0) {
                OnboardingRow(name: profile?.name ?? "Choose profile",
                              fact: profile?.isLocked == true ? "PIN protected" : "Name, avatar and PIN",
                              action: permitted ? "Edit…" : "Choose…", primary: true) {
                    perform(.show(permitted ? .editor : .profiles))
                }
                OnboardingRow(name: "Profiles", fact: "\(count) of \(Profile.maxProfiles)",
                              action: "Manage…") { perform(.show(.profiles)) }
                Toggle("Remember last profile", isOn: $remember)
                    .toggleStyle(.switch)
                    .frame(minHeight: 50)
                    .overlay(alignment: .top) { Rectangle().fill(OnboardingInk.line).frame(height: 1) }
                if restoring {
                    HStack(spacing: 8) {
                        FLoader()
                        Text("Restoring profiles…")
                    }
                    .padding(.vertical, 12)
                } else if restoreFailed {
                    OnboardingRow(name: "Profile sync", fact: "Restore unavailable", action: "Account…") {
                        perform(.show(.account))
                    }
                }
            }
            .disabled(restoring)
            OnboardingActions(title: permitted ? "Continue" : "Choose profile",
                              secondary: "Skip setup",
                              canAdvance: !restoring,
                              advance: { perform(.advance) }, skip: { perform(.skip) })
        } outcome: {
            if let profile {
                VStack(spacing: 14) {
                    ProfileAvatarView(profile: portrait(profile), size: 132).accessibilityHidden(true)
                    Text(profile.name).font(.system(size: 20, weight: .semibold))
                        .lineLimit(2).multilineTextAlignment(.center)
                    if profile.isLocked {
                        Label("PIN protected", systemImage: "lock.fill").foregroundStyle(OnboardingInk.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func portrait(_ profile: Profile) -> Profile {
        var safe = profile
        safe.avatarURL = permitted ? profile.avatarURL.flatMap(ProfileAssetURL.validated) : nil
        return safe
    }
}

struct OnboardingSourcePage: View {
    let sources: OnboardingSources
    var diagnostics = IntegrationsDebridFacts()
    let perform: (OnboardingAction) -> Void

    var body: some View {
        OnboardingPage(step: .sources, back: { perform(.back) }) {
            VStack(spacing: 0) {
                OnboardingRow(name: "TorBox", fact: torBoxStatus,
                              action: sources.torBoxConfigured ? "Manage…" : "Connect…", mark: "T", primary: true) {
                    perform(.show(.debrid))
                }
                if let plan = diagnostics.planFact(now: .now) { OnboardingFact(name: "Plan", value: plan) }
                if let usage = diagnostics.usage { OnboardingFact(name: "Downloaded", value: usage) }
                if diagnostics.plan == nil { OnboardingFact(name: "Resolver", value: sources.resolver ?? "Off") }
                OnboardingRow(name: "Addons", fact: sources.installed == 0 ? "None installed" :
                              "\(sources.enabled) of \(sources.installed) enabled",
                              action: sources.installed == 0 ? "Add…" : "Review", plain: true) {
                    perform(.show(.addons))
                }
                OnboardingRow(name: "Stremio", fact: "Library and progress", action: "Import…", plain: true) {
                    perform(.show(.stremio))
                }
            }
            OnboardingActions(advance: { perform(.advance) }, skip: { perform(.skip) })
        } outcome: {
            VStack(alignment: .leading, spacing: 0) {
                Text("First play").font(.system(size: 15, weight: .semibold))
                    .padding(.bottom, 14).accessibilityAddTraits(.isHeader)
                OnboardingFact(name: "Catalogs", value: sources.catalogs == 0 ? "None available" : "\(sources.catalogs)")
                OnboardingFact(name: "Stream addons", value: sources.streamSources == 0 ?
                               "None enabled" : "\(sources.streamSources)")
                OnboardingFact(name: "Cached streams", value: diagnostics.cache ?? (sources.cached ? "Enabled" : "Off"))
                OnboardingFact(name: "Server speed", value: "Measured during playback")
            }
        }
    }

    private var torBoxStatus: String {
        guard sources.torBoxConfigured else { return "Not connected" }
        switch diagnostics.validation {
        case .accepted: return "Connected"
        case .rejected: return "Check key"
        case .unavailable: return "Check unavailable"
        case .unknown: return "Key saved"
        }
    }
}

struct OnboardingTrackingPage: View {
    let trakt: String?
    let diary: String
    let library: [LibraryItem]
    var lastImport: String? = nil
    let perform: (OnboardingAction) -> Void

    var body: some View {
        OnboardingPage(step: .tracking, back: { perform(.back) }) {
            VStack(spacing: 0) {
                OnboardingRow(name: "Trakt", fact: trakt ?? "Watch history and progress",
                              action: trakt == nil ? "Connect…" : "Manage…", mark: "T", primary: true) {
                    perform(.show(.tracking))
                }
                OnboardingRow(name: "Letterboxd", fact: diary.isEmpty ? "Public diary" : diary,
                              action: diary.isEmpty ? "Add…" : "Edit…", mark: "L") { perform(.show(.letterboxd)) }
                OnboardingRow(name: "Moctale", fact: lastImport ?? "Ratings and reviews", action: "Import…", mark: "M") {
                    perform(.show(.moctale))
                }
            }
            OnboardingActions(title: "Start watching", secondary: "Later",
                              advance: { perform(.advance) }, skip: { perform(.skip) })
        } outcome: {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text("Your library").font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Text("\(library.count) saved").font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(OnboardingInk.secondary)
                }
                if library.isEmpty {
                    OnboardingFact(name: "Saved titles", value: "No titles in this profile yet")
                } else {
                    HStack(spacing: 16) {
                        ForEach(library.prefix(4).enumerated(), id: \.offset) { _, item in
                            Color.clear.aspectRatio(2 / 3, contentMode: .fit)
                                .overlay { SettingsPreviewArt.cover(item) }
                                .clipShape(.rect(cornerRadius: 12))
                                .frame(maxWidth: 164)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(item.name)
                        }
                    }
                    OnboardingFact(name: "Tracking", value: trakt ?? "Trakt is not connected")
                }
            }
        }
    }
}

/// Isolated captures share the production presentation without creating any
/// authentication, profile restore, browser or provider session.
struct OnboardingSnapshot: View {
    let step: OnboardingStep

    var body: some View {
        switch step {
        case .account:
            OnboardingAccountPage(session: .unauthenticated, busy: false, perform: { _ in })
        case .profile:
            OnboardingProfilePage(profile: SnapshotHarness.profile, count: [SnapshotHarness.profile].count,
                                  permitted: true, restoring: false, restoreFailed: false, remember: .constant(true)) { _ in }
        case .sources:
            OnboardingSourcePage(sources: OnboardingSources(addons: [SnapshotHarness.addon],
                                                           debrid: DebridSettings())) { _ in }
        case .tracking:
            OnboardingTrackingPage(trakt: nil, diary: "", library: SettingsPreviewArt.defaults) { _ in }
        }
    }
}

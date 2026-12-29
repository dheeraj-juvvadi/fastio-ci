import AppKit
import Combine
import SwiftUI

/// Room entry and live playback status; the app shell owns the session lifetime.
///
/// Outside a room the page is a choice between two things: a code you were given
/// or a room for what you are watching. Inside one it is the room: its title, its
/// code, who is here and what playback is doing.
struct PartyScreen: View {
    // Read directly; `updates` decides when the page re-renders. The app shell
    // keeps visited tabs alive, so observing these six objects outright made the
    // hidden page re-render for every room tick, setting and player change.
    private var store: PartyStore { PartySession.shared.store }
    private var presence: PartyPresenceBook { PartySession.shared.store.presence }
    private var synchronization: PartyPlaybackSync { PartySession.shared.playback }
    private var auth: AuthStore { AuthStore.shared }
    private var settings: Settings { Settings.shared }
    private var player: PlayerBridge { PlayerBridge.shared }
    @StateObject private var updates = PartyScreenUpdates.live()
    @Environment(\.selectAppTab) private var selectAppTab
    @Environment(\.nuvioReturnTab) private var returnTab
    @Environment(\.nuvioDesktopScale) private var desktopScale
    @Environment(\.screenIsActive) private var active
    @State private var code = ""
    @State private var showAccount = false
    @State private var position = ""
    @State private var selectedMedia: PartyMedia?
    @State private var showsSavedControls = false
    @State private var copied = false
    @State private var width: CGFloat = 1100
    @FocusState private var codeFocused: Bool

    /// Captures show the signed-in entry without an account.
    var previewsSignedIn = false
    private var signedIn: Bool { previewsSignedIn || (auth.state.isLoggedIn && !auth.state.isAnonymous) }
    private var currentMedia: PartyMedia? {
        guard let item = player.nowPlaying else { return nil }
        return PartyMedia(type: item.mediaType.rawValue, meta_id: item.itemID,
                          meta_type: item.mediaType.rawValue, season: item.season,
                          episode: item.episode, title: item.title)
    }
    private var trailing: CGFloat { width + 76 < 1280 ? 32 : 48 }

    @Environment(\.mountsBrowseContent) private var mountsBrowseContent

    var body: some View {
        Group {
            if mountsBrowseContent || store.room != nil {
                if Theme.isNuvio { desktopPage }
                else { regularPage }
            }
        }
        .background(Theme.canvas)
        .artContext(false)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .sheet(isPresented: $showAccount) {
            AccountScreen().frame(idealWidth: 620, idealHeight: 580)
        }
        .sheet(item: $selectedMedia) { media in
            if let type = MediaType(rawValue: media.meta_type) {
            StreamListView(item: MediaItem(id: media.meta_id, type: type,
                                          name: media.title),
                           video: media.season.flatMap { season in media.episode.map {
                               Video(id: media.video_id ?? "\(media.meta_id):\(season):\($0)", season: season, episode: $0)
                           } }, onClose: { selectedMedia = nil }, roomRelease: media.source)
            } else { Text("This media type is not supported by Fastio.").padding() }
        }
        .onReceive(AppNavigator.shared.$partyInvitation) { invitation in
            guard let invitation, invitation.profile == settings.activeProfileID else { return }
            code = invitation.code
            AppNavigator.shared.partyInvitation = nil
        }
        .onChange(of: store.room?.id) { _, _ in selectedMedia = nil; position = "" }
        .onChange(of: auth.state) { _, _ in clearDrafts() }
        .onChange(of: settings.activeProfileID) { _, _ in clearDrafts() }
    }

    private func clearDrafts() {
        code = ""
        position = ""
        selectedMedia = nil
        showAccount = false
        copied = false
    }

    private var regularPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 36) {
                if let room = store.room, signedIn {
                    if store.isCompanion { companionView(room) } else { roomView(room) }
                } else {
                    header
                    if signedIn { entryView } else { signInView }
                }
                status
            }
            .padding(.leading, HeroMetrics.leading)
            .padding(.trailing, trailing)
            .padding(.top, 44)
            .padding(.bottom, 64)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var desktopPage: some View {
        GeometryReader { proxy in
            let dp = desktopScale ?? NuvioDesktop.scale(width: proxy.size.width, height: proxy.size.height)
            VStack(spacing: 0) {
                NuvioFormHeader(title: "Watch party", dp: dp, back: goBack)
                ScrollView {
                    if let room = store.room, signedIn {
                        VStack(alignment: .leading, spacing: 24 * dp) {
                            if store.isCompanion { companionView(room) } else { roomView(room) }
                            status
                        }
                        .padding(.horizontal, 32 * dp).padding(.vertical, 24 * dp)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        VStack(spacing: 20 * dp) {
                            if let profile = settings.activeProfile {
                                HStack(spacing: 8 * dp) {
                                    NuvioProfileAvatar(profile: profile, size: 52 * dp)
                                    ForEach(0..<2, id: \.self) { _ in
                                        Circle().strokeBorder(Theme.ink3, style: StrokeStyle(dash: [4, 4]))
                                            .frame(width: 52 * dp, height: 52 * dp)
                                            .accessibilityHidden(true)
                                    }
                                }
                            }
                            if signedIn { entryView } else { signInView }
                            status
                        }
                        .frame(maxWidth: 520 * dp)
                        .padding(.horizontal, 16 * dp).padding(.vertical, 24 * dp)
                        .frame(maxWidth: .infinity)
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .nuvioImmersivePage()
        .onExitCommand(perform: goBack)
    }

    private func goBack() {
        guard active, !showAccount, selectedMedia == nil else { return }
        selectAppTab?(returnTab == .party ? .settings : returnTab)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Watch Party").jbs(34, .bold).tracking(-0.8).foregroundStyle(Theme.ink)
                .accessibilityAddTraits(.isHeader)
            Text("Watch the same title together. Each person chooses a source, and the host decides who can control playback.")
                .jbs(15).lineSpacing(4).foregroundStyle(Theme.ink2)
                .frame(maxWidth: 560, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var status: some View {
        if store.busy { FLoader(label: "Contacting the room") }
        if let message = store.message {
            Label(message, systemImage: "exclamationmark.circle")
                .jbs(14).foregroundStyle(Theme.warn).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var signInView: some View {
        panel {
            VStack(alignment: .leading, spacing: 14) {
                Text("Sign in to share a room").jbs(20, .semibold).foregroundStyle(Theme.ink)
                Text("Rooms use your Nuvio account, so friends can find the code you send them.")
                    .jbs(14).foregroundStyle(Theme.ink2).fixedSize(horizontal: false, vertical: true)
                PillButton(title: "Open account settings", icon: "person.crop.circle", height: 40) {
                    showAccount = true
                }
            }
        }
        .frame(maxWidth: 520)
    }

    // MARK: Entry

    @ViewBuilder private var entryView: some View {
        AnyLayout(Theme.isNuvio || width < 860 ? AnyLayout(VStackLayout(alignment: .leading, spacing: 20))
                  : AnyLayout(HStackLayout(alignment: .top, spacing: 20))) {
            joinPanel
            createPanel
        }
        .frame(maxWidth: 980, alignment: .leading)
        if store.canLinkCompanion {
            PillButton(title: "Link as companion", icon: "bubble.left.and.bubble.right", height: 36) {
                Task { await store.linkCompanion() }
            }
            .disabled(store.busy)
            .help("Chat in the room this account profile is watching on another device.")
        }
    }

    private var joinPanel: some View {
        panel {
            VStack(alignment: .leading, spacing: 18) {
                Text("Join a room").jbs(20, .semibold).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
                codeField
                if let preview = store.preview {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(preview.media?.title ?? "Watch Party").jbs(15, .semibold).foregroundStyle(Theme.ink)
                        Text([preview.host.map { "Hosted by \($0.display_name)" },
                              "\(preview.members ?? 0) of \(preview.max_members ?? 0) here"].compactMap { $0 }.joined(separator: ", "))
                            .jbs(13).monospacedDigit().foregroundStyle(Theme.ink2)
                    }
                    .transition(.opacity)
                }
                HStack(spacing: 10) {
                    PillButton(title: "Join room", icon: "person.2", height: 40, isOn: PartyCode.valid(code)) {
                        Task { await store.join(code: code) }
                    }
                    PillButton(title: "Preview", height: 40) { Task { await store.inspect(code: code) } }
                }
                .disabled(store.busy || !PartyCode.valid(code))
            }
        }
    }

    /// Six places for six characters; the real field sits on top, invisible.
    private var codeField: some View {
        let letters = Array(PartyCode.normalize(code).prefix(6))
        return HStack(spacing: 8) {
            ForEach(0..<6, id: \.self) { index in
                let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                Text(index < letters.count ? String(letters[index]) : " ")
                    .font(.system(size: 24, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.ink)
                    .frame(maxWidth: 52).frame(height: 60)
                    .frame(maxWidth: .infinity)
                    .background(Theme.ink.opacity(0.07), in: shape)
                    .overlay {
                        shape.strokeBorder(Theme.ink.opacity(codeFocused && index == min(letters.count, 5) ? 0.9 : 0.1),
                                           lineWidth: codeFocused && index == min(letters.count, 5) ? 2 : 1)
                    }
            }
        }
        .accessibilityHidden(true)
        .overlay {
            TextField("Room code or invitation link", text: Binding(
                get: { code }, set: { code = PartyCode.pastedInvitation($0) ?? $0 }
            ))
                .textFieldStyle(.plain)
                .foregroundStyle(.clear)
                .tint(.clear)
                .focused($codeFocused)
                .opacity(0.02)
                .accessibilityLabel("Six-character room code or invitation link")
                .onChange(of: code) { _, _ in store.clearPreview() }
                .onSubmit { if PartyCode.valid(code) { Task { await store.inspect(code: code) } } }
        }
        .contentShape(Rectangle())
        .onTapGesture { codeFocused = true }
    }

    private var createPanel: some View {
        panel {
            VStack(alignment: .leading, spacing: 18) {
                Text("Start a room").jbs(20, .semibold).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
                if let media = currentMedia {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(media.title).jbs(15, .semibold).foregroundStyle(Theme.ink).lineLimit(2)
                        Text("Playing now").jbs(13).foregroundStyle(Theme.ink2)
                    }
                    PillButton(title: "Create room", icon: "plus", height: 40, isOn: true) {
                        Task { await store.create(media: media) }
                    }
                    .disabled(store.busy)
                } else {
                    Text("Play something first. The room is made for the title you're watching.")
                        .jbs(14).lineSpacing(3).foregroundStyle(Theme.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    PillButton(title: "Find something to watch", icon: "house", height: 40) { selectAppTab?(.home) }
                }
            }
        }
    }

    // MARK: Room

    private func companionView(_ room: PartyRoom) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            ScreenChrome(title: room.media.title, subtitle: "Companion · Playback on your other device")
            HStack {
                PillButton(title: "Reconnect", icon: "arrow.clockwise", height: 32) { Task { await store.reconnect() } }
                PillButton(title: "Disconnect companion", height: 32) { Task { await store.leave() } }
            }
            PartyChatPanel(chat: store.chat, connected: store.connected, liveConnected: store.liveConnected)
        }
    }

    private func roomView(_ room: PartyRoom) -> some View {
        VStack(alignment: .leading, spacing: 32) {
            AnyLayout(width < 860 ? AnyLayout(VStackLayout(alignment: .leading, spacing: 24))
                      : AnyLayout(HStackLayout(alignment: .bottom, spacing: 32))) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(room.media.title).jbs(40, .bold).tracking(-1).foregroundStyle(Theme.ink)
                        .lineLimit(2).minimumScaleFactor(0.6)
                        .accessibilityAddTraits(.isHeader)
                    HStack(spacing: 8) {
                        Circle().fill(store.liveConnected ? Theme.ok : Theme.warn).frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                        Text(synchronization.status).jbs(14).foregroundStyle(Theme.ink2)
                    }
                    if let message = store.liveMessage { Text(message).jbs(13).foregroundStyle(Theme.ink2) }
                }
                Spacer(minLength: 0)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(room.code, forType: .string)
                    copied = true
                } label: {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(room.code).font(.system(size: 40, weight: .bold, design: .monospaced)).tracking(4)
                            .foregroundStyle(Theme.ink)
                        Text(copied ? "Copied" : "Copy room code").jbs(13).foregroundStyle(Theme.ink2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Room code \(room.code). Copy")
            }

            HStack(spacing: 10) {
                PillButton(title: "Choose my source", icon: "play.fill", height: 40, isOn: true) { selectedMedia = room.media }
                if PartyCode.valid(room.code), let invite = URL(string: "fastio://party/" + PartyCode.normalize(room.code)) {
                    ShareLink(item: invite) { Label("Invite", systemImage: "square.and.arrow.up") }
                        .help("Share the invitation to this room")
                }
                PillButton(title: "Reconnect", icon: "arrow.clockwise", height: 40) { Task { await store.reconnect() } }
                    .disabled(store.busy)
                if store.isHost {
                    SettingsDangerButton(title: "End room", confirmationTitle: "End for everyone?") { Task { await store.endRoom() } }
                        .disabled(store.busy || !store.connected)
                }
                SettingsDangerButton(title: "Leave room", confirmationTitle: "Click again to leave") { Task { await store.leave() } }
                    .disabled(store.busy)
            }

            if store.isHost, currentMedia?.key == room.media.key, let release = player.nowPlaying?.partyRelease {
                Toggle("Share release match", isOn: Binding(get: { room.media.source != nil }, set: { enabled in
                    Task { await store.shareRelease(enabled ? release : nil) }
                }))
                .toggleStyle(.switch).disabled(store.busy || !store.connected)
                Text("Shares only a release fingerprint or exact file size so guests can find their own matching source.")
                    .font(FFont.caption).foregroundStyle(Theme.ink2)
            } else if store.isHost, room.media.source != nil {
                PillButton(title: "Stop sharing release match", height: 32) { Task { await store.shareRelease(nil) } }
            } else if room.media.source != nil {
                Text("The host shared a release match. Choose your source to look for the same cut.")
                    .font(FFont.caption).foregroundStyle(Theme.ink2)
            }
            VStack(alignment: .leading, spacing: 14) {
                RowHeader(title: "In the room", note: "\(store.members.count)")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200, maximum: 280), spacing: 14)], alignment: .leading, spacing: 14) {
                    ForEach(store.members) { member in memberRow(member, room: room) }
                }
            }

            PartyChatPanel(chat: store.chat, connected: store.connected, liveConnected: store.liveConnected)
                .id(room.id)

            VStack(alignment: .leading, spacing: 14) {
                RowHeader(title: "Playback", note: store.liveConnected ? "Shared live" : "Saved in the room")
                Text(playbackLine(room)).jbs(15).monospacedDigit().foregroundStyle(Theme.ink)
                Text("Use the same cut of the title; different edits may not line up.").jbs(13).foregroundStyle(Theme.ink2)
                if store.isHost {
                    Toggle("Only the host controls the room", isOn: Binding(get: { room.host_only == true }, set: { value in
                        Task { await store.setHostOnly(value) }
                    }))
                    .toggleStyle(.switch).tint(Theme.lamp).jbs(14)
                    .disabled(store.busy || !store.connected)
                }
                if !store.liveConnected || (!store.isHost && store.canControl) { savedControls(room) }
            }
        }
        .onChange(of: room.code) { _, _ in copied = false }
    }

    private func memberRow(_ member: PartyMember, room: PartyRoom) -> some View {
        HStack(spacing: 12) {
            Text(String(member.display_name.prefix(1)).uppercased())
                .jbs(16, .semibold).foregroundStyle(Theme.ink)
                .frame(width: 44, height: 44)
                .background(Theme.ink.opacity(0.12), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(member.display_name).jbs(15, .semibold).foregroundStyle(Theme.ink).lineLimit(1)
                let state = presence.entries[member.id]
                let readiness = state?.status == .behind && (state?.behind_ms ?? 0) > 0
                    ? "\((state?.behind_ms ?? 0) / 1_000)s behind" : state?.status.label
                let roles = [member.id == room.host_member_id ? "Host" : nil, member.id == store.memberID ? "You" : nil, readiness].compactMap { $0 }
                if !roles.isEmpty { Text(roles.joined(separator: ", ")).jbs(13).foregroundStyle(Theme.ink2) }
            }
        }
        .contextMenu {
            if store.isHost, member.id != store.memberID {
                Button("Remove from room", role: .destructive) {
                    Task { await store.removeMember(member.id) }
                }.disabled(store.busy || !store.connected)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func playbackLine(_ room: PartyRoom) -> String {
        guard let playback = room.playback else { return "Nothing shared yet" }
        let seconds = Int(playback.position(at: store.now) / 1000)
        let clock = seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
        let rate = playback.rate == 1 ? "" : String(format: ", %.2f×", playback.rate)
        return "\(playback.paused ? "Paused" : "Playing") at \(clock)\(rate)"
    }

    /// Only useful without a live connection, so it stays folded away.
    private func savedControls(_ room: PartyRoom) -> some View {
        DisclosureGroup(store.liveConnected ? "Control shared playback" : "Edit the saved room state", isExpanded: $showsSavedControls) {
            VStack(alignment: .leading, spacing: 14) {
                Text(store.liveConnected ? "These controls change playback for everyone." : "These change what the room remembers. They don't move this Mac's player.").jbs(13).foregroundStyle(Theme.ink2)
                HStack(spacing: 10) {
                    PillButton(title: store.liveConnected ? "Pause room" : "Save as paused", height: 36) { publish(paused: true, room: room) }
                    PillButton(title: store.liveConnected ? "Play room" : "Save as playing", height: 36) { publish(paused: false, room: room) }
                }
                .disabled(store.busy || !store.canControl)
                HStack(spacing: 10) {
                    TextField("Position in seconds", text: $position).textFieldStyle(.roundedBorder).frame(width: 200)
                    PillButton(title: store.liveConnected ? "Seek room" : "Save position", height: 36) {
                        guard let seconds = Int64(position), seconds >= 0, seconds <= Int64.max / 1000 else { return }
                        Task { await store.publish(paused: room.playback?.paused ?? true, position: seconds * 1000, rate: room.playback?.rate ?? 1) }
                    }
                    .disabled(store.busy || !store.canControl || Int64(position).map { $0 >= 0 && $0 <= Int64.max / 1000 } != true)
                }
            }
            .padding(.top, 12)
        }
        .jbs(14).foregroundStyle(Theme.ink)
    }

    private func panel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(24)
            .frame(maxWidth: .infinity, minHeight: 220, alignment: .topLeading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func publish(paused: Bool, room: PartyRoom) {
        Task { await store.publish(paused: paused, position: room.playback?.position(at: store.now) ?? 0, rate: room.playback?.rate ?? 1) }
    }
}

extension PartyMedia: Identifiable { var id: String { key } }

/// Decides when the Watch Party page re-renders. Room, presence and playback
/// status changes re-render it while the page is shown; while another tab is
/// shown they are held as one pending refresh, delivered when the page returns.
/// Account, profile and room identity changes always re-render it, so the code
/// and source fields are cleared as soon as they belong to another context.
@MainActor
final class PartyScreenUpdates: ObservableObject {
    private(set) var isShown: Bool?
    private(set) var hasPendingRefresh = false
    private var subscriptions: Set<AnyCancellable> = []

    init(shown: AnyPublisher<Bool, Never>, deferrable: [AnyPublisher<Void, Never>],
         immediate: [AnyPublisher<Void, Never>], onShow: @escaping @MainActor () -> Void = {}) {
        shown.removeDuplicates().sink { [weak self] value in self?.setShown(value, onShow: onShow) }
            .store(in: &subscriptions)
        Publishers.MergeMany(deferrable).sink { [weak self] in self?.sourceChanged() }.store(in: &subscriptions)
        Publishers.MergeMany(immediate).sink { [weak self] in self?.refresh() }.store(in: &subscriptions)
    }

    private func setShown(_ value: Bool, onShow: @MainActor () -> Void) {
        let wasShown = isShown
        isShown = value
        guard value, wasShown != true else { return }
        onShow()
        if hasPendingRefresh { refresh() }
    }

    private func sourceChanged() {
        if isShown == false { hasPendingRefresh = true } else { refresh() }
    }

    private func refresh() {
        hasPendingRefresh = false
        objectWillChange.send()
    }

    /// Without the app shell (captures) there is no tab, so the page counts as shown.
    static func live() -> PartyScreenUpdates {
        let session = PartySession.shared, store = session.store
        func void<P: Publisher>(_ publisher: P) -> AnyPublisher<Void, Never> where P.Failure == Never {
            publisher.map { _ in () }.eraseToAnyPublisher()
        }
        return PartyScreenUpdates(
            shown: AppNavigator.shared.$tab.map { $0 == nil || $0 == .party }.eraseToAnyPublisher(),
            deferrable: [void(store.objectWillChange), void(store.presence.objectWillChange),
                         void(session.playback.objectWillChange),
                         void(PlayerBridge.shared.$nowPlaying.removeDuplicates().dropFirst())],
            immediate: [void(store.$room.map { $0?.id }.removeDuplicates().dropFirst()),
                        void(AuthStore.shared.$state.removeDuplicates().dropFirst()),
                        void(Settings.shared.$activeProfileID.removeDuplicates().dropFirst())],
            onShow: { session.refreshScope() })
    }
}

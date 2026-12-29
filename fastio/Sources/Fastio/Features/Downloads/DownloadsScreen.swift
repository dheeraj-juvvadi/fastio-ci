import SwiftUI

struct DownloadsScreen: View {
    var onBack: (() -> Void)? = nil
    @ObservedObject private var manager = DownloadManager.shared
    @Environment(\.settingsInlinePage) private var inlinePage
    @Environment(\.settingsEmbeddedPage) private var embeddedPage
    @Environment(\.settingsContentWidth) private var settingsWidth
    @Environment(\.settingsRowTarget) private var rowTarget
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var storageBytes: Int64 = 0
    @State private var sampledBytes: Int64 = 0
    @State private var details: MediaItem?
    @State private var confirmationID: UUID?
    @FocusState private var focusedID: UUID?

    @Environment(\.mountsBrowseContent) private var mountsBrowseContent
    @State private var scrollMemory = BrowseScrollMemory()
    @State private var mount = BrowseMount.primary

    var body: some View {
        let request = mountsBrowseContent ? manager.storageRequest : nil
        Group {
            if embeddedPage {
                content(width: settingsWidth)
            } else if mountsBrowseContent {
                GeometryReader { geometry in
                    let rightPadding: CGFloat = geometry.size.width + 76 < 1280 ? 32 : 48
                    let width = inlinePage ? geometry.size.width : geometry.size.width - 24 - rightPadding
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 28) {
                                header
                                if mount != .primary || rowTarget != nil {
                                    AnyView(content(width: width))
                                }
                            }
                            .frame(maxWidth: 1100, alignment: .leading)
                            .padding(.leading, inlinePage ? 0 : 24)
                            .padding(.trailing, inlinePage ? 0 : rightPadding)
                            .padding(.top, inlinePage ? 0 : 56)
                            .padding(.bottom, 40)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .restoreBrowseScroll(scrollMemory)
                        .task { await BrowseMount.finish($mount) }
                        .scrollIndicators(.hidden)
                        .task(id: rowTarget) {
                            guard let rowTarget else { return }
                            await Task.yield()
                            withAnimation(Motion.animation(Motion.snap, reduceMotion: reduceMotion)) {
                                proxy.scrollTo(targetID(rowTarget), anchor: .center)
                            }
                        }
                    }
                }
            }
        }
        .background(Theme.canvas)
        .foregroundStyle(Theme.ink)
        .font(FFont.body)
        .artContext(false)
        .task(id: request) {
            guard let request, let measured = await request.measure(),
                  !Task.isCancelled, request == manager.storageRequest else { return }
            if storageBytes != measured { storageBytes = measured }
            let received = receivedTotal
            if sampledBytes != received { sampledBytes = received }
        }
        .sheet(item: $details) { item in
            AnyView(DetailSheetPage { NavigationStack { DetailScreen(item: item) } }
                .environment(\.settingsInlinePage, false)
                .environment(\.settingsEmbeddedPage, false)
                .environment(\.settingsRowTarget, nil))
        }
        .alert("Could not play download", isPresented: Binding(
            get: { manager.playbackError != nil },
            set: { if !$0 { manager.dismissPlaybackError() } }
        )) {
            Button("OK") { manager.dismissPlaybackError() }
        } message: {
            Text(manager.playbackError ?? "")
        }
        .onChange(of: manager.profileID) { _, _ in
            scrollMemory.reset()
            if storageBytes != 0 { storageBytes = 0 }
            if sampledBytes != 0 { sampledBytes = 0 }
            details = nil
            confirmationID = nil
        }
        .onExitCommand {
            if confirmationID != nil { confirmationID = nil }
            else { onBack?() }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            if let onBack, !embeddedPage {
                Droplet(icon: "chevron.left", size: 32, accessibilityTitle: "Back", action: onBack)
            }
            if embeddedPage {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 12) {
                        compactTitle
                        Spacer(minLength: 8)
                        folderButton
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        compactTitle
                        folderButton
                    }
                }
            } else {
                ScreenChrome(title: "Downloads", subtitle: summary) {
                    folderButton.help(manager.rootURL.path)
                }
            }
        }
        .modifier(DownloadTargetHighlight(matches: ["Downloads", "Open Folder", "Open in Finder"].contains(rowTarget ?? "")))
        .id("Downloads")
    }

    @ViewBuilder
    private func content(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 28) {
            if embeddedPage {
                header
            }
            if !manager.items.isEmpty && !embeddedPage {
                DiskMeter(folder: manager.rootURL, used: currentStorageBytes, path: manager.rootURL.path)
                    .modifier(DownloadTargetHighlight(matches: rowTarget == "Storage"))
                    .id(storageID)
            }
            if manager.items.isEmpty {
                VStack(spacing: 8) {
                    GhostPile(kind: .files).padding(.bottom, 8)
                    SectionTitle("No downloads.")
                    Text("Choose Download from a source's menu to watch offline. Files stay on this Mac until you delete them, and paused downloads resume from the last byte.")
                        .font(FFont.body).foregroundStyle(Theme.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: 460)
                .frame(maxWidth: .infinity)
                .padding(.top, embeddedPage ? 24 : 120).padding(.bottom, 24)
            } else {
                section("In progress.", items: inProgress, width: width)
                section("On this Mac.", items: completed, width: width)
            }
            if embeddedPage || rowTarget != nil || mount == .complete {
                if let profile = manager.profileID {
                    EpisodeAutomationControls(profile: profile, activeID: manager.activeID, downloadCount: manager.items.count)
                        .id(profile)
                }
                if manager.items.isEmpty || embeddedPage { storage }
            }
        }
        .frame(maxWidth: 1100, alignment: .leading)
        .animation(Motion.animation(.easeOut(duration: 0.2), reduceMotion: reduceMotion), value: structure)
    }

    private var inProgress: [DownloadItem] {
        manager.items.filter { $0.state != .completed }.sorted {
            let left = $0.state == .queued && $0.episodeUpgradeOf != nil
            let right = $1.state == .queued && $1.episodeUpgradeOf != nil
            return left == right ? $0.createdAt > $1.createdAt : !left
        }
    }

    private var completed: [DownloadItem] {
        manager.items.filter { $0.state == .completed }.sorted { $0.updatedAt > $1.updatedAt }
    }

    private var structure: [String] {
        manager.items.map { "\($0.id):\($0.state.rawValue)" }
    }

    private var summary: String {
        let count = manager.items.filter { $0.state == .downloading || $0.state == .queued }.count
        return "\(count) in progress · \(DownloadFormat.bytes(currentStorageBytes)) on this Mac"
    }

    private var receivedTotal: Int64 { manager.items.reduce(0) { $0 + $1.bytesReceived } }
    private var currentStorageBytes: Int64 { max(0, storageBytes + receivedTotal - sampledBytes) }
}

private extension DownloadsScreen {
    @ViewBuilder
    func section(_ title: String, items: [DownloadItem], width: CGFloat) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    SectionTitle(title)
                    Text("\(items.count)").font(FFont.body).foregroundStyle(Theme.ink2).monospacedDigit()
                }
                LazyVStack(spacing: 12) {
                    ForEach(items) { item in
                        DownloadRow(
                            item: item, manager: manager,
                            compact: width < 1024 || inlinePage || embeddedPage,
                            narrow: width < 640, isFocused: focusedID == item.id,
                            confirmationID: $confirmationID,
                            showDetails: { showDetails(item) }
                        )
                        .focused($focusedID, equals: item.id)
                        .onMoveCommand { direction in moveFocus(from: item.id, direction: direction) }
                        .modifier(DownloadTargetHighlight(matches: rowTarget == item.title || rowTarget == item.id.uuidString))
                        .id(rowTarget == item.title ? item.title : item.id.uuidString)
                        .transition(Motion.transition(reduceMotion: reduceMotion))
                    }
                }
            }
            .modifier(DownloadTargetHighlight(matches: rowTarget == title || rowTarget == String(title.dropLast()) || title == "In progress." && rowTarget == "Queue"))
            .id(sectionID(title))
        }
    }

    var storage: some View {
        VStack(alignment: .leading, spacing: 6) {
            storagePath
            Text("\(DownloadFormat.bytes(currentStorageBytes)) on disk · one download at a time")
                .font(FFont.caption).foregroundStyle(Theme.ink3)
        }
        .padding(.top, 8)
        .modifier(DownloadTargetHighlight(matches: rowTarget == "Storage"))
        .id(storageID)
    }

    var compactTitle: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle("Downloads.")
            Text(summary).font(FFont.caption).foregroundStyle(Theme.ink2)
        }
    }

    var storageID: String {
        guard let rowTarget, ["Storage", "Open Folder", "Open in Finder"].contains(rowTarget) else { return "Storage" }
        return rowTarget
    }

    func sectionID(_ title: String) -> String {
        if title == "In progress.", rowTarget == "Queue" { return "Queue" }
        return rowTarget == title ? title : String(title.dropLast())
    }

    var storagePath: some View {
        Label(manager.rootURL.path, systemImage: "folder")
            .font(FFont.caption).foregroundStyle(Theme.ink2)
            .lineLimit(1).truncationMode(.middle)
            .help(manager.rootURL.path)
    }

    var folderButton: some View {
        PillButton(title: "Open in Finder", icon: "folder", height: 32) { manager.revealFolder() }
    }

    func targetID(_ target: String) -> String {
        if let item = manager.items.first(where: { $0.title == target || $0.id.uuidString == target }) {
            return rowTarget == item.title ? item.title : item.id.uuidString
        }
        switch target {
        case "Storage": return storageID
        case "Open Folder", "Open in Finder": return "Downloads"
        case "Queue", "In progress", "In progress.": return inProgress.isEmpty ? "Downloads" : sectionID("In progress.")
        case "On this Mac", "On this Mac.": return completed.isEmpty ? "Downloads" : sectionID("On this Mac.")
        default: return "Downloads"
        }
    }

    func showDetails(_ item: DownloadItem) {
        guard let itemID = item.itemID, !itemID.isEmpty,
              let rawType = item.mediaType, let type = MediaType(rawValue: rawType) else { return }
        details = MediaItem(id: itemID, type: type, name: item.title, poster: item.poster)
    }

    func moveFocus(from id: UUID, direction: MoveCommandDirection) {
        let rows = inProgress + completed
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        let nextIndex: Int
        switch direction {
        case .up: nextIndex = max(0, index - 1)
        case .down: nextIndex = min(rows.count - 1, index + 1)
        default: return
        }
        focusedID = rows[nextIndex].id
    }
}

private struct DownloadTargetHighlight: ViewModifier {
    let matches: Bool
    @State private var flashing = false

    func body(content: Content) -> some View {
        content
            .background {
                if flashing { Color.clear.fGlass(Capsule(), style: .flat) }
            }
            .task(id: matches) {
                guard matches else { flashing = false; return }
                flashing = true
                try? await Task.sleep(for: .milliseconds(400))
                flashing = false
            }
            .onDisappear { flashing = false }
    }
}

private struct DownloadRow: View {
    let item: DownloadItem
    let manager: DownloadManager
    let compact: Bool
    let narrow: Bool
    let isFocused: Bool
    @Binding var confirmationID: UUID?
    let showDetails: () -> Void
    @ObservedObject private var history = WatchHistory.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var displayedProgress: Double = 0
    @State private var receivedBytes: Int64 = 0
    @State private var rate: Double = 0
    @State private var artworkAttempt = 0
    @Environment(\.artworkIsVisible) private var tabVisible

    // DownloadManager already publishes progress at quarter-second intervals.
    // Subscribe through the parent row value instead of running a clock per
    // file, including finished files and rows on hidden tabs.
    private var progressSample: DownloadRowSample? {
        guard tabVisible != false, !ArtworkVisibility.shared.suspended else { return nil }
        return DownloadRowSample(item: item, activeID: manager.activeID, speed: manager.bytesPerSecond)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if narrow {
                HStack(spacing: 16) { thumbnail; identity }
                HStack(spacing: 16) { progressOrStatus; Spacer(minLength: 0); actions }
            } else {
                HStack(alignment: .center, spacing: 18) {
                    thumbnail
                    if compact {
                        VStack(alignment: .leading, spacing: 12) {
                            identity
                            progressOrStatus
                        }
                    } else {
                        identity
                        progressOrStatus.frame(width: 260)
                    }
                    actions
                }
            }
            if item.state == .failed, let error = item.error, !error.isEmpty {
                Text(error).font(FFont.caption).foregroundStyle(Theme.warn)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if confirmationID == item.id { confirmation }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if hovering { RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Theme.ink.opacity(0.05)) }
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .focusable()
        .focusEffectDisabled()
        .fFocusRing(RoundedRectangle(cornerRadius: 16, style: .continuous), isFocused: isFocused)
        .onTapGesture(count: 2, perform: activate)
        .onKeyPress(.return) {
            guard isFocused else { return .ignored }
            activate(); return .handled
        }
        .onKeyPress(.space) {
            guard isFocused else { return .ignored }
            activate(); return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.title)
        .accessibilityAction(named: "Open") { activate() }
        .contextMenu { contextActions }
        .onChange(of: progressSample, initial: true) { previous, current in
            guard let current else { return }
            let animate = current.advances(from: previous) && !reduceMotion
            if displayedProgress != current.progress {
                withAnimation(animate ? .linear(duration: 0.25) : nil) { displayedProgress = current.progress }
            }
            if receivedBytes != current.received { receivedBytes = current.received }
            if rate != current.rate { rate = current.rate }
        }
        .fMotion(.easeOut(duration: 0.12), value: item.state)
        .fMotion(Motion.tap, value: confirmationID == item.id)
    }

    /// Landscape art when it is known; a tall poster is composed, never cropped.
    @ViewBuilder
    private var thumbnail: some View {
        Group {
            if let raw = ContinueWatchingArtwork.metahubBackdrop(poster: item.poster) ?? item.poster, !raw.isEmpty,
               let url = URL(string: raw) {
                if raw == item.poster {
                    PosterSpread(url: url, width: 152, height: 86)
                } else {
                    CachedImage(url: url, targetSize: CGSize(width: 152, height: 86)) { thumbnailPlaceholder } failure: {
                        thumbnailPlaceholder
                    }
                }
            } else { thumbnailPlaceholder }
        }
        .customPoster(for: item.itemID.flatMap { id in
            item.mediaType.flatMap(MediaType.init(rawValue:)).map { MediaItem(id: id, type: $0, name: item.title) }
        }, on: .library, shape: .landscape, size: CGSize(width: 152, height: 86))
        .id(artworkAttempt)
        .frame(width: 152, height: 86)
        .artCard(10, hovering: hovering)
    }

    private var thumbnailPlaceholder: some View {
        Rectangle().fill(Theme.surface)
            .overlay { Image(systemName: "film").font(.system(size: 20)).foregroundStyle(Theme.ink3) }
    }

    private var identity: some View {
        let summary = metadata
        return VStack(alignment: .leading, spacing: 5) {
            Text(item.title).jbs(15, .semibold).foregroundStyle(Theme.ink)
                .lineLimit(1).truncationMode(.tail)
            Text(summary).jbs(13).foregroundStyle(Theme.ink2)
                .lineLimit(1).truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(item.title + "\n" + summary)
    }

    @ViewBuilder
    private var progressOrStatus: some View {
        if item.state == .completed {
            Label(OfflinePlaybackCoordinator.resumePosition(item).map {
                "Resume at \(Int($0) / 60):" + String(format: "%02d", Int($0) % 60)
            } ?? "On this Mac", systemImage: "checkmark.circle.fill")
                .font(FFont.caption).foregroundStyle(Theme.ok)
                .frame(maxWidth: .infinity, alignment: compact ? .leading : .trailing)
        } else {
            progress
        }
    }
}

private extension DownloadRow {
    var playTitle: String { OfflinePlaybackCoordinator.resumePosition(item) == nil ? "Play" : "Resume" }
    var canChooseSource: Bool { item.itemID?.isEmpty == false && item.mediaType.flatMap(MediaType.init(rawValue:)) != nil }
    var needsSource: Bool { !item.canResolveAgain && (item.sourceURL.isEmpty || item.state == .failed) }

    var actions: some View {
        FGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                switch item.state {
                case .downloading, .queued:
                    pauseResume
                case .paused:
                    if needsSource && canChooseSource {
                        PillButton(title: "Choose source", icon: "arrow.clockwise", height: 32, action: showDetails)
                    } else { pauseResume }
                case .failed:
                    if needsSource && canChooseSource {
                        PillButton(title: "Choose source", icon: "arrow.clockwise", height: 32, action: showDetails)
                    } else {
                        PillButton(title: "Retry", icon: "arrow.clockwise", height: 32) { manager.resume(item.id) }
                    }
                case .completed:
                    PillButton(title: playTitle, icon: "play.fill", height: 32, accessibilityTitle: "\(playTitle) \(item.title)") {
                        manager.play(item.id)
                    }
                }
                if item.state == .completed {
                    Droplet(icon: "folder", size: 32, accessibilityTitle: "Show \(item.title) in Finder") {
                        manager.reveal(item.id)
                    }
                }
                if item.state == .completed {
                    // Confirms inline; the context menu keeps the explained confirmation.
                    DeleteButton(label: "Delete \(item.title) and its download history") {
                        manager.delete(item.id)
                        confirmationID = nil
                    }
                } else {
                    Droplet(icon: "xmark", size: 32, accessibilityTitle: "Cancel \(item.title)") {
                        confirmationID = confirmationID == item.id ? nil : item.id
                    }
                }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    var pauseResume: some View {
        Droplet(icon: item.state == .paused ? "play.fill" : "pause.fill", size: 32,
                accessibilityTitle: "\(item.state == .paused ? "Resume" : "Pause") \(item.title)") {
            if item.state == .paused { manager.resume(item.id) }
            else { manager.pause(item.id) }
        }
        .contentTransition(.symbolEffect(.replace))
    }

    var confirmation: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                confirmationText
                Spacer(minLength: 8)
                confirmationActions
            }
            VStack(alignment: .leading, spacing: 12) {
                confirmationText
                confirmationActions
            }
        }
        .padding(12)
        .fGlass(Capsule(), style: .flat)
        .transition(.opacity)
    }

    var confirmationText: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Delete \(DownloadFormat.bytes(item.bytesReceived))?")
                .font(FFont.body.weight(.semibold)).foregroundStyle(Theme.warn)
            Text(item.state == .completed ? "Removes this file and its download history." : "Cancels this download and removes its saved file and history.")
                .font(FFont.caption).foregroundStyle(Theme.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    var confirmationActions: some View {
        FGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                PillButton(title: "Delete", icon: "trash", height: 32,
                           accessibilityTitle: "Confirm deleting \(item.title) and its download history") {
                    manager.delete(item.id)
                    confirmationID = nil
                }
                PillButton(title: "Keep", height: 32) { confirmationID = nil }
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    var contextActions: some View {
        Button(playTitle, systemImage: "play.fill") { manager.play(item.id) }
            .disabled(item.state != .completed)
        if item.state == .completed {
            Button("Start Over", systemImage: "backward.end.fill") {
                manager.play(item.id, startFromBeginning: true)
            }
        }
        Button("Show in Finder", systemImage: "folder") { manager.reveal(item.id) }
        Button("Details", systemImage: "info.circle", action: showDetails)
            .disabled(item.itemID?.isEmpty != false || item.mediaType.flatMap { MediaType(rawValue: $0) } == nil)
        switch item.state {
        case .downloading, .queued:
            Button("Pause", systemImage: "pause.fill") { manager.pause(item.id) }
        case .paused:
            if needsSource && canChooseSource { Button("Choose source", action: showDetails) }
            else { Button("Resume", systemImage: "play.fill") { manager.resume(item.id) } }
        case .failed:
            Button("Retry", systemImage: "arrow.clockwise") { manager.resume(item.id) }
            if canChooseSource { Button("Choose source", action: showDetails) }
            Button("Restart download", systemImage: "arrow.counterclockwise") { manager.restart(item.id) }
        case .completed: EmptyView()
        }
        Button(role: .destructive) { confirmationID = item.id } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    var progress: some View {
        VStack(alignment: .leading, spacing: 7) {
            if compact {
                HStack(spacing: 10) { progressTrack; percentage }
                Text(progressCaption).font(FFont.caption).foregroundStyle(statusColor)
                    .lineLimit(1).truncationMode(.tail)
            } else {
                progressTrack
                HStack(spacing: 12) {
                    percentage
                    Spacer(minLength: 0)
                    Text(progressCaption).font(FFont.caption).foregroundStyle(statusColor)
                        .lineLimit(1).truncationMode(.tail)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    var progressTrack: some View {
        ProgressPill(fraction: displayedProgress)
            .overlay {
                if item.state == .paused {
                    Theme.ink3.mask(ProgressPill(fraction: displayedProgress))
                        .accessibilityHidden(true)
                }
            }
    }

    var percentage: some View {
        // Odometer digits: the percentage rolls forward as bytes arrive.
        RollingNumber(text: item.bytesTotal.map { $0 > 0 } == true ? "\(Int(displayedProgress * 100))%" : DownloadFormat.bytes(receivedBytes),
                      size: 12, duration: 0.45)
            .foregroundStyle(Theme.ink3)
            .fixedSize()
    }

    var progressCaption: String {
        switch item.state {
        case .queued:
            if let error = item.error { return error }
            return item.episodeUpgradeOf == nil ? "Queued · waiting for the current download" : "Queued · after regular downloads"
        case .paused: return "Paused · \(DownloadFormat.bytes(receivedBytes)) saved"
        case .failed: return "Failed · Retry"
        case .completed: return "On this Mac"
        case .downloading:
            guard rate > 0 else { return "Downloading · calculating time left" }
            let speed = "\(DownloadFormat.bytes(Int64(min(rate, Double(Int64.max / 2)))))/s"
            guard let total = item.bytesTotal,
                  let eta = DownloadFormat.eta(remaining: max(0, total - receivedBytes), rate: rate) else { return speed }
            return "\(speed) · \(eta)"
        }
    }

    var statusColor: Color { item.state == .failed ? Theme.warn : Theme.ink3 }

    var metadata: String {
        var parts: [String] = []
        if let subtitle = item.subtitle, !subtitle.isEmpty { parts.append(subtitle) }
        let size = item.bytesTotal ?? item.sizeBytes ?? item.bytesReceived
        if size > 0 { parts.append(DownloadFormat.bytes(size)) }
        if item.state == .completed {
            parts.append("Downloaded " + item.updatedAt.formatted(date: .abbreviated, time: .omitted))
        }
        return parts.isEmpty ? "Size not yet available" : parts.joined(separator: " · ")
    }

    func activate() {
        if item.state == .completed { manager.play(item.id) }
        else { showDetails() }
    }
}

struct DownloadRowSample: Equatable {
    let id: UUID
    let downloading: Bool
    let progress: Double
    let received: Int64
    let rate: Double

    init(item: DownloadItem, activeID: UUID?, speed: Double) {
        id = item.id
        downloading = item.state == .downloading && activeID == item.id
        progress = min(1, max(0, item.progress))
        received = max(0, item.bytesReceived)
        rate = downloading && speed.isFinite ? max(0, speed) : 0
    }

    func advances(from previous: Self?) -> Bool {
        guard let previous, previous.id == id, previous.downloading, downloading else { return false }
        return received > previous.received && progress > previous.progress
    }
}

/// Where downloads stand on the disk they live on: Fastio's share, what else is
/// there, and what is free. Every figure is read from the volume.
private struct DiskMeter: View {
    private struct Sample: Equatable {
        let folder: URL
        let bucket: Int64
    }
    let folder: URL
    let used: Int64
    let path: String
    @State private var total: Int64 = 0
    @State private var free: Int64 = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(DownloadFormat.bytes(used)).jbs(40, .bold).tracking(-1).monospacedDigit().foregroundStyle(Theme.ink)
                Text("downloaded").jbs(15).foregroundStyle(Theme.ink2)
                Spacer(minLength: 12)
                if total > 0 {
                    Text("\(DownloadFormat.bytes(free)) free").jbs(15).monospacedDigit().foregroundStyle(Theme.ink2)
                }
            }
            if total > 0 {
                GeometryReader { proxy in
                    let width = proxy.size.width
                    HStack(spacing: 2) {
                        Rectangle().fill(Theme.lamp).frame(width: max(used > 0 ? 4 : 0, width * CGFloat(used) / CGFloat(total)))
                        Rectangle().fill(Theme.ink.opacity(0.26))
                            .frame(width: max(0, width * CGFloat(max(0, total - free - used)) / CGFloat(total)))
                        Rectangle().fill(Theme.ink.opacity(0.08))
                    }
                }
                .frame(height: 10)
                .clipShape(Capsule())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Disk")
                .accessibilityValue("\(DownloadFormat.bytes(used)) downloaded, \(DownloadFormat.bytes(free)) free of \(DownloadFormat.bytes(total))")
            }
            Label(path, systemImage: "folder").jbs(12).foregroundStyle(Theme.ink2)
                .lineLimit(1).truncationMode(.middle).help(path)
        }
        .task(id: Sample(folder: folder, bucket: used / 50_000_000)) {
            let capacity = await DownloadStorageRequest.capacity(of: folder)
            guard !Task.isCancelled else { return }
            if total != capacity.total { total = capacity.total }
            if free != capacity.free { free = capacity.free }
        }
    }
}

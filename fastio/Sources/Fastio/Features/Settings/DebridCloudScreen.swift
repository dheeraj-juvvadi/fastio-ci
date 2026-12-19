import SwiftUI
import UniformTypeIdentifiers

struct DebridCloudScreen: View {
    var isSheet = true
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var debrid = DebridStore.shared

    var body: some View {
        let scope = CloudLibraryScope(profile: settings.activeProfileID, settings: debrid.settings)
        CloudBrowser(scope: scope, settings: debrid.settings, isSheet: isSheet, live: true, close: { dismiss() })
            .id(scope)
    }
}

struct CloudBrowser: View {
    let isSheet: Bool
    let close: () -> Void
    @StateObject private var model: CloudWorkspace
    @Environment(\.screenIsActive) private var active
    @FocusState private var searchFocused: Bool
    @State private var dropping = false
    @State private var mounted = false

    init(scope: CloudLibraryScope, settings: DebridSettings, isSheet: Bool, store: CloudLibraryBrowseStore? = nil,
         client: CloudLibraryClient = .init(), live: Bool = false, close: @escaping () -> Void) {
        self.isSheet = isSheet
        self.close = close
        _model = StateObject(wrappedValue: CloudWorkspace(scope: scope, settings: settings, store: store,
                                                         client: client, live: live))
    }

    init(model: CloudWorkspace, isSheet: Bool, close: @escaping () -> Void) {
        self.isSheet = isSheet
        self.close = close
        _model = StateObject(wrappedValue: model)
    }

    private var shortcuts: Bool {
        active && !searchFocused && model.review == nil && model.confirmation == nil && model.pixeldrain == nil && model.enabled
    }

    var body: some View {
        surface
            .frame(minWidth: isSheet ? 360 : nil, idealWidth: isSheet ? 1000 : nil, maxWidth: .infinity,
                   minHeight: isSheet ? 420 : nil, idealHeight: isSheet ? 700 : nil, maxHeight: .infinity)
            .foregroundStyle(CloudStyle.ink).font(CloudStyle.body).tint(CloudStyle.ink)
            .background(CloudStyle.canvas).artContext(false)
            .onAppear { mounted = true; model.setVisible(active) }
            .onChange(of: active) { _, value in if mounted { model.setVisible(value) } }
            .onDisappear { mounted = false; model.unmount() }
            .onExitCommand(perform: exit)
            .onMoveCommand(perform: shortcuts && model.selection.panel == .item ? move : nil)
            .onDeleteCommand(perform: shortcuts && model.selection.panel == .item ? removeSelected : nil)
            .onDrop(of: model.torbox && model.pixeldrain == nil ? CloudWorkspace.dropTypes : [], isTargeted: $dropping) { model.accept($0) }
            .onPasteCommand(of: shortcuts && model.torbox ? CloudWorkspace.dropTypes : []) { providers in
                _ = model.accept(providers)
            }
            .alert(model.confirmation?.title ?? "Review changes", isPresented: presenting,
                   presenting: model.confirmation) { prompt in
                Button(prompt.action, role: prompt.destructive ? .destructive : nil) { model.confirm(prompt) }
                Button("Cancel", role: .cancel) {}
            } message: { prompt in Text(prompt.detail) }
    }

    private var presenting: Binding<Bool> {
        Binding(get: { model.confirmation != nil }, set: { if !$0 && model.confirmation != nil { model.confirmation = nil } })
    }

    private func exit() {
        if model.review != nil { model.dismissReview() }
        else if searchFocused { searchFocused = false }
        else if model.selection.panel != .item { model.panel(.item) }
        else { close() }
    }

    private func removeSelected() {
        guard shortcuts, let job = model.selected, model.mayWrite else { return }
        model.request(.delete, job: job)
    }

    private func move(_ direction: MoveCommandDirection) {
        guard shortcuts, model.selection.panel == .item else { return }
        if direction == .down { model.step(1) }
        if direction == .up { model.step(-1) }
    }

    private var surface: some View {
        GeometryReader { proxy in
            let inset: CGFloat = isSheet || proxy.size.width < 760 ? 16 : 28
            let width = max(1, proxy.size.width - 2 * inset)
            let short = proxy.size.height < 600
            VStack(alignment: .leading, spacing: short ? 12 : 18) {
                CloudHeader(model: model, width: width, isSheet: isSheet, close: close)
                if !model.enabled {
                    CloudPlaceholder(title: "Cloud library",
                                     message: model.scope.enabled ? "Connect TorBox or Premiumize in Connected Services."
                                         : "Enable Cloud library in Connected Services.")
                } else if !model.loaded && model.review == nil {
                    CloudSkeleton()
                } else {
                    notice
                    content(width: width, short: short)
                }
            }
            .padding(.horizontal, inset)
            .padding(.top, isSheet || short ? 16 : 36)
            .padding(.bottom, 16)
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .overlay {
                if dropping && model.torbox {
                    CloudPlaceholder(title: "Drop to review", message: "Magnet  ·  .torrent  ·  NZB  ·  Link",
                                     symbol: "tray.and.arrow.down")
                        .background(CloudStyle.canvas.opacity(0.94), in: RoundedRectangle(cornerRadius: 18))
                        .overlay {
                            RoundedRectangle(cornerRadius: 18)
                                .strokeBorder(CloudStyle.secondary, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                        }
                        .padding(inset).allowsHitTesting(false)
                }
            }
        }
    }

    @ViewBuilder private var notice: some View {
        if let text = model.busy ?? model.notice ?? failureText {
            HStack(spacing: 10) {
                Image(systemName: model.busy == nil ? "info.circle" : "hourglass")
                Text(text).lineLimit(2)
                Spacer(minLength: 0)
                if model.busy == nil {
                    if model.notice != nil {
                        CloudButton(title: "", icon: "xmark", style: .quiet, small: true) { model.show(nil) }
                            .accessibilityLabel("Dismiss message")
                    } else {
                        CloudButton(title: "Review", style: .quiet, small: true) { model.panel(.doctor) }
                    }
                }
            }.font(CloudStyle.caption).foregroundStyle(CloudStyle.secondary)
        }
    }

    private var failureText: String? {
        if !model.board.failures.isEmpty { return "Some cloud files couldn’t be loaded." }
        if model.torbox {
            switch model.board.extras.account {
            case .unauthorized: return "Check your TorBox account in Connected Services."
            case .unavailable: return "TorBox account details unavailable. Changes are paused."
            default: break
            }
        }
        return nil
    }

    @ViewBuilder private func content(width: CGFloat, short: Bool) -> some View {
        if width >= 790 && !short {
            VStack(alignment: .leading, spacing: 20) {
                if model.torbox { top(width: width, short: short) }
                split(width: width)
            }
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if model.torbox { top(width: width, short: true) }
                        if width >= 790 {
                            split(width: width).frame(height: 440)
                        } else {
                            inspector(compact: true).id("cloud-detail")
                            jobList(width: width).frame(height: 450)
                        }
                    }
                    .frame(width: width, alignment: .topLeading)
                }
                .onChange(of: model.selection) { _, _ in
                    if width < 790 && !searchFocused && model.review == nil {
                        proxy.scrollTo("cloud-detail", anchor: .top)
                    }
                }
            }
        }
    }

    @ViewBuilder private func top(width: CGFloat, short: Bool) -> some View {
        if let review = model.review {
            CloudDropReview(model: model, batch: review, narrow: width < 620)
        } else {
            CloudTimeline(model: model, width: width, short: short)
        }
    }

    private func split(width: CGFloat) -> some View {
        let compact = width < 1040
        let side: CGFloat = compact ? 292 : 344
        let gap: CGFloat = compact ? 20 : 28
        let listWidth = max(1, width - side - gap)
        return HStack(alignment: .top, spacing: gap) {
            jobList(width: listWidth).frame(width: listWidth)
            ScrollViewReader { proxy in
                ScrollView {
                    inspector(compact: compact).id("cloud-inspector-top")
                }
                .onChange(of: model.selection.panel) { _, _ in proxy.scrollTo("cloud-inspector-top", anchor: .top) }
                .onChange(of: model.selection.id) { _, _ in proxy.scrollTo("cloud-inspector-top", anchor: .top) }
            }.frame(width: side)
        }
        .disabled(model.review != nil)
    }

    private func inspector(compact: Bool) -> some View {
        CloudInspector(model: model, compact: compact, shortcuts: shortcuts)
            .disabled(model.review != nil)
    }

    private func jobList(width: CGFloat) -> some View {
        CloudJobList(model: model, width: width, searchFocused: $searchFocused)
            .disabled(model.review != nil)
    }
}

private struct CloudHeader: View {
    @ObservedObject var model: CloudWorkspace
    let width: CGFloat
    let isSheet: Bool
    let close: () -> Void
    @Environment(\.screenIsActive) private var active
    private var narrow: Bool { width < 690 }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .center, spacing: 8) {
                if !isSheet {
                    CloudButton(title: "", icon: "chevron.left", style: .quiet, action: close)
                        .accessibilityLabel("Back to Library")
                }
                Text("Cloud").font(.system(size: 28, weight: .semibold)).tracking(-0.55)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if !narrow { tools }
                refresh
                if isSheet {
                    CloudButton(title: "", icon: "xmark", style: .quiet, action: close)
                        .accessibilityLabel("Close cloud library")
                }
            }
            if model.enabled {
                facts
                if narrow { HStack(spacing: 6) { tools } }
            }
        }
    }

    @ViewBuilder private var tools: some View {
        if model.enabled {
            let issues = model.board.issueCount
            CloudButton(title: issues > 0 ? "Doctor \(issues)" : "Doctor", icon: "waveform.path.ecg",
                        style: model.selection.panel == .doctor ? .secondary : .quiet, small: narrow) {
                model.panel(model.selection.panel == .doctor ? .item : .doctor)
            }.disabled(!model.loaded || model.review != nil)
            if model.torbox {
                CloudButton(title: tidyTitle, icon: "sparkles", style: model.selection.panel == .tidy ? .secondary : .quiet,
                            small: narrow) {
                    model.panel(model.selection.panel == .tidy ? .item : .tidy)
                }.disabled(!model.loaded || model.review != nil)
                CloudButton(title: "Add", icon: "plus", key: narrow ? nil : "⌘V", style: .primary, small: narrow) {
                    model.review = .init()
                }.disabled(model.busy != nil || model.review != nil || !model.loaded)
            }
        }
    }

    private var tidyTitle: String {
        if width > 950, let bytes = model.board.tidy.eligibleBytes, bytes > 0 {
            return "Tidy · " + DownloadFormat.bytes(bytes)
        }
        return "Tidy"
    }

    private var refresh: some View {
        CloudButton(title: "", icon: model.loading ? "hourglass" : "arrow.clockwise", style: .quiet) {
            model.show(nil)
            model.refresh()
        }
        .disabled(!model.enabled || model.loading || model.busy != nil)
        .keyboardShortcut(active && model.enabled ? KeyboardShortcut("r", modifiers: .command) : nil)
        .accessibilityLabel(model.loading ? "Refreshing Cloud" : "Refresh Cloud").help("Refresh Cloud (⌘R)")
    }

    private var facts: some View {
        HStack(spacing: narrow ? 10 : 17) {
            Text(accountTitle).font(CloudStyle.body.weight(.medium)).foregroundStyle(CloudStyle.ink)
            if model.loaded {
                if model.torbox { Text(model.board.slots.summary + " slots") }
                if let bytes = model.board.storedSize {
                    Text(DownloadFormat.bytes(bytes) + (model.board.failures.isEmpty ? " stored" : " known"))
                }
                if width > 850, let expiry = model.board.extras.plan?.expiry, model.board.extras.plan?.plan != 0 {
                    Text("expires " + expiry.formatted(date: .abbreviated, time: .omitted))
                }
            }
        }.font(CloudStyle.mono).foregroundStyle(CloudStyle.secondary).lineLimit(1)
    }

    private var accountTitle: String {
        guard model.torbox else { return "Premiumize" }
        return ["TorBox", model.board.extras.plan?.planName].compactMap { $0 }.joined(separator: " ")
    }
}

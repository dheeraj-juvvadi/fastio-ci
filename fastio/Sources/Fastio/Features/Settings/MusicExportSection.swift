import SwiftUI
import UniformTypeIdentifiers

/// Embedded in the Apple Music sheet so the original saved count and Forget
/// action apply equally to a manually chosen export.
struct MusicExportSection: View {
    let profile: UUID
    let connection: MusicLibraryConnection
    let savedCount: Int?
    @Binding var busy: Bool
    let onSaved: (Int) -> Void

    @Environment(\.artworkIsVisible) private var visible
    @State private var session = MusicExportSession()
    @State private var picking = false
    @State private var operation: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch session.phase {
            case .choose, .failure:
                choice
            case .picking:
                Text("Choose a library XML file…").foregroundStyle(Theme.ink2)
            case .reading:
                HStack(spacing: 12) {
                    ProgressView("Reading export…").controlSize(.small)
                    Spacer()
                    PillButton(title: "Cancel", height: 36) { discard() }
                }
            case .review(let review):
                MusicExportReviewPanel(preview: review.preview, replacing: savedCount != nil,
                                       cancel: discard, confirm: confirm)
            case .saving:
                ProgressView("Saving to this profile…").controlSize(.small)
            }
        }
        .font(FFont.body)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.xml], allowsMultipleSelection: false,
                      onCompletion: selected, onCancellation: discard)
        .fileDialogImportsUnresolvedAliases(true)
        .fileDialogConfirmationLabel("Preview")
        .onChange(of: session.busy) { _, next in
            if busy != next { busy = next }
        }
        .onChange(of: visible) { _, next in
            if next == false { discard() }
        }
        .onDisappear { discard() }
    }

    private var choice: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Text("Library export").fontWeight(.semibold)
                Spacer(minLength: 0)
                PillButton(title: "Choose XML…", height: 36, isOn: true,
                           accessibilityTitle: "Choose a Music library XML file to preview") {
                    guard permitted, session.begin(profile: profile, connection: connection) else { return }
                    picking = true
                }
                .disabled(!permitted)
            }
            Text("In Music on your Mac, choose File › Library › Export Library. Select the saved XML file to preview it.")
                .foregroundStyle(Theme.ink2)
            if case .failure(let issue) = session.phase {
                Text(issue.message).foregroundStyle(Theme.warn)
            }
        }
    }

    private var permitted: Bool { visible != false && !IntegrationsAccess.isPreview }

    private func selected(_ result: Result<[URL], Error>) {
        guard permitted else { discard(); return }
        switch result {
        case .success(let urls):
            guard urls.count == 1, let url = urls.first else { session.pickerFailed(); return }
            operation = Task {
                await session.prepare(url, connection: connection)
                if !Task.isCancelled { operation = nil }
            }
        case .failure(let error):
            if (error as? CocoaError)?.code == .userCancelled { discard() }
            else { session.pickerFailed() }
        }
    }

    private func confirm() {
        guard permitted, operation == nil else { return }
        operation = Task {
            if let count = await session.confirm(connection: connection), !Task.isCancelled { onSaved(count) }
            if !Task.isCancelled { operation = nil }
        }
    }

    private func discard() {
        operation?.cancel()
        if operation != nil { operation = nil }
        if picking { picking = false }
        session.cancel()
        if busy { busy = false }
    }
}

/// Can also be captured in isolation using an in-memory synthetic XML preview.
struct MusicExportReviewPanel: View {
    let preview: MusicExportPreview
    let replacing: Bool
    let cancel: () -> Void
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Preview").fontWeight(.semibold)
                Spacer(minLength: 8)
                Text(summary).monospacedDigit().foregroundStyle(Theme.ink2)
            }
            .accessibilityElement(children: .combine)
            Text(replacing
                 ? "This replaces the saved music for this profile. Fastio won’t keep the XML file."
                 : "Only this profile will use these details. Fastio won’t keep the XML file.")
                .foregroundStyle(Theme.ink2).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                PillButton(title: "Cancel", height: 36, action: cancel)
                Spacer(minLength: 0)
                PillButton(title: replacing ? "Replace import" : "Import music", height: 36, isOn: true, action: confirm)
            }
        }
        .font(FFont.body)
    }

    private var summary: String {
        let count = preview.signals.count
        if preview.eligible > count { return "Top \(count) of \(preview.eligible.formatted()) songs" }
        return count == 1 ? "1 song" : "\(count) songs"
    }
}

private extension MusicExportIssue {
    var message: String {
        switch self {
        case .unreadable: "Choose a readable XML file stored on this Mac."
        case .tooLarge: "Choose a smaller export with up to 50,000 tracks and 32 MB of data."
        case .invalid: "Fastio couldn’t read this library XML. Export it again from Music."
        case .empty: "No songs with an artist or composer and usable play or release details were found."
        case .changed: "The profile, account or saved import changed. Choose the file again."
        case .busy: "Another import is in progress. Try again when it finishes."
        case .storage: "Fastio couldn’t save the music for this profile. Try again."
        }
    }
}

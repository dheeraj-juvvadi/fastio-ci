import FastioRecs
import SwiftUI
import UniformTypeIdentifiers

struct IntegrationsMoctaleRow: View {
    let profile: UUID?
    let selected: Bool
    let open: () -> Void
    @Environment(\.integrationsFixture) private var fixture

    var body: some View {
        let receipt = SnapshotHarness.isActive ? fixture?.imported : IntegrationsMoctaleReceipts.shared.receipt(for: profile)
        IntegrationsRow(title: "Moctale", initial: "M", fact: receipt?.summary ?? "Ratings and reviews",
                        selected: selected) {
            if receipt != nil {
                IntegrationsStatus("Imported", .on)
                Button("Manage", action: open).buttonStyle(.plain).accessibilityLabel("Manage Moctale import")
            } else {
                IntegrationsStatus("File import", .off)
                Button("Import…", action: open).accessibilityLabel("Import Moctale ratings")
            }
        }
    }
}

struct IntegrationsMoctalePanel: View {
    let profile: UUID?
    let close: () -> Void
    private enum Phase {
        case choose, reading, review(IntegrationsMoctaleImport), saving
        case finished(IntegrationsMoctaleReceipts.Receipt), failure(String)
    }

    @State private var phase = Phase.choose
    @State private var picking = false
    @State private var operation: Task<Void, Never>?
    @Environment(\.artworkIsVisible) private var selectedTab
    @ObservedObject private var settings = Settings.shared
    @FocusState private var closeFocused: Bool

    private var permitted: Bool {
        guard let profile else { return false }
        return selectedTab != false && !IntegrationsAccess.isPreview && settings.activeProfile?.id == profile
    }

    private var saving: Bool {
        if case .saving = phase { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Button(action: close) {
                    Image(systemName: "xmark").frame(width: 28, height: 28).contentShape(Circle())
                }
                .buttonStyle(.plain).focused($closeFocused)
                .accessibilityLabel("Close Moctale").disabled(saving)
                Text("Moctale").font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                if let owner = settings.activeProfile, profile == owner.id {
                    Text(owner.name).lineLimit(1).foregroundStyle(SettingsLedgerStyle.secondary)
                }
            }
            .padding(.horizontal, 16).frame(height: 52)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    panelContent
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text("For You · This profile only").font(.system(size: 12))
                        .foregroundStyle(SettingsLedgerStyle.secondary).fixedSize()
                    Spacer(minLength: 8)
                    actions
                }
                HStack { Spacer(minLength: 0); actions }
            }
            .padding(.horizontal, 16).frame(minHeight: 56)
        }
        .font(.system(size: 13))
        .foregroundStyle(SettingsLedgerStyle.ink)
        .buttonStyle(.bordered)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(white: 20.0 / 255), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.white.opacity(0.12)))
        .preferredColorScheme(.dark)
        .onAppear { closeFocused = true }
        .onExitCommand { if !saving { close() } }
        .interactiveDismissDisabled(saving)
        .onChange(of: settings.activeProfileID) { _, next in
            if next != profile { operation?.cancel(); close() }
        }
        .onDisappear { operation?.cancel() }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.json, .commaSeparatedText, .html],
                      allowsMultipleSelection: false) { result in
            guard permitted, let profile else { return }
            switch result {
            case .success(let files):
                if let url = files.first { prepare(url, owner: profile) }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {
                    phase = .failure(IntegrationsMoctaleFile.Issue.file.message)
                }
            }
        }
    }

    @ViewBuilder private var panelContent: some View {
        switch phase {
        case .choose:
            instructions
        case .reading:
            ProgressView("Matching films on this Mac…").controlSize(.small)
        case .review(let request):
            IntegrationsMoctaleReview(plan: request.plan)
        case .saving:
            ProgressView("Saving ratings…").controlSize(.small)
        case .finished(let receipt):
            Text("Imported to For You").font(.system(size: 18, weight: .semibold))
            Text(receipt.summary).foregroundStyle(SettingsLedgerStyle.secondary)
        case .failure(let message):
            Label(message, systemImage: "exclamationmark.circle")
                .fixedSize(horizontal: false, vertical: true)
            instructions
        }
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Import your ratings").font(.system(size: 20, weight: .semibold))
            Text("Sign in on Moctale in your browser. Fastio can read a file you choose, and has no access to your browser session.")
                .foregroundStyle(SettingsLedgerStyle.secondary).fixedSize(horizontal: false, vertical: true)
            Button { openBrowser() } label: { Label("Open Moctale in browser", systemImage: "arrow.up.right") }
                .disabled(!permitted)
            Divider()
            Text("Ratings file").fontWeight(.semibold)
            Text("Use a JSON array or CSV with title, year, language and verdict. Use a two-letter language code. Date and review are optional.")
                .foregroundStyle(SettingsLedgerStyle.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Fastio also accepts saved HTML marked with your own ratings. Only exact matches in the local film catalogue can be imported.")
                .foregroundStyle(SettingsLedgerStyle.secondary).fixedSize(horizontal: false, vertical: true)
            if profile == nil { Text("Choose a profile before importing.") }
        }
    }

    @ViewBuilder private var actions: some View {
        switch phase {
        case .review(let request):
            Button("Choose another…") { picking = true }.disabled(!permitted)
            if !request.plan.matches.isEmpty {
                Button("Import \(request.plan.matches.count)") { save(request) }
                    .buttonStyle(.borderedProminent).disabled(!permitted)
            }
        case .finished:
            Button("Done", action: close)
        case .reading:
            Button("Cancel") { operation?.cancel(); phase = .choose }
        case .saving:
            EmptyView()
        case .choose, .failure:
            Button("Choose file…") { picking = true }
                .buttonStyle(.borderedProminent).disabled(!permitted)
        }
    }

    private func openBrowser() {
        guard permitted else { return }
        do { try VisibleMoctaleImport().openOwnRatingsWithPresentUser(confirmed: true) }
        catch { phase = .failure("Couldn’t open Moctale in your browser.") }
    }

    private func prepare(_ url: URL, owner: UUID) {
        guard permitted, owner == profile else { return }
        operation?.cancel()
        phase = .reading
        operation = Task { @MainActor in
            do {
                let result = try await IntegrationsMoctaleImport.prepare(file: url, profile: owner, root: ForYouHost.root)
                guard !Task.isCancelled, permitted, owner == profile else { return }
                phase = .review(result)
            } catch {
                guard !Task.isCancelled, permitted else { return }
                phase = .failure((error as? IntegrationsMoctaleFile.Issue)?.message ?? "Couldn’t read the file or catalogue.")
            }
        }
    }

    private func save(_ request: IntegrationsMoctaleImport) {
        guard permitted, profile == request.plan.profile, !saving else { return }
        phase = .saving
        operation = Task { @MainActor in
            do {
                try await request.save { Settings.shared.activeProfile?.id }
                guard !Task.isCancelled, permitted, profile == request.plan.profile else { return }
                IntegrationsMoctaleReceipts.shared.record(request.plan)
                ForYouHost.shared.didFinish()
                if let receipt = IntegrationsMoctaleReceipts.shared.receipt(for: profile) { phase = .finished(receipt) }
            } catch {
                guard !Task.isCancelled, permitted else { return }
                phase = .failure((error as? IntegrationsMoctaleFile.Issue)?.message ?? "Couldn’t save these ratings. Try again.")
            }
        }
    }
}

private struct IntegrationsMoctaleReview: View {
    let plan: IntegrationsMoctalePlan

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review import").font(.system(size: 18, weight: .semibold))
            LabeledContent("Ratings to import", value: "\(plan.matches.count)")
            if plan.reviews > 0 { LabeledContent("With reviews", value: "\(plan.reviews)") }
            if plan.updates > 0 { LabeledContent("Replacing previous ratings", value: "\(plan.updates)") }
            if plan.unchanged > 0 { LabeledContent("Already imported", value: "\(plan.unchanged)") }
            if plan.duplicates > 0 { LabeledContent("Duplicates skipped", value: "\(plan.duplicates)") }
            if plan.unmatched > 0 { LabeledContent("No unique local match", value: "\(plan.unmatched)") }
            Text("Only ratings and reviews are saved. Your watch history and online accounts stay unchanged.")
                .foregroundStyle(SettingsLedgerStyle.secondary).fixedSize(horizontal: false, vertical: true)
            LazyVStack(spacing: 0) {
                ForEach(plan.matches) { match in
                    Divider()
                    HStack {
                        Text(match.title).lineLimit(2)
                        Text(String(match.year)).foregroundStyle(SettingsLedgerStyle.secondary)
                        Spacer()
                        if match.replacesRating { Text("Update").foregroundStyle(SettingsLedgerStyle.secondary) }
                        Text(match.verdict).fontWeight(.medium)
                    }
                    .frame(minHeight: 40)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .monospacedDigit()
    }
}

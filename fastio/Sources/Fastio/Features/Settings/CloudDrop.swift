import SwiftUI
import UniformTypeIdentifiers

extension CloudWorkspace {
    static var dropTypes: [UTType] { [.fileURL, .url, .utf8PlainText, .plainText] }

    func accept(_ providers: [NSItemProvider]) -> Bool {
        guard scopeMatches, torbox, busy == nil, pixeldrain == nil, !providers.isEmpty else { return false }
        guard providers.count <= CloudImport.maxEntries else {
            var batch = review ?? CloudImportBatch()
            batch.report(.tooMany)
            review = batch
            return true
        }
        let staged = review ?? CloudImportBatch()
        if review == nil { review = staged }
        busy = "Checking dropped items…"
        actionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var batch = staged
            for provider in providers {
                guard !Task.isCancelled, self.scopeMatches else { return }
                guard let type = Self.dropTypes.first(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) }),
                      let bytes = await Self.representation(provider, type: type),
                      bytes.count <= CloudImport.maxTextBytes * CloudImport.maxEntries else {
                    batch.report(.invalid)
                    continue
                }
                guard !Task.isCancelled, self.scopeMatches else { return }
                if type == .fileURL {
                    // Only the dedicated file URL representation can request
                    // a local read. Text and generic URL drops never do.
                    guard let url = URL(dataRepresentation: bytes, relativeTo: nil), url.isFileURL else {
                        batch.report(.file)
                        continue
                    }
                    batch = await self.projector.stage(urls: [url], into: batch)
                } else if let value = String(data: bytes, encoding: .utf8) {
                    batch = await self.projector.stage(text: value, into: batch)
                } else { batch.report(.invalid) }
            }
            guard !Task.isCancelled, self.scopeMatches else { return }
            self.review = batch
            self.stagingFinished()
        }
        return true
    }

    private static func representation(_ provider: NSItemProvider, type: UTType) async -> Data? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { bytes, _ in
                continuation.resume(returning: bytes)
            }
        }
    }

    func stage(text: String = "", urls: [URL] = []) {
        guard scopeMatches, torbox, busy == nil else { return }
        let batch = review ?? CloudImportBatch()
        busy = "Checking input…"
        actionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.projector.stage(text: text, urls: urls, into: batch)
            guard self.scopeMatches, !Task.isCancelled else { return }
            self.review = result
            self.stagingFinished()
        }
    }

    func dismissReview() {
        guard review != nil else { return }
        if busy != nil {
            actionTask?.cancel()
            stagingFinished()
        }
        review = nil
    }
}

extension CloudProjector {
    func stage(text: String = "", urls: [URL] = [], into previous: CloudImportBatch) -> CloudImportBatch {
        var batch = previous
        if !text.isEmpty { batch.add(text: text) }
        guard urls.count <= CloudImport.maxEntries - batch.entries.count else { batch.report(.tooMany); return batch }
        for url in urls {
            if Task.isCancelled { return previous }
            do { batch.add(try CloudImport.file(url)) }
            catch { batch.report(error as? CloudImport.Issue ?? .unreadable) }
        }
        return batch
    }
}

struct CloudDropReview: View {
    @ObservedObject var model: CloudWorkspace
    let batch: CloudImportBatch
    let narrow: Bool
    @State private var input = ""
    @State private var picker = false
    @State private var queued = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Add to TorBox").font(.system(size: 17, weight: .semibold))
                Spacer()
                Text(batch.entries.count == 1 ? "1 item" : "\(batch.entries.count) items")
                    .font(CloudStyle.small).foregroundStyle(CloudStyle.secondary)
                CloudButton(title: "", icon: "xmark", style: .quiet, small: true) { model.dismissReview() }
                    .accessibilityLabel("Cancel add")
            }
            if narrow { inputField; fileControls }
            else { HStack { inputField; fileControls } }
            if !batch.entries.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(batch.entries) { entry in row(entry) }
                    }
                }.frame(height: min(108, CGFloat(batch.entries.count) * 36))
            }
            if !batch.issues.isEmpty {
                Text(batch.issues.map(\.rawValue).joined(separator: " "))
                    .font(CloudStyle.caption).foregroundStyle(CloudStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if case .available = model.board.extras.account {
                Text("Only the listed items will be sent to TorBox. Links include their full query.")
                    .font(CloudStyle.caption).foregroundStyle(CloudStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Refresh to verify your TorBox account before adding files.")
                    .font(CloudStyle.caption).foregroundStyle(CloudStyle.secondary)
            }
            HStack(spacing: 8) {
                if model.board.extras.plan?.supportsQueue(at: model.board.sampledAt) == true {
                    Toggle("Queue only", isOn: $queued).toggleStyle(.checkbox)
                }
                Spacer(minLength: 0)
                CloudButton(title: "Cancel", style: .quiet) { model.dismissReview() }
                CloudButton(title: queued ? "Queue \(batch.entries.count)" : "Add \(batch.entries.count)",
                            style: .primary) { model.submitReview(queued: queued) }
                    .disabled(!model.mayWrite || batch.entries.isEmpty || !input.isEmpty)
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading).cloudPanel()
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(.white.opacity(0.27), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                .allowsHitTesting(false)
        }
        .fileImporter(isPresented: $picker,
                      allowedContentTypes: ["torrent", "nzb"].compactMap { UTType(filenameExtension: $0) },
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): model.stage(urls: urls)
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { model.show("Couldn’t read the chosen files.") }
            }
        }
        .onAppear { focused = batch.entries.isEmpty }
    }

    private var inputField: some View {
        TextField("Paste a magnet or public link", text: $input, axis: .vertical)
            .lineLimit(1...2).textFieldStyle(.plain).focused($focused)
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(focused ? CloudStyle.secondary : .clear) }
            .onSubmit { reviewText() }
    }

    private var fileControls: some View {
        HStack(spacing: 6) {
            CloudButton(title: "Review", small: true) { reviewText() }.disabled(input.isEmpty || model.busy != nil)
            CloudButton(title: "Choose files…", icon: "doc", small: true) { picker = true }.disabled(model.busy != nil)
        }
    }

    private func reviewText() {
        guard !input.isEmpty, model.busy == nil else { return }
        model.stage(text: input)
        input = ""
    }

    private func row(_ entry: CloudImport) -> some View {
        HStack(spacing: 8) {
            Image(systemName: entry.byteCount > 0 ? "doc" : "link").foregroundStyle(CloudStyle.secondary)
            Text(entry.previewTitle).lineLimit(1).truncationMode(.middle).help(entry.previewTitle)
            Spacer(minLength: 4)
            Text(entry.label).font(CloudStyle.small).foregroundStyle(CloudStyle.secondary)
            CloudButton(title: "", icon: "minus.circle", style: .quiet, small: true) {
                var next = batch
                next.remove(entry.id)
                model.review = next
            }.disabled(model.busy != nil).accessibilityLabel("Remove \(entry.previewTitle) from review")
        }
        .frame(height: 36)
        .overlay(alignment: .top) { CloudStyle.hairline.frame(height: 1) }
    }
}

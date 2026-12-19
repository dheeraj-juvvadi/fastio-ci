import SwiftUI

struct CloudPixeldrainSheet: View {
    @ObservedObject var model: CloudWorkspace
    let target: CloudPixeldrainTarget
    @State private var key = ""
    @State private var confirmed = false
    @FocusState private var focused: Bool

    private var valid: Bool {
        CloudPixeldrainTarget.validKey(key) && key != model.torboxKey
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Send to Pixeldrain?").font(CloudStyle.heading).accessibilityAddTraits(.isHeader)
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(verbatim: target.file.name).lineLimit(2).truncationMode(.middle)
                        .help(target.file.name)
                    Spacer(minLength: 0)
                    Text(DownloadFormat.bytes(target.size)).font(CloudStyle.mono).fixedSize()
                }
                .foregroundStyle(CloudStyle.secondary)
            }
            Text("TorBox will receive your Pixeldrain API key to upload this file. Fastio won’t save the key. Anyone with the link can access the file.")
                .foregroundStyle(CloudStyle.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 8) {
                Text("Pixeldrain API key").font(CloudStyle.body.weight(.medium))
                SecureField("Enter your key", text: Binding(get: { key }, set: {
                    key = $0
                    confirmed = false
                }))
                .textFieldStyle(.plain)
                .privacySensitive()
                .accessibilityLabel("Pixeldrain API key")
                .focused($focused)
                .padding(.horizontal, 10).frame(height: 34)
                .background(CloudStyle.block, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(focused ? CloudStyle.secondary : CloudStyle.hairline)
                        .allowsHitTesting(false)
                }
                if !key.isEmpty && !valid {
                    Text("Enter only your Pixeldrain API key, without spaces.")
                        .font(CloudStyle.caption).foregroundStyle(CloudStyle.secondary)
                }
            }
            Toggle("Share my key with TorBox for this transfer.", isOn: $confirmed)
                .toggleStyle(.checkbox).disabled(!valid)
            HStack(spacing: 8) {
                Spacer()
                CloudButton(title: "Cancel") {
                    clear()
                    if model.pixeldrain?.id == target.id { model.pixeldrain = nil }
                }.keyboardShortcut(.cancelAction)
                CloudButton(title: "Send file", style: .primary) {
                    model.confirmPixeldrain(target, key: key, confirmed: confirmed)
                    clear()
                }.disabled(!valid || !confirmed || model.pixeldrain?.id != target.id)
            }
        }
        .padding(24).frame(width: 420)
        .font(CloudStyle.body).foregroundStyle(CloudStyle.ink)
        .background(CloudStyle.panel)
        .preferredColorScheme(.dark)
        .onAppear { focused = true }
        .onDisappear { clear() }
    }

    private func clear() {
        key = ""
        confirmed = false
    }
}

extension CloudWorkspace {
    func requestPixeldrain() {
        guard current, mayWrite, review == nil, selection.panel == .send,
              let job = selected, job.isMutable, let file = selectedFile,
              let target = CloudPixeldrainTarget(scope: scope, item: job.item, file: file) else { return }
        pixeldrain = target
    }

    private func matchesPixeldrain(_ target: CloudPixeldrainTarget) -> Bool {
        guard current, scope == target.scope, !loading, !filtering, review == nil, confirmation == nil,
              case .available = board.extras.account, selection.panel == .send,
              selected?.item == target.item, selectedFile == target.file else { return false }
        return true
    }

    func confirmPixeldrain(_ target: CloudPixeldrainTarget, key: String, confirmed: Bool) {
        guard pixeldrain?.id == target.id else { return }
        guard confirmed, CloudPixeldrainTarget.validKey(key), key != torboxKey else { return }
        pixeldrain = nil
        guard busy == nil, matchesPixeldrain(target) else {
            if current { show(CloudRequestError.changed.message) }
            return
        }
        show(nil)
        busy = "Sending to Pixeldrain…"
        actionTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled {
                    self.actionTask = nil
                    self.busy = nil
                    if self.current { self.refresh() }
                }
            }
            do {
                try await target.send(confirmed: confirmed, key: key, torboxKey: self.torboxKey, current: { [weak self] in
                    !Task.isCancelled && self?.matchesPixeldrain(target) == true
                })
                guard !Task.isCancelled, self.current else { return }
                self.show("TorBox queued the Pixeldrain upload. Check Transfers for the result.")
            } catch {
                guard !Task.isCancelled, self.current else { return }
                self.show((error as? CloudRequestError ?? .unconfirmed).message)
            }
        }
    }
}

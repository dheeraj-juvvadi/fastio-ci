import SwiftUI

struct IntroDBSubmissionSettings: View {
    @ObservedObject private var store = SkipSourceStore.shared
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var auth = AuthStore.shared

    var body: some View {
        SettingsPreferenceToggle("Submit IntroDB timestamps", isOn: Binding(
            get: { store.settings.introDBSubmissionEnabled == true },
            set: { store.settings.introDBSubmissionEnabled = $0 }))
        if store.settings.introDBSubmissionEnabled == true {
            if let destination = IntroDBSubmission.Destination.current {
                IntroDBKeyEditor(destination: destination).id(destination.credentialID)
            } else {
                Text("Enter an HTTPS IntroDB server address to configure submissions.").font(FFont.caption).foregroundStyle(Theme.ink2)
            }
        }
    }
}

private struct IntroDBKeyEditor: View {
    let destination: IntroDBSubmission.Destination
    @State private var key = ""
    @State private var saved = false
    @State private var status = ""
    @State private var checking: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SecureField(saved ? "Replace IntroDB API key" : "IntroDB API key", text: $key).textFieldStyle(.roundedBorder)
            Text("Submissions go to " + destination.base.absoluteString + ". During an episode, use Playback → Submit timestamps.")
                .font(FFont.caption).foregroundStyle(Theme.ink2)
            HStack {
                PillButton(title: checking == nil ? "Check and save key" : "Checking…", height: 32) { save() }
                    .disabled(checking != nil || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if saved {
                    Button("Remove key") {
                        checking?.cancel(); checking = nil
                        SourceCredentialVault.remove(destination.credentialID)
                        saved = SourceCredentialVault.read(destination.credentialID) != nil
                        key = ""
                        status = saved ? "Couldn’t remove this key." : "Key removed."
                    }
                }
            }
            if !status.isEmpty { Text(status).font(FFont.caption).foregroundStyle(Theme.ink2) }
        }.onAppear { saved = SourceCredentialVault.read(destination.credentialID) != nil }
        .onDisappear { checking?.cancel(); key = "" }
    }

    private func save() {
        let draft = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard checking == nil, !draft.isEmpty else { return }
        checking = Task { @MainActor in
            defer { checking = nil }
            do {
                try await IntroDBSubmission().verify(base: destination.base, key: draft)
                guard !Task.isCancelled, IntroDBSubmission.Destination.current == destination,
                      SkipSourceStore.shared.settings.introDBSubmissionEnabled == true else { return }
                try SourceCredentialVault.save(draft, id: destination.credentialID)
                saved = true; key = ""; status = "Key saved."
            } catch {
                guard !Task.isCancelled else { return }
                status = (error as? IntroDBSubmission.Failure)?.localizedDescription ?? "Couldn’t save the key."
            }
        }
    }
}

struct IntroDBPlayerCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var player = PlayerBridge.shared
    @ObservedObject private var settings = SkipSourceStore.shared
    var body: some Commands {
        CommandMenu("Playback") {
            Button("Submit timestamps…") { openWindow(id: "introdb-timestamps") }
                .disabled(settings.settings.introDBSubmissionEnabled != true || player.nowPlaying.flatMap(IntroDBSubmission.Episode.init(identity:)) == nil)
        }
    }
}

struct IntroDBSubmissionWindow: View {
    @ObservedObject private var player = PlayerBridge.shared
    @ObservedObject private var store = SkipSourceStore.shared
    @ObservedObject private var settings = Settings.shared
    @ObservedObject private var auth = AuthStore.shared
    @State private var sample: PlaybackTelemetry?

    private struct ActiveSubmission {
        let destination: IntroDBSubmission.Destination
        let episode: IntroDBSubmission.Episode
        let title: String
        let sample: PlaybackTelemetry
        let formID: String
    }

    private var activeSubmission: ActiveSubmission? {
        guard store.settings.introDBSubmissionEnabled == true,
              let dest: IntroDBSubmission.Destination = IntroDBSubmission.Destination.current,
              let identity: PlaybackIdentity = player.nowPlaying,
              let episode: IntroDBSubmission.Episode = IntroDBSubmission.Episode(identity: identity),
              let sample: PlaybackTelemetry = sample,
              sample.itemID == identity.itemID,
              sample.season == identity.season,
              sample.episode == identity.episode else {
            return nil
        }
        let formID: String = "\(sample.sessionID.uuidString)\(dest.credentialID)\(episode.imdb)\(episode.season).\(episode.episode)"
        return ActiveSubmission(destination: dest, episode: episode, title: identity.title, sample: sample, formID: formID)
    }

    @ViewBuilder
    private var windowContent: some View {
        if let active: ActiveSubmission = activeSubmission {
            IntroDBSubmissionForm(
                destination: active.destination,
                episode: active.episode,
                title: active.title,
                sample: active.sample
            )
            .id(active.formID)
        } else {
            Text("Play an IMDb-linked episode and enable IntroDB submissions in Playback settings.")
                .font(FFont.body)
                .foregroundStyle(Theme.ink2)
        }
    }

    var body: some View {
        Group {
            windowContent
        }
        .padding(24)
        .frame(minWidth: 410, minHeight: 275)
        .background(Theme.canvas)
        .foregroundStyle(Theme.ink)
        .onReceive(player.telemetryPublisher) { sample = $0 }
    }
}

private struct IntroDBSubmissionForm: View {
    let destination: IntroDBSubmission.Destination
    let episode: IntroDBSubmission.Episode
    let title: String
    let sample: PlaybackTelemetry
    @State private var kind = IntroDBSubmission.Kind.intro
    @State private var start = ""
    @State private var end = ""
    @State private var response = ""
    @State private var sending: Task<Void, Never>?
    @State private var sent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(FFont.page).lineLimit(2)
            Text("Season \(episode.season) · Episode \(episode.episode) · \(episode.imdb)").font(FFont.caption).foregroundStyle(Theme.ink2)
            Picker("Segment", selection: $kind) {
                ForEach(IntroDBSubmission.Kind.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
            }.pickerStyle(.segmented).disabled(sending != nil)
            row("Start", $start)
            row("End", $end)
            if !response.isEmpty { Text(response).font(FFont.caption).foregroundStyle(Theme.ink2) }
            HStack {
                Text(destination.base.host ?? "").font(FFont.caption).foregroundStyle(Theme.ink2)
                Spacer()
                PillButton(title: sent ? "Submitted" : (sending == nil ? "Submit timestamps" : "Submitting…"), height: 32, isOn: true) { submit() }
                    .disabled(sending != nil || sent || start.isEmpty || end.isEmpty)
            }
        }.onChange(of: start) { _,_ in sent = false }
        .onChange(of: end) { _,_ in sent = false }
        .onChange(of: kind) { _,_ in sent = false }
        .onDisappear { sending?.cancel() }
    }
    private func row(_ title: String, _ binding: Binding<String>) -> some View {
        HStack {
            Text(title).frame(width: 40, alignment: .leading)
            TextField("mm:ss", text: binding).textFieldStyle(.roundedBorder)
            Button("Use current time") { binding.wrappedValue = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), sample.position) }
        }.disabled(sending != nil)
    }
    private func submit() {
        guard !sent, sending == nil else { return }
        guard let startTime = IntroDBSubmission.time(start), let endTime = IntroDBSubmission.time(end) else {
            response = "Enter seconds or a time such as 1:24.500."
            return
        }
        guard let key = SourceCredentialVault.read(destination.credentialID), !key.isEmpty else {
            response = IntroDBSubmission.Failure.noAccount.localizedDescription
            return
        }
        let segment = kind
        sending = Task { @MainActor in
            defer { sending = nil }
            guard !Task.isCancelled, IntroDBSubmission.Destination.current == destination,
                  SkipSourceStore.shared.settings.introDBSubmissionEnabled == true,
                  PlayerBridge.shared.telemetry?.sessionID == sample.sessionID,
                  PlayerBridge.shared.nowPlaying.flatMap(IntroDBSubmission.Episode.init(identity:)) == episode else { return }
            do {
                try await IntroDBSubmission().submit(episode, kind: segment, start: startTime, end: endTime,
                                                     duration: sample.duration, base: destination.base, key: key)
                guard !Task.isCancelled else { return }
                sent = true; response = "Timestamps submitted."
            } catch {
                guard !Task.isCancelled else { return }
                response = (error as? IntroDBSubmission.Failure)?.localizedDescription ?? "Couldn’t confirm the submission."
            }
        }
    }
}

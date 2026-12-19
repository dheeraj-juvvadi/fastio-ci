import AppKit
import Combine
import SwiftUI

/// Placing this row in Playback settings does not open a listener.
struct PhoneRemoteSettingsRow: View {
    @State private var presented = false

    var body: some View {
        SettingsNavigationRow(title: "Phone remote",
                              subtitle: "Pair with a QR code on your local network.",
                              systemImage: "iphone") { presented = true }
            .sheet(isPresented: $presented) { PhoneRemoteSheet() }
    }
}

struct PhoneRemoteSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var remote = PhoneRemoteController()

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                Text("Phone remote").font(FFont.page).accessibilityAddTraits(.isHeader)
                Spacer()
                Droplet(icon: "xmark", size: 32, accessibilityTitle: "Close and stop phone remote", action: close)
            }
            contents
        }
        .font(FFont.body)
        .foregroundStyle(Theme.ink)
        .padding(24)
        .frame(width: 492, alignment: .leading)
        .background(Theme.canvas)
        .environment(\.flatControls, true)
        .onExitCommand(perform: close)
        .onDisappear { remote.stop() }
        .onReceive(Settings.shared.$activeProfileID.removeDuplicates().dropFirst()) { _ in close() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in close() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in close() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in remote.stop() }
    }

    @ViewBuilder private var contents: some View {
        switch remote.phase {
        case .off:
            setup()
        case .ended(let message):
            setup(message: message)
        case .starting:
            ProgressView("Opening a local connection…").controlSize(.small)
            stopButton
        case .scanning:
            HStack(alignment: .center, spacing: 24) {
                if let image = remote.qrCode {
                    Image(image, scale: 1, label: Text("One-time pairing QR code"))
                        .interpolation(.none).resizable().frame(width: 184, height: 184)
                        .padding(24).background(.white, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityHint("Scan with your phone’s camera. The code expires in 90 seconds.")
                }
                VStack(alignment: .leading, spacing: 12) {
                    Text("Scan on your phone").font(FFont.section.weight(.semibold))
                    detail("Use the camera on a phone connected to this network. Open the link and tap Pair.")
                    Text("Expires in \(remote.secondsLeft)s")
                        .monospacedDigit().foregroundStyle(Theme.ink2)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            stopButton
        case .verifying(let digits):
            detail("Check the four digits on your phone. Allow control only if they match.")
            Text(digits).font(.system(size: 54, weight: .medium, design: .monospaced))
                .tracking(6)
                .accessibilityLabel("Pairing digits " + digits.map { String($0) }.joined(separator: " "))
            HStack(spacing: 12) {
                PillButton(title: "Decline", height: 36, action: remote.stop)
                Spacer()
                PillButton(title: "Allow control", height: 36, isOn: true, action: remote.approve)
            }
        case .connected:
            HStack(spacing: 8) {
                Circle().fill(Theme.lamp).frame(width: 8, height: 8).accessibilityHidden(true)
                Text("Phone connected").font(FFont.section.weight(.semibold))
            }
            detail("Your phone can pause, resume and skip 10 seconds. Keep this sheet open. Closing it disconnects the phone and leaves playback alone.")
            stopButton
        }
    }

    private func setup(message: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if let message {
                Text(message).font(FFont.body.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            } else {
                detail("Play a film or episode in Fastio. Scan the QR code with a phone on the same network, then approve it here.")
            }
            detail("Use a trusted private network. The local connection is unencrypted and ends when you close this sheet.")
            PillButton(title: "Show QR Code", icon: "qrcode", height: 36, isOn: true, action: remote.start)
        }
    }

    private func detail(_ text: String) -> some View {
        Text(text).foregroundStyle(Theme.ink2).fixedSize(horizontal: false, vertical: true)
    }

    private var stopButton: some View {
        PillButton(title: "Stop remote", height: 36, action: remote.stop)
    }

    private func close() {
        remote.stop()
        dismiss()
    }
}

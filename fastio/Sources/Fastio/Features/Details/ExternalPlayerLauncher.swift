import AppKit
import Combine
import UniformTypeIdentifiers

@MainActor
final class ExternalPlayerLauncher: ObservableObject {
    static let shared = ExternalPlayerLauncher()
    @Published private(set) var errorMessage: String?

    func chooseApplication() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        guard panel.runModal() == .OK, let applicationURL = panel.url else { return }
        var selection = Settings.shared.streamSelection
        selection.externalPlayerApplicationPath = applicationURL.path
        Settings.shared.streamSelection = selection
    }

    func open(_ link: URL) {
        errorMessage = nil
        guard let path = Settings.shared.streamSelection.externalPlayerApplicationPath else {
            if NSWorkspace.shared.open(link) {
                ForYouHost.shared.externalPlayback(active: true)
                PlayerBridge.shared.stop()
            } else {
                errorMessage = "No application can open this stream."
            }
            return
        }
        let applicationURL = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else {
            errorMessage = "The selected player is unavailable. Choose another application in Streams settings."
            return
        }
        ForYouHost.shared.externalPlayback(active: true)
        Task {
            do {
                let application = try await NSWorkspace.shared.open([link], withApplicationAt: applicationURL,
                                                                    configuration: NSWorkspace.OpenConfiguration())
                ForYouHost.shared.externalPlayback(active: !application.isTerminated, application: application)
                PlayerBridge.shared.stop()
            } catch {
                ForYouHost.shared.externalPlayback(active: false)
                errorMessage = "Could not open the selected player. Check the application in Streams settings."
            }
        }
    }
}

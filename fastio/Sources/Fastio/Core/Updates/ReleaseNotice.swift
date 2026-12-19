import SwiftUI

/// Manual builds have no configured feed and do not start a network request.
struct ReleaseNotice: View {
    let showDetails: () -> Void
    @AppStorage("fastio.releaseAudience") private var audience = UpdateAudience.stable
    @AppStorage("fastio.dismissedReleaseBuild") private var dismissed = 0
    @State private var candidate: FastioRelease?
    static func shouldPresent(_ build: Int, installed: Int, dismissed: Int) -> Bool {
        build > installed && build > dismissed
    }

    var body: some View {
        Group {
            if let candidate, let installed = Int(AppVersion.build),
               Self.shouldPresent(candidate.build, installed: installed, dismissed: dismissed) {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.down.circle")
                    Text("Fastio \(candidate.version) is available").font(.headline)
                    Spacer()
                    Button("Release details", action: showDetails)
                    Button { dismissed = candidate.build } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Dismiss this release")
                }
                .padding(12).background(.bar)
            }
        }
        .task(id: audience) {
            candidate = nil
            guard let url = FastioReleaseFeed.trustedURL(Bundle.main.object(forInfoDictionaryKey: "FastioReleaseFeedURL") as? String),
                  let data = try? await FastioReleaseFeed.fetch(url),
                  let matches = try? FastioReleaseFeed.releases(in: data, audience: audience,
                      os: ProcessInfo.processInfo.operatingSystemVersion, architecture: FastioReleaseFeed.architecture),
                  !Task.isCancelled else { return }
            candidate = matches.first
        }
    }
}

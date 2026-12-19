import SwiftUI

struct ProfileAvatarOption: Identifiable {
    let id: String
    let name: String
    let url: URL
    let color: String?

    private struct Row: Decodable {
        let id: String
        let display_name: String?
        let storage_path: String?
        let is_active: Bool?
        let category: String?
        let sort_order: Int?
        let bg_color: String?
    }

    static func decode(_ data: Data, base: URL) throws -> [Self] {
        let bucket = base.appending(path: "storage/v1/object/public/avatars")
        var seen = Set<String>()
        return try JSONDecoder().decode([Row].self, from: data)
            .sorted { ($0.category ?? "", $0.sort_order ?? 0, $0.id) < ($1.category ?? "", $1.sort_order ?? 0, $1.id) }
            .compactMap { row in
                guard row.is_active != false, !row.id.isEmpty, let path = row.storage_path, !path.isEmpty else { return nil }
                let url: URL
                if let absolute = ProfileAssetURL.validated(path), let absoluteURL = URL(string: absolute) { url = absoluteURL }
                else {
                    let components = path.split(separator: "/")
                    guard !path.contains(":"), !components.contains(".."), !path.hasPrefix("/"),
                          !components.isEmpty, base.scheme == "https" else { return nil }
                    url = bucket.appending(path: path)
                }
                guard seen.insert(row.id).inserted else { return nil }
                let displayName = row.display_name ?? ""
                return Self(id: row.id, name: displayName.isEmpty ? row.id : displayName,
                            url: url, color: row.bg_color)
            }
    }
}

struct ProfileAvatarCatalog: View {
    let selectedID: String?
    let select: (ProfileAvatarOption) -> Void

    @State private var items: [ProfileAvatarOption] = []
    @State private var error = false
    @State private var loading = true
    @State private var attempt = 0

    var body: some View {
        Group {
            if loading {
                ProgressView("Loading avatars").controlSize(.small)
            } else if error {
                PillButton(title: "Retry loading avatars", icon: "arrow.clockwise", height: 32) { attempt += 1 }
            } else if items.isEmpty {
                Text("No catalog avatars available.").font(FFont.caption).foregroundStyle(Theme.ink2)
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 10) {
                        ForEach(items) { avatar in
                            Button {
                                select(avatar)
                            } label: {
                                AsyncImage(url: avatar.url) { image in
                                    image.resizable().scaledToFill()
                                } placeholder: {
                                    Image(systemName: "person.fill").foregroundStyle(Theme.ink2)
                                }
                                .frame(width: 54, height: 54)
                                .background(Color(hex: avatar.color ?? "#504840"))
                                .clipShape(Circle())
                                .overlay(Circle().strokeBorder(Theme.ink, lineWidth: selectedID == avatar.id ? 2 : 0))
                            }
                            .buttonStyle(.plain).help(avatar.name)
                            .accessibilityLabel(avatar.name)
                            .accessibilityAddTraits(selectedID == avatar.id ? .isSelected : [])
                        }
                    }.padding(2)
                }
            }
        }
        .task(id: attempt) {
            loading = true
            do {
                let config = await BackendConfiguration.shared.current()
                guard let base = URL(string: config.normalizedBackendURL) else { throw URLError(.badURL) }
                let data = try await SupabaseClient.shared.rpc("get_avatar_catalog",
                    accessToken: await AuthStore.shared.currentAccessToken())
                let decoded = try ProfileAvatarOption.decode(data, base: base)
                try Task.checkCancellation()
                items = decoded
                error = false
            } catch {
                guard !Task.isCancelled else { return }
                self.error = true
            }
            loading = false
        }
    }
}

import SwiftUI

/// The public GitHub list can be read without sending a Fastio account or provider key.
struct UpstreamContributor: Decodable, Identifiable {
    let id: Int
    let login: String
    let contributions: Int

    var profile: URL {
        URL(string: "https://github.com")!.appendingPathComponent(login)
    }
}

struct UpstreamContributors: View {
    @State private var entries: [UpstreamContributor] = []
    @State private var page = 1
    @State private var exhausted = false
    @State private var request: Int?
    @State private var failed = false
    private let pageSize = 30

    var body: some View {
        SettingsSection(title: "Nuvio Desktop contributors") {
            SettingsGroup {
                ForEach(entries) { entry in
                    Link(destination: entry.profile) {
                        HStack {
                            Text(entry.login)
                            Spacer()
                            Text("\(entry.contributions) commits").foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 8)
                    }
                }
                if failed { Text("GitHub couldn’t load this page.").padding(.horizontal, 16) }
                if !exhausted {
                    Button(failed ? "Retry" : entries.isEmpty ? "Show contributors" : "Load more contributors") {
                        request = page
                    }
                    .padding(12).disabled(request != nil)
                } else if entries.isEmpty {
                    Text("No contributors listed.").padding(12)
                }
            }
        }
        .task(id: request) {
            guard let pageNumber = request else { return }
            failed = false
            defer { if !Task.isCancelled { request = nil } }
            do {
                let endpoint = URL(string: "https://api.github.com/repos/NuvioMedia/NuvioDesktop/contributors?per_page=\(pageSize)&page=\(pageNumber)")!
                var query = URLRequest(url: endpoint)
                query.setValue("Fastio", forHTTPHeaderField: "User-Agent")
                let (data, response) = try await URLSession.shared.data(for: query)
                guard let response = response as? HTTPURLResponse, response.statusCode == 200 else { throw URLError(.badServerResponse) }
                let rows = try JSONDecoder().decode([UpstreamContributor].self, from: data)
                try Task.checkCancellation()
                var seen = Set(entries.map(\.id))
                entries.append(contentsOf: rows.filter { seen.insert($0.id).inserted })
                exhausted = rows.count < pageSize
                page = pageNumber + 1
            } catch { if !Task.isCancelled { failed = true } }
        }
    }
}

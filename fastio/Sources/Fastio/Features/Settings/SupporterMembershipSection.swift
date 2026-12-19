import SwiftUI

struct SupporterMembership: Decodable {
    var status: String?
    var tier: String?
    var provider_connected: Bool?
    var supporter_since: String?
    var has_active_grant: Bool?
    var has_lifetime_grant: Bool?
    var subscription_access_active: Bool?
    var cancels_at_period_end: Bool?
    var current_period_end: String?
    var provider: String?

    var label: String {
        if status == "active" {
            switch tier {
            case "SUPPORTER_PLUS": return "Supporter Plus"
            case "SUPPORTER": return "Supporter"
            default: break
            }
        }
        return provider_connected == true ? "Connected · no active membership" : "No active membership"
    }
    static func decode(_ data: Data) throws -> Self {
        try JSONDecoder().decode([Self].self, from: data).first ?? Self()
    }
}

struct SupporterMembershipSection: View {
    @ObservedObject private var auth = AuthStore.shared
    @State private var attempt = 0
    @State private var overview: SupporterMembership?
    @State private var failed = false
    private var user: String? { auth.state.isAnonymous ? nil : auth.state.userId }

    var body: some View {
        SettingsSection(title: "Nuvio supporter membership") {
            SettingsGroup {
                if user == nil {
                    SettingsInfoRow(text: "Sign in to your account to check membership.", symbol: "person")
                } else if let overview {
                    SettingsInfoRow(text: overview.label, symbol: "heart")
                    if overview.has_active_grant == true && overview.has_lifetime_grant == true {
                        SettingsInfoRow(text: "Lifetime supporter access")
                    }
                    if let since = overview.supporter_since {
                        SettingsInfoRow(text: "Supporter since " + String(since.prefix(10)))
                    }
                    if overview.subscription_access_active == true, overview.cancels_at_period_end == true, let date = overview.current_period_end {
                        SettingsInfoRow(text: "Subscription ends " + String(date.prefix(10)))
                    }
                    if overview.provider?.lowercased() == "patreon", overview.provider_connected == true {
                        Link("Manage Patreon membership", destination: URL(string: "https://www.patreon.com/settings/memberships")!).padding(12)
                    }
                    Button("Refresh membership") { attempt += 1 }.padding(12)
                } else if failed {
                    SettingsInfoRow(text: "Membership could not be loaded.")
                    Button("Retry") { attempt += 1 }.padding(12)
                } else { ProgressView("Checking membership").padding(12) }
            }
        }
        .task(id: "\(user ?? "")/\(attempt)") {
            overview = nil
            failed = false
            guard let owner = user else { return }
            do {
                guard let token = await auth.currentAccessToken(), !Task.isCancelled, owner == user else { throw URLError(.userAuthenticationRequired) }
                let data = try await SupabaseClient.shared.rpc("get_my_membership_overview", accessToken: token)
                let result = try SupporterMembership.decode(data)
                guard !Task.isCancelled, owner == user else { return }
                overview = result
            } catch { if !Task.isCancelled && owner == user { failed = true } }
        }
    }
}

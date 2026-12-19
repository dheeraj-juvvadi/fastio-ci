import SwiftUI

// MARK: - Profile avatars and asset URLs
//
// Source parity (`ProfileEditScreen.kt`): a profile may carry an image avatar
// and a background image, both remote URLs offered by the account service.
// Local profiles keep the emoji + colour pair. Both surfaces render through
// `ProfileAvatarView` so the rail, the launch picker, the switcher and the
// management grid can never drift apart.

enum ProfileAssetURL {
    /// The source only accepts absolute https URLs for avatars and backgrounds;
    /// anything else silently falls back to the emoji/colour preview, so a
    /// malformed paste never blanks the tile.
    static func validated(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https",
              let host = url.host, host.contains(".") else { return nil }
        return trimmed
    }

    /// Message for the editor's inline validation hint; nil when the field is
    /// empty or valid.
    static func validationMessage(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return validated(trimmed) == nil ? "Enter an absolute https image URL." : nil
    }
}

struct ProfileAvatarView: View {
    let profile: Profile
    var size: CGFloat = 64
    private var color: Color { Color(hex: profile.avatarColorHex) }

    var body: some View {
        ZStack {
            Circle().fill(LinearGradient(colors: [color.opacity(0.70), color.opacity(0.28)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
            if let raw = profile.avatarURL,
               let url = URL(string: raw) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        fallback
                    }
                }
                .clipShape(Circle())
            } else {
                fallback
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityLabel(Text(profile.name))
    }

    @ViewBuilder
    private var fallback: some View {
        Text(profile.avatarEmoji.isEmpty ? String(profile.name.prefix(1)).uppercased() : profile.avatarEmoji)
            .font(.system(size: size * 0.49, weight: .semibold, design: .rounded))
            .foregroundStyle(Theme.ink)
    }
}

/// Countdown label shown while a profile is locked out after repeated wrong
/// PINs. Renders nothing when the profile is free to unlock.
struct ProfileLockoutLabel: View {
    let until: Date?

    var body: some View {
        if let until, until > Date() {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if until > context.date {
                    Text(Self.text(until: until, now: context.date))
                    .font(FFont.caption.weight(.semibold))
                    .foregroundStyle(Theme.warn)
                }
            }
        }
    }

    static func text(until: Date, now: Date) -> String {
        let remaining = max(0, Int(until.timeIntervalSince(now).rounded(.up)))
        let minutes = remaining / 60
        let seconds = remaining % 60
        return String(format: "Locked %d:%02d", minutes, seconds)
    }
}

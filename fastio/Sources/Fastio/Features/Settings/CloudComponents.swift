import SwiftUI

// The approved Cloud v2 uses a neutral charcoal surface and Fastio's single
// adjustable accent. Keep the dark levels local to this screen.
enum CloudStyle {
    static let canvas = Color(hex: "0A0A0A")
    static let panel = Color(hex: "111111")
    static let block = Color(hex: "1C1C1C")
    static let selected = Color(hex: "242424")
    static let ink = Color(hex: "EDEDED")
    static let secondary = Color(hex: "A1A1A1")
    static let muted = Color(hex: "898989")
    static let hairline = Color.white.opacity(0.075)
    static let body = Font.system(size: 13)
    static let caption = Font.system(size: 12)
    static let small = Font.system(size: 11, design: .monospaced)
    static let mono = Font.system(size: 12, design: .monospaced)
    static let heading = Font.system(size: 20, weight: .semibold)
}

extension View {
    func cloudPanel() -> some View {
        background(CloudStyle.panel, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(CloudStyle.hairline) }
    }
}

struct CloudButton: View {
    enum Style { case primary, secondary, quiet, destructive }
    let title: String
    var icon: String?
    var key: String?
    var style: Style = .secondary
    var small = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: small ? 5 : 7) {
                if let icon {
                    Image(systemName: icon).font(.system(size: small ? 11 : 12, weight: .medium))
                        .accessibilityHidden(true)
                }
                if !title.isEmpty { Text(title).lineLimit(1) }
                if let key {
                    Text(key).font(CloudStyle.small).opacity(0.7)
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(.primary.opacity(0.075), in: RoundedRectangle(cornerRadius: 4))
                        .accessibilityHidden(true)
                }
            }
            .font(small ? CloudStyle.caption : CloudStyle.body)
            .padding(.horizontal, title.isEmpty ? 0 : (small ? 9 : 12))
            .frame(minWidth: small ? 26 : 32, minHeight: small ? 26 : 32)
            .contentShape(Capsule())
        }
        .buttonStyle(CloudButtonFace(style: style))
    }
}

private struct CloudButtonFace: ButtonStyle {
    let style: CloudButton.Style
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    private var foreground: Color {
        switch style {
        case .primary: return CloudStyle.canvas
        case .destructive: return Theme.lamp
        case .secondary: return CloudStyle.ink
        case .quiet: return hovering && enabled ? CloudStyle.ink : CloudStyle.secondary
        }
    }

    func makeBody(configuration: Configuration) -> some View {
        let hot = enabled && hovering
        let base: Color = style == .primary ? CloudStyle.ink : .white.opacity(style == .secondary ? 0.08 : 0)
        return configuration.label
            .foregroundStyle(foreground)
            .background(base, in: Capsule())
            .overlay {
                Capsule().fill(foreground.opacity(configuration.isPressed ? 0.15 : hot ? 0.07 : 0))
                    .allowsHitTesting(false)
            }
            .opacity(enabled ? 1 : 0.5)
            .onHover { if hovering != $0 { hovering = $0 } }
    }
}

struct CloudSegmentButton: View {
    let title: String
    var count: Int?
    let selected: Bool
    var compact = false
    var small = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: compact ? 3 : 6) {
                Text(title).font(small || compact ? CloudStyle.caption : CloudStyle.body)
                if let count { Text(String(count)).font(CloudStyle.small).foregroundStyle(CloudStyle.secondary) }
            }
            .lineLimit(1).fixedSize()
            .padding(.horizontal, compact ? 7 : small ? 9 : 12)
            .frame(height: small ? 23 : 28)
            .foregroundStyle(selected || hovering ? CloudStyle.ink : CloudStyle.secondary)
            .background(.white.opacity(selected ? 0.12 : hovering ? 0.05 : 0), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { if hovering != $0 { hovering = $0 } }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct CloudPoster: View {
    let job: CloudJob
    var width: CGFloat = 28
    var height: CGFloat = 42

    var body: some View {
        Group {
            if let url = job.media.poster {
                CachedImage(url: url, targetSize: CGSize(width: width, height: height), diskOnly: true,
                            placeholder: { fallback }, failure: { fallback })
                    .id(url)
            } else { fallback }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(CloudStyle.hairline) }
        .accessibilityHidden(true)
    }

    private var fallback: some View {
        ZStack {
            CloudStyle.block
            Image(systemName: job.media.show ? "tv" : (job.group == .files ? "doc" : "film"))
                .font(.system(size: min(13, width * 0.5))).foregroundStyle(CloudStyle.secondary)
        }
    }
}

struct CloudBar: View {
    let progress: Double
    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Color.white.opacity(0.09)
                Theme.lamp.frame(width: proxy.size.width * CGFloat(min(1, max(0, progress))))
            }
        }
        .frame(height: 2).clipShape(Capsule()).accessibilityHidden(true)
    }
}

struct CloudFact: View {
    let label: String
    let value: String
    var symbol: String?
    var body: some View {
        HStack(spacing: 8) {
            Text(label).font(CloudStyle.caption).foregroundStyle(CloudStyle.secondary)
                .frame(width: 76, alignment: .leading)
            Text(value).font(CloudStyle.small).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading).help(value)
            if let symbol {
                Image(systemName: symbol).font(CloudStyle.caption).foregroundStyle(CloudStyle.secondary)
            }
        }
        .padding(.horizontal, 4).padding(.vertical, 4)
        .frame(minHeight: 32)
        .overlay(alignment: .top) { CloudStyle.hairline.frame(height: 1) }
        .accessibilityElement(children: .combine)
    }
}

struct CloudPlaceholder: View {
    let title: String
    var message: String?
    var symbol = "cloud"
    var actionTitle: String?
    var action: (() -> Void)?
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 21)).foregroundStyle(CloudStyle.secondary)
            Text(title).font(.system(size: 15, weight: .medium))
            if let message { Text(message).foregroundStyle(CloudStyle.secondary).multilineTextAlignment(.center) }
            if let actionTitle, let action {
                CloudButton(title: actionTitle, style: .primary, action: action)
            }
        }
        .padding(20).frame(maxWidth: .infinity, minHeight: 150, maxHeight: .infinity)
    }
}

struct CloudSkeleton: View {
    var body: some View {
        VStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 18) {
                bar(0.16, height: 14)
                ForEach([0.6, 0.44, 0.7], id: \.self) { value in bar(value, height: 30) }
            }.padding(16).cloudPanel()
            HStack(alignment: .top, spacing: 20) {
                VStack(spacing: 14) {
                    ForEach(0..<3, id: \.self) { _ in
                        HStack(spacing: 12) {
                            RoundedRectangle(cornerRadius: 4).fill(CloudStyle.block).frame(width: 28, height: 42)
                            VStack(spacing: 5) { bar(0.42, height: 10); bar(0.78, height: 8) }
                        }
                    }
                }
                RoundedRectangle(cornerRadius: 16).fill(CloudStyle.panel).frame(maxWidth: 300, minHeight: 120)
            }
        }.accessibilityElement(children: .ignore).accessibilityLabel("Loading Cloud")
    }

    private func bar(_ fraction: Double, height: CGFloat) -> some View {
        GeometryReader { proxy in
            RoundedRectangle(cornerRadius: 6).fill(CloudStyle.block)
                .frame(width: proxy.size.width * CGFloat(fraction))
        }.frame(height: height)
    }
}

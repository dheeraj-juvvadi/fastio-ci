// Nuvio Desktop 0.1.45-beta, GPL-3.0. Fastio adaptation, 26 December 2026.
// See Notices/NuvioDesktop. The service marks belong to their respective owners.
import AppKit
import SwiftUI

struct ServiceNavigationGlyph: View {
    let name: String
    let size: CGFloat

    @ViewBuilder var body: some View {
        switch name {
        case "link":
            Image(systemName: "link").rotationEffect(.degrees(45))
                .font(.system(size: size * 0.76, weight: .bold)).frame(width: size, height: size)
        case "square.grid.2x2.fill":
            Path { path in
                for x in [2, 12] {
                    for y in [2, 12] {
                        let origin = CGPoint(x: CGFloat(x) * size / 24, y: CGFloat(y) * size / 24)
                        let rect = CGRect(origin: origin, size: CGSize(width: size * 0.375, height: size * 0.375))
                        path.addRect(rect)
                        path.addRect(rect.insetBy(dx: size * 0.09, dy: size * 0.09))
                    }
                }
            }
            .fill(style: FillStyle(eoFill: true)).frame(width: size, height: size)
        case "play.fill":
            Path { path in
                path.move(to: CGPoint(x: size * 0.28, y: size * 0.17))
                path.addLine(to: CGPoint(x: size * 0.8, y: size * 0.5))
                path.addLine(to: CGPoint(x: size * 0.28, y: size * 0.83))
                path.closeSubpath()
            }.fill().frame(width: size, height: size)
        case "person.fill":
            Path { path in
                path.addEllipse(in: CGRect(x: size / 3, y: size / 6, width: size / 3, height: size / 3))
                path.move(to: CGPoint(x: size / 6, y: size * 0.84))
                path.addLine(to: CGPoint(x: size / 6, y: size * 0.76))
                path.addCurve(to: CGPoint(x: size * 5 / 6, y: size * 0.76),
                              control1: CGPoint(x: size / 6, y: size * 0.51),
                              control2: CGPoint(x: size * 5 / 6, y: size * 0.51))
                path.addLine(to: CGPoint(x: size * 5 / 6, y: size * 0.84))
                path.closeSubpath()
            }.fill().frame(width: size, height: size)
        default:
            Image(systemName: name).font(.system(size: size * 0.8, weight: .medium))
                .frame(width: size, height: size)
        }
    }
}

enum ServiceBrand: String, CaseIterable {
    case tmdb = "rating_tmdb"
    case mdblist = "mdblist_logo"
    case jellyfin = "jellyfin_logo"
    case emby = "emby_logo"
    case plex = "plex_logo"
    case silo = "silo_logo"
    case trakt = "trakt_tv_favicon"
    case simkl = "simkl_logo_glyph"
    case traktName = "trakt_logo_wordmark"
    case simklName = "simkl_logo_wordmark"
    case introDB = "introdb_favicon"
    case torbox, premiumize

    init(_ provider: MediaServerProvider) {
        switch provider {
        case .jellyfin: self = .jellyfin
        case .emby: self = .emby
        case .plex: self = .plex
        case .silo: self = .silo
        }
    }

    @MainActor private static let images = NSCache<NSString, NSImage>()

    @MainActor var image: NSImage? {
        if let cached = Self.images.object(forKey: rawValue as NSString) { return cached }
        let image: NSImage?
        if let svg {
            image = NSImage(data: Data(svg.utf8))
        } else {
            let ext = [.jellyfin, .introDB, .tmdb].contains(self) ? "png" : "svg"
            image = FontRegistrar.bundledResourceURL(rawValue, ext: ext, subdirectory: "Marks")
                .flatMap { NSImage(contentsOf: $0) }
        }
        guard let image else { return nil }
        Self.images.setObject(image, forKey: rawValue as NSString)
        return image
    }

    // Original vector path data from composeResources/drawable. A local SVG
    // wrapper lets AppKit render the Android vector assets without a web view.
    private var svg: String? {
        switch self {
        case .emby:
            ##"""
            <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24">
              <path fill="#52B54B" fill-rule="evenodd" d="M11.041 0c-.007 0-1.456 1.43-3.219 3.176L4.615 6.352l.512.513.512.512-2.819 2.791L0 12.961l1.83 1.848c1.006 1.016 2.438 2.46 3.182 3.209l1.351 1.359.508-.496c.28-.273.515-.498.524-.498.008 0 1.266 1.264 2.794 2.808L12.97 24l.187-.182c.23-.225 5.007-4.95 5.717-5.656l.52-.516-.502-.513c-.276-.282-.5-.52-.496-.53.003-.009 1.264-1.26 2.802-2.783 1.538-1.522 2.8-2.776 2.803-2.785.005-.012-3.617-3.684-6.107-6.193L17.65 4.6l-.505.505c-.279.278-.517.501-.53.497-.013-.005-1.27-1.267-2.793-2.805A449.655 449.655 0 0 0 11.041 0zM9.223 7.367c.091.038 7.951 4.608 7.957 4.627.003.013-1.781 1.056-3.965 2.32a999.898 999.898 0 0 1 -3.996 2.307c-.019.006-.026-1.266-.026-4.629 0-3.7.007-4.634.03-4.625Z"/>
              <path fill="#FFFFFF" fill-rule="evenodd" d="M9.223 7.367c.091.038 7.951 4.608 7.957 4.627.003.013-1.781 1.056-3.965 2.32a999.898 999.898 0 0 1 -3.996 2.307c-.019.006-.026-1.266-.026-4.629 0-3.7.007-4.634.03-4.625Z"/>
            </svg>
            """##
        case .plex:
            ##"""
            <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24">
              <path fill="#E5A00D" fill-rule="evenodd" d="M11.643 0H4.68l7.679 12L4.68 24h6.963l7.677-12-7.677-12"/>
            </svg>
            """##
        case .silo:
            ##"""
            <svg xmlns="http://www.w3.org/2000/svg" width="266.2084" height="855.3524" viewBox="0 0 266.2084 855.3524">
              <path fill="#0034FB" fill-rule="evenodd" d="M0.167,24.131 A24.000,24.000 0 0 1 36.167,3.346 L239.822,120.927 A24.000,24.000 0 0 1 239.822,162.496 L36.167,280.077 A24.000,24.000 0 0 1 0.167,259.292 Z"/>
              <path fill="#0034FB" fill-rule="evenodd" d="M0.167,356.350 A27.000,27.000 0 0 1 13.667,332.967 L225.667,210.569 A27.000,27.000 0 0 1 266.167,233.952 L266.167,323.098 A27.000,27.000 0 0 1 252.667,346.481 L40.667,468.879 A27.000,27.000 0 0 1 0.167,445.496 Z M81.167,349.097 A11.000,11.000 0 0 1 86.667,339.571 L168.667,292.228 A11.000,11.000 0 0 1 185.167,301.754 L185.167,330.351 A11.000,11.000 0 0 1 179.667,339.877 L97.667,387.220 A11.000,11.000 0 0 1 81.167,377.694 Z"/>
              <path fill="#F50B4F" fill-rule="evenodd" d="M0.167,547.750 A27.000,27.000 0 0 1 13.667,524.367 L225.667,401.969 A27.000,27.000 0 0 1 266.167,425.352 L266.167,514.498 A27.000,27.000 0 0 1 252.667,537.881 L40.667,660.279 A27.000,27.000 0 0 1 0.167,636.896 Z M81.167,540.497 A11.000,11.000 0 0 1 86.667,530.971 L168.667,483.628 A11.000,11.000 0 0 1 185.167,493.154 L185.167,521.751 A11.000,11.000 0 0 1 179.667,531.277 L97.667,578.620 A11.000,11.000 0 0 1 81.167,569.094 Z"/>
              <path fill="#FA7604" fill-rule="evenodd" d="M0.167,739.150 A27.000,27.000 0 0 1 13.667,715.767 L225.667,593.369 A27.000,27.000 0 0 1 266.167,616.752 L266.167,705.898 A27.000,27.000 0 0 1 252.667,729.281 L40.667,851.679 A27.000,27.000 0 0 1 0.167,828.296 Z M81.167,731.897 A11.000,11.000 0 0 1 86.667,722.371 L168.667,675.028 A11.000,11.000 0 0 1 185.167,684.554 L185.167,713.151 A11.000,11.000 0 0 1 179.667,722.677 L97.667,770.020 A11.000,11.000 0 0 1 81.167,760.494 Z"/>
            </svg>
            """##
        default: nil
        }
    }
}

struct ServiceMark: View {
    let mark: ServiceBrand

    var body: some View {
        Group {
            if let image = mark.image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                fallback
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder private var fallback: some View {
        switch mark {
        case .traktName: Text("trakt").font(.system(size: 38, weight: .bold)).tracking(-2)
        case .simklName: Text("SIMKL").font(.system(size: 25, weight: .black)).tracking(1)
        case .simkl: badge("S", "242424")
        case .trakt: badge("trakt", "CC2053")
        case .mdblist: badge("M", "3980CA")
        case .introDB: badge("IDB", "415663")
        case .jellyfin: Image(systemName: "triangle").resizable().scaledToFit().foregroundStyle(Color(hex: "59AADB"))
        case .plex: Image(systemName: "chevron.right").resizable().scaledToFit().foregroundStyle(Color(hex: "E5A00D"))
        case .emby: Image(systemName: "diamond.fill").resizable().scaledToFit().foregroundStyle(Color(hex: "52B54B"))
        case .silo: Image(systemName: "square.3.layers.3d").resizable().scaledToFit().foregroundStyle(Color(hex: "729EFF"))
        case .tmdb:
            VStack(spacing: 0) {
                Text("THE").frame(maxWidth: .infinity, alignment: .leading)
                Text("MOVIE")
                Text("DB").frame(maxWidth: .infinity, alignment: .trailing)
            }
            .font(.system(size: 11, weight: .heavy)).minimumScaleFactor(0.5)
            .foregroundStyle(Color(hex: "60C9BF"))
        case .torbox:
            Image(systemName: "shippingbox.fill").resizable().scaledToFit().foregroundStyle(Color(hex: "44AC8E"))
        case .premiumize:
            Image(systemName: "checkmark").resizable().scaledToFit().foregroundStyle(Color(hex: "F6B900"))
        }
    }

    private func badge(_ value: String, _ color: String) -> some View {
        Text(value).font(.system(size: 24, weight: .black)).minimumScaleFactor(0.3).lineLimit(1)
            .padding(3).frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(.white).background(Color(hex: color), in: RoundedRectangle(cornerRadius: 5))
    }
}

struct ServiceBrandRow: View {
    let mark: ServiceBrand
    let title: String
    let detail: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                ServiceMark(mark: mark).frame(width: 28, height: 28)
                    .frame(width: 42, height: 42)
                    .background(Theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 2) {
                    Text(NuvioText.string(title)).font(NuvioDesktop.font(15)).foregroundStyle(Theme.ink)
                    Text(NuvioText.string(detail)).font(NuvioDesktop.font(14)).foregroundStyle(Theme.ink3)
                }.fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 20).padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.ink.opacity(hovering ? 0.04 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
        .modifier(SettingsRowHighlight(title: title))
    }
}

// Paths adapted from Nuvio Desktop sidebar_library.xml, sidebar_search.xml
// and sidebar_settings.xml, GPL-3.0. Fastio, 2026-12-21. See Notices/NuvioDesktop.
import SwiftUI

/// Keep artwork in vector form at every desktop scale. Build the immutable
/// 24-point outlines once, with the original even-odd fill rule.
struct NuvioTabGlyph: Shape {
    let tab: AppTab

    func path(in rect: CGRect) -> Path {
        let shape: Path
        switch tab {
        case .home: shape = Self.home
        case .search: shape = Self.search
        case .library: shape = Self.library
        case .settings: shape = Self.settings
        default: return Path()
        }
        let scale = min(rect.width, rect.height) / 24
        return shape.applying(CGAffineTransform(translationX: rect.midX - scale * 12, y: rect.midY - scale * 12)
            .scaledBy(x: scale, y: scale))
    }

    private static let home = Path { p in
        p.addLines([CGPoint(x: 10, y: 20), CGPoint(x: 10, y: 14), CGPoint(x: 14, y: 14),
                    CGPoint(x: 14, y: 20), CGPoint(x: 19, y: 20), CGPoint(x: 19, y: 12),
                    CGPoint(x: 22, y: 12), CGPoint(x: 12, y: 3), CGPoint(x: 2, y: 12),
                    CGPoint(x: 5, y: 12), CGPoint(x: 5, y: 20)])
        p.closeSubpath()
    }

    private static let search = Path { p in
        p.addEllipse(in: CGRect(x: 2.4, y: 2.4, width: 16.8, height: 16.8))
        p.addEllipse(in: CGRect(x: 4.8, y: 4.8, width: 12, height: 12))
        var stem = Path()
        stem.move(to: CGPoint(x: 16.65, y: 16.65))
        stem.addLine(to: CGPoint(x: 20.4, y: 20.4))
        // Resolve the ring's counter before joining the stem. Filling three
        // overlapping outlines with even-odd punches a notch at the join.
        p = p.union(stem.strokedPath(StrokeStyle(lineWidth: 2.4, lineCap: .round)), eoFill: true)
    }

    private static let library = Path { p in
        p.move(to: .init(x: 8.50989, y: 2.00001))
        p.addLine(to: .init(x: 15.49, y: 2.00001))
        p.addCurve(to: .init(x: 16.0565, y: 2.01515), control1: .init(x: 15.7225, y: 1.99995), control2: .init(x: 15.9007, y: 1.99991))
        p.addCurve(to: .init(x: 18.4556, y: 3.68678), control1: .init(x: 17.1643, y: 2.12352), control2: .init(x: 18.0711, y: 2.78958))
        p.addLine(to: .init(x: 5.54428, y: 3.68678))
        p.addCurve(to: .init(x: 7.94337, y: 2.01515), control1: .init(x: 5.92879, y: 2.78958), control2: .init(x: 6.83555, y: 2.12352))
        p.addCurve(to: .init(x: 8.50989, y: 2.00001), control1: .init(x: 8.09917, y: 1.99991), control2: .init(x: 8.27741, y: 1.99995))
        p.closeSubpath()
        p.move(to: .init(x: 6.31052, y: 4.72312))
        p.addCurve(to: .init(x: 3.3991, y: 6.67691), control1: .init(x: 4.91989, y: 4.72312), control2: .init(x: 3.77963, y: 5.56287))
        p.addCurve(to: .init(x: 3.37629, y: 6.74693), control1: .init(x: 3.39117, y: 6.70013), control2: .init(x: 3.38356, y: 6.72348))
        p.addCurve(to: .init(x: 4.60827, y: 6.49382), control1: .init(x: 3.77444, y: 6.62636), control2: .init(x: 4.18881, y: 6.54759))
        p.addCurve(to: .init(x: 8.64002, y: 6.35547), control1: .init(x: 5.68865, y: 6.35531), control2: .init(x: 7.05399, y: 6.35538))
        p.addLine(to: .init(x: 8.75846, y: 6.35547))
        p.addLine(to: .init(x: 15.5321, y: 6.35547))
        p.addCurve(to: .init(x: 19.5639, y: 6.49382), control1: .init(x: 17.1181, y: 6.35538), control2: .init(x: 18.4835, y: 6.35531))
        p.addCurve(to: .init(x: 20.7958, y: 6.74693), control1: .init(x: 19.9833, y: 6.54759), control2: .init(x: 20.3977, y: 6.62636))
        p.addCurve(to: .init(x: 20.773, y: 6.67691), control1: .init(x: 20.7886, y: 6.72348), control2: .init(x: 20.781, y: 6.70013))
        p.addCurve(to: .init(x: 17.8616, y: 4.72312), control1: .init(x: 20.3925, y: 5.56287), control2: .init(x: 19.2522, y: 4.72312))
        p.addLine(to: .init(x: 6.31052, y: 4.72312))
        p.closeSubpath()
        p.move(to: .init(x: 8.67239, y: 7.54204))
        p.addLine(to: .init(x: 15.3276, y: 7.54204))
        p.addCurve(to: .init(x: 21.3377, y: 8.52887), control1: .init(x: 18.7024, y: 7.54204), control2: .init(x: 20.3898, y: 7.54204))
        p.addCurve(to: .init(x: 21.6165, y: 14.0896), control1: .init(x: 22.2855, y: 9.5157), control2: .init(x: 22.0625, y: 11.0403))
        p.addLine(to: .init(x: 21.1935, y: 16.9811))
        p.addCurve(to: .init(x: 19.7717, y: 21.284), control1: .init(x: 20.8437, y: 19.3724), control2: .init(x: 20.6689, y: 20.568))
        p.addCurve(to: .init(x: 14.9046, y: 22), control1: .init(x: 18.8745, y: 22), control2: .init(x: 17.5512, y: 22))
        p.addLine(to: .init(x: 9.09536, y: 22))
        p.addCurve(to: .init(x: 4.22834, y: 21.284), control1: .init(x: 6.44881, y: 22), control2: .init(x: 5.12553, y: 22))
        p.addCurve(to: .init(x: 2.80648, y: 16.9811), control1: .init(x: 3.33115, y: 20.568), control2: .init(x: 3.15626, y: 19.3724))
        p.addLine(to: .init(x: 2.38351, y: 14.0896))
        p.addCurve(to: .init(x: 2.66232, y: 8.52887), control1: .init(x: 1.93748, y: 11.0403), control2: .init(x: 1.71447, y: 9.5157))
        p.addCurve(to: .init(x: 8.67239, y: 7.54204), control1: .init(x: 3.61017, y: 7.54204), control2: .init(x: 5.29758, y: 7.54204))
        p.closeSubpath()
        p.move(to: .init(x: 8, y: 18.0001))
        p.addCurve(to: .init(x: 8.83333, y: 17.2501), control1: .init(x: 8, y: 17.5859), control2: .init(x: 8.3731, y: 17.2501))
        p.addLine(to: .init(x: 15.1667, y: 17.2501))
        p.addCurve(to: .init(x: 16, y: 18.0001), control1: .init(x: 15.6269, y: 17.2501), control2: .init(x: 16, y: 17.5859))
        p.addCurve(to: .init(x: 15.1667, y: 18.7502), control1: .init(x: 16, y: 18.4144), control2: .init(x: 15.6269, y: 18.7502))
        p.addLine(to: .init(x: 8.83333, y: 18.7502))
        p.addCurve(to: .init(x: 8, y: 18.0001), control1: .init(x: 8.3731, y: 18.7502), control2: .init(x: 8, y: 18.4144))
        p.closeSubpath()
    }

    private static let settings = Path { p in
        p.move(to: .init(x: 14.2788, y: 2.15224))
        p.addCurve(to: .init(x: 12.5, y: 2), control1: .init(x: 13.9085, y: 2), control2: .init(x: 13.439, y: 2))
        p.addCurve(to: .init(x: 10.7212, y: 2.15224), control1: .init(x: 11.561, y: 2), control2: .init(x: 11.0915, y: 2))
        p.addCurve(to: .init(x: 9.63056, y: 3.23463), control1: .init(x: 10.2274, y: 2.35523), control2: .init(x: 9.83509, y: 2.74458))
        p.addCurve(to: .init(x: 9.48635, y: 4.09799), control1: .init(x: 9.53719, y: 3.45834), control2: .init(x: 9.50065, y: 3.7185))
        p.addCurve(to: .init(x: 8.69017, y: 5.45093), control1: .init(x: 9.46534, y: 4.65568), control2: .init(x: 9.17716, y: 5.17189))
        p.addCurve(to: .init(x: 7.11149, y: 5.45876), control1: .init(x: 8.20318, y: 5.72996), control2: .init(x: 7.60864, y: 5.71954))
        p.addCurve(to: .init(x: 6.28599, y: 5.15102), control1: .init(x: 6.77318, y: 5.2813), control2: .init(x: 6.52789, y: 5.18262))
        p.addCurve(to: .init(x: 4.79616, y: 5.5472), control1: .init(x: 5.75609, y: 5.08178), control2: .init(x: 5.22018, y: 5.22429))
        p.addCurve(to: .init(x: 3.7739, y: 6.99993), control1: .init(x: 4.47814, y: 5.78938), control2: .init(x: 4.24339, y: 6.1929))
        p.addCurve(to: .init(x: 3.01735, y: 8.60491), control1: .init(x: 3.30441, y: 7.80697), control2: .init(x: 3.06967, y: 8.21048))
        p.addCurve(to: .init(x: 3.41655, y: 10.0835), control1: .init(x: 2.94758, y: 9.1308), control2: .init(x: 3.09118, y: 9.66266))
        p.addCurve(to: .init(x: 4.0977, y: 10.639), control1: .init(x: 3.56506, y: 10.2756), control2: .init(x: 3.77377, y: 10.437))
        p.addCurve(to: .init(x: 4.88029, y: 12), control1: .init(x: 4.57391, y: 10.936), control2: .init(x: 4.88032, y: 11.4419))
        p.addCurve(to: .init(x: 4.0977, y: 13.3608), control1: .init(x: 4.88026, y: 12.5581), control2: .init(x: 4.57386, y: 13.0639))
        p.addCurve(to: .init(x: 3.41645, y: 13.9165), control1: .init(x: 3.77372, y: 13.5629), control2: .init(x: 3.56497, y: 13.7244))
        p.addCurve(to: .init(x: 3.01725, y: 15.395), control1: .init(x: 3.09108, y: 14.3373), control2: .init(x: 2.94749, y: 14.8691))
        p.addCurve(to: .init(x: 3.7738, y: 17), control1: .init(x: 3.06957, y: 15.7894), control2: .init(x: 3.30432, y: 16.193))
        p.addCurve(to: .init(x: 4.79606, y: 18.4527), control1: .init(x: 4.24329, y: 17.807), control2: .init(x: 4.47804, y: 18.2106))
        p.addCurve(to: .init(x: 6.28589, y: 18.8489), control1: .init(x: 5.22008, y: 18.7756), control2: .init(x: 5.75599, y: 18.9181))
        p.addCurve(to: .init(x: 7.11133, y: 18.5412), control1: .init(x: 6.52778, y: 18.8173), control2: .init(x: 6.77305, y: 18.7186))
        p.addCurve(to: .init(x: 8.69012, y: 18.549), control1: .init(x: 7.60852, y: 18.2804), control2: .init(x: 8.2031, y: 18.27))
        p.addCurve(to: .init(x: 9.48635, y: 19.9021), control1: .init(x: 9.17714, y: 18.8281), control2: .init(x: 9.46533, y: 19.3443))
        p.addCurve(to: .init(x: 9.63056, y: 20.7654), control1: .init(x: 9.50065, y: 20.2815), control2: .init(x: 9.53719, y: 20.5417))
        p.addCurve(to: .init(x: 10.7212, y: 21.8478), control1: .init(x: 9.83509, y: 21.2554), control2: .init(x: 10.2274, y: 21.6448))
        p.addCurve(to: .init(x: 12.5, y: 22), control1: .init(x: 11.0915, y: 22), control2: .init(x: 11.561, y: 22))
        p.addCurve(to: .init(x: 14.2788, y: 21.8478), control1: .init(x: 13.439, y: 22), control2: .init(x: 13.9085, y: 22))
        p.addCurve(to: .init(x: 15.3694, y: 20.7654), control1: .init(x: 14.7726, y: 21.6448), control2: .init(x: 15.1649, y: 21.2554))
        p.addCurve(to: .init(x: 15.5137, y: 19.902), control1: .init(x: 15.4628, y: 20.5417), control2: .init(x: 15.4994, y: 20.2815))
        p.addCurve(to: .init(x: 16.3098, y: 18.549), control1: .init(x: 15.5347, y: 19.3443), control2: .init(x: 15.8228, y: 18.8281))
        p.addCurve(to: .init(x: 17.8886, y: 18.5412), control1: .init(x: 16.7968, y: 18.2699), control2: .init(x: 17.3914, y: 18.2804))
        p.addCurve(to: .init(x: 18.714, y: 18.8488), control1: .init(x: 18.2269, y: 18.7186), control2: .init(x: 18.4721, y: 18.8172))
        p.addCurve(to: .init(x: 20.2038, y: 18.4527), control1: .init(x: 19.2439, y: 18.9181), control2: .init(x: 19.7798, y: 18.7756))
        p.addCurve(to: .init(x: 21.2261, y: 16.9999), control1: .init(x: 20.5219, y: 18.2105), control2: .init(x: 20.7566, y: 17.807))
        p.addCurve(to: .init(x: 21.9827, y: 15.395), control1: .init(x: 21.6956, y: 16.1929), control2: .init(x: 21.9303, y: 15.7894))
        p.addCurve(to: .init(x: 21.5835, y: 13.9164), control1: .init(x: 22.0524, y: 14.8691), control2: .init(x: 21.9088, y: 14.3372))
        p.addCurve(to: .init(x: 20.9022, y: 13.3608), control1: .init(x: 21.4349, y: 13.7243), control2: .init(x: 21.2262, y: 13.5628))
        p.addCurve(to: .init(x: 20.1197, y: 11.9999), control1: .init(x: 20.4261, y: 13.0639), control2: .init(x: 20.1197, y: 12.558))
        p.addCurve(to: .init(x: 20.9022, y: 10.6392), control1: .init(x: 20.1197, y: 11.4418), control2: .init(x: 20.4261, y: 10.9361))
        p.addCurve(to: .init(x: 21.5836, y: 10.0835), control1: .init(x: 21.2263, y: 10.4371), control2: .init(x: 21.435, y: 10.2757))
        p.addCurve(to: .init(x: 21.9828, y: 8.60497), control1: .init(x: 21.9089, y: 9.66273), control2: .init(x: 22.0525, y: 9.13087))
        p.addCurve(to: .init(x: 21.2262, y: 7), control1: .init(x: 21.9304, y: 8.21055), control2: .init(x: 21.6957, y: 7.80703))
        p.addCurve(to: .init(x: 20.2039, y: 5.54727), control1: .init(x: 20.7567, y: 6.19297), control2: .init(x: 20.522, y: 5.78945))
        p.addCurve(to: .init(x: 18.7141, y: 5.15109), control1: .init(x: 19.7799, y: 5.22436), control2: .init(x: 19.244, y: 5.08185))
        p.addCurve(to: .init(x: 17.8887, y: 5.4588), control1: .init(x: 18.4722, y: 5.18269), control2: .init(x: 18.2269, y: 5.28136))
        p.addCurve(to: .init(x: 16.3099, y: 5.45096), control1: .init(x: 17.3915, y: 5.71959), control2: .init(x: 16.7969, y: 5.73002))
        p.addCurve(to: .init(x: 15.5136, y: 4.09794), control1: .init(x: 15.8229, y: 5.17191), control2: .init(x: 15.5347, y: 4.65566))
        p.addCurve(to: .init(x: 15.3694, y: 3.23463), control1: .init(x: 15.4993, y: 3.71848), control2: .init(x: 15.4628, y: 3.45833))
        p.addCurve(to: .init(x: 14.2788, y: 2.15224), control1: .init(x: 15.1649, y: 2.74458), control2: .init(x: 14.7726, y: 2.35523))
        p.closeSubpath()
        p.move(to: .init(x: 12.5, y: 15))
        p.addCurve(to: .init(x: 15.5228, y: 12), control1: .init(x: 14.1695, y: 15), control2: .init(x: 15.5228, y: 13.6569))
        p.addCurve(to: .init(x: 12.5, y: 9), control1: .init(x: 15.5228, y: 10.3431), control2: .init(x: 14.1695, y: 9))
        p.addCurve(to: .init(x: 9.47716, y: 12), control1: .init(x: 10.8305, y: 9), control2: .init(x: 9.47716, y: 10.3431))
        p.addCurve(to: .init(x: 12.5, y: 15), control1: .init(x: 9.47716, y: 13.6569), control2: .init(x: 10.8305, y: 15))
        p.closeSubpath()
    }
}

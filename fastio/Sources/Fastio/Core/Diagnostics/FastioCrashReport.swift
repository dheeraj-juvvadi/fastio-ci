import Foundation
import CryptoKit
import MetricKit

/// This is the entire wire schema. Raw MetricKit dictionaries, strings from
/// exception reasons, player logs and system diagnostic files are never sent.
struct FastioCrashReport: Codable, Equatable, Sendable {
    struct Frame: Codable, Equatable, Sendable {
        let imageUUID: UUID
        let offset: UInt32
    }
    private(set) var schema: Int = 1
    let reportID: UUID
    let appVersion: String?
    let appBuild: String?
    let architecture: String?
    let osVersion: String?
    let signal: Int?
    let exceptionType: Int?
    let frames: [Frame]

    static func numberTag(_ raw: String) -> String? {
        guard !raw.isEmpty, raw.utf8.count <= 24,
              raw.range(of: ##"\A[0-9]{1,8}(\.[0-9]{1,8}){0,3}\z"##, options: .regularExpression) != nil else { return nil }
        return raw
    }

    static func parseFrames(_ data: Data) -> [Frame] {
        guard data.count <= 4_000_000,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stacks = object["callStacks"] as? [[String: Any]],
              let crash = stacks.first(where: { $0["threadAttributed"] as? Bool == true }),
              let roots = crash["callStackRootFrames"] as? [[String: Any]] else { return [] }
        var frames: [Frame] = []
        func visit(_ node: [String: Any], depth: Int) {
            guard depth < 128, frames.count < 24 else { return }
            if node["binaryName"] as? String == "fastio",
               let raw = node["binaryUUID"] as? String, let uuid = UUID(uuidString: raw),
               let offset = node["offsetIntoBinaryTextSegment"] as? UInt32 {
                frames.append(Frame(imageUUID: uuid, offset: offset))
            }
            for child in (node["subFrames"] as? [[String: Any]])?.prefix(32) ?? [] {
                visit(child, depth: depth + 1)
            }
        }
        for root in roots.prefix(32) { visit(root, depth: 0) }
        return frames
    }

    init(version: String, build: String, architecture: String, signal: Int?, exception: Int?, stack: Data, osTag: String = "", reportID: UUID = UUID()) {
        self.reportID = reportID
        appVersion = Self.numberTag(version)
        appBuild = Self.numberTag(build)
        // MetricKit typically supplies "macOS 15.4.1 (24E263)". Retain only
        // the version component, excluding free text and the OS build string.
        let versionWord = osTag.hasPrefix("macOS ") ? String(osTag.dropFirst(6).prefix(while: { $0 != " " })) : osTag
        osVersion = Self.numberTag(versionWord)
        self.architecture = ["arm64", "arm64e", "x86_64"].contains(architecture) ? architecture : nil
        self.signal = signal.flatMap { (1...127).contains($0) ? $0 : nil }
        exceptionType = exception.flatMap { (1...255).contains($0) ? $0 : nil }
        frames = Self.parseFrames(stack)
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try values.decode(Int.self, forKey: .schema) == 1 else {
            throw DecodingError.dataCorruptedError(forKey: .schema, in: values, debugDescription: "Unsupported crash schema")
        }
        reportID = try values.decode(UUID.self, forKey: .reportID)
        appVersion = try values.decodeIfPresent(String.self, forKey: .appVersion).flatMap(Self.numberTag)
        appBuild = try values.decodeIfPresent(String.self, forKey: .appBuild).flatMap(Self.numberTag)
        osVersion = try values.decodeIfPresent(String.self, forKey: .osVersion).flatMap(Self.numberTag)
        let arch = try values.decodeIfPresent(String.self, forKey: .architecture)
        architecture = arch.flatMap { ["arm64", "arm64e", "x86_64"].contains($0) ? $0 : nil }
        signal = try values.decodeIfPresent(Int.self, forKey: .signal).flatMap { (1...127).contains($0) ? $0 : nil }
        exceptionType = try values.decodeIfPresent(Int.self, forKey: .exceptionType).flatMap { (1...255).contains($0) ? $0 : nil }
        frames = Array(try values.decode([Frame].self, forKey: .frames).prefix(24))
    }

    func localKey(window: Date, index: Int) -> String {
        // Each callback regenerates a random wire ID. Match re-delivered
        // diagnostics locally using the window and the sanitized crash fields.
        let pieces = [String(window.timeIntervalSince1970), String(index), appVersion ?? "", appBuild ?? "",
                      String(signal ?? -1), String(exceptionType ?? -1)] + frames.map { "\($0.imageUUID):\($0.offset)" }
        return SHA256.hash(data: Data(pieces.joined(separator: "|").utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

final class FastioCrashSubscriber: NSObject, MXMetricManagerSubscriber {
    let onReport: @Sendable (Date, Date, Int, FastioCrashReport) -> Void
    init(onReport: @escaping @Sendable (Date, Date, Int, FastioCrashReport) -> Void) { self.onReport = onReport }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            for (index, diagnostic) in (payload.crashDiagnostics ?? []).prefix(20).enumerated() {
                let meta = diagnostic.metaData
                let report = FastioCrashReport(version: diagnostic.applicationVersion, build: meta.applicationBuildVersion,
                    architecture: meta.platformArchitecture, signal: diagnostic.signal?.intValue,
                    exception: diagnostic.exceptionType?.intValue, stack: diagnostic.callStackTree.jsonRepresentation(), osTag: meta.osVersion)
                onReport(payload.timeStampBegin, payload.timeStampEnd, index, report)
            }
        }
    }
}

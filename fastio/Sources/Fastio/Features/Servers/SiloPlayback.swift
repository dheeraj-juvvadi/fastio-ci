import Foundation

extension SiloClient {
    static func mediaURL(_ raw: String, base: String) throws -> URL {
        guard let origin = URL(string: base), !raw.hasPrefix("//"),
              let url = URL(string: raw.hasPrefix("/") ? base.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + raw : raw),
              url.scheme == origin.scheme, url.host?.lowercased() == origin.host?.lowercased(),
              url.port == origin.port, url.user == nil, url.password == nil else {
            throw SourceServiceError.unsupported("Silo offered a stream outside this server.")
        }
        return url
    }

    func prepare(_ target: SiloSelection) async throws -> SiloPlaybackLease {
        guard target.connectionID == connection.id, let profile = credential.profile else { throw SourceServiceError.authentication }
        let support = try await get("playback/capabilities")
        guard support["allowed"] as? Bool == true, support["state"] as? String == "available",
              (support["protocol_versions"] as? [Int])?.contains(3) == true,
              (support["features"] as? [String])?.contains("sequenced_progress_v1") == true,
              let install = support["installation_id"] as? String, !install.isEmpty else {
            throw SourceServiceError.unsupported("Silo v3 direct playback is unavailable on this server.")
        }
        let containers = ["mkv", "matroska", "mp4", "m4v", "mov", "webm", "ts", "mpegts"]
        let video = ["h264", "hevc", "av1", "vp9", "mpeg2video"], audio = ["aac", "ac3", "eac3", "dts", "flac", "opus", "mp3"]
        let hdr: Object = ["hdr10": true, "hdr10_plus": false, "hlg":true, "dolby_vision_profiles":[8]]
        let delivery: Object = ["enabled":true, "supported_on_device":true, "containers":containers,
            "video_codecs":video, "audio_decode_codecs":audio, "audio_passthrough_codecs":[] as [String],
            "subtitles":["embedded_text":true, "sidecar_text":false, "ass_styling":true, "embedded_bitmap":true, "sidecar_bitmap":false, "font_attachments":false],
            "features":[] as [String], "auth_header_refresh":false,
            "validated_claims":["client_managed_dynamic_range_v1"], "transformations":[] as [String]]
        let capabilities: Object = ["video_evidence":"exact", "audio_evidence":"exact", "codecs_video":video,
            "codecs_video_hardware":["h264","hevc"], "codecs_audio":audio, "containers":containers, "max_resolution":"2160p",
            "hdr":true, "hdr_details":hdr, "video_decode":video.map { ["codec":$0,"hardware":["h264","hevc"].contains($0),"bit_depths":[8,10]] as Object }]
        let context: Object = ["protocol_version":3, "form_factor":"desktop", "app_version":AppVersion.display,
            "device":["platform":"macos"], "output":["hdr_details":hdr,"output_context_id":"1"] as Object,
            "deliveries":["original_http":delivery]]
        let body: Object = ["installation_id":install, "protocol_version":3, "client_features":["playback_plan_v3","direct_stream_resume_v1"],
            "file_id":target.fileID, "profile_id":profile, "playback_attempt_id":UUID().uuidString,
            "quality_preference":"auto", "start_position":0, "subtitle_fidelity_preference":"preserve",
            "client_capabilities":capabilities, "client_playback_context":context]
        let response = try await Self.json(connection.address, "playback/start", headers: deviceHeaders, body: body)
        guard let session = response["session_id"] as? String, !session.isEmpty else {
            throw SourceServiceError.unsupported("Silo could not start this version.")
        }
        let lease = try SiloPlaybackLease(client: self, installation: install, session: Self.segment(session))
        do {
            guard response["outcome"] as? String == "playable", let plan = response["playback_plan"] as? Object,
                  plan["delivery"] as? String == "original_http",
                  let stream = plan["stream"] as? Object, let raw = stream["url"] as? String else {
                throw SourceServiceError.unsupported("This version requires a Silo conversion. Choose a direct-play version.")
            }
            if let timeline = plan["timeline"] as? Object,
               timeline["can_seek_anywhere"] as? Bool == false || (timeline["timeline_offset_seconds"] as? Double ?? 0) != 0 {
                throw SourceServiceError.unsupported("This Silo version requires server-managed seeking.")
            }
            lease.url = try Self.mediaURL(raw, base: connection.address)
            return lease
        } catch {
            await lease.sendStop(position: 0)
            throw error
        }
    }
}

final class SiloPlaybackLease {
    let client: SiloClient
    let installation: String
    let session: String
    fileprivate(set) var url: URL?
    @MainActor private var lastReport = Date.distantPast
    @MainActor private var sequence = 0
    @MainActor private var position = 0.0
    @MainActor private var stopped = false

    init(client: SiloClient, installation: String, session: String) {
        self.client = client; self.installation = installation; self.session = session
    }

    @MainActor func update(_ sample: PlaybackTelemetry) {
        guard !stopped, sample.position.isFinite else { return }
        position = max(0, sample.position)
        guard Date().timeIntervalSince(lastReport) >= 10 else { return }
        lastReport = Date()
        sequence += 1
        let body: SiloClient.Object = ["installation_id":installation, "sequence":sequence, "position":position, "is_paused":sample.paused]
        Task {
            _ = try? await SiloClient.json(client.connection.address, "playback/\(session)/progress",
                                           headers: client.deviceHeaders, body: body)
        }
    }

    @MainActor func stop() {
        guard !stopped else { return }
        stopped = true
        let finalPosition = position
        Task { await sendStop(position: finalPosition) }
    }

    @MainActor fileprivate func sendStop(position: Double) async {
        sequence += 1
        _ = try? await SiloClient.json(client.connection.address, "playback/\(session)",
            headers: client.deviceHeaders, body: ["installation_id":installation, "stop_id":UUID().uuidString,
            "sequence":sequence, "position":position, "is_paused":true], method: "DELETE")
    }
}

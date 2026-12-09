import Foundation

public enum CambroPaths {
    public static var userHomeDirectory: URL {
        #if os(macOS)
        return FileManager.default.homeDirectoryForCurrentUser
        #else
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        #endif
    }

    public static func expandTilde(_ rawPath: String) -> URL {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let home = userHomeDirectory
        if trimmed == "~" {
            return home
        }
        if trimmed.hasPrefix("~/") {
            let suffix = String(trimmed.dropFirst(2))
            return home.appendingPathComponent(suffix)
        }
        return URL(fileURLWithPath: trimmed)
    }

    public static var configDirectory: URL {
        if let envDir = ProcessInfo.processInfo.environment["CAMBRO_CONFIG_DIR"], !envDir.isEmpty {
            return expandTilde(envDir)
        }
        return userHomeDirectory
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("cambro", isDirectory: true)
    }

    public static var configFile: URL {
        if let envFile = ProcessInfo.processInfo.environment["CAMBRO_CONFIG"], !envFile.isEmpty {
            return expandTilde(envFile)
        }
        return configDirectory.appendingPathComponent("cambro.toml")
    }

    public static var shadersDirectory: URL {
        configDirectory.appendingPathComponent("shaders", isDirectory: true)
    }

    public static var hooksDirectory: URL {
        configDirectory.appendingPathComponent("hooks", isDirectory: true)
    }

    public static var appSupportDirectory: URL {
        userHomeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("Cambro", isDirectory: true)
    }

    public static var databaseFile: URL {
        if let envDB = ProcessInfo.processInfo.environment["CAMBRO_DB_PATH"], !envDB.isEmpty {
            return expandTilde(envDB)
        }
        return appSupportDirectory.appendingPathComponent("cambro.sqlite3")
    }

    public static var controlSocketPath: String {
        if let envSock = ProcessInfo.processInfo.environment["CAMBRO_SOCKET_PATH"], !envSock.isEmpty {
            return envSock
        }
        let uid = getuid()
        return "/tmp/cambro-\(uid).sock"
    }
}

public enum CaptionOutputFormat: String, Codable, Sendable, CaseIterable, Equatable {
    case srt
    case vtt
}

public struct GeneralSettings: Codable, Sendable, Equatable {
    public var outputDir: String
    public var container: VideoContainerFormat
    public var codec: VideoCodecKind
    public var fps: Int
    public var showsCursor: Bool
    public var showMouseClicks: Bool
    public var separateAudioTracks: Bool
    public var replayBufferEnabled: Bool
    public var writeEventsSidecar: Bool
    public var countdownSeconds: Int

    public init(
        outputDir: String = "",
        container: VideoContainerFormat = .mp4,
        codec: VideoCodecKind = .hevc,
        fps: Int = 60,
        showsCursor: Bool = true,
        showMouseClicks: Bool = true,
        separateAudioTracks: Bool = true,
        replayBufferEnabled: Bool = true,
        writeEventsSidecar: Bool = true,
        countdownSeconds: Int = 0
    ) {
        self.outputDir = outputDir
        self.container = container
        self.codec = codec
        self.fps = min(max(fps, 1), 120)
        self.showsCursor = showsCursor
        self.showMouseClicks = showMouseClicks
        self.separateAudioTracks = separateAudioTracks
        self.replayBufferEnabled = replayBufferEnabled
        self.writeEventsSidecar = writeEventsSidecar
        self.countdownSeconds = min(max(countdownSeconds, 0), 10)
    }

    public var resolvedOutputDirectoryURL: URL {
        let trimmed = outputDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first {
                return movies.appendingPathComponent("Cambro", isDirectory: true)
            }
            return CambroPaths.appSupportDirectory.appendingPathComponent("Recordings", isDirectory: true)
        }
        return CambroPaths.expandTilde(trimmed)
    }
}

public struct PostProcessingSettings: Codable, Sendable, Equatable {
    public var autoTranscribe: Bool
    public var captionFormat: CaptionOutputFormat
    public var smartSlugFilename: Bool
    public var runUserHooks: Bool
    public var heylookEndpoint: String

    public init(
        autoTranscribe: Bool = false,
        captionFormat: CaptionOutputFormat = .srt,
        smartSlugFilename: Bool = false,
        runUserHooks: Bool = true,
        heylookEndpoint: String = ""
    ) {
        self.autoTranscribe = autoTranscribe
        self.captionFormat = captionFormat
        self.smartSlugFilename = smartSlugFilename
        self.runUserHooks = runUserHooks
        self.heylookEndpoint = heylookEndpoint
    }
}

public struct CambroConfig: Codable, Sendable, Equatable {
    public var general: GeneralSettings
    public var post: PostProcessingSettings
    public var scenes: [SceneSpec]

    public init(
        general: GeneralSettings = GeneralSettings(),
        post: PostProcessingSettings = PostProcessingSettings(),
        scenes: [SceneSpec] = SceneSpec.defaultScenes
    ) {
        self.general = general
        self.post = post
        self.scenes = scenes.isEmpty ? SceneSpec.defaultScenes : scenes
    }

    public func scene(id: String?) -> SceneSpec {
        if let id, let matched = scenes.first(where: { $0.id == id }) {
            return matched
        }
        return scenes.first ?? SceneSpec.defaultScenes[0]
    }

    public static func loadOrDefault(from url: URL = CambroPaths.configFile) throws -> CambroConfig {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return CambroConfig()
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        return try CambroTOMLCodec.parse(text)
    }

    public func save(to url: URL = CambroPaths.configFile) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let existingText = try? String(contentsOf: url, encoding: .utf8)
        let encoded = CambroTOMLCodec.encode(self, existingText: existingText)
        try encoded.write(to: url, atomically: true, encoding: .utf8)
    }
}

public enum CambroTOMLError: LocalizedError, Sendable, Equatable {
    case syntaxError(line: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .syntaxError(let line, let message):
            return "TOML syntax error at line \(line): \(message)"
        }
    }
}

private struct RawSceneBlock {
    var fields: [String: String] = [:]
    var videoSources: [[String: String]] = []
    var audioBuses: [[String: String]] = []
    var filters: [[String: String]] = []
}

public enum CambroTOMLCodec {
    public static func parse(_ text: String) throws -> CambroConfig {
        var general = GeneralSettings()
        var post = PostProcessingSettings()
        var rawScenes: [RawSceneBlock] = []
        var activeSection = "root"

        let lines = text.components(separatedBy: .newlines)
        for (idx, rawLine) in lines.enumerated() {
            let lineNo = idx + 1
            let clean = stripComment(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty { continue }

            if clean.hasPrefix("[[") && clean.hasSuffix("]]") {
                let tableName = String(clean.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
                switch tableName {
                case "scenes":
                    activeSection = "scenes"
                    rawScenes.append(RawSceneBlock())
                case "scenes.video_sources":
                    guard !rawScenes.isEmpty else {
                        throw CambroTOMLError.syntaxError(line: lineNo, message: "'[[scenes.video_sources]]' must follow '[[scenes]]'.")
                    }
                    activeSection = "scenes.video_sources"
                    rawScenes[rawScenes.count - 1].videoSources.append([:])
                case "scenes.audio_buses":
                    guard !rawScenes.isEmpty else {
                        throw CambroTOMLError.syntaxError(line: lineNo, message: "'[[scenes.audio_buses]]' must follow '[[scenes]]'.")
                    }
                    activeSection = "scenes.audio_buses"
                    rawScenes[rawScenes.count - 1].audioBuses.append([:])
                case "scenes.filters":
                    guard !rawScenes.isEmpty else {
                        throw CambroTOMLError.syntaxError(line: lineNo, message: "'[[scenes.filters]]' must follow '[[scenes]]'.")
                    }
                    activeSection = "scenes.filters"
                    rawScenes[rawScenes.count - 1].filters.append([:])
                default:
                    throw CambroTOMLError.syntaxError(line: lineNo, message: "Unsupported array table '[[\(tableName)]]'.")
                }
                continue
            }

            if clean.hasPrefix("[") && clean.hasSuffix("]") {
                let section = String(clean.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                guard section == "general" || section == "post" else {
                    throw CambroTOMLError.syntaxError(line: lineNo, message: "Unsupported section '[\(section)]'.")
                }
                activeSection = section
                continue
            }

            guard let eqIdx = clean.firstIndex(of: "=") else {
                throw CambroTOMLError.syntaxError(line: lineNo, message: "Expected 'key = value'.")
            }
            let key = clean[..<eqIdx].trimmingCharacters(in: .whitespaces)
            let rawVal = clean[clean.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)

            switch activeSection {
            case "general":
                try applyGeneral(key: key, rawValue: rawVal, into: &general, line: lineNo)
            case "post":
                try applyPost(key: key, rawValue: rawVal, into: &post, line: lineNo)
            case "scenes":
                rawScenes[rawScenes.count - 1].fields[key] = rawVal
            case "scenes.video_sources":
                let sIdx = rawScenes.count - 1
                let vIdx = rawScenes[sIdx].videoSources.count - 1
                rawScenes[sIdx].videoSources[vIdx][key] = rawVal
            case "scenes.audio_buses":
                let sIdx = rawScenes.count - 1
                let aIdx = rawScenes[sIdx].audioBuses.count - 1
                rawScenes[sIdx].audioBuses[aIdx][key] = rawVal
            case "scenes.filters":
                let sIdx = rawScenes.count - 1
                let fIdx = rawScenes[sIdx].filters.count - 1
                rawScenes[sIdx].filters[fIdx][key] = rawVal
            default:
                throw CambroTOMLError.syntaxError(line: lineNo, message: "Key '\(key)' outside of section header.")
            }
        }

        var parsedScenes: [SceneSpec] = []
        for raw in rawScenes {
            let dict = raw.fields
            let id = unquote(dict["id"] ?? "")
            guard !id.isEmpty else { continue }
            let name = unquote(dict["name"] ?? id)

            let vSources: [VideoSourceSpec]
            if !raw.videoSources.isEmpty {
                vSources = raw.videoSources.enumerated().map { idx, d in
                    parseVideoSource(d, fallbackID: "\(id)-v\(idx)")
                }
            } else {
                let sourceMode = unquote(dict["video_source"] ?? "primary_display")
                var legacy: [VideoSourceSpec] = [
                    VideoSourceSpec(id: "\(id)-screen", label: "Primary Display", kind: .primaryDisplay, zIndex: 0)
                ]
                if sourceMode == "primary_display_plus_camera" {
                    legacy.append(
                        VideoSourceSpec(
                            id: "\(id)-camera",
                            label: "Camera PiP",
                            kind: .camera(deviceUniqueID: nil),
                            layoutFrame: .bottomRightPiP,
                            zIndex: 10,
                            cornerRadiusPoints: 24
                        )
                    )
                }
                vSources = legacy
            }

            let aBuses: [AudioBusSpec]
            if !raw.audioBuses.isEmpty {
                aBuses = raw.audioBuses.enumerated().map { idx, d in
                    parseAudioBus(d, fallbackID: "\(id)-a\(idx)")
                }
            } else {
                let sysAudio = (dict["capture_system_audio"].flatMap(parseBool)) ?? true
                let micAudio = (dict["capture_microphone"].flatMap(parseBool)) ?? true
                var legacy: [AudioBusSpec] = []
                if sysAudio {
                    legacy.append(AudioBusSpec(id: "\(id)-sys", label: "System Audio", kind: .systemAudio))
                }
                if micAudio {
                    legacy.append(AudioBusSpec(id: "\(id)-mic", label: "Microphone", kind: .microphone(deviceUniqueID: nil)))
                }
                aBuses = legacy
            }

            let filters: [VideoFilterSpec]
            if !raw.filters.isEmpty {
                filters = raw.filters.enumerated().map { idx, d in
                    parseFilter(d, fallbackID: "\(id)-f\(idx)")
                }
            } else {
                let shaderName = dict["filter_shader"].map(unquote) ?? ""
                if shaderName == "rounded_shadow" {
                    filters = [
                        VideoFilterSpec(
                            id: "\(id)-rounded",
                            label: "Rounded Shadow",
                            kind: .roundedShadow(cornerRadius: 18, padding: 24)
                        )
                    ]
                } else if !shaderName.isEmpty {
                    filters = [
                        VideoFilterSpec(
                            id: "\(id)-shader",
                            label: shaderName,
                            kind: .customMetalShader(shaderName: shaderName, intensity: 1.0)
                        )
                    ]
                } else {
                    filters = []
                }
            }

            let fpsOv = dict["fps"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            let containerOv = dict["container"].flatMap { VideoContainerFormat(rawValue: unquote($0)) }
            let codecOv = dict["codec"].flatMap { VideoCodecKind(rawValue: unquote($0)) }
            let showsCursorOv = dict["shows_cursor"].flatMap(parseBool)
            let showClicksOv = dict["show_mouse_clicks"].flatMap(parseBool)
            let sepTracksOv = dict["separate_audio_tracks"].flatMap(parseBool)
            let replayOv = dict["replay_buffer_enabled"].flatMap(parseBool)
            let sidecarOv = dict["write_events_sidecar"].flatMap(parseBool)

            parsedScenes.append(
                SceneSpec(
                    id: id,
                    name: name,
                    videoSources: vSources,
                    audioBuses: aBuses,
                    filters: filters,
                    fpsOverride: fpsOv,
                    containerOverride: containerOv,
                    codecOverride: codecOv,
                    showsCursorOverride: showsCursorOv,
                    showMouseClicksOverride: showClicksOv,
                    separateAudioTracksOverride: sepTracksOv,
                    replayBufferEnabledOverride: replayOv,
                    writeEventsSidecarOverride: sidecarOv
                )
            )
        }

        return CambroConfig(
            general: general,
            post: post,
            scenes: parsedScenes.isEmpty ? SceneSpec.defaultScenes : parsedScenes
        )
    }

    public static func encode(_ config: CambroConfig, existingText: String? = nil) -> String {
        var out: [String] = []
        if let existingText {
            let leading = extractLeadingCommentBlock(from: existingText)
            if !leading.isEmpty {
                out.append(contentsOf: leading)
            }
        }
        if out.isEmpty {
            out.append("# Cambro configuration (~/.config/cambro/cambro.toml)")
        }

        out.append("")
        out.append("[general]")
        out.append("output_dir = \"\(escapeString(config.general.outputDir))\"")
        out.append("container = \"\(config.general.container.rawValue)\"")
        out.append("codec = \"\(config.general.codec.rawValue)\"")
        out.append("fps = \(config.general.fps)")
        out.append("shows_cursor = \(config.general.showsCursor)")
        out.append("show_mouse_clicks = \(config.general.showMouseClicks)")
        out.append("separate_audio_tracks = \(config.general.separateAudioTracks)")
        out.append("replay_buffer_enabled = \(config.general.replayBufferEnabled)")
        out.append("write_events_sidecar = \(config.general.writeEventsSidecar)")
        out.append("countdown_seconds = \(config.general.countdownSeconds)")
        out.append("")
        out.append("[post]")
        out.append("auto_transcribe = \(config.post.autoTranscribe)")
        out.append("caption_format = \"\(config.post.captionFormat.rawValue)\"")
        out.append("smart_slug_filename = \(config.post.smartSlugFilename)")
        out.append("run_user_hooks = \(config.post.runUserHooks)")
        out.append("heylook_endpoint = \"\(escapeString(config.post.heylookEndpoint))\"")

        for scene in config.scenes {
            out.append("")
            out.append("[[scenes]]")
            out.append("id = \"\(escapeString(scene.id))\"")
            out.append("name = \"\(escapeString(scene.name))\"")
            if let fpsOv = scene.fpsOverride { out.append("fps = \(fpsOv)") }
            if let contOv = scene.containerOverride { out.append("container = \"\(contOv.rawValue)\"") }
            if let codecOv = scene.codecOverride { out.append("codec = \"\(codecOv.rawValue)\"") }
            if let curOv = scene.showsCursorOverride { out.append("shows_cursor = \(curOv)") }
            if let clkOv = scene.showMouseClicksOverride { out.append("show_mouse_clicks = \(clkOv)") }
            if let sepOv = scene.separateAudioTracksOverride { out.append("separate_audio_tracks = \(sepOv)") }
            if let repOv = scene.replayBufferEnabledOverride { out.append("replay_buffer_enabled = \(repOv)") }
            if let sidOv = scene.writeEventsSidecarOverride { out.append("write_events_sidecar = \(sidOv)") }

            for src in scene.videoSources {
                out.append("")
                out.append("[[scenes.video_sources]]")
                out.append("id = \"\(escapeString(src.id))\"")
                out.append("label = \"\(escapeString(src.label))\"")
                switch src.kind {
                case .primaryDisplay:
                    out.append("kind = \"primary_display\"")
                case .display(let displayID):
                    out.append("kind = \"display\"")
                    out.append("display_id = \(displayID)")
                case .window(let windowID, let appBundleID):
                    out.append("kind = \"window\"")
                    out.append("window_id = \(windowID)")
                    if let appBundleID {
                        out.append("app_bundle_id = \"\(escapeString(appBundleID))\"")
                    }
                case .displayRegion(let displayID, let rectPoints):
                    out.append("kind = \"display_region\"")
                    if let displayID { out.append("display_id = \(displayID)") }
                    out.append("region_csv = \"\(rectPoints.csvString)\"")
                case .camera(let deviceID):
                    out.append("kind = \"camera\"")
                    if let deviceID { out.append("device_id = \"\(escapeString(deviceID))\"") }
                case .remoteIOSPeer(let peerName):
                    out.append("kind = \"remote_ios\"")
                    out.append("peer_name = \"\(escapeString(peerName))\"")
                }
                out.append("layout_csv = \"\(src.layoutFrame.csvString)\"")
                out.append("z_index = \(src.zIndex)")
                out.append("corner_radius = \(formatDouble(src.cornerRadiusPoints))")
                out.append("enabled = \(src.isEnabled)")
            }

            for bus in scene.audioBuses {
                out.append("")
                out.append("[[scenes.audio_buses]]")
                out.append("id = \"\(escapeString(bus.id))\"")
                out.append("label = \"\(escapeString(bus.label))\"")
                switch bus.kind {
                case .systemAudio:
                    out.append("kind = \"system_audio\"")
                case .microphone(let deviceID):
                    out.append("kind = \"microphone\"")
                    if let deviceID { out.append("device_id = \"\(escapeString(deviceID))\"") }
                case .processTapInclude(let bundleIDs):
                    out.append("kind = \"process_tap_include\"")
                    out.append("bundle_ids = \(encodeStringArray(bundleIDs))")
                case .processTapExclude(let bundleIDs):
                    out.append("kind = \"process_tap_exclude\"")
                    out.append("bundle_ids = \(encodeStringArray(bundleIDs))")
                }
                out.append("gain_db = \(formatDouble(bus.gainDB))")
                out.append("muted = \(bus.isMuted)")
            }

            for filter in scene.filters {
                out.append("")
                out.append("[[scenes.filters]]")
                out.append("id = \"\(escapeString(filter.id))\"")
                out.append("label = \"\(escapeString(filter.label))\"")
                switch filter.kind {
                case .roundedShadow(let cornerRadius, let padding):
                    out.append("kind = \"rounded_shadow\"")
                    out.append("corner_radius = \(formatDouble(cornerRadius))")
                    out.append("padding = \(formatDouble(padding))")
                case .vignette(let intensity):
                    out.append("kind = \"vignette\"")
                    out.append("intensity = \(formatDouble(intensity))")
                case .colorControls(let exposureEV, let saturation):
                    out.append("kind = \"color_controls\"")
                    out.append("exposure_ev = \(formatDouble(exposureEV))")
                    out.append("saturation = \(formatDouble(saturation))")
                case .customMetalShader(let shaderName, let intensity):
                    out.append("kind = \"custom_metal_shader\"")
                    out.append("shader_name = \"\(escapeString(shaderName))\"")
                    out.append("intensity = \(formatDouble(intensity))")
                }
                out.append("enabled = \(filter.isEnabled)")
            }
        }

        out.append("")
        return out.joined(separator: "\n")
    }

    private static func extractLeadingCommentBlock(from text: String) -> [String] {
        var result: [String] = []
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                result.append(line)
            } else if trimmed.isEmpty && !result.isEmpty {
                continue
            } else {
                break
            }
        }
        return result
    }

    private static func parseVideoSource(_ d: [String: String], fallbackID: String) -> VideoSourceSpec {
        let id = unquote(d["id"] ?? fallbackID)
        let label = unquote(d["label"] ?? id)
        let kindStr = unquote(d["kind"] ?? "primary_display")
        let layout = d["layout_csv"].flatMap { NormalizedRect.parseCSV(unquote($0)) } ?? .fullCanvas
        let zIndex = d["z_index"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 0
        let cornerRadius = d["corner_radius"].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } ?? 0
        let enabled = d["enabled"].flatMap(parseBool) ?? true

        let kind: VideoSourceKind
        switch kindStr {
        case "display":
            let did = d["display_id"].flatMap { UInt32($0.trimmingCharacters(in: .whitespaces)) } ?? 0
            kind = .display(displayID: did)
        case "window":
            let wid = d["window_id"].flatMap { UInt32($0.trimmingCharacters(in: .whitespaces)) } ?? 0
            let bundle = d["app_bundle_id"].map(unquote)
            kind = .window(windowID: wid, appBundleID: bundle)
        case "display_region":
            let did = d["display_id"].flatMap { UInt32($0.trimmingCharacters(in: .whitespaces)) }
            let rect = d["region_csv"].flatMap { DisplayPointRect.parseCSV(unquote($0)) }
                ?? DisplayPointRect(x: 0, y: 0, width: 1280, height: 720)
            kind = .displayRegion(displayID: did, rectPoints: rect)
        case "camera":
            let dev = d["device_id"].map(unquote)
            kind = .camera(deviceUniqueID: (dev?.isEmpty == false) ? dev : nil)
        case "remote_ios":
            let peer = unquote(d["peer_name"] ?? "")
            kind = .remoteIOSPeer(peerName: peer)
        default:
            kind = .primaryDisplay
        }

        return VideoSourceSpec(
            id: id,
            label: label,
            kind: kind,
            layoutFrame: layout,
            zIndex: zIndex,
            cornerRadiusPoints: cornerRadius,
            isEnabled: enabled
        )
    }

    private static func parseAudioBus(_ d: [String: String], fallbackID: String) -> AudioBusSpec {
        let id = unquote(d["id"] ?? fallbackID)
        let label = unquote(d["label"] ?? id)
        let kindStr = unquote(d["kind"] ?? "system_audio")
        let gainDB = d["gain_db"].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } ?? 0.0
        let muted = d["muted"].flatMap(parseBool) ?? false

        let kind: AudioBusKind
        switch kindStr {
        case "microphone":
            let dev = d["device_id"].map(unquote)
            kind = .microphone(deviceUniqueID: (dev?.isEmpty == false) ? dev : nil)
        case "process_tap_include":
            kind = .processTapInclude(bundleIDs: parseStringArray(d["bundle_ids"] ?? "[]"))
        case "process_tap_exclude":
            kind = .processTapExclude(bundleIDs: parseStringArray(d["bundle_ids"] ?? "[]"))
        default:
            kind = .systemAudio
        }

        return AudioBusSpec(id: id, label: label, kind: kind, gainDB: gainDB, isMuted: muted)
    }

    private static func parseFilter(_ d: [String: String], fallbackID: String) -> VideoFilterSpec {
        let id = unquote(d["id"] ?? fallbackID)
        let label = unquote(d["label"] ?? id)
        let kindStr = unquote(d["kind"] ?? "vignette")
        let enabled = d["enabled"].flatMap(parseBool) ?? true

        let kind: VideoFilterKind
        switch kindStr {
        case "rounded_shadow":
            let r = d["corner_radius"].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } ?? 18.0
            let p = d["padding"].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } ?? 24.0
            kind = .roundedShadow(cornerRadius: r, padding: p)
        case "color_controls":
            let ev = d["exposure_ev"].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } ?? 0.0
            let sat = d["saturation"].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } ?? 1.0
            kind = .colorControls(exposureEV: ev, saturation: sat)
        case "custom_metal_shader":
            let shader = unquote(d["shader_name"] ?? label)
            let intensity = d["intensity"].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } ?? 1.0
            kind = .customMetalShader(shaderName: shader, intensity: intensity)
        default:
            let intensity = d["intensity"].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } ?? 0.5
            kind = .vignette(intensity: intensity)
        }

        return VideoFilterSpec(id: id, label: label, kind: kind, isEnabled: enabled)
    }

    private static func applyGeneral(
        key: String,
        rawValue: String,
        into general: inout GeneralSettings,
        line: Int
    ) throws {
        switch key {
        case "output_dir":
            general.outputDir = unquote(rawValue)
        case "container":
            guard let v = VideoContainerFormat(rawValue: unquote(rawValue)) else {
                throw CambroTOMLError.syntaxError(line: line, message: "Invalid container '\(rawValue)'.")
            }
            general.container = v
        case "codec":
            guard let v = VideoCodecKind(rawValue: unquote(rawValue)) else {
                throw CambroTOMLError.syntaxError(line: line, message: "Invalid codec '\(rawValue)'.")
            }
            general.codec = v
        case "fps":
            guard let v = Int(rawValue) else {
                throw CambroTOMLError.syntaxError(line: line, message: "Expected integer fps.")
            }
            general.fps = min(max(v, 1), 120)
        case "shows_cursor":
            general.showsCursor = try requireBool(rawValue, line: line)
        case "show_mouse_clicks":
            general.showMouseClicks = try requireBool(rawValue, line: line)
        case "separate_audio_tracks":
            general.separateAudioTracks = try requireBool(rawValue, line: line)
        case "replay_buffer_enabled":
            general.replayBufferEnabled = try requireBool(rawValue, line: line)
        case "write_events_sidecar":
            general.writeEventsSidecar = try requireBool(rawValue, line: line)
        case "countdown_seconds":
            guard let v = Int(rawValue) else {
                throw CambroTOMLError.syntaxError(line: line, message: "Expected integer countdown_seconds.")
            }
            general.countdownSeconds = min(max(v, 0), 10)
        default:
            break
        }
    }

    private static func applyPost(
        key: String,
        rawValue: String,
        into post: inout PostProcessingSettings,
        line: Int
    ) throws {
        switch key {
        case "auto_transcribe":
            post.autoTranscribe = try requireBool(rawValue, line: line)
        case "caption_format":
            guard let fmt = CaptionOutputFormat(rawValue: unquote(rawValue)) else {
                throw CambroTOMLError.syntaxError(line: line, message: "Invalid caption_format '\(rawValue)'.")
            }
            post.captionFormat = fmt
        case "smart_slug_filename":
            post.smartSlugFilename = try requireBool(rawValue, line: line)
        case "run_user_hooks":
            post.runUserHooks = try requireBool(rawValue, line: line)
        case "heylook_endpoint":
            post.heylookEndpoint = unquote(rawValue)
        default:
            break
        }
    }

    private static func encodeStringArray(_ items: [String]) -> String {
        let inner = items.map { "\"\(escapeString($0))\"" }.joined(separator: ", ")
        return "[\(inner)]"
    }

    private static func parseStringArray(_ raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("[") && trimmed.hasSuffix("]") else { return [] }
        let inner = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        if inner.isEmpty { return [] }
        var items: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        for ch in inner {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                current.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                current.append(ch)
                continue
            }
            if ch == "," && !inQuotes {
                let tok = unquote(current)
                if !tok.isEmpty { items.append(tok) }
                current = ""
                continue
            }
            current.append(ch)
        }
        let last = unquote(current)
        if !last.isEmpty { items.append(last) }
        return items
    }

    private static func formatDouble(_ v: Double) -> String {
        if v.rounded() == v {
            return String(format: "%.1f", v)
        }
        return String(format: "%.4f", v)
    }

    private static func stripComment(_ line: String) -> String {
        var inQuotes = false
        var escaped = false
        var result = ""
        for ch in line {
            if escaped {
                result.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                result.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" {
                inQuotes.toggle()
                result.append(ch)
                continue
            }
            if ch == "#" && !inQuotes {
                break
            }
            result.append(ch)
        }
        return result
    }

    private static func unquote(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if trimmed.count >= 2 && trimmed.hasPrefix("\"") && trimmed.hasSuffix("\"") {
            let inner = String(trimmed.dropFirst().dropLast())
            return inner
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        return trimmed
    }

    private static func escapeString(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func parseBool(_ raw: String) -> Bool? {
        switch raw.trimmingCharacters(in: .whitespaces).lowercased() {
        case "true": return true
        case "false": return false
        default: return nil
        }
    }

    private static func requireBool(_ raw: String, line: Int) throws -> Bool {
        guard let b = parseBool(raw) else {
            throw CambroTOMLError.syntaxError(line: line, message: "Expected boolean 'true' or 'false', got '\(raw)'.")
        }
        return b
    }
}

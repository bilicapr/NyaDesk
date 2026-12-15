import Foundation
import Network

/// Serial controller for the Flutter bridge. This target never accepts a host session.
final class IOSClient {
    typealias Fields = [String: Any]
    typealias Update = (Fields) -> Void
    enum ActionResult { case value(Any?), unsupported }

    let video = IOSVideoInbox()
    private let queue = DispatchQueue(label: "nyadesk.ios.session", qos: .userInitiated)
    private let engine = GoEngine()
    private let preferences = IOSPreferences()
    private let directory: URL
    private let deviceName: String
    private let version: String
    private let update: Update
    private let networkMonitor = NWPathMonitor()
    private var networkPath: NWPath?
    private var engineGeneration = 0
    private var device: Fields = [:]
    private var settings: Fields = [:]
    private var online = false
    private var statusError: String?
    private var foreground = true
    private var phase = "idle"
    private var session = ""
    private var peer = ""
    private var view = false
    private var control = false
    private var transport = "quic"
    private var rtt = 0.0
    private var videoSize: (width: Int, height: Int)?
    private var sessionError: String?
    private var lastIDR: TimeInterval = -.infinity
    private var last: (target: String, password: String, viewOnly: Bool)?
    private var heldKeys: Set<Int> = []
    private var holdingButton = false
    private var requestedH264 = false

    init(directory: URL, deviceName: String, version: String, update: @escaping Update) {
        self.directory = directory
        self.deviceName = deviceName
        self.version = version
        self.update = update
        video.onDecoderRecovery = { [weak self] in self?.recoverVideo() }
    }

    func start() {
        queue.async {
            self.networkMonitor.pathUpdateHandler = { [weak self] path in
                guard let self else { return }
                let changed = self.networkPath.map { $0 != path } ?? false
                self.networkPath = path
                if changed, self.foreground { self.engine.networkChanged() }
            }
            self.networkMonitor.start(queue: self.queue)
            do { try self.openEngine() }
            catch {
                self.statusError = error.localizedDescription
                self.notice("engineUnavailable", error: true)
            }
            self.publish()
        }
    }

    private func openEngine() throws {
        guard !engine.running else { return }
        engineGeneration += 1
        let generation = engineGeneration
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try engine.start(config: ["data_dir": directory.path, "device_name": deviceName,
                                  "platform": "ios", "friendly_platform": "iOS"], event: { [weak self] role, name, payload in
            guard let self else { return }
            self.queue.async {
                guard self.engineGeneration == generation else { return }
                self.receive(role, name, payload)
            }
        }, video: { [inbox = video] bytes, size in
            inbox.submit(bytes, size: size)
        })
        do {
            engine.setRoleActive("host", false)
            // No incoming approvals or advertised pairing codes on this controller-only target.
            engine.setRoleActive("ui", false)
            _ = try engine.call("settings.update", ["auto_accept": false, "allow_control": false])
            try refresh()
            statusError = nil
        } catch {
            engine.stop()
            throw error
        }
    }

    func perform(_ action: String, arguments: Fields, completion: @escaping (Result<ActionResult, Error>) -> Void) {
        queue.async {
            let result = Result { try self.handle(action, arguments) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func handle(_ action: String, _ args: Fields) throws -> ActionResult {
        if let expected = args["sessionId"] as? String, expected != session { return .value(false) }
        switch action {
        case "getState": return .value(snapshot())
        case "refreshStatus":
            if engine.running { try refresh() }
            else { try openEngine() }
        case "connect":
            try connect(try Self.string(args, "target"), password: try Self.string(args, "password"), viewOnly: args["viewOnly"] as? Bool == true)
        case "retry":
            if let last { try connect(last.target, password: last.password, viewOnly: last.viewOnly) }
        case "disconnect":
            disconnect(clearRetry: true)
        case "theme":
            let value = try Self.string(args, "value")
            guard ["light", "dark", "system"].contains(value) else { throw Self.invalid("theme") }
            preferences.theme = value
        case "language":
            let value = try Self.string(args, "value")
            guard ["", "zh-Hans", "zh-Hant", "en", "ja"].contains(value) else { throw Self.invalid("language") }
            preferences.language = value
        case "updateSetting": try changeSetting(try Self.string(args, "key"), value: args["value"])
        case "addFavorite": preferences.addFavorite(try Self.string(args, "target"), alias: try Self.string(args, "alias"))
        case "toggleFavorite": preferences.toggleFavorite(try Self.string(args, "target"))
        case "removeRecent": preferences.remove(try Self.string(args, "target"))
        case "clearRecents": preferences.clearRecents()
        case "forceIdr": requestIDR(manual: true)
        case "quality": try setQuality(args)
        case "keyboard":
            let text = try Self.string(args, "text")
            if !text.isEmpty { send(["kind": "key_text", "text": String(text.prefix(500))]) }
            return .value(nil)
        case "keyCombo":
            guard let codes = args["codes"] as? [Int], (1...6).contains(codes.count),
                  codes.allSatisfy({ (4...231).contains($0) }) else { throw Self.invalid("codes") }
            if canControl {
                let keys = codes.reduce(into: [Int]()) { if !$0.contains($1) && !heldKeys.contains($1) { $0.append($1) } }
                for code in keys { key(code, down: true) }
                for code in keys.reversed() { key(code, down: false) }
            }
            return .value(nil)
        case "releaseInputs": releaseInputs(); return .value(nil)
        default: return .unsupported
        }
        publish()
        return .value(nil)
    }

    private func connect(_ raw: String, password: String, viewOnly: Bool) throws {
        guard phase == "idle" || phase == "closed" || phase == "failed" else { return }
        guard foreground, online else { throw EngineFailure(code: "signalingOffline", detail: "") }
        guard let target = IOSTarget.parse(raw), password.utf8.count <= 1024 else {
            throw EngineFailure(code: "invalidTarget", detail: "")
        }
        disconnect(clearRetry: false)
        last = (raw, password, viewOnly)
        phase = "connecting"
        publish()
        do {
            var id = target.value
            if target.isCode {
                let result = try engine.call("pairing.join", ["code": target.value])
                id = try Self.string(result, "device_id")
            }
            guard let normalized = IOSTarget.parse(id), !normalized.isCode, normalized.value == id,
                  id != device["id"] as? String else { throw EngineFailure(code: "invalidTarget", detail: "") }
            var params: Fields = ["device_id": id, "mode": viewOnly ? "view" : "control"]
            if !password.isEmpty { params["password"] = password }
            if target.isCode { params["pairing_code"] = target.value }
            let reply = try engine.call("session.connect", params)
            let sessionID = try Self.string(reply, "session_id")
            guard let number = UInt64(sessionID), number != 0, String(number) == sessionID else {
                throw EngineFailure(code: "actionFailed", detail: "Invalid session ID")
            }
            peer = id
            session = sessionID
        } catch {
            phase = "failed"
            publish()
            throw error
        }
    }

    /// Phase reported to Dart when the app backgrounds an active session.
    /// "closed" keeps the remote page (and its Reconnect action) alive in
    /// Dart's SessionRouter; "idle" would dismiss it. The retry credentials in
    /// `last` are retained separately so `retry` can reconnect from here.
    static func backgroundPhase(session: String) -> String {
        session.isEmpty ? "idle" : "closed"
    }

    /// Releases the active session. A background disconnect ends the session
    /// visibly (`closed`) without clearing `last`, so the foregrounded app
    /// offers Reconnect instead of silently dropping the remote page.
    private func disconnect(clearRetry: Bool, background: Bool = false) {
        let endedPhase = background ? Self.backgroundPhase(session: session) : "idle"
        releaseInputs()
        let previous = session
        session = ""
        peer = ""
        phase = endedPhase
        view = false
        control = false
        sessionError = nil
        transport = "quic"
        rtt = 0
        videoSize = nil
        lastIDR = -.infinity
        requestedH264 = false
        if clearRetry { last = nil }
        video.expect(session: nil)
        if !previous.isEmpty { _ = try? engine.call("session.close", ["session_id": previous]) }
    }

    func setForeground(_ active: Bool, disconnectOnBackground: Bool = false) {
        queue.async {
            let wasForeground = self.foreground
            if !active { self.releaseInputs() }
            self.foreground = active
            if disconnectOnBackground {
                self.disconnect(clearRetry: false, background: true)
            } else if active && !wasForeground {
                self.engine.networkChanged()
                try? self.refresh()
                self.requestIDR()
            }
            self.publish()
        }
    }

    func stop() {
        queue.async {
            self.disconnect(clearRetry: true)
            self.engine.stop()
            self.networkMonitor.cancel()
            self.online = false
            self.publish()
        }
    }

    private func receive(_ role: String, _ name: String, _ payload: Data) {
        guard engine.running, let fields = (try? JSONSerialization.jsonObject(with: payload)) as? Fields else { return }
        if name == "device.status" {
            online = fields["online"] as? Bool == true
            statusError = online ? nil : fields["error"] as? String
            publish()
            return
        }
        if name == "session.incoming" {
            if role == "host", let id = fields["session_id"] as? String {
                _ = try? engine.call("session.reject", ["session_id": id, "reason": "This device only initiates remote sessions"], role: "host")
            }
            return
        }
        guard role == "ui", !session.isEmpty, fields["session_id"] as? String == session else { return }
        switch name {
        case "session.state":
            guard fields["role"] as? String != "host", let next = fields["state"] as? String,
                  phase != "closed", phase != "failed",
                  ["connecting", "authorizing", "connected", "failed", "closed"].contains(next) else { return }
            if next != "connected" {
                releaseInputs()
                view = false
                control = false
                videoSize = nil
                if phase == "connected" { requestedH264 = false }
            }
            phase = next
            transport = fields["transport"] as? String ?? transport
            sessionError = (fields["error"] as? Fields)?["message"] as? String
        case "session.permission":
            guard phase != "closed", phase != "failed" else { return }
            let nextView = fields["view"] as? Bool == true
            let nextControl = nextView && last?.viewOnly == false && fields["control"] as? Bool == true
            if !nextControl { releaseInputs() }
            if !nextView { videoSize = nil }
            view = nextView
            control = nextControl
        case "session.control":
            guard fields["action"] as? String == "control_revoked", control else { return }
            releaseInputs()
            control = false
        case "session.stats":
            rtt = fields["rtt_ms"] as? Double ?? rtt
            transport = fields["transport"] as? String ?? transport
        default: return
        }
        video.expect(session: phase == "connected" && view ? UInt64(session) : nil)
        if phase == "connected" && view && !requestedH264 {
            requestedH264 = true
            // Current iOS preview decodes H.264; ask the remote host to select it.
            _ = try? engine.call("session.control", ["session_id": session, "action": "quality", "codec": "h264"])
            requestIDR()
            preferences.record(peer, viewOnly: last?.viewOnly ?? true)
        }
        publish()
    }

    private func refresh() throws {
        let info = try engine.call("device.info")
        device = ["id": info["device_id"] as? String ?? "", "name": info["name"] as? String ?? deviceName]
        online = info["server_connected"] as? Bool == true
        if online { statusError = nil }
        settings = ["serverUrl": info["server_url"] as? String ?? "",
                    "stun": (info["stun"] as? [String] ?? []).joined(separator: "\n"),
                    "enableRelay": info["enable_relay"] as? Bool ?? true,
                    "relayUrl": info["relay_url"] as? String ?? "",
                    "allowInsecureHttp": info["allow_insecure_http"] as? Bool ?? false]
    }

    private func changeSetting(_ key: String, value: Any?) throws {
        let params: Fields
        switch key {
        case "serverUrl", "relayUrl":
            guard let value = value as? String else { throw Self.invalid(key) }
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let components = URLComponents(string: text)
            let valid = ["http", "https"].contains(components?.scheme ?? "") &&
                components?.host?.isEmpty == false && components?.user == nil &&
                components?.password == nil && components?.query == nil && components?.fragment == nil
            guard valid || (key == "relayUrl" && text.isEmpty) else { throw EngineFailure(code: "badEndpoint", detail: "") }
            params = [key == "serverUrl" ? "server_url" : "relay_url": text]
        case "stun":
            guard let value = value as? String, value.utf8.count <= 8192 else { throw Self.invalid(key) }
            params = ["stun": value.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }]
        case "enableRelay", "allowInsecureHttp":
            guard let value = value as? Bool else { throw Self.invalid(key) }
            params = [key == "enableRelay" ? "enable_relay" : "allow_insecure_http": value]
        default: throw Self.invalid(key)
        }
        _ = try engine.call("settings.update", params)
        try refresh()
    }

    private func setQuality(_ args: Fields) throws {
        guard phase == "connected", view else { return }
        var params: Fields = ["session_id": session, "action": "quality"]
        if let resolution = args["resolution"] as? String,
           ["auto", "native", "1080p", "720p", "540p"].contains(resolution) { params["resolution"] = resolution }
        if let codec = args["codec"] as? String, codec == "h264" { params["codec"] = codec }
        if let fps = args["fps"] as? Int, (1...144).contains(fps) { params["fps"] = fps }
        if let bitrate = args["bitrateKbps"] as? Int, (500...500_000).contains(bitrate) { params["bitrate_kbps"] = bitrate }
        if params.count > 2 { _ = try engine.call("session.control", params) }
    }

    private func requestIDR(manual: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard foreground, phase == "connected", view, now - lastIDR >= (manual ? 0.25 : 1.0) else { return }
        lastIDR = now
        _ = try? engine.call("session.control", ["session_id": session, "action": "force_idr"])
    }

    func recoverVideo() { queue.async { self.requestIDR() } }

    func firstVideoFrame(_ header: IOSFrameHeader) {
        queue.async {
            guard self.phase == "connected", self.view, String(header.session) == self.session else { return }
            self.videoSize = (header.width, header.height)
            self.publish()
        }
    }

    func videoSurfaceReset(sessionID: UInt64) {
        queue.async {
            guard String(sessionID) == self.session else { return }
            self.releaseInputs()
            guard self.videoSize != nil else { return }
            self.videoSize = nil
            self.publish()
        }
    }

    func pointer(_ point: CGPoint, screen: Int, button: Bool?, sessionID: UInt64) {
        queue.async {
            guard self.canControl, String(sessionID) == self.session else { return }
            self.send(["kind": "mouse_move", "x": Double(point.x), "y": Double(point.y), "screen": screen])
            if let button, self.holdingButton != button {
                self.holdingButton = button
                self.send(["kind": "mouse_button", "button": 1, "down": button])
            }
        }
    }

    func hardwareKey(_ code: Int, down: Bool, sessionID: UInt64) {
        queue.async {
            guard String(sessionID) == self.session else { return }
            self.key(code, down: down)
        }
    }
    func releaseFromView() { queue.async { self.releaseInputs() } }

    private var canControl: Bool { foreground && phase == "connected" && view && control && !session.isEmpty }

    private func key(_ code: Int, down: Bool) {
        guard canControl, (4...231).contains(code) else { return }
        if down {
            guard heldKeys.insert(code).inserted else { return }
        } else if heldKeys.remove(code) == nil { return }
        send(["kind": "key", "code": code, "down": down])
    }

    private func send(_ event: Fields) { if canControl { engine.sendInput(session: session, event: event) } }

    private func releaseInputs() {
        if !session.isEmpty {
            for code in heldKeys { engine.sendInput(session: session, event: ["kind": "key", "code": code, "down": false]) }
            if holdingButton { engine.sendInput(session: session, event: ["kind": "mouse_button", "button": 1, "down": false]) }
        }
        heldKeys.removeAll()
        holdingButton = false
    }

    private func snapshot() -> Fields {
        var result: Fields = ["platform": "ios", "canShare": false, "engineRunning": engine.running,
                              "version": version, "serverOnline": online, "device": device,
                              "settings": settings, "recents": preferences.devices,
                              "theme": preferences.theme, "language": preferences.language,
                              "connecting": phase == "connecting" || phase == "authorizing"]
        result["statusError"] = statusError
        var controller: Fields = ["sessionId": session, "deviceId": peer, "label": peer, "state": phase,
                                  "view": view, "control": control, "rtt": rtt, "transport": transport, "codec": "H.264"]
        controller["error"] = sessionError
        controller["videoReady"] = videoSize != nil
        controller["width"] = videoSize?.width
        controller["height"] = videoSize?.height
        result["controller"] = controller
        return result
    }

    private func publish() { update(["type": "state", "state": snapshot()]) }
    private func notice(_ key: String, error: Bool) { update(["type": "notice", "key": key, "error": error]) }

    private static func string(_ fields: Fields, _ key: String) throws -> String {
        guard let value = fields[key] as? String else { throw invalid(key) }
        return value
    }
    private static func invalid(_ key: String) -> EngineFailure {
        EngineFailure(code: "actionFailed", detail: "Invalid argument: \(key)")
    }
}

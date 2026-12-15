import Foundation

struct EngineFailure: LocalizedError {
    let code: String
    let detail: String
    var errorDescription: String? { detail }
}

/// Owns the C handle on the client's serial queue. Go callbacks run on Go
/// threads; borrowed bounds-checked buffers never escape a callback.
final class GoEngine {
    typealias Object = [String: Any]
    typealias Event = (String, String, Data) -> Void
    typealias Video = (UnsafePointer<UInt8>, Int) -> Void

    private final class Callbacks {
        let event: Event
        let video: Video

        init(event: @escaping Event, video: @escaping Video) {
            self.event = event
            self.video = video
        }
    }

    private var handle: Int64 = 0
    private var callbacks: Unmanaged<Callbacks>?
    var running: Bool { handle != 0 }

    func start(config: Object, event: @escaping Event, video: @escaping Video) throws {
        guard !running else { return }
        let json = try Self.encode(config)
        let context = Unmanaged.passRetained(Callbacks(event: event, video: video))
        var error: UnsafeMutablePointer<CChar>?
        handle = json.withCString {
            nyadesk_start(UnsafeMutablePointer(mutating: $0), context.toOpaque(), { ptr, role, name, bytes, size in
                guard let ptr, let name, let bytes, size > 0, size <= 65_536 else { return }
                let target = Unmanaged<Callbacks>.fromOpaque(ptr).takeUnretainedValue()
                target.event(role.map { String(cString: $0) } ?? "", String(cString: name),
                             Data(bytes: bytes, count: Int(size)))
            }, { ptr, bytes, size in
                guard let ptr, let bytes, size > 30, size <= 16 * 1024 * 1024 else { return }
                Unmanaged<Callbacks>.fromOpaque(ptr).takeUnretainedValue().video(bytes, Int(size))
            }, nil, &error)
        }
        defer { if let error { nyadesk_free(error) } }
        guard running else {
            context.release()
            throw EngineFailure(code: "engineUnavailable", detail: error.map { String(cString: $0) } ?? "Go engine did not start")
        }
        callbacks = context
    }

    func stop() {
        guard running else { return }
        // nyadesk_stop blocks until the Go engine has shut down and every
        // callback invocation has returned (F-07). Only then is it safe to
        // drop the retained Callbacks box the C callbacks dereference with
        // takeUnretainedValue. Host threads calling stop() must not be inside
        // an engine callback; the event/video closures hand off async, so the
        // serial client queue this runs on is never needed to finish them.
        nyadesk_stop(handle)
        handle = 0
        callbacks?.release()
        callbacks = nil
    }

    func call(_ method: String, _ params: Object = [:], role: String = "ui") throws -> Object {
        guard running else { throw EngineFailure(code: "engineUnavailable", detail: "Go engine has not started") }
        let json = try Self.encode(params)
        let raw = role.withCString { role in
            method.withCString { method in
                json.withCString { json in
                    nyadesk_call(handle, UnsafeMutablePointer(mutating: role),
                                 UnsafeMutablePointer(mutating: method), UnsafeMutablePointer(mutating: json))
                }
            }
        }
        guard let raw else { throw EngineFailure(code: "engineUnavailable", detail: "Empty engine response") }
        defer { nyadesk_free(raw) }
        let reply = (try JSONSerialization.jsonObject(with: Data(String(cString: raw).utf8))) as? Object
        guard reply?["ok"] as? Bool == true else {
            let failure = reply?["error"] as? Object
            throw EngineFailure(code: failure?["code"] as? String ?? "actionFailed",
                                detail: failure?["message"] as? String ?? "Unexpected engine response")
        }
        return (reply?["result"] as? Object) ?? [:]
    }

    @discardableResult
    func sendInput(session: String, event: Object) -> Bool {
        guard running, let json = try? Self.encode(["session_id": session, "event": event]),
              json.utf8.count <= 65_536 else { return false }
        return json.withCString { nyadesk_send_input(handle, UnsafeMutablePointer(mutating: $0), Int32(json.utf8.count)) != 0 }
    }

    func setRoleActive(_ role: String, _ active: Bool) {
        if running { role.withCString { nyadesk_set_role_active(handle, UnsafeMutablePointer(mutating: $0), active ? 1 : 0) } }
    }

    func networkChanged() { if running { nyadesk_notify_network_changed(handle) } }

    private static func encode(_ object: Object) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
}

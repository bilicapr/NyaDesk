import Foundation
import NyaDeskNet

// The preflight links this standalone probe; it does not execute it on iOS.
private enum SmokeError: Error {
    case missingReply
    case startup(String)
    case unexpectedDeviceInfo
    case engineDidNotStop
}

private struct DeviceInfo: Decodable {
    let device_id: String
    let platform: String
    let server_connected: Bool
}

private struct Reply: Decodable {
    struct Failure: Decodable { let code: String }
    let ok: Bool
    let result: DeviceInfo?
    let error: Failure?
}

private func rpc(_ handle: Int64, _ method: String) throws -> Reply {
    guard let value = "ui".withCString({ role in
        method.withCString { name in
            "{}".withCString { params in
                nyadesk_call(handle, UnsafeMutablePointer(mutating: role),
                    UnsafeMutablePointer(mutating: name), UnsafeMutablePointer(mutating: params))
            }
        }
    }) else { throw CocoaError(.fileReadUnknown) }
    defer { nyadesk_free(value) }
    return try JSONDecoder().decode(Reply.self, from: Data(String(cString: value).utf8))
}

private func run(in directory: URL) throws {
    let options: [String: Any] = [
        "data_dir": directory.path,
        "device_name": "iOS Bridge Smoke",
        "platform": "ios",
        "friendly_platform": "iOS",
        "disable_signal": true,
    ]
    let config = try JSONSerialization.data(withJSONObject: options)
    var failure: UnsafeMutablePointer<CChar>?
    let handle = String(decoding: config, as: UTF8.self).withCString { value in
        nyadesk_start(UnsafeMutablePointer(mutating: value), nil, nil, nil, nil, &failure)
    }
    let startupError = failure.map { String(cString: $0) }
    if let failure { nyadesk_free(failure) }
    guard handle != 0 else { throw SmokeError.startup(startupError ?? "Go engine did not start") }
    let reply: Reply = try {
        defer { nyadesk_stop(handle) }
        return try rpc(handle, "device.info")
    }()
    guard reply.ok, let info = reply.result,
          info.device_id.count == 9, info.platform == "ios", !info.server_connected else {
        throw SmokeError.unexpectedDeviceInfo
    }
    let stopped = try rpc(handle, "device.info")
    guard !stopped.ok, stopped.error?.code == "DEVICE_OFFLINE" else { throw SmokeError.engineDidNotStop }
    print("NyaDesk bridge lifecycle OK")
}

private func smoke() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("nyadesk-ios-smoke-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    try run(in: directory)
}

try smoke()

import Foundation

struct IOSTarget: Equatable {
    let value: String
    let isCode: Bool

    static func parse(_ input: String) -> Self? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.range(of: "^[A-Za-z0-9]{6}$", options: .regularExpression) != nil {
            return .init(value: trimmed, isCode: true)
        }
        let compact = trimmed.replacingOccurrences(of: "[\\s-]", with: "", options: .regularExpression)
        if compact.range(of: "^[0-9]{6}$", options: .regularExpression) != nil {
            return .init(value: compact, isCode: true)
        }
        guard compact.range(of: "^[2-9A-HJ-NP-Za-hj-np-z]{9}$", options: .regularExpression) != nil else { return nil }
        return .init(value: compact.uppercased(), isCode: false)
    }
}

/// Accessed on the client queue; no pairing code or session password is persisted here.
final class IOSPreferences {
    private let store: UserDefaults
    private let historyKey = "nyadesk.devices.v1"

    init(store: UserDefaults = .standard) { self.store = store }

    var theme: String {
        get { store.string(forKey: "nyadesk.theme") ?? "system" }
        set { store.set(newValue, forKey: "nyadesk.theme") }
    }
    var language: String {
        get { store.string(forKey: "nyadesk.language") ?? "" }
        set { store.set(newValue, forKey: "nyadesk.language") }
    }
    var devices: [[String: Any]] { (store.array(forKey: historyKey) as? [[String: Any]]) ?? [] }

    func record(_ id: String, viewOnly: Bool) {
        update(id) { row in
            row["lastUsed"] = Int64(Date().timeIntervalSince1970 * 1000)
            row["mode"] = viewOnly ? "view" : "control"
        }
    }

    func addFavorite(_ id: String, alias: String) {
        update(id) { row in
            row["favorite"] = true
            row["alias"] = String(alias.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        }
    }

    func toggleFavorite(_ id: String) {
        guard devices.contains(where: { $0["target"] as? String == id }) else { return }
        update(id) { $0["favorite"] = $0["favorite"] as? Bool != true }
    }

    func remove(_ id: String) { save(devices.filter { $0["target"] as? String != id }) }

    func clearRecents() {
        save(devices.filter { $0["favorite"] as? Bool == true }.map { row in
            var favorite = row
            favorite["lastUsed"] = Int64(0)
            return favorite
        })
    }

    private func update(_ id: String, change: (inout [String: Any]) -> Void) {
        guard let target = IOSTarget.parse(id), !target.isCode else { return }
        let current = devices
        var row = current.first { $0["target"] as? String == target.value } ?? [
            "target": target.value, "label": target.value, "alias": "", "favorite": false,
            "lastUsed": Int64(0), "mode": "control",
        ]
        change(&row)
        save([row] + current.filter { $0["target"] as? String != target.value })
    }

    private func save(_ rows: [[String: Any]]) {
        let sorted = rows.sorted { ($0["lastUsed"] as? Int64 ?? 0) > ($1["lastUsed"] as? Int64 ?? 0) }
        let favorites = sorted.filter { $0["favorite"] as? Bool == true }
        let others = sorted.filter { $0["favorite"] as? Bool != true && ($0["lastUsed"] as? Int64 ?? 0) > 0 }
        store.set(favorites + Array(others.prefix(10)), forKey: historyKey)
    }
}

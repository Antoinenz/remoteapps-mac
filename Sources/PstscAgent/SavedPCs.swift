import CryptoKit
import Foundation

struct Credentials {
    var host: String
    var username: String
    var password: String
}

/// A PC in the connect window's list. The password is not here: it lives in the Keychain.
struct SavedPC: Codable, Equatable {
    var id = UUID()
    var name = ""
    var host = ""
    var user = ""
    var rememberPassword = true

    var title: String {
        if !name.isEmpty { return name }
        return host.isEmpty ? L("New PC") : host
    }

    var subtitle: String {
        if host.isEmpty { return "" }
        if user.isEmpty { return name.isEmpty ? "" : host }
        return "\(user) @ \(host)"
    }

    func matches(host: String, user: String) -> Bool {
        self.host.caseInsensitiveCompare(host) == .orderedSame && self.user == user
    }
}

/// The saved PCs, in the order the user added them.
enum SavedPCStore {
    private static let key = "savedPCs"
    /// Earlier builds kept up to eight recent "host"/"user" pairs here.
    private static let legacyKey = "recentPCs"

    static var all: [SavedPC] {
        get {
            let defaults = UserDefaults.standard
            if let data = defaults.data(forKey: key),
               let list = try? JSONDecoder().decode([SavedPC].self, from: data) {
                return list
            }
            return legacyList()
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
    }

    /// Copies the old recent list over once; afterwards `all` reads the new key only.
    static func migrate() {
        guard UserDefaults.standard.data(forKey: key) == nil else { return }
        let list = legacyList()
        if !list.isEmpty { all = list }
    }

    private static func legacyList() -> [SavedPC] {
        let defaults = UserDefaults.standard
        var list: [SavedPC] = []
        let recents = (defaults.array(forKey: legacyKey) as? [[String: String]]) ?? []
        for entry in recents {
            guard let host = entry["host"], !host.isEmpty,
                  !list.contains(where: { $0.host.caseInsensitiveCompare(host) == .orderedSame }) else { continue }
            list.append(legacyPC(host: host, user: entry["user"] ?? ""))
        }
        if let last = CredentialStore.lastUsed, !list.contains(where: { $0.matches(host: last.host, user: last.user) }) {
            list.insert(legacyPC(host: last.host, user: last.user), at: 0)
        }
        return list
    }

    /// Until the list is first saved it is rebuilt on every read, so its ids must not change.
    private static func legacyPC(host: String, user: String) -> SavedPC {
        var bytes = Array(Insecure.MD5.hash(data: Data("\(user)@\(host.lowercased())".utf8)))
        bytes[6] = (bytes[6] & 0x0F) | 0x30 // version 3 (name-based) UUID
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let id = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                             bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        return SavedPC(id: id, host: host, user: user)
    }

    /// Adds the PC or updates the saved one with the same id.
    static func upsert(_ pc: SavedPC) {
        var list = all
        if let index = list.firstIndex(where: { $0.id == pc.id }) {
            list[index] = pc
        } else {
            list.append(pc)
        }
        all = list
    }

    static func remove(id: UUID) {
        all = all.filter { $0.id != id }
    }
}

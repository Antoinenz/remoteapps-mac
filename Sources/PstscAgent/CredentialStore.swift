import Foundation
import Security
import ServiceManagement

/// Passwords in the Keychain (one item per user@host), plus which PC to connect to at launch.
/// Remembering a password and connecting automatically are separate choices.
enum CredentialStore {
    private static let service = "com.antoinenz.remoteapps"
    /// Passwords saved by the Pstsc/kkguai builds; read once and copied to the new service.
    private static let legacyService = Migration.legacyBundleID
    private enum Key {
        /// The PC used last, which the connect window selects when it opens.
        static let host = "host"
        static let user = "username"
        /// The PC to connect to at launch. Earlier builds used the last PC when "autoConnect" was on.
        static let autoConnect = "autoConnect"
        static let autoHost = "autoConnectHost"
        static let autoUser = "autoConnectUser"
    }

    // MARK: Passwords

    /// Saves (or replaces) the password for this user on this PC. False when the Keychain refuses.
    @discardableResult
    static func savePassword(_ credentials: Credentials) -> Bool {
        let query = baseQuery(credentials.host, credentials.username, service: service)
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = Data(credentials.password.utf8)
        item[kSecAttrLabel as String] = "remoteapps — \(credentials.host)"
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func deletePassword(host: String, user: String) {
        SecItemDelete(baseQuery(host, user, service: service) as CFDictionary)
        SecItemDelete(baseQuery(host, user, service: legacyService) as CFDictionary)
    }

    /// Whether a password is saved, without reading it (so macOS never asks for permission here).
    static func hasPassword(host: String, user: String) -> Bool {
        guard !host.isEmpty, !user.isEmpty else { return false }
        for name in [service, legacyService] {
            var query = baseQuery(host, user, service: name)
            query[kSecReturnAttributes as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            if SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess { return true }
        }
        return false
    }

    /// The saved password, if any. Looks under the old app's name too and moves it over.
    static func password(host: String, user: String) -> String? {
        if let current = readPassword(host, user, service: service) { return current }
        guard let legacy = readPassword(host, user, service: legacyService) else { return nil }
        if savePassword(Credentials(host: host, username: user, password: legacy)) {
            SecItemDelete(baseQuery(host, user, service: legacyService) as CFDictionary)
        }
        return legacy
    }

    /// Keeps a saved password when the PC's address or user name is edited.
    static func movePassword(fromHost: String, fromUser: String, toHost: String, toUser: String) {
        guard fromHost != toHost || fromUser != toUser, !toHost.isEmpty, !toUser.isEmpty,
              let password = password(host: fromHost, user: fromUser),
              savePassword(Credentials(host: toHost, username: toUser, password: password)) else { return }
        deletePassword(host: fromHost, user: fromUser)
    }

    // MARK: Connect at launch

    /// Credentials to connect with right after launch, if the user chose that and a password is saved.
    static func savedForAutoConnect() -> Credentials? {
        guard let target = autoConnectTarget,
              let password = password(host: target.host, user: target.user) else { return nil }
        return Credentials(host: target.host, username: target.user, password: password)
    }

    static var autoConnectTarget: (host: String, user: String)? {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: Key.autoConnect),
              let host = defaults.string(forKey: Key.autoHost) ?? defaults.string(forKey: Key.host), !host.isEmpty,
              let user = defaults.string(forKey: Key.autoUser) ?? defaults.string(forKey: Key.user), !user.isEmpty
        else { return nil }
        return (host, user)
    }

    static func isAutoConnect(host: String, user: String) -> Bool {
        guard let target = autoConnectTarget else { return false }
        return target.host.caseInsensitiveCompare(host) == .orderedSame && target.user == user
    }

    /// Turning it on points it at this PC; turning it off only matters when this PC is the one.
    static func setAutoConnect(_ enabled: Bool, host: String, user: String) {
        let defaults = UserDefaults.standard
        if enabled {
            defaults.set(host, forKey: Key.autoHost)
            defaults.set(user, forKey: Key.autoUser)
            defaults.set(true, forKey: Key.autoConnect)
        } else if isAutoConnect(host: host, user: user) {
            defaults.set(false, forKey: Key.autoConnect)
        }
    }

    static func setLastUsed(host: String, user: String) {
        let defaults = UserDefaults.standard
        // Pin auto-connect to its PC before "last used" moves on (earlier builds read it from there).
        if defaults.bool(forKey: Key.autoConnect), defaults.string(forKey: Key.autoHost) == nil {
            defaults.set(defaults.string(forKey: Key.host), forKey: Key.autoHost)
            defaults.set(defaults.string(forKey: Key.user), forKey: Key.autoUser)
        }
        defaults.set(host, forKey: Key.host)
        defaults.set(user, forKey: Key.user)
    }

    static var lastUsed: (host: String, user: String)? {
        let defaults = UserDefaults.standard
        guard let host = defaults.string(forKey: Key.host), !host.isEmpty else { return nil }
        return (host, defaults.string(forKey: Key.user) ?? "")
    }

    // MARK: Keychain queries

    private static func baseQuery(_ host: String, _ user: String, service: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: "\(user)@\(host)"]
    }

    private static func readPassword(_ host: String, _ user: String, service: String) -> String? {
        var query = baseQuery(host, user, service: service)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// "Open remoteapps at login" through the system login items (only works for the installed app).
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    /// Returns an error message when macOS refuses, e.g. when running outside an app bundle.
    static func setEnabled(_ enabled: Bool) -> String? {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

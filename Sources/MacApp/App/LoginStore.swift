import DownloadEngine
import Foundation
import Observation
import Security

/// Logins for sites and for single downloads, kept in the user's Keychain (passwords never touch our files).
/// The list (site and user) is mirrored in memory for the engine, which asks from its own threads.
final class LoginKeychain: @unchecked Sendable {
    private let lock = NSLock()
    private var sites: [SiteLogin] = []
    private var downloads: [UUID: String] = [:]
    /// Passwords already read this session, so the Keychain is asked once per login.
    private var passwords: [String: String] = [:]

    private let siteService: String
    private let downloadService: String
    private let proxyService: String
    private let cookieService: String

    init() {
        let base = Bundle.main.bundleIdentifier ?? "app.downloads"
        siteService = base + ".site-login"
        downloadService = base + ".download-login"
        proxyService = base + ".proxy-login"
        cookieService = base + ".download-cookies"
        reload()
    }

    // MARK: Reading

    var siteLogins: [SiteLogin] { lock.lock(); defer { lock.unlock() }; return sites }

    func downloadUser(_ id: UUID) -> String? { lock.lock(); defer { lock.unlock() }; return downloads[id] }

    /// The login for a download's request: its own login first, then the closest site login.
    func login(for id: UUID, url: URL) -> LoginCredential? {
        lock.lock()
        let own = downloads[id]
        let site = SiteLogin.best(for: url, in: sites)
        lock.unlock()
        if let own, let password = password(service: downloadService, account: id.uuidString) {
            return LoginCredential(user: own, password: password)
        }
        if let site, let password = password(service: siteService, account: site.id) {
            return LoginCredential(user: site.user, password: password)
        }
        return nil
    }

    func sitePassword(_ login: SiteLogin) -> String? { password(service: siteService, account: login.id) }

    // MARK: Changing

    func saveSite(_ login: SiteLogin, password: String, replacing old: SiteLogin? = nil) {
        if let old, old.id != login.id { removeSite(old) }
        let meta = (try? JSONEncoder().encode(login)) ?? Data()
        save(service: siteService, account: login.id, password: password,
             label: "\(AppInfo.name) login for \(login.site)", meta: meta)
        reload()
    }

    func removeSite(_ login: SiteLogin) {
        delete(service: siteService, account: login.id)
        reload()
    }

    func saveDownload(_ id: UUID, user: String, password: String) {
        save(service: downloadService, account: id.uuidString, password: password,
             label: "\(AppInfo.name) login for a download", meta: Data(user.utf8))
        reload()
    }

    func removeDownload(_ id: UUID) {
        guard downloadUser(id) != nil else { return }
        delete(service: downloadService, account: id.uuidString)
        reload()
    }

    /// The SOCKS proxy's password (Settings › Proxy).
    func proxyPassword() -> String? { password(service: proxyService, account: "socks") }

    func saveProxyPassword(_ password: String) {
        if password.isEmpty { delete(service: proxyService, account: "socks") }
        else { save(service: proxyService, account: "socks", password: password, label: "\(AppInfo.name) SOCKS proxy", meta: Data()) }
    }

    // MARK: Keychain

    private func reload() {
        var newSites: [SiteLogin] = []
        for attributes in list(service: siteService) {
            if let data = attributes[kSecAttrGeneric as String] as? Data, let login = try? JSONDecoder().decode(SiteLogin.self, from: data) {
                newSites.append(login)
            }
        }
        var newDownloads: [UUID: String] = [:]
        for attributes in list(service: downloadService) {
            if let account = attributes[kSecAttrAccount as String] as? String, let id = UUID(uuidString: account),
               let data = attributes[kSecAttrGeneric as String] as? Data {
                newDownloads[id] = String(decoding: data, as: UTF8.self)
            }
        }
        lock.lock()
        sites = newSites.sorted { $0.site.localizedStandardCompare($1.site) == .orderedAscending }
        downloads = newDownloads
        lock.unlock()
    }

    private func list(service: String) -> [[String: Any]] {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecMatchLimit as String: kSecMatchLimitAll, kSecReturnAttributes as String: true]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return [] }
        return result as? [[String: Any]] ?? []
    }

    private func password(service: String, account: String) -> String? {
        let key = service + "/" + account
        lock.lock()
        if let cached = passwords[key] { lock.unlock(); return cached }
        lock.unlock()
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecReturnData as String: true]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        let password = String(decoding: data, as: UTF8.self)
        lock.lock(); passwords[key] = password; lock.unlock()
        return password
    }

    private func save(service: String, account: String, password: String, label: String, meta: Data) {
        let match: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
        let values: [String: Any] = [kSecValueData as String: Data(password.utf8), kSecAttrLabel as String: label,
                                     kSecAttrGeneric as String: meta]
        if SecItemUpdate(match as CFDictionary, values as CFDictionary) == errSecItemNotFound {
            SecItemAdd(match.merging(values) { $1 } as CFDictionary, nil)
        }
        lock.lock(); passwords[service + "/" + account] = password; lock.unlock()
    }

    /// Deletes every login and password this app keeps in the Keychain (site and download logins, the proxy's).
    /// Returns how many items were deleted.
    @discardableResult
    func removeEverything() -> Int {
        var removed = 0
        for service in [siteService, downloadService, proxyService, cookieService] {
            let match: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
            // One item per call on some Keychains; stop when none is left (or something else goes wrong).
            for _ in 0..<10_000 where SecItemDelete(match as CFDictionary) == errSecSuccess { removed += 1 }
        }
        lock.lock(); passwords = [:]; sites = []; downloads = [:]; lock.unlock()
        return removed
    }

    /// How many logins and passwords this app keeps in the Keychain.
    var storedCount: Int {
        [siteService, downloadService, proxyService, cookieService].map { list(service: $0).count }.reduce(0, +)
    }

    private func delete(service: String, account: String) {
        let match: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
        SecItemDelete(match as CFDictionary)
        lock.lock(); passwords[service + "/" + account] = nil; lock.unlock()
    }
}

/// Unfinished downloads' cookies, one Keychain item per download, so they can resume after a restart.
extension LoginKeychain: CookieKeeper {
    func keep(_ cookies: KeptCookies, for id: UUID) {
        guard let data = try? JSONEncoder().encode(cookies) else { return }
        save(service: cookieService, account: id.uuidString, password: String(decoding: data, as: UTF8.self),
             label: "\(AppInfo.name) download cookies", meta: Data())
    }

    func cookies(for id: UUID) -> KeptCookies? {
        password(service: cookieService, account: id.uuidString).flatMap { try? JSONDecoder().decode(KeptCookies.self, from: Data($0.utf8)) }
    }

    func forget(_ id: UUID) { delete(service: cookieService, account: id.uuidString) }

    func keptIDs() -> Set<UUID> {
        Set(list(service: cookieService).compactMap { ($0[kSecAttrAccount as String] as? String).flatMap(UUID.init(uuidString:)) })
    }
}

/// The observable side of the logins, for Settings and the login prompt.
@MainActor
@Observable
final class Logins {
    @ObservationIgnored let keychain = LoginKeychain()
    private(set) var sites: [SiteLogin] = []

    init() { sites = keychain.siteLogins }

    func save(_ login: SiteLogin, password: String, replacing old: SiteLogin? = nil) {
        keychain.saveSite(login, password: password, replacing: old)
        sites = keychain.siteLogins
    }

    func remove(_ login: SiteLogin) {
        keychain.removeSite(login)
        sites = keychain.siteLogins
    }
}

/// A download that stopped because the server wants a login.
struct LoginRequest: Identifiable {
    let id = UUID()
    var downloadID: UUID
    var host: String
}

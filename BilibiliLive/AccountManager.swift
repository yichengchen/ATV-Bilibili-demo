import Foundation
import SwiftyJSON

final class AccountManager {
    struct Profile: Codable, Equatable {
        let mid: Int
        var username: String
        var avatar: String
    }

    struct Account: Codable, Equatable {
        var token: LoginToken
        var profile: Profile
        var cookies: [StoredCookie]
        var lastActiveAt: Date
    }

    static let shared = AccountManager()
    static let didUpdateNotification = Notification.Name("AccountManagerDidUpdate")

    private let accountsKey = "app.multiple.accounts"
    private let activeKey = "app.multiple.accounts.active"
    private let storage = UserDefaults.standard

    private var storedAccounts: [Account] = []
    private var activeMID: Int?
    // Changes even when the user switches away and back to the same UID.
    private(set) var sessionRevision = UUID()
    private var webStartup: Task<Void, Never>?
    private var refreshingRevision: UUID?

    private init() {
        loadFromStorage()
    }

    // MARK: - Public

    var accounts: [Account] {
        storedAccounts.sorted(by: { $0.lastActiveAt > $1.lastActiveAt })
    }

    var activeAccount: Account? {
        guard let activeMID else { return nil }
        return storedAccounts.first(where: { $0.profile.mid == activeMID })
    }

    var isLoggedIn: Bool { activeAccount != nil }

    func bootstrap() {
        if activeAccount == nil, let first = storedAccounts.sorted(by: { $0.lastActiveAt > $1.lastActiveAt }).first {
            activeMID = first.profile.mid
            persistActiveMID()
        }
        applyActiveAccountCookies()
        startWebSession()
    }

    func registerAccount(token: LoginToken, cookies: [HTTPCookie]) {
        let profile = storedAccounts.first(where: { $0.profile.mid == token.mid })?.profile
            ?? Profile(mid: token.mid, username: "UID \(token.mid)", avatar: "")
        let account = Account(token: token,
                              profile: profile,
                              cookies: cookies.map(StoredCookie.init),
                              lastActiveAt: Date())
        upsert(account: account)
        setActiveAccount(mid: token.mid)
        refreshActiveAccountProfile()
    }

    func setActiveAccount(_ account: Account) {
        setActiveAccount(mid: account.profile.mid)
    }

    func setActiveAccount(mid: Int) {
        guard storedAccounts.contains(where: { $0.profile.mid == mid }) else { return }
        invalidateSession()
        activeMID = mid
        updateAccount(mid: mid) { account in
            account.lastActiveAt = Date()
        }
        applyActiveAccountCookies()
        persistAll()
        startWebSession()
        notifyChange()
    }

    func beginRefresh() -> (revision: UUID, token: LoginToken)? {
        guard let token = activeAccount?.token, refreshingRevision == nil else { return nil }
        refreshingRevision = sessionRevision
        return (sessionRevision, token)
    }

    func finishRefresh(revision: UUID) {
        if refreshingRevision == revision { refreshingRevision = nil }
    }

    func isCurrentSession(_ revision: UUID, token: LoginToken) -> Bool {
        revision == sessionRevision && activeAccount?.token == token
    }

    func applyRefresh(token: LoginToken, cookies: [HTTPCookie], replacing previousToken: LoginToken, revision: UUID) {
        guard isCurrentSession(revision, token: previousToken),
              token.mid == previousToken.mid, let mid = activeMID else { return }

        // Refresh updates this account's login cookies, not its entire web session.
        let jar = CookieHandler.shared
        jar.mergeCookies(cookies)
        let snapshot = jar.currentStoredCookies()
        updateAccount(mid: mid) { account in
            account.token = token
            account.cookies = snapshot
            account.lastActiveAt = Date()
        }
        persistAll()
        notifyChange()
    }

    @MainActor
    func waitForWebSession() async throws {
        guard isLoggedIn else { throw CancellationError() }
        let revision = sessionRevision
        await webStartup?.value
        guard revision == sessionRevision else { throw CancellationError() }
        try Task.checkCancellation()
    }

    func updateActiveProfile(username: String, avatar: String) {
        guard let mid = activeAccount?.profile.mid else { return }
        updateAccount(mid: mid) { account in
            account.profile.username = username
            account.profile.avatar = avatar
        }
        persistAll()
        notifyChange()
    }

    func refreshActiveAccountProfile() {
        guard let token = activeAccount?.token else { return }
        let revision = sessionRevision
        WebRequest.requestLoginInfo(accessKey: token.accessToken) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.sessionRevision == revision else { return }
                switch result {
                case let .success(json):
                    self.updateActiveProfile(username: json["uname"].stringValue,
                                             avatar: json["face"].stringValue)
                case .failure:
                    break
                }
            }
        }
    }

    func syncActiveAccountCookies() {
        guard let mid = activeAccount?.profile.mid else { return }
        let cookies = CookieHandler.shared.currentStoredCookies()
        updateAccount(mid: mid) { account in
            account.cookies = cookies
        }
        persistAll()
    }

    @discardableResult
    func removeAccount(_ account: Account) -> Bool {
        storedAccounts.removeAll(where: { $0.profile.mid == account.profile.mid })
        persistAccounts()
        let removedActive = activeMID == account.profile.mid
        if removedActive {
            invalidateSession()
            activeMID = nil
            persistActiveMID()
            if let next = storedAccounts.sorted(by: { $0.lastActiveAt > $1.lastActiveAt }).first {
                setActiveAccount(mid: next.profile.mid)
            } else {
                CookieHandler.shared.removeCookie()
                notifyChange()
            }
        } else {
            notifyChange()
        }
        return !storedAccounts.isEmpty
    }

    func removeAllAccounts() {
        invalidateSession()
        storedAccounts.removeAll()
        persistAccounts()
        activeMID = nil
        persistActiveMID()
        CookieHandler.shared.removeCookie()
        notifyChange()
    }

    func handleAuthenticationFailure() {
        guard let account = activeAccount else { return }
        _ = removeAccount(account)
    }

    // MARK: - Private helpers

    private func invalidateSession() {
        sessionRevision = UUID()
        refreshingRevision = nil
        webStartup?.cancel()
        webStartup = nil
    }

    private func startWebSession() {
        guard isLoggedIn else { return }
        let revision = sessionRevision
        let cookies = CookieHandler.shared.currentStoredCookies()
        webStartup = Task { @MainActor [weak self] in
            let issuedCookies = await WebRequest.requestIndex(cookies: cookies)
            guard let self, !Task.isCancelled, self.sessionRevision == revision else { return }
            // A startup response cannot replace cookies already installed by a refresh.
            CookieHandler.shared.mergeCookies(issuedCookies, replacingExisting: false)
            self.syncActiveAccountCookies()
        }
    }

    private func applyActiveAccountCookies() {
        guard let cookies = activeAccount?.cookies else { return }
        CookieHandler.shared.replaceCookies(with: cookies)
    }

    private func loadFromStorage() {
        if let data = storage.data(forKey: accountsKey) {
            do {
                storedAccounts = try JSONDecoder().decode([Account].self, from: data)
            } catch {
                storedAccounts = []
            }
        }
        if storage.object(forKey: activeKey) != nil {
            let mid = storage.integer(forKey: activeKey)
            activeMID = storedAccounts.contains(where: { $0.profile.mid == mid }) ? mid : nil
        }
    }

    private func persistAll() {
        persistAccounts()
        persistActiveMID()
    }

    private func persistAccounts() {
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(storedAccounts) {
            storage.set(data, forKey: accountsKey)
        } else {
            storage.removeObject(forKey: accountsKey)
        }
    }

    private func persistActiveMID() {
        if let activeMID {
            storage.set(activeMID, forKey: activeKey)
        } else {
            storage.removeObject(forKey: activeKey)
        }
    }

    private func upsert(account: Account) {
        if let index = storedAccounts.firstIndex(where: { $0.profile.mid == account.profile.mid }) {
            storedAccounts[index] = account
        } else {
            storedAccounts.append(account)
        }
    }

    private func updateAccount(mid: Int, update: (inout Account) -> Void) {
        guard let index = storedAccounts.firstIndex(where: { $0.profile.mid == mid }) else { return }
        update(&storedAccounts[index])
    }

    private func notifyChange() {
        NotificationCenter.default.post(name: AccountManager.didUpdateNotification, object: self)
    }
}

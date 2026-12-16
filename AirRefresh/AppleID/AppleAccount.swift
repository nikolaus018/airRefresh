import Foundation
import Observation
import Security

/// The Apple ID AirRefresh signs in with on its own, so a refresh never
/// depends on Xcode's session still being alive.
///
/// Xcode keeps a free account's session in a keychain token that lapses or
/// disappears every week or two, and once it is gone every `xcodebuild
/// -allowProvisioningUpdates` fails with "No Accounts" until someone signs in
/// again by hand. AirRefresh instead keeps the Apple ID password in the login
/// keychain (the same place Xcode keeps its token) and, whenever its developer
/// token runs out, signs in again by itself, exactly as Xcode's own sign-in does.
@MainActor
@Observable
final class AppleAccount {
    static let shared = AppleAccount()

    enum State: Equatable {
        case signedOut
        case working(String)
        case awaitingCode(viaSMS: Bool)
        case signedIn
        /// Signed in once, but the last silent renewal needs the user.
        case needsAttention(String)
    }

    private(set) var state: State = .signedOut
    private(set) var username: String = ""
    private(set) var teams: [DeveloperServices.Team] = []
    private(set) var lastError: String?

    var isConfigured: Bool { !username.isEmpty }

    private let store: CredentialStore
    private var pending: (login: GrandSlam.Login, password: String)?
    private var session: CachedSession?
    private var renewal: Task<DeveloperServices, Error>?

    struct CachedSession: Codable, Equatable, Sendable {
        var login: GrandSlam.Login
        var token: GrandSlam.AppToken
    }

    init(store: CredentialStore = .keychain) {
        self.store = store
        username = UserDefaults.standard.string(forKey: Self.usernameKey) ?? ""
        if !username.isEmpty {
            session = store.loadSession(username)
            state = store.loadPassword(username) == nil ? .needsAttention("Sign in again to save your password.") : .signedIn
            if let cached = UserDefaults.standard.array(forKey: Self.teamsKey) as? [[String]] {
                teams = cached.compactMap { $0.count == 3 ? .init(id: $0[0], name: $0[1], type: $0[2]) : nil }
            }
        }
    }

    private static let usernameKey = "AppleID.username"
    private static let teamsKey = "AppleID.teams"

    // MARK: Interactive sign-in

    func signIn(username rawUsername: String, password: String) async {
        let username = rawUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !username.isEmpty, !password.isEmpty else { return }
        lastError = nil
        state = .working("Signing in…")
        do {
            let anisette = try Anisette.current()
            let login = try await GrandSlam.signIn(username: username, password: password, anisette: anisette)
            if let factor = login.secondFactor {
                pending = (login, password)
                self.username = username
                if factor == .sms {
                    try await GrandSlam.requestSMSCode(login, anisette: anisette)
                } else {
                    try await GrandSlam.requestTrustedDeviceCode(login, anisette: anisette)
                }
                state = .awaitingCode(viaSMS: factor == .sms)
                return
            }
            try await finishSignIn(username: username, password: password, login: login, anisette: anisette)
        } catch {
            fail(error)
        }
    }

    /// Switches a pending two-factor sign-in over to a text message.
    func sendCodeBySMS() async {
        guard let pending else { return }
        do {
            try await GrandSlam.requestSMSCode(pending.login, anisette: try Anisette.current())
            state = .awaitingCode(viaSMS: true)
        } catch {
            lastError = error.localizedDescription
        }
    }

    func submitCode(_ code: String) async {
        guard let pending, case .awaitingCode(let viaSMS) = state else { return }
        let trimmed = code.filter(\.isNumber)
        guard !trimmed.isEmpty else { return }
        lastError = nil
        state = .working("Checking the code…")
        do {
            let anisette = try Anisette.current()
            try await GrandSlam.submitCode(trimmed, for: pending.login, viaSMS: viaSMS, anisette: anisette)
            // A verified machine signs in again without a second factor, and
            // only that second sign-in is allowed to hand out app tokens.
            let login = try await GrandSlam.signIn(username: username, password: pending.password, anisette: anisette)
            guard login.secondFactor == nil else {
                throw AppleIDError.server("Apple still wants a verification code. Try signing in again.")
            }
            try await finishSignIn(username: username, password: pending.password, login: login, anisette: anisette)
        } catch {
            state = .awaitingCode(viaSMS: viaSMS)
            lastError = error.localizedDescription
        }
    }

    func cancelSignIn() {
        pending = nil
        lastError = nil
        state = isConfigured && store.loadPassword(username) != nil ? .signedIn : .signedOut
        if state == .signedOut { username = "" }
    }

    func signOut() {
        store.delete(username)
        UserDefaults.standard.removeObject(forKey: Self.usernameKey)
        UserDefaults.standard.removeObject(forKey: Self.teamsKey)
        username = ""
        teams = []
        session = nil
        pending = nil
        lastError = nil
        state = .signedOut
    }

    private func finishSignIn(username: String, password: String,
                              login: GrandSlam.Login, anisette: Anisette) async throws {
        let token = try await GrandSlam.xcodeToken(for: login, anisette: anisette)
        let services = DeveloperServices(token: token, anisette: anisette)
        let teams = try await services.teams()

        try store.savePassword(password, username)
        let session = CachedSession(login: login, token: token)
        store.saveSession(session, username)
        UserDefaults.standard.set(username, forKey: Self.usernameKey)
        UserDefaults.standard.set(teams.map { [$0.id, $0.name, $0.type] }, forKey: Self.teamsKey)

        self.username = username
        self.session = session
        self.teams = teams
        pending = nil
        state = .signedIn
    }

    private func fail(_ error: Error) {
        lastError = error.localizedDescription
        pending = nil
        state = isConfigured && store.loadPassword(username) != nil ? .signedIn : .signedOut
    }

    // MARK: Unattended use

    /// A developer-portal client with a live token, signing in again on its
    /// own if the token has run out. Concurrent callers share one renewal.
    func developerServices() async throws -> DeveloperServices {
        if let renewal { return try await renewal.value }
        let task = Task { try await self.renew() }
        renewal = task
        defer { renewal = nil }
        return try await task.value
    }

    private func renew() async throws -> DeveloperServices {
        guard isConfigured else { throw AppleIDError.notSignedIn }
        let anisette = try Anisette.current()

        if let session, session.token.expiry.timeIntervalSinceNow > 5 * 60 {
            return DeveloperServices(token: session.token, anisette: anisette)
        }
        // The identity token often outlives the app token; trading it in
        // again needs no password at all.
        if let session, let token = try? await GrandSlam.xcodeToken(for: session.login, anisette: anisette) {
            remember(CachedSession(login: session.login, token: token))
            return DeveloperServices(token: token, anisette: anisette)
        }
        guard let password = store.loadPassword(username) else {
            state = .needsAttention("AirRefresh no longer has your password. Sign in again.")
            throw AppleIDError.notSignedIn
        }
        do {
            let login = try await GrandSlam.signIn(username: username, password: password, anisette: anisette)
            guard login.secondFactor == nil else {
                state = .needsAttention("Apple wants a verification code. Sign in again.")
                throw AppleIDError.needsSecondFactor
            }
            let token = try await GrandSlam.xcodeToken(for: login, anisette: anisette)
            remember(CachedSession(login: login, token: token))
            if state != .signedIn { state = .signedIn }
            return DeveloperServices(token: token, anisette: anisette)
        } catch let error as AppleIDError {
            if case .wrongCredentials = error {
                state = .needsAttention("Apple rejected the saved password. Sign in again.")
            }
            throw error
        }
    }

    /// Throws the cached token away, so the next call signs in afresh.
    func invalidateToken() {
        guard var session else { return }
        session.token.expiry = .distantPast
        remember(session)
    }

    private func remember(_ session: CachedSession) {
        self.session = session
        store.saveSession(session, username)
    }
}

/// Where the password and the session live: generic-password items in the
/// login keychain, readable only by AirRefresh without asking.
struct CredentialStore: Sendable {
    var loadPassword: @Sendable (String) -> String?
    var savePassword: @Sendable (String, String) throws -> Void
    var loadSession: @Sendable (String) -> AppleAccount.CachedSession?
    var saveSession: @Sendable (AppleAccount.CachedSession, String) -> Void
    var delete: @Sendable (String) -> Void

    static let passwordService = "AirRefresh Apple ID"
    static let sessionService = "AirRefresh Apple ID Session"

    static let keychain = CredentialStore(
        loadPassword: { account in
            Keychain.read(service: passwordService, account: account).flatMap { String(data: $0, encoding: .utf8) }
        },
        savePassword: { password, account in
            try Keychain.write(Data(password.utf8), service: passwordService, account: account,
                               label: "AirRefresh — Apple ID")
        },
        loadSession: { account in
            Keychain.read(service: sessionService, account: account)
                .flatMap { try? JSONDecoder().decode(AppleAccount.CachedSession.self, from: $0) }
        },
        saveSession: { session, account in
            guard let data = try? JSONEncoder().encode(session) else { return }
            try? Keychain.write(data, service: sessionService, account: account,
                                label: "AirRefresh — Apple ID session")
        },
        delete: { account in
            Keychain.delete(service: passwordService, account: account)
            Keychain.delete(service: sessionService, account: account)
        }
    )

    static let inMemory: CredentialStore = {
        final class Box: @unchecked Sendable { var passwords: [String: String] = [:]; var sessions: [String: AppleAccount.CachedSession] = [:] }
        let box = Box()
        return CredentialStore(
            loadPassword: { box.passwords[$0] },
            savePassword: { box.passwords[$1] = $0 },
            loadSession: { box.sessions[$0] },
            saveSession: { box.sessions[$1] = $0 },
            delete: { box.passwords[$0] = nil; box.sessions[$0] = nil })
    }()
}

enum Keychain {
    static func read(service: String, account: String) -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ] as CFDictionary, &result)
        return status == errSecSuccess ? result as? Data : nil
    }

    static func write(_ data: Data, service: String, account: String, label: String) throws {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        let update = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else {
            throw AppleIDError.protocolFailure("Could not save to the keychain (\(update)).")
        }
        var attributes = query
        attributes[kSecValueData] = data
        attributes[kSecAttrLabel] = label
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw AppleIDError.protocolFailure("Could not save to the keychain (\(status)).")
        }
    }

    static func delete(service: String, account: String) {
        SecItemDelete([
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ] as CFDictionary)
    }
}

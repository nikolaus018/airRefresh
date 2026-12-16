import CryptoKit
import Foundation

/// Signs in to an Apple ID the way Xcode does, and gets the token Xcode would
/// use to talk to the developer portal.
///
/// The flow is GrandSlam (`gsa.apple.com`): SRP `init` → `complete`, decrypt
/// the server's reply, prove a second factor if Apple asks for one, then trade
/// the identity token for an app token scoped to `com.apple.gs.xcode.auth`.
enum GrandSlam {
    static let endpoint = URL(string: "https://gsa.apple.com/grandslam/GsService2")!
    static let xcodeApp = "com.apple.gs.xcode.auth"

    /// What a password sign-in leaves us holding.
    struct Login: Codable, Equatable, Sendable {
        var dsid: String
        var idmsToken: String
        /// `c`, a cookie the app-token request has to echo back.
        var cookie: Data
        /// `sk`, the key app tokens arrive encrypted with.
        var sessionKey: Data
        /// Set when Apple wants a second factor before handing out app tokens.
        var secondFactor: SecondFactor?
    }

    enum SecondFactor: String, Codable, Sendable {
        case trustedDevice = "trustedDeviceSecondaryAuth"
        case sms = "secondaryAuth"
    }

    struct AppToken: Codable, Equatable, Sendable {
        var dsid: String
        var token: String
        var expiry: Date
    }

    // MARK: Password sign-in

    static func signIn(username: String, password: String,
                       anisette: Anisette, transport: HTTPTransport = .live) async throws -> Login {
        let client = SRPClient()

        let initReply = try await send([
            "A2k": client.A.bytes,
            "cpd": anisette.clientData,
            "o": "init",
            "ps": ["s2k", "s2k_fo"],
            "u": username,
        ], anisette: anisette, transport: transport)

        guard let salt = initReply["s"] as? Data,
              let iterations = initReply["i"] as? Int,
              let cookie = initReply["c"] as? String,
              let serverPublic = initReply["B"] as? Data,
              let proto = initReply["sp"] as? String
        else { throw AppleIDError.protocolFailure("Apple's sign-in reply was missing fields.") }

        let key = SRPClient.passwordKey(password: password, salt: salt, iterations: iterations, protocol: proto)
        let proof = try client.proof(username: username, passwordKey: key, salt: salt, serverPublic: BigUInt(serverPublic))

        let completeReply = try await send([
            "c": cookie,
            "cpd": anisette.clientData,
            "M1": proof.clientProof,
            "o": "complete",
            "u": username,
        ], anisette: anisette, transport: transport)

        guard let serverProof = completeReply["M2"] as? Data, serverProof == proof.expectedServerProof else {
            throw AppleIDError.protocolFailure("Apple's server failed to prove itself during sign-in.")
        }
        guard let encrypted = completeReply["spd"] as? Data else {
            throw AppleIDError.protocolFailure("Apple's sign-in reply had no session data.")
        }
        let spd = try decryptSessionData(encrypted, sessionKey: proof.sessionKey)
        guard let dsid = spd["adsid"] as? String,
              let idms = spd["GsIdmsToken"] as? String,
              let c = spd["c"] as? Data,
              let sk = spd["sk"] as? Data
        else { throw AppleIDError.protocolFailure("Apple's session data was missing fields.") }

        let status = completeReply["Status"] as? [String: Any] ?? [:]
        let factor = (status["au"] as? String).flatMap(SecondFactor.init(rawValue:))
        return Login(dsid: dsid, idmsToken: idms, cookie: c, sessionKey: sk, secondFactor: factor)
    }

    static func decryptSessionData(_ data: Data, sessionKey: Data) throws -> [String: Any] {
        let key = hmacSHA256(key: sessionKey, Data("extra data key:".utf8))
        let iv = hmacSHA256(key: sessionKey, Data("extra data iv:".utf8)).prefix(16)
        let plain = try aes256CBCDecrypt(data, key: key, iv: Data(iv))
        guard let plist = try PropertyListSerialization.propertyList(from: plain, format: nil) as? [String: Any] else {
            throw AppleIDError.protocolFailure("Apple's session data was not readable.")
        }
        return plist
    }

    // MARK: Second factor

    /// Asks Apple to push a code to the account's trusted devices.
    static func requestTrustedDeviceCode(_ login: Login, anisette: Anisette,
                                         transport: HTTPTransport = .live) async throws {
        var request = URLRequest(url: URL(string: "https://gsa.apple.com/auth/verify/trusteddevice")!)
        request.httpMethod = "GET"
        apply(secondFactorHeaders(login, anisette: anisette), to: &request)
        let (_, response) = try await transport.send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw AppleIDError.server("Apple would not send a code to your devices (HTTP \(response.statusCode)).")
        }
    }

    /// Asks Apple to text a code to the account's first trusted phone number.
    static func requestSMSCode(_ login: Login, anisette: Anisette,
                               transport: HTTPTransport = .live) async throws {
        var request = URLRequest(url: URL(string: "https://gsa.apple.com/auth/verify/phone/")!)
        request.httpMethod = "PUT"
        var headers = secondFactorHeaders(login, anisette: anisette)
        headers["Content-Type"] = "application/json"
        headers["Accept"] = "application/json"
        apply(headers, to: &request)
        request.httpBody = try JSONSerialization.data(withJSONObject: ["phoneNumber": ["id": 1], "mode": "sms"])
        let (_, response) = try await transport.send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw AppleIDError.server("Apple would not text a code (HTTP \(response.statusCode)).")
        }
    }

    static func submitCode(_ code: String, for login: Login, viaSMS: Bool,
                           anisette: Anisette, transport: HTTPTransport = .live) async throws {
        var headers = secondFactorHeaders(login, anisette: anisette)
        var request: URLRequest
        if viaSMS {
            request = URLRequest(url: URL(string: "https://gsa.apple.com/auth/verify/phone/securitycode")!)
            request.httpMethod = "POST"
            headers["Content-Type"] = "application/json"
            headers["Accept"] = "application/json"
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "securityCode": ["code": code], "phoneNumber": ["id": 1], "mode": "sms",
            ])
        } else {
            request = URLRequest(url: URL(string: "https://gsa.apple.com/grandslam/GsService2/validate")!)
            request.httpMethod = "GET"
            headers["security-code"] = code
        }
        apply(headers, to: &request)
        let (data, response) = try await transport.send(request)

        if !viaSMS, let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let ec = plist["ec"] as? Int, ec != 0 {
            throw AppleIDError.wrongCredentials(plist["em"] as? String ?? "That code was not accepted.")
        }
        guard (200..<300).contains(response.statusCode) else {
            throw AppleIDError.wrongCredentials("That code was not accepted (HTTP \(response.statusCode)).")
        }
    }

    static func secondFactorHeaders(_ login: Login, anisette: Anisette) -> [String: String] {
        var headers = anisette.headers
        headers["Content-Type"] = "text/x-xml-plist"
        headers["Accept"] = "text/x-xml-plist"
        headers["User-Agent"] = "Xcode"
        headers["Accept-Language"] = "en-us"
        headers["X-Apple-App-Info"] = xcodeApp
        headers["X-Xcode-Version"] = DeveloperServices.xcodeVersion
        headers["X-Apple-Identity-Token"] = Data("\(login.dsid):\(login.idmsToken)".utf8).base64EncodedString()
        return headers
    }

    // MARK: App token

    static func xcodeToken(for login: Login, anisette: Anisette,
                           transport: HTTPTransport = .live) async throws -> AppToken {
        let checksum = hmacSHA256(key: login.sessionKey,
                                  Data("apptokens".utf8), Data(login.dsid.utf8), Data(xcodeApp.utf8))
        let reply = try await send([
            "app": [xcodeApp],
            "c": login.cookie,
            "checksum": checksum,
            "cpd": anisette.clientData,
            "o": "apptokens",
            "t": login.idmsToken,
            "u": login.dsid,
        ], anisette: anisette, transport: transport)

        guard let encrypted = reply["et"] as? Data else {
            throw AppleIDError.protocolFailure("Apple did not hand out a developer token.")
        }
        let plist = try decryptAppTokens(encrypted, sessionKey: login.sessionKey)
        guard let tokens = plist["t"] as? [String: Any],
              let entry = tokens[xcodeApp] as? [String: Any],
              let token = entry["token"] as? String
        else { throw AppleIDError.protocolFailure("Apple's developer token was missing.") }

        let expiry: Date
        if let millis = (entry["expiry"] as? NSNumber)?.doubleValue {
            expiry = Date(timeIntervalSince1970: millis / 1000)
        } else if let seconds = (entry["duration"] as? NSNumber)?.doubleValue {
            expiry = Date().addingTimeInterval(seconds)
        } else {
            expiry = Date().addingTimeInterval(3600)
        }
        return AppToken(dsid: login.dsid, token: token, expiry: expiry)
    }

    /// `et` is a 3-byte version tag, a 16-byte IV, ciphertext and a 16-byte
    /// GCM tag; the version tag is the additional authenticated data.
    static func decryptAppTokens(_ data: Data, sessionKey: Data) throws -> [String: Any] {
        guard data.count > 3 + 16 + 16 else { throw AppleIDError.protocolFailure("Apple's token was truncated.") }
        let bytes = [UInt8](data)
        let header = Data(bytes[0..<3])
        let iv = Data(bytes[3..<19])
        let ciphertext = Data(bytes[19..<(bytes.count - 16)])
        let tag = Data(bytes[(bytes.count - 16)...])
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: ciphertext, tag: tag)
        let plain = try AES.GCM.open(box, using: SymmetricKey(data: sessionKey), authenticating: header)
        guard let plist = try PropertyListSerialization.propertyList(from: plain, format: nil) as? [String: Any] else {
            throw AppleIDError.protocolFailure("Apple's token was not readable.")
        }
        return plist
    }

    // MARK: Transport

    private static func send(_ body: [String: Any], anisette: Anisette,
                             transport: HTTPTransport) async throws -> [String: Any] {
        let envelope: [String: Any] = ["Header": ["Version": "1.0.1"], "Request": body]
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = try PropertyListSerialization.data(fromPropertyList: envelope, format: .xml, options: 0)
        apply([
            "Content-Type": "text/x-xml-plist",
            "Accept": "*/*",
            "User-Agent": "akd/1.0 CFNetwork/978.0.7 Darwin/18.7.0",
            "X-MMe-Client-Info": anisette.clientInfo,
        ], to: &request)

        let (data, _) = try await transport.send(request)
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let response = plist["Response"] as? [String: Any]
        else { throw AppleIDError.protocolFailure("Apple's sign-in server sent something unreadable.") }

        let status = response["Status"] as? [String: Any] ?? [:]
        let code = (status["ec"] as? NSNumber)?.intValue ?? 0
        if code != 0 {
            let message = status["em"] as? String ?? "Sign-in failed (error \(code))."
            // -22406: wrong password; -20101: wrong username or password.
            if code == -22406 || code == -20101 || code == -20283 {
                throw AppleIDError.wrongCredentials(message)
            }
            throw AppleIDError.server(message)
        }
        return response
    }

    static func apply(_ headers: [String: String], to request: inout URLRequest) {
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
    }
}

/// The network, behind a seam so tests never reach Apple.
struct HTTPTransport: Sendable {
    var send: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    static let live = HTTPTransport { request in
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AppleIDError.protocolFailure("No HTTP response from \(request.url?.host ?? "Apple").")
        }
        return (data, http)
    }
}

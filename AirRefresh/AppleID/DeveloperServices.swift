import CryptoKit
import Foundation

/// The developer-portal API Xcode itself uses (`QH65B2`), for the handful of
/// calls a free account needs: teams, devices, App IDs, certificates and the
/// team provisioning profile.
struct DeveloperServices: Sendable {
    static let base = URL(string: "https://developerservices2.apple.com/services/QH65B2/")!
    static let clientID = "XABBG36SBA"
    static let xcodeVersion = "11.2 (11B41)"

    var token: GrandSlam.AppToken
    var anisette: Anisette
    var transport: HTTPTransport = .live

    struct Team: Equatable, Sendable {
        var id: String
        var name: String
        var type: String
    }

    struct RegisteredDevice: Equatable, Sendable {
        var id: String
        var udid: String
        var name: String
    }

    struct AppID: Equatable, Sendable {
        var id: String
        var identifier: String
    }

    struct Certificate: Equatable, Sendable {
        var id: String
        var serialNumber: String
        var der: Data
        var machineName: String

        /// SHA-1 of the DER, upper-case hex: what `security find-identity` prints.
        var fingerprint: String { Insecure.SHA1.hash(data: der).map { String(format: "%02X", $0) }.joined() }
    }

    // MARK: Calls

    func teams() async throws -> [Team] {
        let reply = try await call("listTeams.action", [:])
        return (reply["teams"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let id = entry["teamId"] as? String else { return nil }
            return Team(id: id, name: entry["name"] as? String ?? id, type: entry["type"] as? String ?? "")
        }
    }

    func devices(team: String) async throws -> [RegisteredDevice] {
        let reply = try await call("ios/listDevices.action", ["teamId": team])
        return (reply["devices"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let id = entry["deviceId"] as? String, let udid = entry["deviceNumber"] as? String else { return nil }
            return RegisteredDevice(id: id, udid: udid, name: entry["name"] as? String ?? "")
        }
    }

    func registerDevice(team: String, udid: String, name: String) async throws {
        _ = try await call("ios/addDevice.action", ["teamId": team, "deviceNumber": udid, "name": name])
    }

    func appIDs(team: String) async throws -> [AppID] {
        let reply = try await call("ios/listAppIds.action", ["teamId": team])
        return (reply["appIds"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let id = entry["appIdId"] as? String, let identifier = entry["identifier"] as? String else { return nil }
            return AppID(id: id, identifier: identifier)
        }
    }

    func addAppID(team: String, bundleID: String) async throws -> AppID {
        let reply = try await call("ios/addAppId.action", [
            "teamId": team, "identifier": bundleID, "name": Self.appIDName(for: bundleID),
        ])
        guard let entry = reply["appId"] as? [String: Any], let id = entry["appIdId"] as? String else {
            throw AppleIDError.server("Apple did not confirm the new App ID for \(bundleID).")
        }
        return AppID(id: id, identifier: bundleID)
    }

    /// Xcode's own naming, "XC com example App": the portal only takes
    /// letters, digits and spaces here.
    static func appIDName(for bundleID: String) -> String {
        "XC " + bundleID.map { $0.isLetter || $0.isNumber ? String($0) : " " }.joined()
    }

    func certificates(team: String) async throws -> [Certificate] {
        let reply = try await call("ios/listAllDevelopmentCerts.action", ["teamId": team])
        return (reply["certificates"] as? [[String: Any]] ?? []).compactMap { entry in
            guard let der = entry["certContent"] as? Data else { return nil }
            return Certificate(id: entry["certificateId"] as? String ?? "",
                               serialNumber: entry["serialNumber"] as? String ?? "",
                               der: der,
                               machineName: entry["machineName"] as? String ?? "")
        }
    }

    func submitCSR(team: String, pem: String, machineName: String) async throws -> String {
        let reply = try await call("ios/submitDevelopmentCSR.action", [
            "teamId": team, "csrContent": pem,
            "machineId": UUID().uuidString, "machineName": machineName,
        ])
        guard let request = reply["certRequest"] as? [String: Any] else {
            throw AppleIDError.server("Apple did not confirm the certificate request.")
        }
        return request["serialNum"] as? String ?? request["serialNumber"] as? String ?? ""
    }

    func revokeCertificate(team: String, serialNumber: String) async throws {
        _ = try await call("ios/revokeDevelopmentCert.action", ["teamId": team, "serialNumber": serialNumber])
    }

    /// The Xcode-managed "iOS Team Provisioning Profile" for one App ID — the
    /// very profile Xcode would have downloaded during an automatic-signing build.
    func teamProfile(team: String, appID: AppID) async throws -> Data {
        let reply = try await call("ios/downloadTeamProvisioningProfile.action", [
            "teamId": team, "appIdId": appID.id,
        ])
        guard let profile = reply["provisioningProfile"] as? [String: Any],
              let data = profile["encodedProfile"] as? Data
        else { throw AppleIDError.server("Apple sent no provisioning profile for \(appID.identifier).") }
        return data
    }

    // MARK: Transport

    func call(_ action: String, _ parameters: [String: Any]) async throws -> [String: Any] {
        var body = parameters
        body["clientId"] = Self.clientID
        body["protocolVersion"] = "QH65B2"
        body["requestId"] = UUID().uuidString.uppercased()
        body["userLocale"] = ["en_US"]
        body["DTDK_Platform"] = "ios"

        var components = URLComponents(url: Self.base.appending(path: action), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "clientId", value: Self.clientID)]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.httpBody = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)

        var headers = anisette.headers
        headers["Content-Type"] = "text/x-xml-plist"
        headers["Accept"] = "text/x-xml-plist"
        headers["Accept-Language"] = "en-us"
        headers["User-Agent"] = "Xcode"
        headers["X-Apple-App-Info"] = GrandSlam.xcodeApp
        headers["X-Xcode-Version"] = Self.xcodeVersion
        headers["X-Apple-I-Identity-Id"] = token.dsid
        headers["X-Apple-GS-Token"] = token.token
        GrandSlam.apply(headers, to: &request)

        let (data, response) = try await transport.send(request)
        guard let reply = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            if response.statusCode == 401 || response.statusCode == 403 {
                throw AppleIDError.notSignedIn
            }
            throw AppleIDError.server("The developer portal sent an unreadable reply to \(action) (HTTP \(response.statusCode)).")
        }
        let code = (reply["resultCode"] as? NSNumber)?.intValue ?? 0
        // 1100/1101: the session behind the token is gone or expired.
        if code == 1100 || code == 1101 { throw AppleIDError.notSignedIn }
        guard code == 0 else {
            let message = reply["userString"] as? String ?? reply["resultString"] as? String ?? "error \(code)"
            throw PortalError(code: code, message: message, action: action)
        }
        return reply
    }
}

/// A refusal from the developer portal, with its result code kept so callers
/// can tell "already exists" apart from real failures.
struct PortalError: LocalizedError, Equatable {
    var code: Int
    var message: String
    var action: String
    var errorDescription: String? { message }
}

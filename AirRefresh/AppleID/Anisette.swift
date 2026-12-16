import Foundation

/// The machine-identity headers ("anisette") Apple wants on every sign-in and
/// developer-services request.
///
/// On a Mac these come from the system itself, the same place Xcode's come
/// from: `AOSKit` mints the one-time password and machine id, and `AuthKit`
/// knows the device and local user. Because they are this Mac's real values,
/// Apple sees the same machine Xcode signs in from, and a machine that has
/// passed two-factor once is not asked again.
///
/// Both frameworks are private, so everything is looked up by name at run time
/// and a missing piece becomes an error instead of a crash.
struct Anisette: Sendable {
    var oneTimePassword: String
    var machineID: String
    var localUserID: String
    var deviceID: String
    var serialNumber: String
    var clientInfo: String
    var routingInfo = "17106176"
    var date = Date()

    static func current() throws -> Anisette {
        guard dlopen("/System/Library/PrivateFrameworks/AOSKit.framework/AOSKit", RTLD_NOW) != nil,
              dlopen("/System/Library/PrivateFrameworks/AuthKit.framework/AuthKit", RTLD_NOW) != nil
        else { throw AppleIDError.protocolFailure("This version of macOS does not offer the sign-in services AirRefresh needs.") }

        guard let utilities = NSClassFromString("AOSUtilities") as AnyObject?,
              let headers = call(utilities, "retrieveOTPHeadersForDSID:", "-2") as? [String: Any],
              let otp = headers["X-Apple-MD"] as? String,
              let machine = headers["X-Apple-MD-M"] as? String
        else { throw AppleIDError.protocolFailure("macOS did not provide its machine identity (AOSKit).") }

        guard let deviceClass = NSClassFromString("AKDevice") as AnyObject?,
              let device = call(deviceClass, "currentDevice", nil) as AnyObject?
        else { throw AppleIDError.protocolFailure("macOS did not provide its device identity (AuthKit).") }

        let udid = call(device, "uniqueDeviceIdentifier", nil) as? String ?? ""
        let serial = call(device, "serialNumber", nil) as? String ?? ""
        let userUUID = call(device, "localUserUUID", nil) as? String ?? udid
        // AuthKit describes the calling app as "(null)"; Apple's own clients
        // name Xcode, and so do we, since Xcode's credentials are what we ask for.
        let description = (call(device, "serverFriendlyDescription", nil) as? String ?? "<Mac> <macOS> <com.apple.AuthKit/1>")
            .replacingOccurrences(of: "(null)", with: "com.apple.dt.Xcode")

        return Anisette(oneTimePassword: otp, machineID: machine,
                        localUserID: Data(userUUID.uppercased().utf8).base64EncodedString(),
                        deviceID: udid.uppercased(), serialNumber: serial, clientInfo: description)
    }

    private static func call(_ target: AnyObject, _ selectorName: String, _ argument: Any?) -> Any? {
        let selector = NSSelectorFromString(selectorName)
        guard target.responds(to: selector) else { return nil }
        let result = argument == nil ? target.perform(selector) : target.perform(selector, with: argument)
        return result?.takeUnretainedValue()
    }

    /// The headers every request carries.
    var headers: [String: String] {
        [
            "X-Apple-I-MD": oneTimePassword,
            "X-Apple-I-MD-M": machineID,
            "X-Apple-I-MD-LU": localUserID,
            "X-Apple-I-MD-RINFO": routingInfo,
            "X-Mme-Device-Id": deviceID,
            "X-Apple-I-SRL-NO": serialNumber,
            "X-MMe-Client-Info": clientInfo,
            "X-Apple-I-Client-Time": Self.timestamp(date),
            "X-Apple-Locale": Locale.current.identifier,
            "X-Apple-I-TimeZone": TimeZone.current.abbreviation() ?? "UTC",
        ]
    }

    /// The same values in the shape GrandSlam's `cpd` dictionary wants.
    var clientData: [String: Any] {
        var data: [String: Any] = [
            "bootstrap": true,
            "icscrec": true,
            "pbe": false,
            "prkgen": true,
            "svct": "iCloud",
            "loc": Locale.current.identifier,
        ]
        for (key, value) in headers where key != "X-MMe-Client-Info" { data[key] = value }
        return data
    }

    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

enum AppleIDError: LocalizedError, Equatable {
    /// The account needs a verification code before it can go on.
    case needsSecondFactor
    case wrongCredentials(String)
    case notSignedIn
    case server(String)
    case protocolFailure(String)

    var errorDescription: String? {
        switch self {
        case .needsSecondFactor:
            return "Apple asked for a verification code. Open AirRefresh ▸ Settings ▸ Apple ID and sign in again."
        case .wrongCredentials(let message): return message
        case .notSignedIn:
            return "No Apple ID is signed in to AirRefresh. Add one under Settings ▸ Apple ID."
        case .server(let message): return message
        case .protocolFailure(let message): return message
        }
    }
}

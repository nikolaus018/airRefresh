import Foundation
import Security

/// Gets fresh team provisioning profiles straight from Apple with AirRefresh's
/// own sign-in, so neither a build nor an `.ipa` re-sign needs Xcode's account.
///
/// It does what Xcode's automatic signing does behind `-allowProvisioningUpdates`:
/// make sure the iPhone is registered, the App ID exists and a development
/// certificate with a private key on this Mac is on the team, then download
/// the "iOS Team Provisioning Profile" for each bundle id. With that profile
/// on disk, `xcodebuild` signs automatically without ever asking for an account.
enum ManagedSigning {

    struct Request: Equatable, Sendable {
        var teamID: String
        var bundleIDs: [String]
        var deviceUDID: String
        var deviceName: String
    }

    /// One downloaded profile, not yet installed anywhere.
    struct Fetched: Equatable, Sendable {
        var bundleID: String
        var data: Data
    }

    static func fetchProfiles(_ request: Request,
                              services: DeveloperServices,
                              localIdentities: @Sendable () async -> Set<String>,
                              log: @MainActor (String) -> Void) async throws -> [Fetched] {
        let teams = try await services.teams()
        let team: String
        if !request.teamID.isEmpty {
            guard teams.contains(where: { $0.id == request.teamID }) else {
                throw PipelineError("The Apple ID signed in to AirRefresh is not on team \(request.teamID). "
                                    + "Its teams: \(teams.map(\.id).joined(separator: ", ")).")
            }
            team = request.teamID
        } else if teams.count == 1 {
            team = teams[0].id
        } else {
            throw PipelineError("This project has no development team set, and the Apple ID is on several. "
                                + "Pick one under Signing & Capabilities.")
        }
        await log("· team \(team)")

        // The device has to be on the team for the profile to include it.
        if !request.deviceUDID.isEmpty {
            let registered = try await services.devices(team: team)
            if registered.contains(where: { $0.udid.caseInsensitiveCompare(request.deviceUDID) == .orderedSame }) {
                await log("· \(request.deviceName.isEmpty ? "device" : request.deviceName) is registered")
            } else {
                await log("· registering \(request.deviceName.isEmpty ? request.deviceUDID : request.deviceName)")
                try await services.registerDevice(team: team, udid: request.deviceUDID,
                                                  name: request.deviceName.isEmpty ? "iPhone" : request.deviceName)
            }
        }

        try await ensureCertificate(team: team, services: services, localIdentities: localIdentities, log: log)

        var appIDs = try await services.appIDs(team: team)
        var fetched: [Fetched] = []
        for bundleID in request.bundleIDs {
            try Task.checkCancellation()
            let appID: DeveloperServices.AppID
            if let existing = appIDs.first(where: { $0.identifier == bundleID }) {
                appID = existing
            } else {
                await log("· registering App ID \(bundleID)")
                appID = try await services.addAppID(team: team, bundleID: bundleID)
                appIDs.append(appID)
            }
            let data = try await services.teamProfile(team: team, appID: appID)
            fetched.append(Fetched(bundleID: bundleID, data: data))
            await log("· downloaded profile for \(bundleID)")
        }
        return fetched
    }

    /// A development certificate is only any use if its private key is in
    /// this Mac's keychain. If none on the team qualifies, make one.
    static func ensureCertificate(team: String, services: DeveloperServices,
                                  localIdentities: @Sendable () async -> Set<String>,
                                  log: @MainActor (String) -> Void) async throws {
        let onPortal = try await services.certificates(team: team)
        let local = await localIdentities()
        if let usable = onPortal.first(where: { local.contains($0.fingerprint) }) {
            await log("· certificate \(usable.fingerprint.prefix(8))… is on this Mac")
            return
        }

        await log("· no development certificate with a key on this Mac — creating one")
        let csr = try CertificateRequest.make()
        let serial: String
        do {
            serial = try await services.submitCSR(team: team, pem: csr.pem, machineName: CertificateRequest.machineName)
        } catch let error as PortalError {
            // A free team holds very few development certificates. Ones that
            // AirRefresh made earlier and whose key is gone are fair game;
            // anyone else's are not.
            let ours = onPortal.filter { $0.machineName == CertificateRequest.machineName }
            guard !ours.isEmpty else {
                CertificateRequest.discardKey(csr.keyLabel)
                throw PipelineError("Apple would not issue a new development certificate: \(error.message) "
                                    + "Revoke an unused one in Xcode ▸ Settings ▸ Accounts ▸ Manage Certificates….")
            }
            for certificate in ours {
                await log("· revoking AirRefresh's old certificate \(certificate.serialNumber)")
                try await services.revokeCertificate(team: team, serialNumber: certificate.serialNumber)
            }
            serial = try await services.submitCSR(team: team, pem: csr.pem, machineName: CertificateRequest.machineName)
        }

        let refreshed = try await services.certificates(team: team)
        guard let issued = refreshed.first(where: { $0.serialNumber == serial })
                ?? refreshed.first(where: { $0.machineName == CertificateRequest.machineName && !local.contains($0.fingerprint) })
        else { throw PipelineError("Apple issued a certificate but it did not show up on the team.") }
        try CertificateRequest.importCertificate(issued.der)
        await log("· installed new development certificate \(issued.fingerprint.prefix(8))…")
    }

    /// Puts downloaded profiles where Xcode looks for them, named by UUID
    /// as Xcode names its own.
    static func install(_ fetched: [Fetched], into directory: URL = SigningReset.profileDirectories[0]) throws -> [ProvisioningProfile] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try fetched.map { item in
            let staging = FileManager.default.temporaryDirectory.appending(path: "airrefresh-\(UUID().uuidString).mobileprovision")
            try item.data.write(to: staging)
            defer { try? FileManager.default.removeItem(at: staging) }
            guard let parsed = ProfileInspector.parse(staging) else {
                throw PipelineError("The profile Apple sent for \(item.bundleID) could not be read.")
            }
            let destination = directory.appending(path: "\(parsed.uuid).mobileprovision")
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try item.data.write(to: destination, options: .atomic)
            var installed = parsed
            installed.url = destination
            return installed
        }
    }
}

/// Builds a PKCS#10 certificate request around a fresh RSA key kept in the
/// login keychain.
enum CertificateRequest {
    static let machineName = "AirRefresh"

    struct Made {
        var pem: String
        var keyLabel: String
    }

    static func make() throws -> Made {
        let label = "AirRefresh Development Key \(UUID().uuidString.prefix(8))"
        var error: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey([
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits: 2048,
            kSecPrivateKeyAttrs: [kSecAttrIsPermanent: true, kSecAttrLabel: label],
        ] as CFDictionary, &error),
              let publicKey = SecKeyCopyPublicKey(privateKey),
              let publicDER = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?
        else {
            throw PipelineError("Could not create a signing key: \(error?.takeRetainedValue().localizedDescription ?? "unknown error")")
        }

        let info = DER.sequence([
            DER.integer(0),
            DER.sequence([
                DER.set([DER.sequence([DER.oid([2, 5, 4, 3]), DER.utf8String("AirRefresh")])]),
                DER.set([DER.sequence([DER.oid([2, 5, 4, 6]), DER.printableString("US")])]),
            ]),
            DER.sequence([
                DER.sequence([DER.oid([1, 2, 840, 113549, 1, 1, 1]), DER.null]),
                DER.bitString(publicDER),
            ]),
            Data([0xA0, 0x00]),
        ])
        guard let signature = SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256,
                                                    info as CFData, &error) as Data? else {
            throw PipelineError("Could not sign the certificate request.")
        }
        let request = DER.sequence([
            info,
            DER.sequence([DER.oid([1, 2, 840, 113549, 1, 1, 11]), DER.null]),
            DER.bitString(signature),
        ])
        let base64 = request.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return Made(pem: "-----BEGIN CERTIFICATE REQUEST-----\n\(base64)\n-----END CERTIFICATE REQUEST-----\n",
                    keyLabel: label)
    }

    static func importCertificate(_ der: Data) throws {
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else {
            throw PipelineError("Apple's certificate could not be read.")
        }
        let status = SecItemAdd([kSecClass: kSecClassCertificate, kSecValueRef: certificate] as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else {
            throw PipelineError("Could not add the new certificate to the keychain (\(status)).")
        }
    }

    static func discardKey(_ label: String) {
        SecItemDelete([kSecClass: kSecClassKey, kSecAttrLabel: label] as CFDictionary)
    }
}

/// The few DER encodings a certificate request needs.
enum DER {
    static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        var out = Data([tag])
        let length = content.count
        if length < 0x80 {
            out.append(UInt8(length))
        } else {
            var bytes: [UInt8] = []
            var remaining = length
            while remaining > 0 { bytes.insert(UInt8(remaining & 0xff), at: 0); remaining >>= 8 }
            out.append(0x80 | UInt8(bytes.count))
            out.append(contentsOf: bytes)
        }
        return out + content
    }

    static func sequence(_ items: [Data]) -> Data { tlv(0x30, items.reduce(Data(), +)) }
    static func set(_ items: [Data]) -> Data { tlv(0x31, items.reduce(Data(), +)) }
    static func integer(_ value: UInt8) -> Data { tlv(0x02, Data([value])) }
    static let null = Data([0x05, 0x00])
    static func utf8String(_ string: String) -> Data { tlv(0x0C, Data(string.utf8)) }
    static func printableString(_ string: String) -> Data { tlv(0x13, Data(string.utf8)) }
    static func bitString(_ data: Data) -> Data { tlv(0x03, Data([0]) + data) }

    static func oid(_ components: [UInt]) -> Data {
        var body = Data([UInt8(components[0] * 40 + components[1])])
        for component in components.dropFirst(2) {
            var chunk: [UInt8] = [UInt8(component & 0x7f)]
            var rest = component >> 7
            while rest > 0 { chunk.insert(UInt8(rest & 0x7f) | 0x80, at: 0); rest >>= 7 }
            body.append(contentsOf: chunk)
        }
        return tlv(0x06, body)
    }
}

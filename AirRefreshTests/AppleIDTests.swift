import CommonCrypto
import CryptoKit
import Foundation
import Testing
@testable import AirRefresh

/// AirRefresh's own Apple ID sign-in. None of this reaches Apple: the maths is
/// checked against vectors computed independently in Python, and the protocol
/// runs against a fake GrandSlam server that does the server half of SRP.
struct AppleIDTests {

    // MARK: Big integers

    @Test func bigIntegersRoundTripBytes() {
        let bytes = Data((1...70).map { UInt8($0) })
        #expect(BigUInt(bytes).bytes == bytes)
        #expect(BigUInt(Data([0, 0, 5])).bytes == Data([5]))
        #expect(BigUInt().bytes == Data([0]))
        #expect(BigUInt(5).bytes(paddedTo: 4) == Data([0, 0, 0, 5]))
    }

    @Test func bigIntegerArithmeticMatchesSmallNumbers() {
        let a = BigUInt(0xFFFF_FFFF_FFFF), b = BigUInt(0x1234_5678)
        #expect(a + b == BigUInt(0xFFFF_FFFF_FFFF + 0x1234_5678))
        #expect(a - b == BigUInt(0xFFFF_FFFF_FFFF - 0x1234_5678))
        #expect((a * b) % BigUInt(1_000_000_007) == BigUInt(UInt64((0xFFFF_FFFF_FFFF % 1_000_000_007) * (0x1234_5678 % 1_000_000_007) % 1_000_000_007)))
        #expect(BigUInt(3).power(BigUInt(200), modulus: BigUInt(1_000_000_007)) == BigUInt(Self.slowPow(3, 200, 1_000_000_007)))
    }

    @Test func divisionAgreesWithMultiplication() {
        // Algorithm D's rare add-back branch only shows up on big operands, so
        // check q * d + r == n over a spread of them.
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> UInt8 { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return UInt8(truncatingIfNeeded: seed) }
        for round in 0..<200 {
            let n = BigUInt(Data((0..<(64 + round % 64)).map { _ in next() }))
            let d = BigUInt(Data((0..<(8 + round % 40)).map { _ in next() }) + Data([1]))
            let (q, r) = n.quotientAndRemainder(dividingBy: d)
            #expect(r < d)
            #expect(q * d + r == n)
        }
    }

    private static func slowPow(_ base: UInt64, _ exponent: Int, _ modulus: UInt64) -> UInt64 {
        var result: UInt64 = 1
        for _ in 0..<exponent { result = result * base % modulus }
        return result
    }

    // MARK: SRP, against Python

    static let clientSecret = BigUInt(Data(SHA256.hash(data: Data("client secret".utf8))))
    static let salt = Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77])

    @Test(arguments: [
        ("s2k",
         "396e169136328ab17c6f8a6e19182a10666e33191530941e12c39d2849fa75822fe8af18191db188195221ed55e5976f2496f7058e93d3306ac0ac8263e84a7c29094fe50cbd12fc714398e5cf7f4a80a1cb1856ed87b8177bfae257c7334b030524071de8cefbf761c435050ca4b803bc4283a0d1caa3e52da9bc6da6485a0294fa59544e6631202a1e28d357e14792beabd7bb6d79f4b4dda11fbe3012ad2ca602da771f5f4cf654e2bcaab0026998546f8b506383457e3c3863b45715ce2904a4e4c0cc1f5a2066f8e726f0835b09a663035d1e5c8e912e9751389045047db76bf39738cfef0ea76167dde3eac7aa751ba4dfa5485c16a3b99c33548c0d16",
         "5a95a69484ac7a6a0bcbcddbeac07674fff743c170a42e0ef7846eccca0379cd",
         "6ffa24bf1aecf412b8eee376b9acc51e6593874ce009544783c68968a296627d",
         "2c2d7b543d4933f5aa80055e126be4743ccb784dbc343094bc00fee86d534c42"),
        ("s2k_fo",
         "6fa6f77bc6bf1a7ad775dde5dded4a6af25d95013cf8c7a7484ab82faf1d8ee7553696ed242ce6c4b722bd2803d845cd43267c4454e62f59814a1a7f780ea876b37b4a19c7accdb9cc2eb53df16c45949e7db51324d64da896c8e331be8ff97a8c862a8a1e811486ab575e8094ffd569204a039b4d20882ad947fbccb1b2c9975af8d17e4c8ecefdf18728028e58f6bbfb3310de9fa2117eeed7ac2aa5e2bc2175889dad10e2091ac07fea292259e59394c9ddd87384e0aa3cfd0659a366d9a4f30bb68f03ea7bda1e3a7f288f119a9119899aff197232906d7bfa86cc4bdda1988ba0c8fd4a86075eb51181413d7cdb999b56b407f689bd8b6ca38cb3c6a04b",
         "17d7b4ab9c3ba5da1181ccd8d0b4203dc19be91edd549e80ee962ab45fc47c4c",
         "89ac0ed5022d96054d8327848bd866384697486df62d02b7d9e1d013e4f59a65",
         "64ad1c4ef8fccbeb4f31f4a55fb9364f296eaaaa2b05be2a4c1c99ba50517640"),
    ])
    func srpProofMatchesTheReference(proto: String, serverB: String, m1: String, m2: String, k: String) throws {
        let client = SRPClient(privateKey: Self.clientSecret)
        #expect(client.A.bytes.hex.hasPrefix("3c9d092b223eccfeb1e36c46786fb987"))
        let key = SRPClient.passwordKey(password: "correct horse battery staple", salt: Self.salt,
                                        iterations: 20000, protocol: proto)
        let proof = try client.proof(username: "someone@example.com", passwordKey: key, salt: Self.salt,
                                     serverPublic: BigUInt(hex: serverB)!)
        #expect(proof.clientProof.hex == m1)
        #expect(proof.expectedServerProof.hex == m2)
        #expect(proof.sessionKey.hex == k)
    }

    @Test func aZeroServerValueIsRefused() {
        #expect(throws: AppleIDError.self) {
            try SRPClient().proof(username: "u", passwordKey: Data([1]), salt: Data([1]), serverPublic: SRPClient.N)
        }
    }

    // MARK: Sign-in, end to end against a fake server

    @Test func signInRunsTheWholeExchange() async throws {
        let server = FakeGrandSlam(password: "hunter2", secondFactor: nil)
        let login = try await GrandSlam.signIn(username: "someone@example.com", password: "hunter2",
                                               anisette: .fixture, transport: server.transport)
        #expect(login.dsid == "000123-05-abc")
        #expect(login.idmsToken == "IDMS")
        #expect(login.secondFactor == nil)
        #expect(server.operations == ["init", "complete"])

        let token = try await GrandSlam.xcodeToken(for: login, anisette: .fixture, transport: server.transport)
        #expect(token.token == "XCODE-TOKEN")
        #expect(token.dsid == "000123-05-abc")
        #expect(abs(token.expiry.timeIntervalSince1970 - 2_000_000_000) < 1)
        #expect(server.operations == ["init", "complete", "apptokens"])
        #expect(server.checksumWasValid)
    }

    @Test func aSecondFactorIsReported() async throws {
        let server = FakeGrandSlam(password: "hunter2", secondFactor: "trustedDeviceSecondaryAuth")
        let login = try await GrandSlam.signIn(username: "someone@example.com", password: "hunter2",
                                               anisette: .fixture, transport: server.transport)
        #expect(login.secondFactor == .trustedDevice)
    }

    @Test func aWrongPasswordIsAWrongPassword() async {
        let server = FakeGrandSlam(password: "hunter2", secondFactor: nil)
        await #expect(throws: AppleIDError.self) {
            _ = try await GrandSlam.signIn(username: "someone@example.com", password: "nope",
                                           anisette: .fixture, transport: server.transport)
        }
    }

    // MARK: Odds and ends

    @Test func appIDNamesAreWhatThePortalAccepts() {
        #expect(DeveloperServices.appIDName(for: "com.example.my-app") == "XC com example my app")
    }

    @Test func objectIdentifiersEncodeLikeOpenSSL() {
        #expect(DER.oid([1, 2, 840, 113549, 1, 1, 11]) == Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B]))
        #expect(DER.oid([2, 5, 4, 3]) == Data([0x06, 0x03, 0x55, 0x04, 0x03]))
        #expect(DER.tlv(0x04, Data(count: 300)).prefix(4) == Data([0x04, 0x82, 0x01, 0x2C]))
    }

    @Test @MainActor func buildSettingsCarryTheTeamAndExtensions() throws {
        let json = FakePipeline.settingsJSON(bundleID: "com.example.Notes",
                                             appPath: "/build/Products/Debug-iphoneos/Notes.app",
                                             team: "TEAM123456", extensionBundleID: "com.example.Notes.Widget")
        let settings = try #require(SlotRunner.parseBuildSettings(json))
        #expect(settings.bundleID == "com.example.Notes")
        #expect(settings.teamID == "TEAM123456")
        #expect(settings.extensionBundleIDs == ["com.example.Notes.Widget"])
    }

    @Test func certificateFingerprintsMatchSecurityFindIdentity() {
        let der = Data("not really a certificate".utf8)
        let cert = DeveloperServices.Certificate(id: "1", serialNumber: "1", der: der, machineName: "")
        #expect(cert.fingerprint == ProfileInspector.fingerprint(der))
    }

    @Test @MainActor func restoringPutsProfilesBack() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "restore-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let live = root.appending(path: "Provisioning Profiles")
        let backup = root.appending(path: "backup")
        try FileManager.default.createDirectory(at: backup.appending(path: "Provisioning Profiles"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: backup.appending(path: "Provisioning Profiles/one.mobileprovision"))
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: true)
        try Data("newer".utf8).write(to: live.appending(path: "two.mobileprovision"))
        try Data("old".utf8).write(to: backup.appending(path: "Provisioning Profiles/two.mobileprovision"))

        var log: [String] = []
        SigningReset.restore(from: backup, into: [live]) { log.append($0) }
        #expect(FileManager.default.fileExists(atPath: live.appending(path: "one.mobileprovision").path))
        // A name taken again since is left alone.
        #expect(try String(contentsOf: live.appending(path: "two.mobileprovision"), encoding: .utf8) == "newer")
        #expect(log.last == "· put 1 profile(s) back where they were")
    }
}

extension Anisette {
    static let fixture = Anisette(oneTimePassword: "OTP", machineID: "MID", localUserID: "LU",
                                  deviceID: "DEVICE", serialNumber: "SERIAL", clientInfo: "<Mac>")
}

/// The server half of GrandSlam, enough to drive the client through a real
/// SRP exchange, an encrypted session reply and an encrypted app token.
final class FakeGrandSlam: @unchecked Sendable {
    let password: String
    let secondFactor: String?
    private(set) var operations: [String] = []
    private(set) var checksumWasValid = false

    private let salt = Data((0..<16).map { UInt8($0) })
    private let iterations = 1000
    private let b = BigUInt(Data(SHA256.hash(data: Data("server".utf8))))
    private var A = BigUInt()
    private var sessionK = Data()
    private let sk = Data((0..<32).map { UInt8(200 - $0) })
    private let lock = NSLock()

    init(password: String, secondFactor: String?) {
        self.password = password
        self.secondFactor = secondFactor
    }

    var transport: HTTPTransport {
        HTTPTransport { [self] request in
            let reply = try self.lock.withLock { try self.handle(request) }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (reply, response)
        }
    }

    private var verifier: BigUInt {
        let key = SRPClient.passwordKey(password: password, salt: salt, iterations: iterations, protocol: "s2k")
        let x = BigUInt(SRPClient.hash(salt, SRPClient.hash(Data(":".utf8), key)))
        return SRPClient.g.power(x, modulus: SRPClient.N)
    }

    private var k: BigUInt { BigUInt(SRPClient.hash(SRPClient.N.bytes, SRPClient.g.bytes(paddedTo: SRPClient.width))) }

    private var B: BigUInt {
        let N = SRPClient.N
        return ((k * verifier) % N + SRPClient.g.power(b, modulus: N)) % N
    }

    private func handle(_ request: URLRequest) throws -> Data {
        let envelope = try PropertyListSerialization.propertyList(from: request.httpBody!, format: nil) as! [String: Any]
        let body = envelope["Request"] as! [String: Any]
        let operation = body["o"] as! String
        operations.append(operation)
        let N = SRPClient.N, width = SRPClient.width

        switch operation {
        case "init":
            A = BigUInt(body["A2k"] as! Data)
            return try reply(["s": salt, "i": iterations, "c": "cookie", "B": B.bytes, "sp": "s2k"])

        case "complete":
            let u = BigUInt(SRPClient.hash(A.bytes(paddedTo: width), B.bytes(paddedTo: width)))
            let S = ((A * verifier.power(u, modulus: N)) % N).power(b, modulus: N)
            sessionK = SRPClient.hash(S.bytes)
            let hN = SRPClient.hash(N.bytes), hg = SRPClient.hash(SRPClient.g.bytes(paddedTo: width))
            let M1 = SRPClient.hash(Data(zip(hN, hg).map { $0 ^ $1 }), SRPClient.hash(Data((body["u"] as! String).utf8)),
                                    salt, A.bytes, B.bytes, sessionK)
            guard M1 == body["M1"] as? Data else {
                return try reply([:], status: ["ec": -22406, "em": "Your Apple ID or password was incorrect."])
            }
            let spd = try PropertyListSerialization.data(fromPropertyList: [
                "adsid": "000123-05-abc", "GsIdmsToken": "IDMS", "c": Data("c-cookie".utf8), "sk": sk,
            ], format: .xml, options: 0)
            let key = hmacSHA256(key: sessionK, Data("extra data key:".utf8))
            let iv = hmacSHA256(key: sessionK, Data("extra data iv:".utf8)).prefix(16)
            var status: [String: Any] = ["ec": 0]
            if let secondFactor { status["au"] = secondFactor }
            return try reply(["M2": SRPClient.hash(A.bytes, M1, sessionK), "spd": try Self.cbcEncrypt(spd, key: key, iv: Data(iv))],
                             status: status)

        case "apptokens":
            let expected = hmacSHA256(key: sk, Data("apptokens".utf8), Data("000123-05-abc".utf8),
                                      Data(GrandSlam.xcodeApp.utf8))
            checksumWasValid = (body["checksum"] as? Data) == expected && (body["c"] as? Data) == Data("c-cookie".utf8)
            let plain = try PropertyListSerialization.data(fromPropertyList: [
                "t": [GrandSlam.xcodeApp: ["token": "XCODE-TOKEN", "expiry": 2_000_000_000_000]],
            ], format: .xml, options: 0)
            let header = Data("XYZ".utf8)
            let iv = Data((0..<16).map { UInt8($0 * 3) })
            let box = try AES.GCM.seal(plain, using: SymmetricKey(data: sk), nonce: AES.GCM.Nonce(data: iv),
                                       authenticating: header)
            return try reply(["et": header + iv + box.ciphertext + box.tag])

        default:
            return try reply([:], status: ["ec": -1])
        }
    }

    private func reply(_ fields: [String: Any], status: [String: Any] = ["ec": 0]) throws -> Data {
        var response = fields
        response["Status"] = status
        return try PropertyListSerialization.data(fromPropertyList: ["Response": response], format: .xml, options: 0)
    }

    static func cbcEncrypt(_ data: Data, key: Data, iv: Data) throws -> Data {
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var written = 0
        let capacity = out.count
        let status = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { i in key.withUnsafeBytes { k in iv.withUnsafeBytes { v in
                CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                        k.baseAddress, key.count, v.baseAddress, i.baseAddress, data.count, o.baseAddress, capacity, &written)
            } } }
        }
        guard status == kCCSuccess else { throw CancellationError() }
        return out.prefix(written)
    }
}

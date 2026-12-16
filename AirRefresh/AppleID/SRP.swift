import CommonCrypto
import CryptoKit
import Foundation

/// The client half of Apple's SRP-6a sign-in (GrandSlam).
///
/// Apple runs stock SRP-6a over the RFC 5054 2048-bit group with SHA-256,
/// with two quirks that matter: the username is left out of `x`, and the
/// password that goes into it is first stretched with PBKDF2 using the salt
/// and iteration count the server sends back.
struct SRPClient {
    static let N = BigUInt(hex: """
        AC6BDB41324A9A9BF166DE5E1389582FAF72B6651987EE07FC3192943DB56050A37329CBB4A099ED8193E0757767A13DD52312AB4B03310D
        CD7F48A9DA04FD50E8083969EDB767B0CF6095179A163AB3661A05FBD5FAAAE82918A9962F0B93B855F97993EC975EEAA80D740ADBF4FF74
        7359D041D5C33EA71D281E446B14773BCA97B43A23FB801676BD207A436C6481F1D2B9078717461A5B9D32E688F87748544523B524B0D57D
        5EA77A2775D2ECFA032CFBDBF52FB3786160279004E57AE6AF874E7303CE53299CCC041C7BC308D82A5698F3A8D0C38271AE35F8E9DBFBB6
        94B5C803D89F7AE435DE236D525F54759B65E372FCD68EF20FA7111F9E4AFF73
        """)!
    static let g = BigUInt(2)
    static var width: Int { N.bytes.count }

    let a: BigUInt
    let A: BigUInt

    init(privateKey: BigUInt? = nil) {
        if let privateKey {
            a = privateKey
        } else {
            var random = Data(count: 32)
            _ = random.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
            a = BigUInt(random)
        }
        A = Self.g.power(a, modulus: Self.N)
    }

    /// What the server sends back to `init`, and what the client proves with.
    struct Proof: Equatable {
        /// `M1`, sent to the server.
        var clientProof: Data
        /// `M2`, which the server must send back for us to trust it.
        var expectedServerProof: Data
        /// `K`, the shared session key; it decrypts the server's reply.
        var sessionKey: Data
    }

    /// The password key Apple's two protocols feed into SRP.
    ///
    /// `s2k` uses the raw SHA-256 of the password; `s2k_fo` its lowercase hex.
    static func passwordKey(password: String, salt: Data, iterations: Int, protocol: String) -> Data {
        let digest = Data(SHA256.hash(data: Data(password.utf8)))
        let input = `protocol` == "s2k_fo" ? Data(digest.hex.utf8) : digest
        return pbkdf2SHA256(password: input, salt: salt, iterations: iterations, length: 32)
    }

    func proof(username: String, passwordKey: Data, salt: Data, serverPublic B: BigUInt) throws -> Proof {
        let N = Self.N, g = Self.g, width = Self.width
        guard !(B % N).isZero else { throw AppleIDError.protocolFailure("The server sent an invalid SRP value.") }

        let k = BigUInt(Self.hash(N.bytes, g.bytes(paddedTo: width)))
        let u = BigUInt(Self.hash(A.bytes(paddedTo: width), B.bytes(paddedTo: width)))
        let x = BigUInt(Self.hash(salt, Self.hash(Data(":".utf8), passwordKey)))

        let v = g.power(x, modulus: N)
        let kv = (k * v) % N
        let base = ((B % N) + N - kv) % N
        let S = base.power(a + u * x, modulus: N)
        let K = Self.hash(S.bytes)

        let hN = Self.hash(N.bytes)
        let hg = Self.hash(g.bytes(paddedTo: width))
        let xored = Data(zip(hN, hg).map { $0 ^ $1 })
        let M1 = Self.hash(xored, Self.hash(Data(username.utf8)), salt, A.bytes, B.bytes, K)
        let M2 = Self.hash(A.bytes, M1, K)
        return Proof(clientProof: M1, expectedServerProof: M2, sessionKey: K)
    }

    static func hash(_ parts: Data...) -> Data {
        var hasher = SHA256()
        for part in parts { hasher.update(data: part) }
        return Data(hasher.finalize())
    }
}

// MARK: - Primitives

func pbkdf2SHA256(password: Data, salt: Data, iterations: Int, length: Int) -> Data {
    var derived = Data(count: length)
    _ = derived.withUnsafeMutableBytes { out in
        password.withUnsafeBytes { pass in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                     pass.baseAddress?.assumingMemoryBound(to: CChar.self), password.count,
                                     saltBytes.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations),
                                     out.baseAddress?.assumingMemoryBound(to: UInt8.self), length)
            }
        }
    }
    return derived
}

func hmacSHA256(key: Data, _ parts: Data...) -> Data {
    var mac = HMAC<SHA256>(key: SymmetricKey(data: key))
    for part in parts { mac.update(data: part) }
    return Data(mac.finalize())
}

func aes256CBCDecrypt(_ data: Data, key: Data, iv: Data) throws -> Data {
    var out = Data(count: data.count + kCCBlockSizeAES128)
    var written = 0
    let capacity = out.count
    let status = out.withUnsafeMutableBytes { outBytes in
        data.withUnsafeBytes { inBytes in
            key.withUnsafeBytes { keyBytes in
                iv.withUnsafeBytes { ivBytes in
                    CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                            inBytes.baseAddress, data.count,
                            outBytes.baseAddress, capacity, &written)
                }
            }
        }
    }
    guard status == kCCSuccess else { throw AppleIDError.protocolFailure("Could not decrypt Apple's reply (\(status)).") }
    return out.prefix(written)
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

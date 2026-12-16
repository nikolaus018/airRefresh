import Foundation

/// Just enough unsigned big-integer arithmetic for SRP-6a over a 2048-bit group.
///
/// Swift has no big integers and the system's are private API. This is the
/// textbook version — 32-bit limbs, schoolbook multiply, Knuth's algorithm D
/// for division — which is plenty for a handful of modular exponentiations per
/// sign-in. Limbs are little-endian and never carry leading zeros.
struct BigUInt: Equatable, Comparable, Sendable {
    private(set) var limbs: [UInt32]

    init() { limbs = [] }

    init(_ value: UInt64) {
        limbs = [UInt32(truncatingIfNeeded: value), UInt32(truncatingIfNeeded: value >> 32)]
        normalize()
    }

    /// Big-endian bytes, as every wire format here uses.
    init(_ bytes: Data) {
        var result: [UInt32] = []
        result.reserveCapacity(bytes.count / 4 + 1)
        let array = [UInt8](bytes)
        var index = array.count
        while index > 0 {
            var limb: UInt32 = 0
            let start = max(0, index - 4)
            for byte in array[start..<index] { limb = limb << 8 | UInt32(byte) }
            result.append(limb)
            index = start
        }
        limbs = result
        normalize()
    }

    init?(hex: String) {
        let clean = hex.filter { !$0.isWhitespace }
        let padded = clean.count % 2 == 0 ? clean : "0" + clean
        var data = Data(capacity: padded.count / 2)
        var index = padded.startIndex
        while index < padded.endIndex {
            let next = padded.index(index, offsetBy: 2)
            guard let byte = UInt8(padded[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        self.init(data)
    }

    private init(limbs: [UInt32]) {
        self.limbs = limbs
        normalize()
    }

    var isZero: Bool { limbs.isEmpty }

    /// Minimal big-endian bytes (an empty value is one zero byte, like
    /// Python's `long_to_bytes(0)`).
    var bytes: Data {
        guard !limbs.isEmpty else { return Data([0]) }
        var out = Data(capacity: limbs.count * 4)
        for limb in limbs.reversed() {
            out.append(UInt8(limb >> 24)); out.append(UInt8(limb >> 16 & 0xff))
            out.append(UInt8(limb >> 8 & 0xff)); out.append(UInt8(limb & 0xff))
        }
        let firstNonZero = out.firstIndex(where: { $0 != 0 }) ?? out.index(before: out.endIndex)
        return Data(out[firstNonZero...])
    }

    /// Big-endian bytes left-padded with zeros to `width`.
    func bytes(paddedTo width: Int) -> Data {
        let raw = bytes
        guard raw.count < width else { return raw }
        return Data(repeating: 0, count: width - raw.count) + raw
    }

    var bitWidth: Int {
        guard let top = limbs.last else { return 0 }
        return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
    }

    func bit(_ index: Int) -> Bool {
        let limb = index / 32
        guard limb < limbs.count else { return false }
        return limbs[limb] >> UInt32(index % 32) & 1 == 1
    }

    private mutating func normalize() {
        while let last = limbs.last, last == 0 { limbs.removeLast() }
    }

    // MARK: Comparison

    static func < (lhs: BigUInt, rhs: BigUInt) -> Bool {
        if lhs.limbs.count != rhs.limbs.count { return lhs.limbs.count < rhs.limbs.count }
        for index in stride(from: lhs.limbs.count - 1, through: 0, by: -1) where lhs.limbs[index] != rhs.limbs[index] {
            return lhs.limbs[index] < rhs.limbs[index]
        }
        return false
    }

    // MARK: Arithmetic

    static func + (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        var result = [UInt32](repeating: 0, count: max(lhs.limbs.count, rhs.limbs.count) + 1)
        var carry: UInt64 = 0
        for index in 0..<result.count - 1 {
            let sum = UInt64(index < lhs.limbs.count ? lhs.limbs[index] : 0)
                + UInt64(index < rhs.limbs.count ? rhs.limbs[index] : 0) + carry
            result[index] = UInt32(truncatingIfNeeded: sum)
            carry = sum >> 32
        }
        result[result.count - 1] = UInt32(carry)
        return BigUInt(limbs: result)
    }

    /// `lhs - rhs`; the caller guarantees `lhs >= rhs`.
    static func - (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        precondition(lhs >= rhs, "BigUInt subtraction would underflow")
        var result = lhs.limbs
        var borrow: Int64 = 0
        for index in 0..<result.count {
            var difference = Int64(result[index]) - Int64(index < rhs.limbs.count ? rhs.limbs[index] : 0) - borrow
            if difference < 0 { difference += 1 << 32; borrow = 1 } else { borrow = 0 }
            result[index] = UInt32(difference)
        }
        return BigUInt(limbs: result)
    }

    static func * (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        guard !lhs.isZero, !rhs.isZero else { return BigUInt() }
        var result = [UInt32](repeating: 0, count: lhs.limbs.count + rhs.limbs.count)
        for i in 0..<lhs.limbs.count {
            var carry: UInt64 = 0
            let a = UInt64(lhs.limbs[i])
            for j in 0..<rhs.limbs.count {
                let product = a * UInt64(rhs.limbs[j]) + UInt64(result[i + j]) + carry
                result[i + j] = UInt32(truncatingIfNeeded: product)
                carry = product >> 32
            }
            var k = i + rhs.limbs.count
            while carry != 0 {
                let sum = UInt64(result[k]) + carry
                result[k] = UInt32(truncatingIfNeeded: sum)
                carry = sum >> 32
                k += 1
            }
        }
        return BigUInt(limbs: result)
    }

    /// Knuth, TAOCP vol. 2, 4.3.1, algorithm D.
    func quotientAndRemainder(dividingBy divisor: BigUInt) -> (quotient: BigUInt, remainder: BigUInt) {
        precondition(!divisor.isZero, "division by zero")
        if self < divisor { return (BigUInt(), self) }
        if divisor.limbs.count == 1 {
            let d = UInt64(divisor.limbs[0])
            var quotient = [UInt32](repeating: 0, count: limbs.count)
            var remainder: UInt64 = 0
            for index in stride(from: limbs.count - 1, through: 0, by: -1) {
                let current = remainder << 32 | UInt64(limbs[index])
                quotient[index] = UInt32(current / d)
                remainder = current % d
            }
            return (BigUInt(limbs: quotient), BigUInt(remainder))
        }

        let shift = divisor.limbs.last!.leadingZeroBitCount
        let v = divisor.shiftedLeft(shift).limbs
        var u = shiftedLeft(shift).limbs
        if u.count == limbs.count { u.append(0) }
        let n = v.count
        let m = u.count - n
        var q = [UInt32](repeating: 0, count: m)
        let base: UInt64 = 1 << 32

        for j in stride(from: m - 1, through: 0, by: -1) {
            let numerator = UInt64(u[j + n]) << 32 | UInt64(u[j + n - 1])
            var qhat = numerator / UInt64(v[n - 1])
            var rhat = numerator % UInt64(v[n - 1])
            while qhat >= base || qhat * UInt64(v[n - 2]) > (rhat << 32 | UInt64(u[j + n - 2])) {
                qhat -= 1
                rhat += UInt64(v[n - 1])
                if rhat >= base { break }
            }

            var borrow: Int64 = 0
            var carry: UInt64 = 0
            for i in 0..<n {
                let product = qhat * UInt64(v[i]) + carry
                carry = product >> 32
                let t = Int64(u[i + j]) - borrow - Int64(product & 0xffff_ffff)
                u[i + j] = UInt32(truncatingIfNeeded: t)
                borrow = t < 0 ? 1 : 0
            }
            let t = Int64(u[j + n]) - borrow - Int64(carry)
            u[j + n] = UInt32(truncatingIfNeeded: t)

            if t < 0 {
                qhat -= 1
                var c: UInt64 = 0
                for i in 0..<n {
                    let sum = UInt64(u[i + j]) + UInt64(v[i]) + c
                    u[i + j] = UInt32(truncatingIfNeeded: sum)
                    c = sum >> 32
                }
                u[j + n] = UInt32(truncatingIfNeeded: UInt64(u[j + n]) + c)
            }
            q[j] = UInt32(qhat)
        }

        let remainder = BigUInt(limbs: Array(u[0..<n])).shiftedRight(shift)
        return (BigUInt(limbs: q), remainder)
    }

    static func % (lhs: BigUInt, rhs: BigUInt) -> BigUInt {
        lhs.quotientAndRemainder(dividingBy: rhs).remainder
    }

    private func shiftedLeft(_ bits: Int) -> BigUInt {
        guard bits > 0, !isZero else { return self }
        var result = [UInt32](repeating: 0, count: limbs.count + 1)
        for index in 0..<limbs.count {
            result[index] |= limbs[index] << UInt32(bits)
            result[index + 1] = limbs[index] >> UInt32(32 - bits)
        }
        return BigUInt(limbs: result)
    }

    private func shiftedRight(_ bits: Int) -> BigUInt {
        guard bits > 0, !isZero else { return self }
        var result = [UInt32](repeating: 0, count: limbs.count)
        for index in 0..<limbs.count {
            result[index] = limbs[index] >> UInt32(bits)
            if index + 1 < limbs.count { result[index] |= limbs[index + 1] << UInt32(32 - bits) }
        }
        return BigUInt(limbs: result)
    }

    /// `self ^ exponent mod modulus`, square-and-multiply.
    func power(_ exponent: BigUInt, modulus: BigUInt) -> BigUInt {
        var result = BigUInt(1) % modulus
        var base = self % modulus
        for index in 0..<exponent.bitWidth {
            if exponent.bit(index) { result = (result * base) % modulus }
            base = (base * base) % modulus
        }
        return result
    }
}

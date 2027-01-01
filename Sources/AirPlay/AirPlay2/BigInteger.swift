/// Integers thousands of bits long, with just what pairing needs.
/// Stored in 64-bit words, smallest first.
struct BigInteger: Equatable {
    private(set) var words: [UInt64]

    init(words: [UInt64]) {
        self.words = words
        while self.words.last == 0 { self.words.removeLast() }
    }

    /// From bytes, most significant first.
    init(_ bytes: some Collection<UInt8>) {
        var words = [UInt64](repeating: 0, count: (bytes.count + 7) / 8)
        for (i, byte) in bytes.reversed().enumerated() { words[i / 8] |= UInt64(byte) << (8 * (i % 8)) }
        self.init(words: words)
    }

    init(hex: String) {
        let digits = hex.compactMap { $0.hexDigitValue }
        precondition(digits.count.isMultiple(of: 2))
        self.init(stride(from: 0, to: digits.count, by: 2).map { UInt8(digits[$0] * 16 + digits[$0 + 1]) })
    }

    /// To bytes, padded with zeros on the left.
    func bytes(_ size: Int) -> [UInt8] {
        precondition(words.count * 8 <= size + 7)
        return (0..<size).reversed().map { i in
            i / 8 < words.count ? UInt8(truncatingIfNeeded: words[i / 8] >> (8 * (i % 8))) : 0
        }
    }

    var isZero: Bool { words.isEmpty }
    var bits: Int { words.isEmpty ? 0 : words.count * 64 - words.last!.leadingZeroBitCount }
    func bit(_ i: Int) -> Bool { words[i / 64] >> (i % 64) & 1 == 1 }

    static func < (a: Self, b: Self) -> Bool {
        if a.words.count != b.words.count { return a.words.count < b.words.count }
        for i in a.words.indices.reversed() where a.words[i] != b.words[i] { return a.words[i] < b.words[i] }
        return false
    }

    static func + (a: Self, b: Self) -> Self {
        var sum: [UInt64] = [], carry: UInt64 = 0
        for i in 0..<max(a.words.count, b.words.count) {
            let (s1, r1) = (i < a.words.count ? a.words[i] : 0).addingReportingOverflow(i < b.words.count ? b.words[i] : 0)
            let (s2, r2) = s1.addingReportingOverflow(carry)
            sum.append(s2)
            carry = (r1 ? 1 : 0) + (r2 ? 1 : 0)
        }
        return Self(words: sum + [carry])
    }

    /// Requires a ≥ b.
    static func - (a: Self, b: Self) -> Self {
        precondition(!(a < b))
        var remaining = a.words, carry: UInt64 = 0
        for i in remaining.indices {
            let (d1, r1) = remaining[i].subtractingReportingOverflow(i < b.words.count ? b.words[i] : 0)
            let (d2, r2) = d1.subtractingReportingOverflow(carry)
            remaining[i] = d2
            carry = (r1 ? 1 : 0) + (r2 ? 1 : 0)
        }
        return Self(words: remaining)
    }

    static func * (a: Self, b: Self) -> Self {
        var product = [UInt64](repeating: 0, count: a.words.count + b.words.count)
        for i in a.words.indices {
            var carry: UInt64 = 0
            for j in b.words.indices { addProduct(a.words[i], b.words[j], into: &product[i + j], &carry) }
            product[i + b.words.count] = carry
        }
        return Self(words: product)
    }
}

/// slot += a × b + carry; the overflow goes back into the carry.
private func addProduct(_ a: UInt64, _ b: UInt64, into slot: inout UInt64, _ carry: inout UInt64) {
    var (high, low) = a.multipliedFullWidth(by: b)
    var overflow: Bool
    (low, overflow) = low.addingReportingOverflow(slot)
    if overflow { high += 1 }
    (low, overflow) = low.addingReportingOverflow(carry)
    if overflow { high += 1 }
    slot = low
    carry = high
}

/// "Modulo n" arithmetic: we only keep the remainder of the division by n.
/// Montgomery's method replaces slow divisions with shifts.
struct Modulus {
    let n: BigInteger
    private let inverse: UInt64  // -1/n modulo 2^64
    private let rSquared: BigInteger

    init(_ n: BigInteger) {
        precondition(n.bit(0), "the modulus must be odd")
        self.n = n
        var x: UInt64 = 1
        for _ in 0..<6 { x = x &* (2 &- n.words[0] &* x) }
        inverse = 0 &- x
        var r = BigInteger(words: [1])
        for _ in 0..<(128 * n.words.count) {
            r = r + r
            if !(r < n) { r = r - n }
        }
        rSquared = r
    }

    private func montgomery(_ a: BigInteger, _ b: BigInteger) -> BigInteger {
        let size = n.words.count
        var t = (a * b).words
        t += [UInt64](repeating: 0, count: 2 * size + 1 - t.count)
        for i in 0..<size {
            let m = t[i] &* inverse
            var carry: UInt64 = 0
            for j in 0..<size { addProduct(m, n.words[j], into: &t[i + j], &carry) }
            var k = i + size
            while carry > 0 {
                let (sum, overflow) = t[k].addingReportingOverflow(carry)
                t[k] = sum
                carry = overflow ? 1 : 0
                k += 1
            }
        }
        let result = BigInteger(words: Array(t[size...]))
        return result < n ? result : result - n
    }

    func product(_ a: BigInteger, _ b: BigInteger) -> BigInteger { montgomery(montgomery(a, b), rSquared) }

    func power(_ base: BigInteger, _ exponent: BigInteger) -> BigInteger {
        let b = montgomery(base, rSquared)
        var result = montgomery(BigInteger(words: [1]), rSquared)
        for i in (0..<exponent.bits).reversed() {
            result = montgomery(result, result)
            if exponent.bit(i) { result = montgomery(result, b) }
        }
        return montgomery(result, BigInteger(words: [1]))
    }

    func difference(_ a: BigInteger, _ b: BigInteger) -> BigInteger { a < b ? a + n - b : a - b }
}

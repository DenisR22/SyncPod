import CryptoKit
import Foundation

/// Small "type, length, value" messages. A value longer than 255 bytes is split into chunks.
enum TLV {
    static let method: UInt8 = 0, salt: UInt8 = 2, publicKey: UInt8 = 3, proof: UInt8 = 4
    static let state: UInt8 = 6, error: UInt8 = 7, options: UInt8 = 19

    static func encode(_ fields: [(UInt8, [UInt8])]) -> Data {
        var output = Data()
        for (type, value) in fields {
            var start = 0
            repeat {
                let chunk = value[start..<min(start + 255, value.count)]
                output.append(contentsOf: [type, UInt8(chunk.count)] + chunk)
                start += 255
            } while start < value.count
        }
        return output
    }

    static func decode(_ data: Data) throws -> [UInt8: [UInt8]] {
        let bytes = [UInt8](data)
        var fields: [UInt8: [UInt8]] = [:], i = 0
        while i < bytes.count {
            guard i + 1 < bytes.count, i + 2 + Int(bytes[i + 1]) <= bytes.count else { throw AirPlayError.unreadableResponse }
            let end = i + 2 + Int(bytes[i + 1])
            fields[bytes[i], default: []] += bytes[(i + 2)..<end]
            i = end
        }
        return fields
    }
}

/// SRP: both sides prove they know the same code without ever sending it,
/// and come out with a shared secret. Someone listening on the network learns nothing.
///
/// The HomePod accepts a fixed, public code here, 3939: this is "transient" pairing,
/// which encrypts the session but doesn't check who we are.
struct SRPClient {
    static let name = "Pair-Setup", code = "3939"
    private static let modulus = Modulus(BigInteger(hex: prime3072))
    private static let g = BigInteger(words: [5])
    private static let size = 384

    let publicKey: [UInt8]     // A
    let proof: [UInt8]         // M1: "I know the code"
    let secret: [UInt8]        // K: the shared secret, 64 bytes
    private let expectedProof: [UInt8]  // M2: the same promise, from the speaker

    /// Returns `nil` in the rare cases (1 in 128) where a number starts with a zero byte:
    /// implementations disagree on how to write it. We try again with another `a`.
    init?(salt: [UInt8], speakerKey: [UInt8], a: [UInt8]) {
        let (n, m) = (Self.modulus.n, Self.modulus)
        func hash(_ parts: [UInt8]...) -> [UInt8] { Array(SHA512.hash(data: parts.flatMap { $0 })) }
        let b = BigInteger(speakerKey)
        guard !b.isZero, b < n else { return nil }

        let a = BigInteger(a)
        let publicA = m.power(Self.g, a).bytes(Self.size)
        let k = BigInteger(hash(n.bytes(Self.size), Self.g.bytes(Self.size)))
        let u = BigInteger(hash(publicA, b.bytes(Self.size)))
        let x = BigInteger(hash(salt, hash(Array("\(Self.name):\(Self.code)".utf8))))

        // S = (B - k·g^x) ^ (a + u·x)
        let base = m.difference(b, m.product(k, m.power(Self.g, x)))
        let s = m.power(base, a + u * x).bytes(Self.size)
        guard publicA[0] != 0, s[0] != 0 else { return nil }

        publicKey = publicA
        secret = hash(s)
        let mixed = zip(hash(n.bytes(Self.size)), hash([5])).map { $0 ^ $1 }
        proof = hash(mixed, hash(Array(Self.name.utf8)), salt, publicA, b.bytes(Self.size), secret)
        expectedProof = hash(publicA, proof, secret)
    }

    func verify(_ received: [UInt8]) -> Bool { received == expectedProof }
}

/// Makes an encryption key from the shared secret. One purpose, one key.
func deriveKey(_ secret: [UInt8], salt: String, usage: String) -> SymmetricKey {
    HKDF<SHA512>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: Data(salt.utf8),
                           info: Data(usage.utf8), outputByteCount: 32)
}

/// Encrypts a whole connection. Each block: its size (2 bytes), the encrypted text,
/// then a 16-byte tag that gives away any change.
struct EncryptedChannel {
    private let outputKey: SymmetricKey, inputKey: SymmetricKey
    private var outputCounter: UInt64 = 0, inputCounter: UInt64 = 0

    init(output: SymmetricKey, input: SymmetricKey) {
        outputKey = output
        inputKey = input
    }

    mutating func encrypt(_ plain: Data) throws -> Data {
        var output = Data()
        var start = plain.startIndex
        while start < plain.endIndex {
            let block = plain[start..<min(start + 1024, plain.endIndex)]
            let size = withUnsafeBytes(of: UInt16(block.count).littleEndian) { Data($0) }
            let sealed = try ChaChaPoly.seal(block, using: outputKey, nonce: Self.nonce(outputCounter), authenticating: size)
            output += size + sealed.ciphertext + sealed.tag
            outputCounter += 1
            start = block.endIndex
        }
        return output
    }

    /// Decrypts the complete blocks and removes them from `received`.
    mutating func decrypt(_ received: inout Data) throws -> Data {
        var plain = Data()
        while received.count >= 2 {
            let bytes = [UInt8](received.prefix(2))
            let size = Int(bytes[0]) | Int(bytes[1]) << 8
            guard received.count >= 2 + size + 16 else { break }
            let block = Data(received.dropFirst(2).prefix(size)), tag = Data(received.dropFirst(2 + size).prefix(16))
            let box = try ChaChaPoly.SealedBox(nonce: Self.nonce(inputCounter), ciphertext: block, tag: tag)
            plain += try ChaChaPoly.open(box, using: inputKey, authenticating: Data(bytes))
            inputCounter += 1
            received = Data(received.dropFirst(2 + size + 16))
        }
        return plain
    }

    private static func nonce(_ n: UInt64) throws -> ChaChaPoly.Nonce {
        try ChaChaPoly.Nonce(data: [0, 0, 0, 0] + withUnsafeBytes(of: n.littleEndian) { Array($0) })
    }
}

/// Encrypts an audio packet. The header stays readable, but the tag protects it.
func encryptAudio(header: [UInt8], data: [UInt8], sequence: UInt16, key: SymmetricKey) throws -> [UInt8] {
    let nonce = withUnsafeBytes(of: UInt64(sequence).littleEndian) { Array($0) }
    let sealed = try ChaChaPoly.seal(data, using: key, nonce: .init(data: [0, 0, 0, 0] + nonce),
                                     authenticating: header[4..<12])
    return header + sealed.ciphertext + sealed.tag + nonce
}

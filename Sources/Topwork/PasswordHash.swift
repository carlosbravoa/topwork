import CryptoKit
import Foundation

/// SHA-512 crypt (`$6$`), the format of `/etc/shadow` on Ubuntu. macOS's `crypt()` does not
/// make it. With it only a hash of the guest password leaves the app, never the password.
enum SHA512Crypt {
    private static let alphabet = Array("./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8)
    private static let rounds = 5000

    /// Returns `$6$<salt>$<hash>`. `salt` is for tests; a random one is made when it is nil.
    static func hash(_ password: String, salt: String? = nil) -> String {
        let salt = Array((salt ?? randomSalt()).utf8.prefix(16))
        let key = Array(password.utf8)

        func digest(_ parts: [UInt8]...) -> [UInt8] {
            var hasher = SHA512()
            for part in parts { hasher.update(data: part) }
            return Array(hasher.finalize())
        }
        /// `source` repeated and cut to `count` bytes.
        func stretch(_ source: [UInt8], _ count: Int) -> [UInt8] {
            (0..<count).map { source[$0 % source.count] }
        }

        let b = digest(key, salt, key)
        var a = key + salt + stretch(b, key.count)
        var length = key.count
        while length > 0 {
            a += (length & 1) == 1 ? b : key
            length >>= 1
        }
        var result = digest(a)

        let p = stretch(digest(Array(repeating: key, count: key.count).flatMap { $0 }), key.count)
        let s = stretch(
            digest(Array(repeating: salt, count: 16 + Int(result[0])).flatMap { $0 }), salt.count)

        for round in 0..<rounds {
            var c = (round & 1) == 1 ? p : result
            if round % 3 != 0 { c += s }
            if round % 7 != 0 { c += p }
            c += (round & 1) == 1 ? result : p
            result = digest(c)
        }

        let order: [(Int, Int, Int)] = [
            (0, 21, 42), (22, 43, 1), (44, 2, 23), (3, 24, 45), (25, 46, 4), (47, 5, 26),
            (6, 27, 48), (28, 49, 7), (50, 8, 29), (9, 30, 51), (31, 52, 10), (53, 11, 32),
            (12, 33, 54), (34, 55, 13), (56, 14, 35), (15, 36, 57), (37, 58, 16), (59, 17, 38),
            (18, 39, 60), (40, 61, 19), (62, 20, 41),
        ]
        var encoded: [UInt8] = []
        func append(_ b2: UInt8, _ b1: UInt8, _ b0: UInt8, _ count: Int) {
            var word = UInt32(b2) << 16 | UInt32(b1) << 8 | UInt32(b0)
            for _ in 0..<count {
                encoded.append(alphabet[Int(word & 0x3f)])
                word >>= 6
            }
        }
        for (x, y, z) in order { append(result[x], result[y], result[z], 4) }
        append(0, 0, result[63], 2)

        return "$6$" + String(decoding: salt, as: UTF8.self) + "$" + String(decoding: encoded, as: UTF8.self)
    }

    private static func randomSalt() -> String {
        var generator = SystemRandomNumberGenerator()
        return String(decoding: (0..<16).map { _ in alphabet.randomElement(using: &generator)! }, as: UTF8.self)
    }
}

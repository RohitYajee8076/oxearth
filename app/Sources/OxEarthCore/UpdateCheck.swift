import CryptoKit
import Foundation

/// Why an update was refused. Every case means "do not install".
public enum UpdateCheckError: Error, Equatable, LocalizedError, Sendable {
    case invalidVersion(String)
    case notNewer
    case invalidURL
    case insecureURL
    case invalidChecksum
    case checksumMismatch
    case invalidPublicKey
    case invalidSignature
    case signatureMismatch
    case invalidManifest

    public var errorDescription: String? {
        switch self {
        case .invalidVersion(let raw): return "The update has an unreadable version (\(raw))."
        case .notNewer: return "You already have the latest version."
        case .invalidURL: return "The update download address is not valid."
        case .insecureURL: return "The update download address must use HTTPS."
        case .invalidChecksum: return "The update checksum is not a valid SHA-256 value."
        case .checksumMismatch: return "The downloaded file does not match its checksum."
        case .invalidPublicKey: return "The update signing key is not valid."
        case .invalidSignature: return "The update signature is not valid base64."
        case .signatureMismatch: return "The update signature does not match. It was not installed."
        case .invalidManifest: return "The update information could not be read."
        }
    }
}

/// A semantic version (`1.2.3`, `v1.2.3-beta.1+build5`) with SemVer 2.0 precedence.
public struct SemVer: Comparable, Equatable, Sendable {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: [String]

    public init?(_ raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        if let plus = text.firstIndex(of: "+") { text = String(text[..<plus]) }

        var core = text
        var pre: [String] = []
        if let dash = text.firstIndex(of: "-") {
            core = String(text[..<dash])
            pre = String(text[text.index(after: dash)...]).split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard !pre.isEmpty, pre.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") } }) else {
                return nil
            }
        }
        let parts = core.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), part.count <= 9, let value = Int(part) else { return nil }
            numbers.append(value)
        }
        major = numbers[0]
        minor = numbers.count > 1 ? numbers[1] : 0
        patch = numbers.count > 2 ? numbers[2] : 0
        prerelease = pre
    }

    public static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        // A release outranks any of its pre-releases.
        if lhs.prerelease.isEmpty != rhs.prerelease.isEmpty { return !lhs.prerelease.isEmpty }
        for (left, right) in zip(lhs.prerelease, rhs.prerelease) where left != right {
            switch (Int(left), Int(right)) {
            case let (l?, r?): return l < r
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return left < right
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

/// What the update server publishes for one release.
public struct ReleaseManifest: Codable, Equatable, Sendable {
    public let version: String
    public let downloadURL: String
    public let sha256: String
    public let signatureBase64: String
    public let releaseNotes: String

    public init(version: String, downloadURL: String, sha256: String, signatureBase64: String, releaseNotes: String = "") {
        self.version = version
        self.downloadURL = downloadURL
        self.sha256 = sha256
        self.signatureBase64 = signatureBase64
        self.releaseNotes = releaseNotes
    }

    private enum CodingKeys: String, CodingKey {
        case version, sha256, signature
        case downloadURL = "download_url"
        case downloadURLCamel = "downloadURL"
        case signatureBase64 = "signature_base64"
        case signatureBase64Camel = "signatureBase64"
        case releaseNotes = "release_notes"
        case releaseNotesCamel = "releaseNotes"
    }

    /// Accepts both snake_case and camelCase keys.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func first(_ keys: [CodingKeys]) throws -> String? {
            for key in keys { if let value = try c.decodeIfPresent(String.self, forKey: key) { return value } }
            return nil
        }
        guard let version = try first([.version]),
              let url = try first([.downloadURL, .downloadURLCamel]),
              let sha = try first([.sha256]),
              let signature = try first([.signatureBase64, .signatureBase64Camel, .signature]) else {
            throw UpdateCheckError.invalidManifest
        }
        self.version = version
        self.downloadURL = url
        self.sha256 = sha
        self.signatureBase64 = signature
        self.releaseNotes = try first([.releaseNotes, .releaseNotesCamel]) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(downloadURL, forKey: .downloadURL)
        try c.encode(sha256, forKey: .sha256)
        try c.encode(signatureBase64, forKey: .signatureBase64)
        try c.encode(releaseNotes, forKey: .releaseNotes)
    }
}

/// Verifies an update before anything is installed: version, HTTPS address, Ed25519 signature, SHA-256 of the file.
public enum UpdateCheck {
    public static let appVersion = "0.3.0"
    public static let maxManifestBytes = 64 * 1024

    // MARK: Versions

    /// `true` only when both versions parse and `candidate` is strictly newer.
    public static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let new = SemVer(candidate), let old = SemVer(current) else { return false }
        return new > old
    }

    // MARK: Download address

    /// Accepts only a plain `https://host[:443]/path` address: no credentials, no IP literals, no control characters.
    public static func validatedDownloadURL(_ raw: String) throws -> URL {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 2048,
              !text.contains("\\"), !text.unicodeScalars.contains(where: { $0.value <= 32 || $0.value == 127 }),
              let components = URLComponents(string: text), let url = components.url,
              let scheme = components.scheme?.lowercased() else {
            throw UpdateCheckError.invalidURL
        }
        guard scheme == "https" else { throw UpdateCheckError.insecureURL }
        guard let host = components.host, !host.isEmpty, components.user == nil, components.password == nil,
              components.port == nil || components.port == 443, components.fragment == nil else {
            throw UpdateCheckError.invalidURL
        }
        // Release files live on a named host, never a bare IP address.
        let isIPv4 = host.split(separator: ".").count == 4 && host.allSatisfy { $0.isNumber || $0 == "." }
        guard !host.contains(":"), !isIPv4 else { throw UpdateCheckError.invalidURL }
        return url
    }

    // MARK: Checksum

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Streams a file through SHA-256 so a large download never has to fit in memory.
    public static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func normalizedSHA256(_ raw: String) -> String? {
        let hex = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard hex.count == 64, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return hex
    }

    /// Constant-time comparison of a computed digest against the manifest value.
    public static func verifySHA256(actualHex: String, expectedHex: String) throws {
        guard let expected = normalizedSHA256(expectedHex) else { throw UpdateCheckError.invalidChecksum }
        guard let actual = normalizedSHA256(actualHex) else { throw UpdateCheckError.checksumMismatch }
        var difference: UInt8 = 0
        for (a, b) in zip(actual.utf8, expected.utf8) { difference |= a ^ b }
        guard difference == 0 else { throw UpdateCheckError.checksumMismatch }
    }

    public static func verifySHA256(data: Data, expectedHex: String) throws {
        try verifySHA256(actualHex: sha256Hex(of: data), expectedHex: expectedHex)
    }

    // MARK: Signature

    /// The exact bytes the release key signs. It binds the version, address, file checksum and release notes together,
    /// so none of them can be swapped without breaking the signature.
    public static func signedMessage(for manifest: ReleaseManifest) -> Data {
        let sha = normalizedSHA256(manifest.sha256) ?? manifest.sha256
        let notes = sha256Hex(of: Data(manifest.releaseNotes.utf8))
        let text = [
            "oxearth-update-v1",
            "version:\(manifest.version)",
            "url:\(manifest.downloadURL)",
            "sha256:\(sha)",
            "notes-sha256:\(notes)",
        ].joined(separator: "\n")
        return Data(text.utf8)
    }

    public static func publicKey(base64: String) throws -> Curve25519.Signing.PublicKey {
        guard let raw = Data(base64Encoded: base64.trimmingCharacters(in: .whitespacesAndNewlines)),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else {
            throw UpdateCheckError.invalidPublicKey
        }
        return key
    }

    public static func verifySignature(of manifest: ReleaseManifest, with key: Curve25519.Signing.PublicKey) throws {
        guard let signature = Data(base64Encoded: manifest.signatureBase64.trimmingCharacters(in: .whitespacesAndNewlines)),
              signature.count == 64 else {
            throw UpdateCheckError.invalidSignature
        }
        guard key.isValidSignature(signature, for: signedMessage(for: manifest)) else {
            throw UpdateCheckError.signatureMismatch
        }
    }

    // MARK: Whole-manifest decisions

    /// Decodes a manifest from untrusted bytes. Nothing in it is trusted until `verify` passes.
    public static func decodeManifest(_ data: Data) throws -> ReleaseManifest {
        guard data.count <= maxManifestBytes, let manifest = try? JSONDecoder().decode(ReleaseManifest.self, from: data) else {
            throw UpdateCheckError.invalidManifest
        }
        return manifest
    }

    /// Full pre-download check: the version is newer, the address is HTTPS, the checksum is well formed and the
    /// signature is genuine. Returns the address that is safe to download from.
    @discardableResult
    public static func verify(
        _ manifest: ReleaseManifest,
        currentVersion: String = appVersion,
        publicKey: Curve25519.Signing.PublicKey
    ) throws -> URL {
        guard SemVer(manifest.version) != nil else { throw UpdateCheckError.invalidVersion(manifest.version) }
        guard isNewer(manifest.version, than: currentVersion) else { throw UpdateCheckError.notNewer }
        let url = try validatedDownloadURL(manifest.downloadURL)
        guard normalizedSHA256(manifest.sha256) != nil else { throw UpdateCheckError.invalidChecksum }
        try verifySignature(of: manifest, with: publicKey)
        return url
    }
}

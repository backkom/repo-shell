import CryptoKit
import Foundation
import RepoShellShared

public enum AppUpdateClientError: LocalizedError, Equatable, Sendable {
    case invalidManifestURL(String)
    case invalidResponse
    case httpError(statusCode: Int, message: String)
    case decodingFailed(String)
    case unsupportedPlatform(String)
    case missingSignature
    case invalidPublicKey
    case signatureVerificationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidManifestURL(let urlString):
            return "Invalid update manifest URL: \(urlString)"
        case .invalidResponse:
            return "Invalid response from update server."
        case .httpError(let code, let message):
            return message.isEmpty
                ? "Update server returned HTTP \(code)."
                : "Update server returned HTTP \(code): \(message)"
        case .decodingFailed(let detail):
            return "Failed to parse update manifest metadata: \(detail)"
        case .unsupportedPlatform(let platform):
            return "No update artifact is published for platform '\(platform)'."
        case .missingSignature:
            return "Update package is missing an Ed25519 signature."
        case .invalidPublicKey:
            return "Configured updater public key is missing or invalid."
        case .signatureVerificationFailed(let detail):
            return "Update signature verification failed: \(detail)"
        }
    }
}

public enum AppUpdateCheckResult: Equatable, Sendable {
    case upToDate(currentVersion: String, latestVersion: String, latestState: AppUpdateState?)
    case updateAvailable(AppUpdateState)
    case noPublishedRelease
}

public struct DesktopUpdateManifest: Decodable, Equatable, Sendable {
    public struct PlatformAsset: Decodable, Equatable, Sendable {
        public let signature: String
        public let url: String

        public init(signature: String, url: String) {
            self.signature = signature
            self.url = url
        }
    }

    public let version: String
    public let notes: String?
    public let pub_date: String?
    public let dmg_url: String?
    public let platforms: [String: PlatformAsset]

    public init(
        version: String,
        notes: String? = nil,
        pub_date: String? = nil,
        dmg_url: String? = nil,
        platforms: [String: PlatformAsset]
    ) {
        self.version = version
        self.notes = notes
        self.pub_date = pub_date
        self.dmg_url = dmg_url
        self.platforms = platforms
    }
}

public enum DesktopUpdateManifestParser {
    public static func parseLatestManifest(
        data: Data,
        manifestURL: URL,
        platformKey: String = AppConstants.currentArchitecturePlatformKey,
        checkedAt: Date = Date()
    ) throws -> AppUpdateState {
        let manifest: DesktopUpdateManifest
        do {
            manifest = try JSONDecoder().decode(DesktopUpdateManifest.self, from: data)
        } catch {
            throw AppUpdateClientError.decodingFailed(error.localizedDescription)
        }

        guard let asset = manifest.platforms[platformKey] ?? manifest.platforms["darwin-universal"] else {
            throw AppUpdateClientError.unsupportedPlatform(platformKey)
        }

        let trimmedVersion = manifest.version.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedVersion = SemanticVersion(parsing: trimmedVersion)?.normalizedString
            ?? trimmedVersion.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
        let trimmedDmgURL = manifest.dmg_url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let htmlURL = trimmedDmgURL.isEmpty
            ? manifestURL.deletingLastPathComponent().absoluteString
            : trimmedDmgURL
        let assetName = URL(string: asset.url)?.lastPathComponent
        let trimmedSig = asset.signature.trimmingCharacters(in: .whitespacesAndNewlines)

        return AppUpdateState(
            latestVersion: normalizedVersion,
            tagName: trimmedVersion,
            releaseName: "\(AppConstants.appName) \(normalizedVersion)",
            releaseNotes: manifest.notes ?? "",
            htmlURL: htmlURL,
            downloadURL: asset.url.trimmingCharacters(in: .whitespacesAndNewlines),
            assetName: assetName,
            assetSize: nil,
            pubDate: manifest.pub_date?.trimmingCharacters(in: .whitespacesAndNewlines),
            signature: trimmedSig.isEmpty ? nil : trimmedSig,
            isSameVersionRebuild: false,
            checkedAt: checkedAt
        )
    }
}

public enum AppUpdateSignatureVerifier {
    public static let signingDomainPrefix = "reposhell-ed25519-sha256-v1:"

    public static func sha256Hex(fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 64 * 1024) ?? Data()
            if chunk.isEmpty {
                break
            }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func verify(
        fileURL: URL,
        signatureBase64: String,
        publicKeyBase64: String
    ) throws {
        let hex = try sha256Hex(fileURL: fileURL)
        try verify(sha256Hex: hex, signatureBase64: signatureBase64, publicKeyBase64: publicKeyBase64)
    }

    public static func verify(
        data: Data,
        signatureBase64: String,
        publicKeyBase64: String
    ) throws {
        let hex = sha256Hex(data: data)
        try verify(sha256Hex: hex, signatureBase64: signatureBase64, publicKeyBase64: publicKeyBase64)
    }

    private static func verify(
        sha256Hex: String,
        signatureBase64: String,
        publicKeyBase64: String
    ) throws {
        let trimmedPubKey = publicKeyBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPubKey.isEmpty,
              let pubKeyData = Data(base64Encoded: trimmedPubKey),
              pubKeyData.count == 32,
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubKeyData) else {
            throw AppUpdateClientError.invalidPublicKey
        }

        let trimmedSig = signatureBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSig.isEmpty else {
            throw AppUpdateClientError.missingSignature
        }
        guard let sigData = Data(base64Encoded: trimmedSig), sigData.count == 64 else {
            throw AppUpdateClientError.signatureVerificationFailed("Malformed signature encoding or length.")
        }

        let payload = Data("\(signingDomainPrefix)\(sha256Hex.lowercased())".utf8)
        guard publicKey.isValidSignature(sigData, for: payload) else {
            throw AppUpdateClientError.signatureVerificationFailed("Signature does not match downloaded archive.")
        }
    }
}

public struct AppUpdateClient: Sendable {
    public typealias DataLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let loader: DataLoader

    public init(loader: @escaping DataLoader = { request in
        try await URLSession.shared.data(for: request)
    }) {
        self.loader = loader
    }

    public func fetchLatestManifest(
        manifestURL: URL = AppConstants.updaterManifestURL,
        platformKey: String = AppConstants.currentArchitecturePlatformKey,
        currentVersion: String = AppConstants.currentVersion
    ) async throws -> AppUpdateState? {
        guard let scheme = manifestURL.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            throw AppUpdateClientError.invalidManifestURL(manifestURL.absoluteString)
        }

        var request = URLRequest(url: manifestURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("\(AppConstants.appName)/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await loader(request)
        guard let http = response as? HTTPURLResponse else {
            throw AppUpdateClientError.invalidResponse
        }

        if http.statusCode == 404 {
            return nil
        }

        guard (200...299).contains(http.statusCode) else {
            let message = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw AppUpdateClientError.httpError(statusCode: http.statusCode, message: message)
        }

        return try DesktopUpdateManifestParser.parseLatestManifest(
            data: data,
            manifestURL: manifestURL,
            platformKey: platformKey
        )
    }

    public func checkForUpdate(
        manifestURL: URL = AppConstants.updaterManifestURL,
        currentVersion: String = AppConstants.currentVersion,
        currentBuildTimestampMs: Int64? = AppConstants.currentBuildTimestampMs,
        platformKey: String = AppConstants.currentArchitecturePlatformKey
    ) async throws -> AppUpdateCheckResult {
        guard var latest = try await fetchLatestManifest(
            manifestURL: manifestURL,
            platformKey: platformKey,
            currentVersion: currentVersion
        ) else {
            return .noPublishedRelease
        }

        if SemanticVersion.isUpdateAvailable(latest: latest.latestVersion, current: currentVersion) {
            latest.isSameVersionRebuild = false
            return .updateAvailable(latest)
        }

        if latest.isSameVersionNewerBuild(
            than: currentVersion,
            currentBuildTimestampMs: currentBuildTimestampMs
        ) {
            latest.isSameVersionRebuild = true
            return .updateAvailable(latest)
        }

        return .upToDate(
            currentVersion: currentVersion,
            latestVersion: latest.latestVersion,
            latestState: latest
        )
    }
}

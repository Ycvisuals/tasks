import CryptoKit
import Foundation

struct ReleaseVersion: Codable, Equatable {
    let bundleID: String
    let version: String
    let build: Int

    init(bundleURL: URL) throws {
        let plist = bundleURL.appendingPathComponent("Contents/Info.plist")
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil)
        guard let values = info as? [String: Any],
              let bundleID = values["CFBundleIdentifier"] as? String,
              let version = values["CFBundleShortVersionString"] as? String,
              let buildString = values["CFBundleVersion"] as? String,
              let build = Int(buildString), build > 0,
              values["CFBundleExecutable"] as? String == "dot-progress" else {
            throw UpdateFailure.invalidPackage
        }
        self.bundleID = bundleID
        self.version = version
        self.build = build
    }
}

enum UpdateFailure: LocalizedError {
    case invalidPackage, signature, version, appInUse, installation

    var errorDescription: String? {
        switch self {
        case .invalidPackage: return "The update package is invalid."
        case .signature: return "The update signature couldn’t be verified."
        case .version: return "The package doesn’t contain a newer version of Batsad."
        case .appInUse: return "Batsad is still open. Finish editing and try again."
        case .installation: return "The update couldn’t be installed."
        }
    }
}

struct SignedUpdate: Codable {
    private struct Manifest: Codable {
        let schema: Int
        let release: ReleaseVersion
        let archiveHash: Data
    }

    private let manifest: Data
    private let signature: Data
    let archive: Data

    static let maximumArchiveBytes = 64 * 1024 * 1024

    init(release: ReleaseVersion, archive: Data, key: Curve25519.Signing.PrivateKey) throws {
        guard !archive.isEmpty, archive.count <= Self.maximumArchiveBytes else { throw UpdateFailure.invalidPackage }
        self.archive = archive
        manifest = try JSONEncoder().encode(Manifest(schema: 1, release: release, archiveHash: Data(SHA256.hash(data: archive))))
        signature = try key.signature(for: manifest)
    }

    static func read(from url: URL) throws -> SignedUpdate {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size > 0,
              size <= maximumArchiveBytes * 3 / 2 else { throw UpdateFailure.invalidPackage }
        let data = try Data(contentsOf: url)
        guard data.count <= maximumArchiveBytes * 3 / 2 else { throw UpdateFailure.invalidPackage }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    var identity: String { Data(SHA256.hash(data: manifest)).base64EncodedString() }

    func verify(key: Curve25519.Signing.PublicKey, bundleID: String) throws -> ReleaseVersion {
        guard manifest.count <= 4096, key.isValidSignature(signature, for: manifest) else { throw UpdateFailure.signature }
        let metadata = try JSONDecoder().decode(Manifest.self, from: manifest)
        let versionParts = metadata.release.version.split(separator: ".", omittingEmptySubsequences: false)
        guard metadata.schema == 1, metadata.release.bundleID == bundleID,
              metadata.release.build > 0, versionParts.count == 3,
              versionParts.allSatisfy({ Int($0).map { (0...9999).contains($0) } == true }),
              !archive.isEmpty, archive.count <= Self.maximumArchiveBytes else { throw UpdateFailure.invalidPackage }
        guard Data(SHA256.hash(data: archive)) == metadata.archiveHash else { throw UpdateFailure.signature }
        return metadata.release
    }

    static func publicKey(in bundle: URL) throws -> Curve25519.Signing.PublicKey {
        let path = bundle.appendingPathComponent("Contents/Resources/UpdatePublicKey.txt")
        let text = try String(contentsOf: path, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let bytes = Data(base64Encoded: text) else { throw UpdateFailure.invalidPackage }
        return try Curve25519.Signing.PublicKey(rawRepresentation: bytes)
    }
}

func runUpdateTool(_ executable: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw UpdateFailure.installation }
}

import CryptoKit
import Darwin
import Foundation

@main struct SignUpdate {
    static func main() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.count == 2, args[0] == "generate-key" {
            _ = umask(0o077)
            let key = Curve25519.Signing.PrivateKey()
            try key.rawRepresentation.write(to: URL(fileURLWithPath: args[1]), options: .withoutOverwriting)
            print(key.publicKey.rawRepresentation.base64EncodedString())
            return
        }
        guard args.count == 4, args[0] == "sign" else {
            print("Usage: sign-update generate-key <private-key> | sign-update sign <private-key> <app> <output.batsad-update>")
            exit(2)
        }
        let bundle = URL(fileURLWithPath: args[2]).standardizedFileURL
        let output = URL(fileURLWithPath: args[3])
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(contentsOf: URL(fileURLWithPath: args[1])))
        let publicKey = try SignedUpdate.publicKey(in: bundle)
        guard publicKey.rawRepresentation == key.publicKey.rawRepresentation else { throw UpdateFailure.signature }
        let release = try ReleaseVersion(bundleURL: bundle)
        let expectedName = release.bundleID == "local.dot.progress.fixture" ? "Batsad Fixture.app" : "Batsad.app"
        guard ["local.dot.progress", "local.dot.progress.fixture"].contains(release.bundleID),
              bundle.lastPathComponent == expectedName else { throw UpdateFailure.invalidPackage }
        try runUpdateTool("/usr/bin/codesign", ["--verify", "--deep", "--strict", bundle.path])
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("batsad-sign-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
        let zip = work.appendingPathComponent("app.zip")
        try runUpdateTool("/usr/bin/ditto", ["-c", "-k", "--norsrc", "--keepParent", bundle.path, zip.path])
        let update = try SignedUpdate(release: release, archive: Data(contentsOf: zip), key: key)
        guard try update.verify(key: publicKey, bundleID: release.bundleID) == release else { throw UpdateFailure.signature }
        try JSONEncoder().encode(update).write(to: output, options: .withoutOverwriting)
        print(output.path)
    }
}

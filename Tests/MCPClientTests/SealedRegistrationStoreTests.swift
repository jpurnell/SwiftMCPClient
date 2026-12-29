import Foundation
import Testing
import Crypto
import SwiftOAuthClient
import SwiftSealedStore
@testable import MCPClient

/// The registration file in SwiftSealedStore's format, and the files earlier versions wrote.
///
/// Each expected value comes from outside the store under test: legacy files are made with
/// swift-crypto's `AES.GCM.seal(_:using:).combined` directly, which is what every earlier version
/// wrote, and the sealed format's first bytes are SwiftSealedStore's published magic, `SEAL` then
/// format 1 and algorithm 1.
@Suite("Registration record store: the sealed format")
struct SealedRegistrationStoreTests {

    /// What a new file starts with: `S E A L`, format version 1, AES-256-GCM.
    private static let sealedMagic: [UInt8] = [0x53, 0x45, 0x41, 0x4C, 0x01, 0x01]

    @Test("A new file is written in SwiftSealedStore's format, under the key's ID")
    func newFileIsSealed() async throws {
        let file = try sealedTestFile()
        defer { removeSealedTestFile(file) }

        let store = try EncryptedFileRegistrationStore(url: file, key: SymmetricKey(data: keyBytes()))
        try await store.store(sampleRegistration(), for: sampleConnection())

        let raw = try Data(contentsOf: file)
        #expect(Array(raw.prefix(6)) == Self.sealedMagic)
        #expect(try SealedHeader.peek(raw).keyID == SealingKeyID(master: SymmetricKey(data: keyBytes())))
    }

    @Test("A file an earlier version wrote still opens, and the next write moves it to the sealed format")
    func legacyFileOpensThenIsResealed() async throws {
        let file = try sealedTestFile()
        defer { removeSealedTestFile(file) }
        try writeLegacyRegistrations(at: file, key: SymmetricKey(data: keyBytes()))

        let store = try EncryptedFileRegistrationStore(url: file, key: SymmetricKey(data: keyBytes()))
        #expect(try await store.record(for: sampleConnection()) == sampleRegistration())

        // Reading alone does not rewrite the file.
        #expect(Array(try Data(contentsOf: file).prefix(6)) != Self.sealedMagic)

        try await store.store(sampleRegistration(clientId: "client-2"), for: sampleConnection())
        #expect(Array(try Data(contentsOf: file).prefix(6)) == Self.sealedMagic)

        let reopened = try EncryptedFileRegistrationStore(url: file, key: SymmetricKey(data: keyBytes()))
        #expect(try await reopened.record(for: sampleConnection())?.clientId == "client-2")
    }

    /// The point of the context: swift-oauth's credential file sits beside this one under the same
    /// key (``CredentialStoreKey``), and must not open as registrations.
    @Test("swift-oauth's credential file, under the same key, is refused")
    func credentialFileRefused() async throws {
        let file = try sealedTestFile()
        defer { removeSealedTestFile(file) }

        let credentials = try SealingContext(namespace: "swift-oauth", purpose: "client-storage")
        let plaintext = try JSONEncoder().encode([sampleConnection().description: sampleRegistration()])
        let sealed = try SealedValue.seal(
            plaintext, context: credentials, keys: SealingKeyRing(active: SymmetricKey(data: keyBytes())))
        try sealed.write(to: file)

        let store = try EncryptedFileRegistrationStore(url: file, key: SymmetricKey(data: keyBytes()))
        await #expect(throws: StorageError.cannotDecrypt) {
            try await store.record(for: sampleConnection())
        }
    }

    @Test("The registration file's context is (swiftmcpclient, registration-store)")
    func contextIsTheDesigns() async throws {
        let file = try sealedTestFile()
        defer { removeSealedTestFile(file) }

        let store = try EncryptedFileRegistrationStore(url: file, key: SymmetricKey(data: keyBytes()))
        try await store.store(sampleRegistration(), for: sampleConnection())

        // Opened here with SwiftSealedStore alone, under the context the design names.
        let context = try SealingContext(namespace: "swiftmcpclient", purpose: "registration-store")
        let opened = try SealedValue.open(
            Data(contentsOf: file), context: context, keys: SealingKeyRing(active: SymmetricKey(data: keyBytes())))
        let decoded = try JSONDecoder().decode([String: ClientRegistrationResponse].self, from: opened.plaintext)
        #expect(decoded[sampleConnection().description] == sampleRegistration())
    }

    @Test("With a key ring, a file under a retired key opens and is rewritten under the active key")
    func keyRingRotates() async throws {
        let file = try sealedTestFile()
        defer { removeSealedTestFile(file) }

        let old = try EncryptedFileRegistrationStore(url: file, key: SymmetricKey(data: keyBytes(1)))
        try await old.store(sampleRegistration(), for: sampleConnection())

        let ring = try SealingKeyRing(
            active: SymmetricKey(data: keyBytes(2)), retired: [RetiredSealingKey(SymmetricKey(data: keyBytes(1)))])
        let rotated = try EncryptedFileRegistrationStore(url: file, keys: ring)
        #expect(try await rotated.record(for: sampleConnection()) == sampleRegistration())

        try await rotated.store(sampleRegistration(clientId: "client-2"), for: sampleConnection())
        #expect(try SealedHeader.peek(Data(contentsOf: file)).keyID == SealingKeyID(master: SymmetricKey(data: keyBytes(2))))
    }

    @Test("With a key ring and no legacy key, a file an earlier version wrote is refused")
    func keyRingWithoutLegacyRefusesLegacy() async throws {
        let file = try sealedTestFile()
        defer { removeSealedTestFile(file) }
        try writeLegacyRegistrations(at: file, key: SymmetricKey(data: keyBytes()))

        let store = try EncryptedFileRegistrationStore(url: file, keys: SealingKeyRing(active: SymmetricKey(data: keyBytes())))
        await #expect(throws: StorageError.cannotDecrypt) {
            try await store.record(for: sampleConnection())
        }
    }

    @Test("With a key ring and a legacy key, a file an earlier version wrote opens")
    func keyRingWithLegacyKeyOpensLegacy() async throws {
        let file = try sealedTestFile()
        defer { removeSealedTestFile(file) }
        let legacy = Data(repeating: 0x07, count: 16)
        try writeLegacyRegistrations(at: file, key: SymmetricKey(data: legacy))

        let store = try EncryptedFileRegistrationStore(
            url: file, keys: SealingKeyRing(active: SymmetricKey(data: keyBytes())), legacyKey: SymmetricKey(data: legacy))
        #expect(try await store.record(for: sampleConnection()) == sampleRegistration())
    }

    /// Earlier versions accepted any AES key. One the sealed format cannot use as a master (not
    /// 256 bits) keeps working exactly as before rather than failing a caller who upgraded.
    @Test("A 128-bit key keeps the earlier format, readable as before")
    func shortKeyKeepsLegacyFormat() async throws {
        let file = try sealedTestFile()
        defer { removeSealedTestFile(file) }
        let short = Data(repeating: 0x05, count: 16)

        let store = try EncryptedFileRegistrationStore(url: file, key: SymmetricKey(data: short))
        try await store.store(sampleRegistration(), for: sampleConnection())

        let raw = try Data(contentsOf: file)
        #expect(Array(raw.prefix(6)) != Self.sealedMagic)
        let plaintext = try AES.GCM.open(AES.GCM.SealedBox(combined: raw), using: SymmetricKey(data: short))
        let decoded = try JSONDecoder().decode([String: ClientRegistrationResponse].self, from: plaintext)
        #expect(decoded[sampleConnection().description] == sampleRegistration())
    }
}

// MARK: - The two files under one key

/// What `MCPOAuthSession.persistent()` keeps: swift-oauth's credential file and this package's
/// registration file side by side, under the one ``CredentialStoreKey``. With swift-oauth 1.2.0 or
/// later each is bound to its own context, so neither opens as the other. Under 1.1 the credential
/// file was headerless and opened here as a legacy file, failing only at decode.
@Suite("Credential and registration files under one key")
struct SharedKeyFilesTests {

    @Test("The credential file and the registration file each refuse the other's file")
    func eachRefusesTheOther() async throws {
        let file = try sealedTestFile()
        defer { removeSealedTestFile(file) }
        let credentialsFile = file.deletingLastPathComponent().appending(path: "credentials.enc")

        let credentials = try EncryptedFileClientStorage(url: credentialsFile, key: SymmetricKey(data: keyBytes()))
        try await credentials.store(
            StoredCredential(
                accessToken: "access", refreshToken: "refresh",
                accessExpiry: Date(timeIntervalSince1970: 1_767_229_200),
                rotatedAt: Date(timeIntervalSince1970: 1_767_225_600)),
            for: sampleConnection())
        let registrations = try EncryptedFileRegistrationStore(url: file, key: SymmetricKey(data: keyBytes()))
        try await registrations.store(sampleRegistration(), for: sampleConnection())

        let credentialsRead = try EncryptedFileRegistrationStore(url: credentialsFile, key: SymmetricKey(data: keyBytes()))
        await #expect(throws: StorageError.cannotDecrypt) {
            try await credentialsRead.record(for: sampleConnection())
        }
        let registrationsRead = try EncryptedFileClientStorage(url: file, key: SymmetricKey(data: keyBytes()))
        await #expect(throws: StorageError.cannotDecrypt) {
            try await registrationsRead.credential(for: sampleConnection())
        }
    }
}

// MARK: - Helpers

/// What every version before the sealed format wrote: the whole JSON, `AES.GCM.combined`, no header.
private func writeLegacyRegistrations(at url: URL, key: SymmetricKey) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let plaintext = try encoder.encode([sampleConnection().description: sampleRegistration()])
    guard let combined = try AES.GCM.seal(plaintext, using: key).combined else {
        Issue.record("AES.GCM gave no combined form")
        return
    }
    try combined.write(to: url)
}

private func sampleConnection() -> ConnectionID {
    ConnectionID(tenant: "local", provider: "mcp.example.com", account: "https://mcp.example.com")
}

private func sampleRegistration(clientId: String = "client-1") -> ClientRegistrationResponse {
    ClientRegistrationResponse(
        clientId: clientId,
        clientSecret: "secret-value",
        clientName: "Test Client",
        redirectUris: ["http://127.0.0.1:49152/callback"])
}

/// A path in a fresh directory: the suite runs in parallel.
private func sealedTestFile() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "SealedRegistrationStoreTests")
        .appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appending(path: "registrations.enc")
}

private func removeSealedTestFile(_ url: URL) {
    // silent: a test that never wrote the file has nothing to clean up, and a cleanup failure
    // must not be reported as the test failing.
    try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
}

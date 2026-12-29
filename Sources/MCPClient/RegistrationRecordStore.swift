import Foundation
import Crypto
import Logging
import SwiftOAuthClient
import SwiftSealedStore

/// Where a dynamic client registration is kept between launches.
///
/// The credential a sign-in produces is only half of what a later launch needs. The other half
/// is the registration that obtained it — a refresh token is bound to the `client_id` it was
/// issued to (RFC 6749 §6), so a client that registers again cannot use the credential already
/// on file, and the server accumulates one dead registration per launch.
///
/// A protocol so the logic above it can be tested without a file, and so an application that
/// keeps its state somewhere other than a sealed file can say so.
///
/// ## What an implementation must guarantee
///
/// **An unreadable store must not report itself as empty.** Empty means "this user has never
/// signed in", and that answer sends a caller to a fresh sign-in, which mints a new
/// registration and orphans the stored credential. Throw instead; a caller can act on a throw.
public protocol RegistrationRecordStore: Sendable {

    /// The registration for a connection, if one is stored.
    func record(for connection: ConnectionID) async throws -> ClientRegistrationResponse?

    /// Stores a registration, replacing any previous one for the same connection.
    func store(_ record: ClientRegistrationResponse, for connection: ConnectionID) async throws

    /// Forgets a connection's registration.
    ///
    /// Removing what is not there is not an error.
    func remove(_ connection: ConnectionID) async throws
}

/// Registrations kept in an encrypted file.
///
/// The persistent counterpart to ``InMemoryRegistrationStore``, and the sibling of SwiftOAuth's
/// `EncryptedFileClientStorage`: same sealed format, same key, a file beside it. Kept
/// separate rather than folded into the credential file because the two have different owners
/// — one is SwiftOAuth's format, this one is ours — and a client that persisted its
/// registrations *inside* another package's file would break on that package's next format
/// change.
///
/// ## What is protected, and from what
///
/// A registration carries a `client_secret`. Sealed with **AES-256-GCM**, which authenticates as
/// well as encrypts: a store that merely encrypted would open a tampered file into plausible
/// nonsense, and presenting nonsense at a token endpoint is indistinguishable to the user from
/// having been signed out.
///
/// The file is in [SwiftSealedStore](https://github.com/jpurnell/SwiftSealedStore)'s format: a
/// versioned header naming the key by its public ID, a key derived for every write, a key
/// commitment, and the context `(swiftmcpclient, registration-store)` bound in, so the credential
/// file beside it, sealed under the same key, does not open as registrations. A file an earlier
/// version wrote, `AES.GCM`'s combined form with no header, still opens under the same key, and
/// the next write moves it to the sealed format.
///
/// The **whole file** is sealed, so which servers have been connected to is not readable
/// either. This protects a file at rest — copied out of a backup, read off a disk. It does not
/// protect against a process that can already read this one's memory.
///
/// ## The key
///
/// Supplied by the caller, not derived here. On an Apple platform that means
/// ``CredentialStoreKey`` — the same key that opens `credentials.enc`, because the two files
/// are worth exactly the same to an attacker and a second key would double the number of
/// things that can be lost without adding anything. The two contexts keep them apart.
///
/// Give a random 256-bit key (``CredentialStoreKey`` makes one). A key of another size keeps the
/// earlier format: such a file opens and is written exactly as before, without the header,
/// rotation or context. To rotate keys, use ``init(url:keys:legacyKey:)``.
public actor EncryptedFileRegistrationStore: RegistrationRecordStore {

    /// Records as last read or written, so the file is not re-opened per lookup.
    private var cache: [String: ClientRegistrationResponse]?

    private let url: URL
    private let format: Format

    /// What the file is for, bound into every seal: `(swiftmcpclient, registration-store)`.
    private let context: SealingContext

    /// Creates a store over a file.
    ///
    /// The file need not exist; it is created on first write. The containing directory is
    /// created if it is missing, so a caller naming a path under Application Support does not
    /// have to make the path first.
    ///
    /// - Parameters:
    ///   - url: Where the registrations live — conventionally `registrations.enc`, beside the
    ///     credential file.
    ///   - key: The key to seal them with.
    /// - Throws: If the containing directory could not be created.
    public init(url: URL, key: SymmetricKey) throws {
        if key.bitCount == 256 {
            // One key serves both: the master for new seals, and the raw AES-GCM key a file an
            // earlier version wrote opens with. SwiftSealedStore's design accepts this, since the
            // raw use only ever decrypts.
            try self.init(
                url: url, format: .sealed(SealingKeyRing(active: key), legacy: .combinedAESGCM(key: key)))
        } else {
            try self.init(url: url, format: .legacy(key))
        }
    }

    /// Creates a store over a file, with a key ring for rotation.
    ///
    /// New writes are sealed under the ring's active key; a file sealed under one of its retired
    /// keys opens and is rewritten under the active key at the next write.
    ///
    /// - Parameters:
    ///   - url: Where the registrations live.
    ///   - keys: The active key and any retired ones, each a random 256-bit key.
    ///   - legacyKey: The key a file an earlier version wrote was sealed with, while such files
    ///     should still open; `nil` refuses them as `StorageError.cannotDecrypt`. It is only ever
    ///     used to decrypt. Any AES key size.
    /// - Throws: If the containing directory could not be created.
    public init(url: URL, keys: SealingKeyRing, legacyKey: SymmetricKey? = nil) throws {
        try self.init(url: url, format: .sealed(keys, legacy: legacyKey.map { .combinedAESGCM(key: $0) }))
    }

    private init(url: URL, format: Format) throws {
        self.url = url
        self.format = format
        self.context = try SealingContext(namespace: "swiftmcpclient", purpose: "registration-store")

        // Created unconditionally: `withIntermediateDirectories` succeeds when the directory is
        // already there, and checking first would be a time-of-check race — the directory can
        // appear or vanish between the check and the use.
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    /// The registration for this connection, if one is stored.
    ///
    /// - Parameter connection: Which connection.
    /// - Returns: The registration, or `nil` if none is held.
    /// - Throws: `StorageError.cannotDecrypt` if the file cannot be opened with this key,
    ///   `StorageError.unreadable` if it opened but did not decode.
    public func record(for connection: ConnectionID) async throws -> ClientRegistrationResponse? {
        try load()[connection.description]
    }

    /// Stores a registration, replacing any previous one.
    ///
    /// - Parameters:
    ///   - record: What to store.
    ///   - connection: Which connection it belongs to.
    /// - Throws: `StorageError.cannotWrite` if the write could not be made durable.
    public func store(
        _ record: ClientRegistrationResponse,
        for connection: ConnectionID
    ) async throws {
        var records = try load()
        records[connection.description] = record
        try save(records)
    }

    /// Forgets a connection's registration.
    ///
    /// - Parameter connection: Which connection to forget.
    /// - Throws: `StorageError.cannotWrite`.
    public func remove(_ connection: ConnectionID) async throws {
        var records = try load()
        records.removeValue(forKey: connection.description)
        try save(records)
    }

    // MARK: - The file

    /// Reads and decrypts, or returns what was already read.
    private func load() throws -> [String: ClientRegistrationResponse] {
        if let cache { return cache }

        let sealed: Data
        do {
            sealed = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // First run. Read and handle rather than checking existence first: a file can be
            // created or removed between the check and the read, and the absent case has to be
            // handled here regardless.
            let logger = Logger(label: "MCPClient.RegistrationRecordStore")
            // logging: the absent file is the answer to "why am I being asked to sign in again"
            logger.debug("no registration file yet; treating as first run: \(error.localizedDescription)")
            cache = [:]
            return [:]
        } catch {
            // Distinct from the case above: a file that exists and cannot be read must not be
            // mistaken for a first run.
            let logger = Logger(label: "MCPClient.RegistrationRecordStore")
            // logging: the file error behind a write that failed, kept out of the thrown StorageError on purpose
            logger.error("registration file could not be read: \(error.localizedDescription)")
            throw StorageError.cannotDecrypt
        }

        let plaintext: Data
        do {
            plaintext = try open(sealed)
        } catch {
            // A wrong key and a tampered file arrive here identically, and both must throw.
            // Returning empty would look like a first run and send the caller to a sign-in that
            // registers again — orphaning the credential this registration belongs to.
            let logger = Logger(label: "MCPClient.RegistrationRecordStore")
            // logging: which of key or contents failed is the whole diagnosis
            logger.error("registration file could not be opened with this key: \(error.localizedDescription)")
            throw StorageError.cannotDecrypt
        }

        do {
            let records = try JSONDecoder().decode(
                [String: ClientRegistrationResponse].self, from: plaintext)
            cache = records
            return records
        } catch {
            let logger = Logger(label: "MCPClient.RegistrationRecordStore")
            // logging: decrypted-but-undecodable means a format change, not a bad key
            logger.error("registration file decrypted but did not decode: \(error.localizedDescription)")
            throw StorageError.unreadable
        }
    }

    /// Encrypts and writes.
    ///
    /// Written atomically. A half-written registration file is unopenable — AES-GCM
    /// authenticates the whole of it — so a partial write does not lose one record, it loses
    /// every session on the machine.
    private func save(_ records: [String: ClientRegistrationResponse]) throws {
        let encoder = JSONEncoder()
        // Sorted keys so the same records produce the same plaintext. The ciphertext still
        // differs every time — AES-GCM uses a fresh nonce — but the input to it does not depend
        // on a per-process hash seed.
        encoder.outputFormatting = [.sortedKeys]

        do {
            let plaintext = try encoder.encode(records)
            try seal(plaintext).write(to: url, options: [.atomic])
        } catch {
            // Every failure here is the same to a caller: nothing durable was written, and the
            // next launch will ask the user to sign in. The reason is logged because "could not
            // write" alone leaves an operator nothing to go on.
            let logger = Logger(label: "MCPClient.RegistrationRecordStore")
            // logging: the underlying reason, which the thrown error deliberately does not carry
            logger.error("registrations could not be written: \(error.localizedDescription)")
            throw StorageError.cannotWrite
        }

        // Only after the write succeeded. Updating first would leave this store answering from
        // a state the file does not hold.
        cache = records
    }

    // MARK: - The format

    /// How this store's file is sealed.
    private enum Format {
        /// SwiftSealedStore's format, opening a file an earlier version wrote while `legacy` is given.
        case sealed(SealingKeyRing, legacy: LegacyFormat?)
        /// The earlier format, kept for a key that is not 256 bits.
        case legacy(SymmetricKey)
    }

    /// Opens the file's bytes. Any failure is the caller's to map: every one means the same here.
    private func open(_ sealed: Data) throws -> Data {
        switch format {
        case .sealed(let keys, let legacy):
            return try SealedValue.open(sealed, context: context, keys: keys, legacy: legacy).plaintext
        case .legacy(let key):
            return try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key)
        }
    }

    /// Seals the file's bytes.
    private func seal(_ plaintext: Data) throws -> Data {
        switch format {
        case .sealed(let keys, _):
            return try SealedValue.seal(plaintext, context: context, keys: keys)
        case .legacy(let key):
            guard let combined = try AES.GCM.seal(plaintext, using: key).combined else {
                throw StorageError.cannotWrite
            }
            return combined
        }
    }
}

/// Registrations held in memory.
///
/// For tests, and for a tool where re-registering on restart is acceptable. **Not** for an
/// application that persists its credentials: the credential would outlive the registration
/// that can use it, which is the exact failure this whole file exists to prevent.
public actor InMemoryRegistrationStore: RegistrationRecordStore {

    private var records: [ConnectionID: ClientRegistrationResponse] = [:]

    /// Creates an empty store.
    public init() {}

    /// The registration for this connection, if one is stored.
    ///
    /// - Parameter connection: Which connection.
    /// - Returns: The registration, or `nil` if none is held.
    public func record(for connection: ConnectionID) async throws -> ClientRegistrationResponse? {
        records[connection]
    }

    /// Stores a registration, replacing any previous one.
    ///
    /// - Parameters:
    ///   - record: What to store.
    ///   - connection: Which connection it belongs to.
    public func store(
        _ record: ClientRegistrationResponse,
        for connection: ConnectionID
    ) async throws {
        records[connection] = record
    }

    /// Forgets a connection's registration.
    ///
    /// - Parameter connection: Which connection to forget.
    public func remove(_ connection: ConnectionID) async throws {
        records.removeValue(forKey: connection)
    }
}

#if canImport(SwiftKeychain)
import Foundation
import Crypto
import SwiftKeychain

/// The key that `EncryptedFileClientStorage` seals credentials with, kept in the Keychain.
///
/// The storage deliberately does not decide where its key lives, because that is the security
/// decision and it belongs to the application. This is that decision for an Apple platform:
/// the Keychain holds one small key, and the credential file holds everything else.
///
/// The division is the point. Putting every credential in the Keychain means an item per
/// connection and a prompt surface that grows with them; putting the key beside the file
/// protects nothing at all. One key in the Keychain, one encrypted file next to the app's
/// other state.
///
/// The Keychain behind it is SwiftKeychain's, and no SwiftKeychain type is in this type's
/// public interface (1.0.0): the Keychain is injected only inside the package, where tests
/// give it an `InMemoryKeychain`, and a refusal is thrown as ``CredentialStoreKeyError``.
public struct CredentialStoreKey: Sendable {

    /// The Keychain item the key is kept in.
    ///
    /// Fixed, and the same item every earlier version of this package wrote: a key filed
    /// anywhere else is a key that is not found, and a key that is not found is replaced by a
    /// new one that cannot open any credential sealed before it. Kept on this device, readable
    /// after the first unlock, never synchronized, in the application's own access group.
    static let item = KeychainItem(
        service: "com.swiftmcpclient.credential-store",
        account: "credential-encryption-key",
        accessibility: .afterFirstUnlockThisDeviceOnly,
        synchronizable: false,
        accessGroup: nil)

    /// Where the key is kept.
    let keychain: any KeychainAccess

    /// Creates an accessor for the credential key in the system Keychain.
    ///
    /// The system Keychain is used without the data-protection keychain, which on macOS means
    /// the login keychain. That is where every earlier version stored the key, and where an
    /// unsigned command-line build can store one at all. On iOS there is only one keychain
    /// and the choice is ignored.
    public init() {
        self.init(keychain: SystemKeychain(dataProtection: false))
    }

    /// Creates an accessor over any Keychain. Package-internal: tests pass an
    /// `InMemoryKeychain` or one that refuses.
    init(keychain: any KeychainAccess) {
        self.keychain = keychain
    }

    /// The key, creating and storing one on first use.
    ///
    /// Generated here rather than required from a caller, because a caller who forgot would
    /// get a fresh key each launch — and a fresh key does not report an error, it makes every
    /// stored credential undecryptable and sends the user back to a sign-in screen with no
    /// explanation.
    ///
    /// A stored item of the wrong size is refused rather than replaced, a refused read
    /// (`KeychainError.locked`, for one) is thrown rather than read as "no key yet", and a new
    /// key is only added, never stored over another: if a second process created one first,
    /// that one is returned.
    ///
    /// - Returns: The key.
    /// - Throws: ``CredentialStoreKeyError``.
    public func loadOrCreate() throws(CredentialStoreKeyError) -> SymmetricKey {
        do {
            return SymmetricKey(data: try KeychainKey.loadOrCreate(Self.item, using: keychain))
        } catch {
            throw CredentialStoreKeyError(error)
        }
    }

    /// Removes the stored key.
    ///
    /// The credential file becomes undecryptable, which is the intended effect: this is how a
    /// caller discards every stored credential at once without reaching each one. Removing a
    /// key that is not there is not an error.
    ///
    /// - Throws: ``CredentialStoreKeyError``.
    public func delete() throws(CredentialStoreKeyError) {
        do {
            try keychain.delete(Self.item)
        } catch {
            throw CredentialStoreKeyError(error)
        }
    }
}

/// Why the Keychain refused to give up or keep the credential key.
///
/// This package's own type, so that code using ``CredentialStoreKey`` or
/// ``MCPOAuthSession/persistent(directory:setup:)`` need not import SwiftKeychain to catch
/// it. One case for each refusal SwiftKeychain reports when reading or keeping an item; its
/// listing refusal, which this package never meets, is ``locked``. It carries statuses and
/// reasons, never the key.
public enum CredentialStoreKeyError: Error, Equatable, Sendable {

    /// The device is locked, or the item can't be read until it is unlocked. Not "signed
    /// out": the key may well be there.
    case locked

    /// The process lacks the entitlement the Keychain item needs, as an unsigned
    /// command-line tool does for the data-protection keychain.
    case missingEntitlement

    /// The stored item is not a key of the right size. It is refused rather than replaced.
    case malformed(String)

    /// Any other Keychain status, carried as it came.
    case status(Int32)

    /// The person dismissed the Keychain prompt.
    case cancelled

    /// The person tried to confirm it was them, and couldn't.
    case authenticationFailed

    init(_ error: KeychainError) {
        switch error {
        case .locked: self = .locked
        case .missingEntitlement: self = .missingEntitlement
        case .malformed(let reason): self = .malformed(reason)
        case .status(let status): self = .status(status)
        case .cancelled: self = .cancelled
        case .authenticationFailed: self = .authenticationFailed
        // Only a listing throws this, and the credential store never lists. SwiftKeychain 0.x
        // reported the same refusal as `locked`, so a caller sees what it saw before.
        case .listingNeedsInteraction: self = .locked
        }
    }
}
#endif

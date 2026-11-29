import Foundation
import LocalAuthentication
import Security

// The held recovery phrase (sealed core). After the phrase is typed once, at sign-in, the vault
// keeps it here so renewing and revoking need only Face ID or Touch ID.
//
// Two locks, both bound to the biometrics enrolled now (`.biometryCurrentSet`), with no
// passcode fallback:
// - one Keychain item, this device only and only while the phone has a passcode, never synced
//   or backed up, whose data needs Face ID to read;
// - that data is the phrase encrypted to a Secure Enclave P-256 key that also needs Face ID,
//   made fresh each time a phrase is held, which never leaves the chip.
// One evaluated `LAContext` opens both, so it's one prompt. Adding or removing a face or finger
// makes both unreadable; the vault then deletes them and asks for the phrase again.
//
// What isn't secret sits in the item's attributes, which can be read without Face ID: the FID,
// its custody address and the account index the phrase was held for. The phrase itself is
// bytes in `Data`, wiped after use; it never becomes a Swift string.

enum HeldError: Error {
  /// The phone has no Face ID or Touch ID enrolled.
  case noBiometrics
  case cancelled
  /// Face ID is locked after too many tries.
  case lockedOut
  /// The held phrase can't be read any more (biometrics changed): it has been deleted.
  case invalidated
  case keychain(OSStatus)
}

/// What the attributes say a held phrase is for.
struct HeldMeta: Equatable {
  let index: UInt32
  let fid: UInt64
  let custody: Data
}

enum HeldStore {
  private static let service = "xyz.warpstack.vault"
  private static let account = "held"
  private static let keyTag = Data("xyz.warpstack.vault.held-wrap".utf8)
  private static let algorithm = SecKeyAlgorithm.eciesEncryptionCofactorVariableIVX963SHA256AESGCM
  private static let format: UInt8 = 1

  private static var itemQuery: [String: Any] {
    [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
  }

  private static var keyQuery: [String: Any] {
    [kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: keyTag, kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom]
  }

  /// Whether the phone can hold a phrase: Face ID or Touch ID enrolled and available.
  static func biometricsReady() -> Bool {
    LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
  }

  /// "Face ID" or "Touch ID", for the sheet's words.
  static func biometryName() -> String {
    let c = LAContext()
    _ = c.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    return c.biometryType == .touchID ? "Touch ID" : "Face ID"
  }

  // MARK: Metadata: format ‖ index (u32) ‖ fid (u64) ‖ custody (20), big-endian

  private static func encode(_ m: HeldMeta) -> Data {
    var d = Data([format])
    withUnsafeBytes(of: m.index.bigEndian) { d.append(contentsOf: $0) }
    withUnsafeBytes(of: m.fid.bigEndian) { d.append(contentsOf: $0) }
    d.append(m.custody)
    return d
  }

  private static func decode(_ d: Data) -> HeldMeta? {
    let b = [UInt8](d)
    guard b.count == 1 + 4 + 8 + 20, b[0] == format else { return nil }
    let index = b[1..<5].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    let fid = b[5..<13].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    return HeldMeta(index: index, fid: fid, custody: Data(b[13..<33]))
  }

  /// What a held phrase is for, without Face ID, or nil if none is held (or it's unreadable,
  /// which a new hold replaces).
  static func peek() -> HeldMeta? {
    var q = itemQuery
    q[kSecReturnAttributes as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    let context = LAContext()
    context.interactionNotAllowed = true
    q[kSecUseAuthenticationContext as String] = context
    var out: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let item = out as? [String: Any],
          let generic = item[kSecAttrGeneric as String] as? Data else { return nil }
    return decode(generic)
  }

  /// Removes the held phrase and its key. Neither needs Face ID to delete.
  static func delete() {
    SecItemDelete(itemQuery as CFDictionary)
    SecItemDelete(keyQuery as CFDictionary)
  }

  /// Holds `phrase` for `meta`, replacing any phrase held before, with a new wrapping key bound
  /// to the biometrics enrolled now. Needs no prompt: encrypting uses only the public key.
  static func save(phrase: Data, meta: HeldMeta) throws {
    guard biometricsReady() else { throw HeldError.noBiometrics }
    delete()
    do {
      guard let keyAccess = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, [.privateKeyUsage, .biometryCurrentSet], nil),
            let itemAccess = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .biometryCurrentSet, nil) else {
        throw HeldError.keychain(errSecParam)
      }
      var attributes: [String: Any] = [
        kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
        kSecAttrKeySizeInBits as String: 256,
        kSecPrivateKeyAttrs as String: [
          kSecAttrIsPermanent as String: true,
          kSecAttrApplicationTag as String: keyTag,
          kSecAttrAccessControl as String: keyAccess,
        ] as [String: Any],
      ]
      #if !targetEnvironment(simulator)
      // The Simulator has no Secure Enclave: there the same key is made in software.
      attributes[kSecAttrTokenID as String] = kSecAttrTokenIDSecureEnclave
      #endif
      var error: Unmanaged<CFError>?
      guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
        throw keychainError(error?.takeRetainedValue())
      }
      guard let pub = SecKeyCopyPublicKey(key), SecKeyIsAlgorithmSupported(pub, .encrypt, algorithm) else {
        throw HeldError.keychain(errSecUnimplemented)
      }
      guard let sealed = SecKeyCreateEncryptedData(pub, algorithm, phrase as CFData, &error) else {
        throw keychainError(error?.takeRetainedValue())
      }
      var q = itemQuery
      q[kSecValueData as String] = sealed as Data
      q[kSecAttrGeneric as String] = encode(meta)
      q[kSecAttrAccessControl as String] = itemAccess
      let status = SecItemAdd(q as CFDictionary, nil)
      guard status == errSecSuccess else { throw HeldError.keychain(status) }
    } catch {
      // Never half a held phrase: the item without its key, or the reverse.
      delete()
      throw error
    }
  }

  /// One Face ID or Touch ID check, for the operation named in `reason`. `done` gets the
  /// evaluated context, or the error, on a background queue.
  static func authenticate(reason: String, done: @escaping (Result<LAContext, HeldError>) -> Void) {
    let context = LAContext()
    // Biometrics only: no "Enter Password" button.
    context.localizedFallbackTitle = ""
    context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) { ok, error in
      if ok { return done(.success(context)) }
      switch (error as? LAError)?.code {
      case .userCancel?, .appCancel?, .systemCancel?, .userFallback?: done(.failure(.cancelled))
      case .biometryLockout?: done(.failure(.lockedOut))
      case .biometryNotEnrolled?, .biometryNotAvailable?: done(.failure(.noBiometrics))
      default: done(.failure(.cancelled))
      }
    }
  }

  /// The held phrase, read with an evaluated `context`. The caller wipes it after use. If it
  /// can't be read for any reason but a locked phone, it's deleted and `invalidated` thrown.
  static func load(context: LAContext) throws -> Data {
    var q = itemQuery
    q[kSecReturnData as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    q[kSecUseAuthenticationContext as String] = context
    var out: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &out)
    if status == errSecInteractionNotAllowed { throw HeldError.keychain(status) }
    if status == errSecUserCanceled { throw HeldError.cancelled }
    guard status == errSecSuccess, var sealed = out as? Data else { return try gone() }
    defer { sealed.resetBytes(in: 0..<sealed.count) }

    var kq = keyQuery
    kq[kSecReturnRef as String] = true
    kq[kSecUseAuthenticationContext as String] = context
    var ref: CFTypeRef?
    guard SecItemCopyMatching(kq as CFDictionary, &ref) == errSecSuccess, let r = ref, CFGetTypeID(r) == SecKeyGetTypeID() else {
      return try gone()
    }
    var error: Unmanaged<CFError>?
    guard let plain = SecKeyCreateDecryptedData(r as! SecKey, algorithm, sealed as CFData, &error) else {
      let code = error.map { OSStatus(CFErrorGetCode($0.takeRetainedValue())) } ?? errSecInternalError
      if code == errSecUserCanceled { throw HeldError.cancelled }
      if code == errSecInteractionNotAllowed { throw HeldError.keychain(code) }
      return try gone()
    }
    return plain as Data
  }

  private static func gone() throws -> Data {
    delete()
    throw HeldError.invalidated
  }

  private static func keychainError(_ e: CFError?) -> HeldError {
    .keychain(e.map { OSStatus(CFErrorGetCode($0)) } ?? errSecInternalError)
  }
}

// Lumen encryption module (LM-90) - device key vault, native part.
// Licence: to be chosen when this folder is open-sourced (LM-108). Until then
// all rights reserved by the Lumen authors.
//
// Design spec 4.1 to 4.3 (docs/superpowers/specs/2026-11-16-zero-access-journal-design.md):
//  - one P-256 key per phone, created inside the Secure Enclave, never
//    exportable, access control `.privateKeyUsage` ONLY (no Face ID, no
//    passcode prompt per use), accessible class
//    `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (LM-88);
//  - the account secrets (master key + phrase entropy) are sealed to that key
//    by ECIES and stored as a generic-password Keychain item of the same
//    class, not synchronizable (LM-89);
//  - the key's application tag is versioned, so a stricter key left behind by
//    an older build is never reused silently.
//
// In a Simulator build only, where there is no Secure Enclave, the P-256 key is
// an ordinary Keychain key, so that a conversation can be tried there. It
// protects nothing beyond the Mac it runs on. None of it is compiled into an
// iPhone build, which still refuses a phone without a Secure Enclave.
//
// This file uses only Apple's APIs. It never logs, and no error it throws
// carries data: only a code and, where there is one, an OSStatus number.

import CryptoKit
import Foundation
import Security

enum VaultError: Error {
  /// Before the first unlock since restart (errSecInteractionNotAllowed, -25308).
  case locked
  case noSecureEnclave
  /// A blob exists but this phone's wrapping key does not.
  case keyLost
  case status(OSStatus)
  case failure
}

enum DeviceKeyVaultCore {
  /// Versioned application tag. On any change of policy, bump the version and
  /// re-wrap under a new key (spec 4.3, design consequence 2).
  #if targetEnvironment(simulator)
    static let keyTag = Data("lumen.key.simulator.test".utf8)
  #else
    static let keyTag = Data("lumen.key.device.v1".utf8)
  #endif
  static let service = "lumen.key.device.v1"
  static let algorithm: SecKeyAlgorithm =
    .eciesEncryptionCofactorVariableIVX963SHA256AESGCM

  /// True in the Simulator too: the test key stands in for the enclave there.
  static var isSecureEnclaveAvailable: Bool {
    #if targetEnvironment(simulator)
      return true
    #else
      return SecureEnclave.isAvailable
    #endif
  }

  // MARK: error mapping

  private static func map(_ status: OSStatus) -> VaultError {
    if status == errSecInteractionNotAllowed { return .locked }  // -25308
    return .status(status)
  }

  private static func map(_ error: Unmanaged<CFError>?) -> VaultError {
    guard let error = error?.takeRetainedValue() else { return .failure }
    let code = CFErrorGetCode(error)
    if code == Int(errSecInteractionNotAllowed) { return .locked }
    return .status(OSStatus(code))
  }

  // MARK: the Secure Enclave key

  private static var keyQuery: [String: Any] {
    var query: [String: Any] = [
      kSecClass as String: kSecClassKey,
      kSecAttrApplicationTag as String: keyTag,
      kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
    ]
    #if !targetEnvironment(simulator)
      query[kSecAttrTokenID as String] = kSecAttrTokenIDSecureEnclave
    #endif
    return query
  }

  static func loadPrivateKey() throws -> SecKey? {
    var query = keyQuery
    query[kSecReturnRef as String] = true
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let item = item else { throw map(status) }
    return (item as! SecKey)
  }

  static func createPrivateKey() throws -> SecKey {
    guard isSecureEnclaveAvailable else { throw VaultError.noSecureEnclave }
    var error: Unmanaged<CFError>?
    #if targetEnvironment(simulator)
      let attributes: [String: Any] = [
        kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
        kSecAttrKeySizeInBits as String: 256,
        kSecPrivateKeyAttrs as String: [
          kSecAttrIsPermanent as String: true,
          kSecAttrApplicationTag as String: keyTag,
          kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ] as [String: Any],
      ]
    #else
      guard
        let access = SecAccessControlCreateWithFlags(
          kCFAllocatorDefault,
          kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
          .privateKeyUsage,  // and nothing else: background work needs no prompt
          &error)
      else { throw map(error) }
      let attributes: [String: Any] = [
        kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
        kSecAttrKeySizeInBits as String: 256,
        kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
        kSecPrivateKeyAttrs as String: [
          kSecAttrIsPermanent as String: true,
          kSecAttrApplicationTag as String: keyTag,
          kSecAttrAccessControl as String: access,
        ] as [String: Any],
      ]
    #endif
    guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
      throw map(error)
    }
    return key
  }

  static func loadOrCreatePrivateKey() throws -> SecKey {
    if let key = try loadPrivateKey() { return key }
    return try createPrivateKey()
  }

  static func deleteDeviceKey() throws {
    let status = SecItemDelete(keyQuery as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw map(status)
    }
  }

  // MARK: the Keychain blob

  private static func blobQuery(_ account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecAttrSynchronizable as String: false,
    ]
  }

  static func save(account: String, secrets: Data) throws {
    let privateKey = try loadOrCreatePrivateKey()
    guard let publicKey = SecKeyCopyPublicKey(privateKey) else { throw VaultError.failure }
    var error: Unmanaged<CFError>?
    guard
      let sealed = SecKeyCreateEncryptedData(
        publicKey, algorithm, secrets as CFData, &error) as Data?
    else { throw map(error) }

    let update: [String: Any] = [kSecValueData as String: sealed]
    var status = SecItemUpdate(blobQuery(account) as CFDictionary, update as CFDictionary)
    if status == errSecItemNotFound {
      var add = blobQuery(account)
      add[kSecValueData as String] = sealed
      add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      status = SecItemAdd(add as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw map(status) }
  }

  /// nil when this phone holds no blob for the account.
  static func load(account: String) throws -> Data? {
    var query = blobQuery(account)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let sealed = item as? Data else { throw map(status) }

    guard let privateKey = try loadPrivateKey() else { throw VaultError.keyLost }
    var error: Unmanaged<CFError>?
    guard
      let clear = SecKeyCreateDecryptedData(
        privateKey, algorithm, sealed as CFData, &error) as Data?
    else {
      let mapped = map(error)
      if case .locked = mapped { throw mapped }
      throw VaultError.keyLost  // the key is there but cannot open this blob
    }
    return clear
  }

  static func delete(account: String) throws {
    let status = SecItemDelete(blobQuery(account) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw map(status)
    }
  }
}

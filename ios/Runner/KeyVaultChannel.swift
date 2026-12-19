// Lumen encryption module (LM-90) - Flutter channel for the device key vault.
// Licence: to be chosen when this folder is open-sourced (LM-108).
//
// Channel `lumen/key_vault` (Dart: lib/crypto/src/device_key_vault.dart):
//   isAvailable · save {userId, secrets} · load {userId} · delete {userId} ·
//   deleteDeviceKey
// Errors carry a code ("locked", "no_secure_enclave", "key_lost", "failure")
// and at most an OSStatus number in `details`. Never a message with data.
//
// DEBUG builds also answer `armLockedProbe` / `readProbeResults`, the helper
// for the real-iPhone checks in docs/superpowers/plans/2026-12-lm-90-results.md.

import Flutter
import Foundation
import UIKit

enum KeyVaultChannel {
  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "lumen/key_vault", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      do {
        let args = call.arguments as? [String: Any]
        switch call.method {
        case "isAvailable":
          result(DeviceKeyVaultCore.isSecureEnclaveAvailable)
        case "save":
          guard let user = args?["userId"] as? String,
            let secrets = args?["secrets"] as? FlutterStandardTypedData
          else { return result(fail(.failure)) }
          try DeviceKeyVaultCore.save(account: user, secrets: secrets.data)
          result(nil)
        case "load":
          guard let user = args?["userId"] as? String else { return result(fail(.failure)) }
          if let data = try DeviceKeyVaultCore.load(account: user) {
            result(FlutterStandardTypedData(bytes: data))
          } else {
            result(nil)
          }
        case "delete":
          guard let user = args?["userId"] as? String else { return result(fail(.failure)) }
          try DeviceKeyVaultCore.delete(account: user)
          result(nil)
        case "deleteDeviceKey":
          try DeviceKeyVaultCore.deleteDeviceKey()
          result(nil)
        #if DEBUG
        case "armLockedProbe":
          guard let user = args?["userId"] as? String else { return result(fail(.failure)) }
          let delay = (args?["delaySeconds"] as? Double) ?? 20
          KeyVaultProbe.arm(account: user, delaySeconds: delay)
          result(nil)
        case "readProbeResults":
          result(KeyVaultProbe.results())
        case "clearProbeResults":
          KeyVaultProbe.clear()
          result(nil)
        #endif
        default:
          result(FlutterMethodNotImplemented)
        }
      } catch let error as VaultError {
        result(fail(error))
      } catch {
        result(fail(.failure))
      }
    }
  }

  private static func fail(_ error: VaultError) -> FlutterError {
    switch error {
    case .locked:
      return FlutterError(code: "locked", message: nil, details: -25308)
    case .noSecureEnclave:
      return FlutterError(code: "no_secure_enclave", message: nil, details: nil)
    case .keyLost:
      return FlutterError(code: "key_lost", message: nil, details: nil)
    case .status(let s):
      return FlutterError(code: "failure", message: nil, details: Int(s))
    case .failure:
      return FlutterError(code: "failure", message: nil, details: nil)
    }
  }
}

#if DEBUG
/// Checks (a) of the LM-90 device test: with the phone locked, can the app
/// unwrap? `arm` asks iOS for background time, waits, then tries one `load`
/// and records only the outcome name and a timestamp (no data) in
/// UserDefaults. Lock the phone within the delay.
enum KeyVaultProbe {
  private static let key = "lumen.keyvault.probe.results"

  static func arm(account: String, delaySeconds: Double) {
    var task = UIBackgroundTaskIdentifier.invalid
    task = UIApplication.shared.beginBackgroundTask(withName: "lumen.keyvault.probe") {
      record("expired-before-run")
      UIApplication.shared.endBackgroundTask(task)
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + delaySeconds) {
      let state = DispatchQueue.main.sync { UIApplication.shared.applicationState }
      let outcome: String
      do {
        outcome = try DeviceKeyVaultCore.load(account: account) == nil ? "no-blob" : "unwrapped"
      } catch VaultError.locked {
        outcome = "locked(-25308)"
      } catch VaultError.keyLost {
        outcome = "key-lost"
      } catch VaultError.status(let s) {
        outcome = "status(\(s))"
      } catch {
        outcome = "failure"
      }
      let appState = state == .active ? "active" : (state == .background ? "background" : "inactive")
      record("\(outcome) app=\(appState)")
      UIApplication.shared.endBackgroundTask(task)
    }
  }

  static func record(_ line: String) {
    var all = UserDefaults.standard.stringArray(forKey: key) ?? []
    all.append("\(ISO8601DateFormatter().string(from: Date())) \(line)")
    UserDefaults.standard.set(all, forKey: key)
  }

  static func results() -> [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }
  static func clear() { UserDefaults.standard.removeObject(forKey: key) }
}
#endif

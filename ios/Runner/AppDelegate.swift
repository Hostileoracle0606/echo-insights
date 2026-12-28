import AVFoundation
import Flutter
import StoreKit
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    // The app's own voice engine (mic + Lumen's voice on one AVAudioEngine).
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "VoiceEnginePlugin") {
      VoiceEnginePlugin.register(with: registrar)
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "PrivacyCover") {
      PrivacyCover.shared.register(messenger: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "FileProtection") {
      FileProtection.register(messenger: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "InstallState") {
      InstallState.register(messenger: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "ClipPlayer") {
      ClipPlayer.shared.register(messenger: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "Storefront") {
      StoreCountry.register(messenger: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "KeyVault") {
      KeyVaultChannel.register(messenger: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "ScreenCaptureGuard") {
      ScreenCaptureGuard.shared.register(messenger: registrar.messenger())
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "NameRecognizer") {
      NameRecognizer.register(messenger: registrar.messenger())
    }
  }
}

/// Whether this is the first launch since the app was installed (Dart side:
/// lib/security/fresh_install.dart). The flag lives in UserDefaults, which iOS
/// deletes with the app, unlike the Keychain.
///
/// Channel `lumen/install`: isFirstLaunch · markLaunched
enum InstallState {
  private static let key = "lumen.install.launched"

  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "lumen/install", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "isFirstLaunch":
        result(!UserDefaults.standard.bool(forKey: key))
      case "markLaunched":
        UserDefaults.standard.set(true, forKey: key)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

/// The App Store country this phone buys from, as "USA" (Dart side:
/// lib/first_run/billing.dart). Only the US storefront lets an app link out to
/// pay.
///
/// Channel `lumen/store`: storefront -> String?
enum StoreCountry {
  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "lumen/store", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      guard call.method == "storefront" else { return result(FlutterMethodNotImplemented) }
      Task { @MainActor in result(await Storefront.current?.countryCode) }
    }
  }
}

/// Plays one bundled clip for the first-run introduction (Dart side:
/// lib/audio/clip_player.dart).
///
/// A short clip uses the `.ambient` category: it respects the silent switch,
/// never opens the microphone and leaves other apps' audio alone. The
/// narration uses `.playback`, as a video does. The session's own settings
/// go back when the clip ends, fails or is stopped. A session already set to
/// `.playAndRecord` belongs to the voice engine and is not touched.
///
/// Everything runs on the main thread, as the voice engine's session work
/// does, so the two never interleave.
///
/// Channel `lumen/clip`: play {asset, at, narration} -> Bool · position -> Double? ·
/// stop
final class ClipPlayer: NSObject, AVAudioPlayerDelegate {
  static let shared = ClipPlayer()

  private struct SessionSettings {
    let category: AVAudioSession.Category
    let mode: AVAudioSession.Mode
    let policy: AVAudioSession.RouteSharingPolicy
    let options: AVAudioSession.CategoryOptions
  }

  private var player: AVAudioPlayer?
  private var before: SessionSettings?

  func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "lumen/clip", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "play":
        let args = call.arguments as? [String: Any]
        guard let self, let asset = args?["asset"] as? String else { return result(false) }
        result(
          self.play(
            asset, at: args?["at"] as? Double ?? 0,
            narration: args?["narration"] as? Bool ?? false))
      case "position":
        guard let player = self?.player, player.isPlaying,
          AVAudioSession.sharedInstance().outputVolume > 0
        else { return result(nil) }
        result(player.currentTime)
      case "stop":
        self?.stop()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    NotificationCenter.default.addObserver(
      self, selector: #selector(stop), name: UIScene.willDeactivateNotification, object: nil)
  }

  private func play(_ asset: String, at: TimeInterval, narration: Bool) -> Bool {
    stop()
    let key = FlutterDartProject.lookupKey(forAsset: asset)
    guard let url = Bundle.main.url(forResource: key, withExtension: nil),
      let player = try? AVAudioPlayer(contentsOf: url)
    else { return false }

    let session = AVAudioSession.sharedInstance()
    if session.category != .playAndRecord {
      before = SessionSettings(
        category: session.category, mode: session.mode,
        policy: session.routeSharingPolicy, options: session.categoryOptions)
      do {
        try session.setCategory(
          narration ? .playback : .ambient, mode: narration ? .spokenAudio : .default)
      } catch {
        before = nil
        return false
      }
    }
    self.player = player
    player.delegate = self
    if at > 0 { player.currentTime = at }
    guard player.play() else {
      stop()
      return false
    }
    return true
  }

  @objc private func stop() {
    player?.delegate = nil
    player?.stop()
    player = nil
    restoreSession()
  }

  private func restoreSession() {
    guard let before else { return }
    self.before = nil
    let session = AVAudioSession.sharedInstance()
    // Someone else (the voice engine) has set the session since: it is theirs.
    guard session.category == .ambient || session.category == .playback else { return }
    // Playing made the session active. Let go first: the usual category
    // silences other apps' audio if it is set while active.
    try? session.setActive(false)
    try? session.setCategory(
      before.category, mode: before.mode, policy: before.policy, options: before.options)
  }

  func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
    if player === self.player { stop() }
  }

  func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
    if player === self.player { stop() }
  }
}

/// Data-protection class of the files the app writes (Dart side:
/// lib/security/file_protection.dart). The `default-data-protection`
/// entitlement covers files created by default; this sets a class on a file
/// explicitly and reads one back for verification.
///
/// Channel `lumen/file_protection`: set {path, level} · get {path} ·
/// excludeFromBackup {path}
enum FileProtection {
  static func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "lumen/file_protection", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      guard let args = call.arguments as? [String: Any], let path = args["path"] as? String else {
        result(FlutterError(code: "file_protection", message: "bad args", details: nil))
        return
      }
      do {
        switch call.method {
        case "set":
          let level: FileProtectionType =
            (args["level"] as? String) == "completeUnlessOpen" ? .completeUnlessOpen : .complete
          try FileManager.default.setAttributes([.protectionKey: level], ofItemAtPath: path)
          result(nil)
        case "excludeFromBackup":
          var url = URL(fileURLWithPath: path)
          var values = URLResourceValues()
          values.isExcludedFromBackup = true
          try url.setResourceValues(values)
          result(nil)
        case "get":
          let attributes = try FileManager.default.attributesOfItem(atPath: path)
          result((attributes[.protectionKey] as? FileProtectionType)?.rawValue)
        default:
          result(FlutterMethodNotImplemented)
        }
      } catch {
        result(FlutterError(code: "file_protection", message: "\(error)", details: nil))
      }
    }
  }
}

/// Covers the window the moment the app stops being active, so the
/// app-switcher snapshot (taken after this) never shows journal text. Always
/// on, whether or not the app lock is.
///
/// On return the cover stays up when the app lock is on, until Dart says the
/// lock screen (or the content) has been built and presented, so the stale
/// frame the engine last drew can never show. Dart reports the lock's state
/// with `setLockEnabled`; until it has, the lock is assumed on (fails closed).
///
/// Channel `lumen/privacy` (Dart: lib/security/privacy_cover.dart):
///   setLockEnabled(bool) · releaseCover
///
/// If Dart never answers, after `holdLimit` the blur turns opaque and stays:
/// the app is wedged either way, and a blank screen leaks nothing, where
/// dropping the cover could reveal the stale journal frame. A late
/// `releaseCover` still lifts it, so a slow Dart recovers.
final class PrivacyCover {
  static let shared = PrivacyCover()
  private static let holdLimit: TimeInterval = 1.5

  private var lockActive = true
  private var active = true
  private var cover: UIVisualEffectView?
  /// The app is active again and the cover waits for Dart.
  private var held = false
  /// Dart released while the app was still inactive (a Face ID sheet closing
  /// can answer before the scene is active again).
  private var releasePending = false
  private var timer: Timer?

  func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "lumen/privacy", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "setLockEnabled":
        self?.lockActive = (call.arguments as? Bool) ?? true
        // The lock is off: nothing to wait for.
        if self?.lockActive == false { self?.release() }
        result(nil)
      case "releaseCover":
        self?.release()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  func appWillResignActive(in scene: UIWindowScene) {
    active = false
    releasePending = false
    guard cover == nil,
      let window = scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first
    else { return }
    let view = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterial))
    view.frame = window.bounds
    view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.accessibilityIdentifier = "privacyCover"
    window.addSubview(view)
    cover = view
  }

  func appDidBecomeActive() {
    active = true
    guard cover != nil else { return }
    if !lockActive || releasePending {
      remove()
      return
    }
    held = true
    timer?.invalidate()
    timer = Timer.scheduledTimer(withTimeInterval: Self.holdLimit, repeats: false) { [weak self] _ in
      self?.makeOpaque()
    }
  }

  private func release() {
    guard cover != nil else { return }
    if active { remove() } else { releasePending = true }
  }

  private func makeOpaque() {
    guard let cover else { return }
    cover.effect = nil
    cover.backgroundColor = UIColor(red: 0.973, green: 0.965, blue: 0.949, alpha: 1)
  }

  private func remove() {
    timer?.invalidate()
    timer = nil
    cover?.removeFromSuperview()
    cover = nil
    held = false
    releasePending = false
  }
}

/// Keeps the recovery-phrase screens out of screenshots and recordings (LM-91;
/// Dart side: lib/crypto_ui/secure_screen.dart). UNVERIFIED on a real device.
///
/// Two layers, both only while Dart has `setSecure(true)`:
///  1. The root view controller's view layer is re-parented under a secure
///     text field's layer (a window's own layer has no superlayer to use). iOS leaves secure-text-field content out of screenshots and
///     screen recordings (it shows black). This is a known technique, not a
///     documented API, and may change between iOS versions.
///  2. While `UIScreen.isCaptured` (recording, mirroring, AirPlay), an opaque
///     cover goes over the window. This does not stop a screenshot.
///
/// Channel `lumen/secure_screen`: setSecure(bool)
final class ScreenCaptureGuard {
  static let shared = ScreenCaptureGuard()

  private var on = false
  private var field: UITextField?
  private weak var guardedView: UIView?
  private weak var originalSuperlayer: CALayer?
  private var captureCover: UIView?
  private var observer: NSObjectProtocol?

  func register(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "lumen/secure_screen", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "setSecure":
        self?.setSecure((call.arguments as? Bool) ?? false)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func keyWindow() -> UIWindow? {
    UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
      .first { $0.isKeyWindow }
  }

  private func setSecure(_ enable: Bool) {
    guard enable != on else { return }
    on = enable
    if enable {
      guard let window = keyWindow() else { on = false; return }
      attachSecureField(to: window)
      observer = NotificationCenter.default.addObserver(
        forName: UIScreen.capturedDidChangeNotification, object: nil, queue: .main
      ) { [weak self] _ in self?.updateCaptureCover() }
      updateCaptureCover()
    } else {
      if let observer { NotificationCenter.default.removeObserver(observer) }
      observer = nil
      captureCover?.removeFromSuperview()
      captureCover = nil
      detachSecureField()
    }
  }

  private func attachSecureField(to window: UIWindow) {
    let field = UITextField()
    field.isSecureTextEntry = true
    field.isUserInteractionEnabled = false
    // As large as the window: the app is drawn from the field's top left corner,
    // so a field anywhere else moves the whole app with it.
    field.frame = window.bounds
    field.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    window.addSubview(field)
    field.layoutIfNeeded()
    guard let view = window.rootViewController?.view,
      let superlayer = view.layer.superlayer,
      let secureLayer = field.layer.sublayers?.first
    else {
      // Cannot re-parent: leave the app untouched (recording cover still works).
      field.removeFromSuperview()
      return
    }
    superlayer.addSublayer(field.layer)
    secureLayer.addSublayer(view.layer)
    self.field = field
    guardedView = view
    originalSuperlayer = superlayer
  }

  private func detachSecureField() {
    if let view = guardedView, let superlayer = originalSuperlayer {
      superlayer.addSublayer(view.layer)
    }
    field?.layer.removeFromSuperlayer()
    field?.removeFromSuperview()
    field = nil
    guardedView = nil
    originalSuperlayer = nil
  }

  private func updateCaptureCover() {
    guard on, let window = keyWindow() else { return }
    if UIScreen.main.isCaptured {
      guard captureCover == nil else { return }
      let cover = UIView(frame: window.bounds)
      cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      cover.backgroundColor = UIColor(red: 0.973, green: 0.965, blue: 0.949, alpha: 1)
      cover.accessibilityIdentifier = "captureCover"
      window.addSubview(cover)
      captureCover = cover
    } else {
      captureCover?.removeFromSuperview()
      captureCover = nil
    }
  }
}

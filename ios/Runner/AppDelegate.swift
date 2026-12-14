import Flutter
import UIKit
import AVFoundation

@main
@objc class AppDelegate: FlutterAppDelegate {
  var eventAPI: Event?
  private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
  private var keepAlivePlayer: AVAudioPlayer?
  private var keepAliveAudioSessionActive = false
  private var keepAliveChannel: FlutterMethodChannel?
  private var keepAliveBackgroundRequested = false
  private let keepAliveKey = "experimental_background_audio_keepalive"
  private var appStoreUpdateBridge: AppStoreUpdateBridge?
  // Created eagerly so a background-session relaunch can reattach to it.
  private let uploadBridge = UploadBridge()
  private let downloadStorageBridge = DownloadStorageBridge()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    
    // Setup Pigeon APIs
    guard let controller = window?.rootViewController as? FlutterViewController else {
      print("[AppDelegate] Failed to get FlutterViewController")
      return super.application(application, didFinishLaunchingWithOptions: launchOptions)
    }
    
    let messenger = controller.binaryMessenger
    let channel = FlutterMethodChannel(name: "openlist/background_keepalive", binaryMessenger: messenger)
    keepAliveChannel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { result(FlutterError(code: "unavailable", message: nil, details: nil)); return }
      switch call.method {
      case "getEnabled":
        result(UserDefaults.standard.bool(forKey: self.keepAliveKey))
      case "setEnabled":
        guard let enabled = call.arguments as? Bool else {
          result(FlutterError(code: "invalid_argument", message: "Expected Bool", details: nil)); return
        }
        UserDefaults.standard.set(enabled, forKey: self.keepAliveKey)
        self.refreshBackgroundKeepAlive()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    NotificationCenter.default.addObserver(self, selector: #selector(keepAliveInterrupted(_:)),
      name: AVAudioSession.interruptionNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(keepAliveMediaReset(_:)),
      name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
    
    // Register Pigeon API implementations
    AppConfigSetup.setUp(binaryMessenger: messenger, api: AppConfigBridge())
    let openListBridge = OpenListBridge()
    AndroidSetup.setUp(binaryMessenger: messenger, api: openListBridge)
    ServerApiSetup.setUp(binaryMessenger: messenger, api: openListBridge)
    NativeCommonSetup.setUp(binaryMessenger: messenger, api: CommonBridge(viewController: controller))
    uploadBridge.eventAPI = UploadEventApi(binaryMessenger: messenger)
    UploadApiSetup.setUp(binaryMessenger: messenger, api: uploadBridge)
    DownloadStorageSetup.setUp(binaryMessenger: messenger, api: downloadStorageBridge)

    let appStoreChannel = FlutterMethodChannel(
      name: "openlist/app_store_update",
      binaryMessenger: messenger
    )
    let appStoreBridge = AppStoreUpdateBridge(viewController: controller)
    appStoreUpdateBridge = appStoreBridge
    appStoreChannel.setMethodCallHandler { call, result in
      switch call.method {
      case "checkAndShowUpdate":
        appStoreBridge.checkAndShowUpdate(result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    
    // Setup Event API for Flutter callbacks
    eventAPI = Event(binaryMessenger: messenger)
    
    // Initialize OpenList core (if XCFramework is available)
    #if canImport(Openlistlib)
    let eventHandler = OpenListEventHandler()
    let logCallback = OpenListLogCallback()
    eventHandler.eventAPI = eventAPI
    logCallback.eventAPI = eventAPI
    
    do {
      try OpenListManager.shared.initialize(event: eventHandler, logger: logCallback)
      print("[AppDelegate] OpenList core initialized")
    } catch {
      print("[AppDelegate] OpenList core initialization failed: \(error)")
      // Continue without core - will work in Flutter-only mode
    }
    #else
    print("[AppDelegate] OpenList core not available - running in Flutter-only mode")
    #endif
    
    print("[AppDelegate] Pigeon APIs registered successfully")
    
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }
  
  // MARK: - Application Lifecycle
  
  override func applicationWillTerminate(_ application: UIApplication) {
    keepAliveBackgroundRequested = false
    stopBackgroundKeepAlive()
    // Cleanup OpenList core
    OpenListManager.shared.stopServerSync()
    
    // End background task if still active
    endBackgroundTask()
    
    super.applicationWillTerminate(application)
  }
  
  override func applicationWillResignActive(_ application: UIApplication) {
    // Start audio before suspension, not after the background task expires.
    keepAliveBackgroundRequested = true
    refreshBackgroundKeepAlive()
    super.applicationWillResignActive(application)
  }

  override func applicationDidEnterBackground(_ application: UIApplication) {
    keepAliveBackgroundRequested = true
    refreshBackgroundKeepAlive()
    endBackgroundTask()
    backgroundTask = application.beginBackgroundTask { [weak self] in
      self?.endBackgroundTask()
    }
    super.applicationDidEnterBackground(application)
  }

  override func applicationWillEnterForeground(_ application: UIApplication) {
    keepAliveBackgroundRequested = false
    stopBackgroundKeepAlive()
    endBackgroundTask()
    super.applicationWillEnterForeground(application)
  }

  override func applicationDidBecomeActive(_ application: UIApplication) {
    keepAliveBackgroundRequested = false
    stopBackgroundKeepAlive()
    super.applicationDidBecomeActive(application)
  }

  // Personal sideload experiment; not a guarantee of indefinite execution.
  // Run only when explicitly enabled, a local server is running and the app is leaving the foreground.
  func refreshBackgroundKeepAlive() {
    if !Thread.isMainThread {
      DispatchQueue.main.async { [weak self] in self?.refreshBackgroundKeepAlive() }
      return
    }
    guard keepAliveBackgroundRequested,
          UserDefaults.standard.bool(forKey: keepAliveKey),
          OpenListManager.shared.isRunning() else {
      stopBackgroundKeepAlive()
      return
    }
    guard keepAlivePlayer?.isPlaying != true else { return }
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
      try session.setActive(true)
      keepAliveAudioSessionActive = true
      let player = try AVAudioPlayer(data: Self.keepAliveWAV())
      player.numberOfLoops = -1
      player.prepareToPlay()
      guard player.play() else {
        stopBackgroundKeepAlive()
        print("[KeepAlive] Audio start failed")
        return
      }
      keepAlivePlayer = player
      print("[KeepAlive] Experimental background audio started")
    } catch {
      stopBackgroundKeepAlive()
      print("[KeepAlive] Audio setup failed: \(error)")
    }
  }

  private func stopBackgroundKeepAlive() {
    keepAlivePlayer?.stop()
    keepAlivePlayer = nil
    if keepAliveAudioSessionActive {
      keepAliveAudioSessionActive = false
      do { try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation]) }
      catch { print("[KeepAlive] Audio deactivation failed: \(error)") }
    }
  }

  @objc private func keepAliveInterrupted(_ notification: Notification) {
    guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
          let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if type == .began {
        self.keepAlivePlayer?.stop()
        self.keepAlivePlayer = nil
        self.keepAliveAudioSessionActive = false
      } else if let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt,
                AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
        self.refreshBackgroundKeepAlive()
      }
    }
  }

  @objc private func keepAliveMediaReset(_ notification: Notification) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.keepAlivePlayer = nil
      self.keepAliveAudioSessionActive = false
      self.refreshBackgroundKeepAlive()
    }
  }

  // One second of silent, mono 16-bit PCM. No network or bundled asset required.
  private static func keepAliveWAV() -> Data {
    let sampleRate: UInt32 = 16000
    let byteCount = sampleRate * 2
    var data = Data()
    func ascii(_ value: String) { data.append(contentsOf: value.utf8) }
    func u16(_ value: UInt16) {
      data.append(UInt8(truncatingIfNeeded: value))
      data.append(UInt8(truncatingIfNeeded: value >> 8))
    }
    func u32(_ value: UInt32) {
      for shift in [0, 8, 16, 24] { data.append(UInt8(truncatingIfNeeded: value >> shift)) }
    }
    ascii("RIFF"); u32(36 + byteCount); ascii("WAVE")
    ascii("fmt "); u32(16); u16(1); u16(1); u32(sampleRate)
    u32(sampleRate * 2); u16(2); u16(16)
    ascii("data"); u32(byteCount)
    data.append(Data(count: Int(byteCount)))
    return data
  }

  override func application(
    _ application: UIApplication,
    handleEventsForBackgroundURLSession identifier: String,
    completionHandler: @escaping () -> Void
  ) {
    guard identifier == UploadBridge.sessionIdentifier else {
      super.application(
        application, handleEventsForBackgroundURLSession: identifier,
        completionHandler: completionHandler)
      return
    }
    uploadBridge.backgroundCompletionHandler = completionHandler
    // Touching the session reconnects it so pending events are delivered.
    _ = uploadBridge.session
  }

  // MARK: - Background Task Management
  
  private func endBackgroundTask() {
    if backgroundTask != .invalid {
      UIApplication.shared.endBackgroundTask(backgroundTask)
      backgroundTask = .invalid
    }
  }
}

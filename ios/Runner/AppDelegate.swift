import Flutter
import UIKit
import AVFoundation

@main
@objc class AppDelegate: FlutterAppDelegate {
  var eventAPI: Event?
  private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
  private var backgroundAudio: AVAudioPlayer?
  private var backgroundAudioSessionActive = false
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
    stopBackgroundAudio()
    // Cleanup OpenList core
    OpenListManager.shared.stopServerSync()
    
    // End background task if still active
    endBackgroundTask()
    
    super.applicationWillTerminate(application)
  }
  
  override func applicationDidEnterBackground(_ application: UIApplication) {
    // Preserve the original finite background task as a fallback.
    endBackgroundTask()
    backgroundTask = application.beginBackgroundTask { [weak self] in
      self?.endBackgroundTask()
    }
    // No audio setup at launch or in the foreground.
    if OpenListManager.shared.isRunning() {
      startBackgroundAudio()
    }
  }
  
  override func applicationWillEnterForeground(_ application: UIApplication) {
    stopBackgroundAudio()
    // End background task when returning to foreground
    endBackgroundTask()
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

  // MARK: - Experimental background playback (personal build)
  // All calls are on the application lifecycle main thread.
  private func startBackgroundAudio() {
    guard backgroundAudio?.isPlaying != true else { return }
    do {
      let player = try AVAudioPlayer(data: Self.silentWAV())
      player.numberOfLoops = -1
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
      try session.setActive(true)
      backgroundAudioSessionActive = true
      backgroundAudio = player
      guard player.prepareToPlay(), player.play() else {
        stopBackgroundAudio()
        print("[KeepAlive] Audio playback failed")
        return
      }
      print("[KeepAlive] Background audio running")
    } catch {
      stopBackgroundAudio()
      print("[KeepAlive] Could not start background audio: \(error)")
    }
  }

  private func stopBackgroundAudio() {
    guard backgroundAudio != nil || backgroundAudioSessionActive else { return }
    backgroundAudio?.stop()
    backgroundAudio = nil
    if backgroundAudioSessionActive {
      backgroundAudioSessionActive = false
      do {
        try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
      } catch {
        print("[KeepAlive] Audio deactivation failed: \(error)")
      }
    }
  }

  private static func silentWAV() -> Data {
    let rate: UInt32 = 16000
    let bytes = rate * 2
    var wav = Data()
    func ascii(_ string: String) { wav.append(contentsOf: string.utf8) }
    func put16(_ value: UInt16) {
      wav.append(UInt8(truncatingIfNeeded: value))
      wav.append(UInt8(truncatingIfNeeded: value >> 8))
    }
    func put32(_ value: UInt32) {
      for shift in [0, 8, 16, 24] {
        wav.append(UInt8(truncatingIfNeeded: value >> shift))
      }
    }
    ascii("RIFF"); put32(36 + bytes); ascii("WAVE")
    ascii("fmt "); put32(16); put16(1); put16(1); put32(rate)
    put32(rate * 2); put16(2); put16(16)
    ascii("data"); put32(bytes)
    wav.append(Data(count: Int(bytes)))
    return wav
  }

  // MARK: - Background Task Management
  
  private func endBackgroundTask() {
    if backgroundTask != .invalid {
      UIApplication.shared.endBackgroundTask(backgroundTask)
      backgroundTask = .invalid
    }
  }
}

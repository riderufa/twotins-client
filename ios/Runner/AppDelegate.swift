import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var pushChannel: FlutterMethodChannel?
  private var token: String?
  private var lastDeliveredToken: String?
  private var tokenRequests: [UUID: FlutterResult] = [:]
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    let launched = super.application(application, didFinishLaunchingWithOptions: launchOptions)
    UNUserNotificationCenter.current().delegate = self
    return launched
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    // Plugins are registered after launch with the implicit engine. Keep direct
    // APNs callbacks on this delegate even if a plugin changed the delegate.
    UNUserNotificationCenter.current().delegate = self
    let push = FlutterMethodChannel(
      name: "app.twotins.messenger/push",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    pushChannel = push
    push.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { result(nil); return }
      switch call.method {
      case "getToken":
        if let token = self.token {
          self.lastDeliveredToken = token
          result(["platform": "apns", "token": token])
        } else {
          let requestID = UUID()
          self.tokenRequests[requestID] = result
          DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            self?.tokenRequests.removeValue(forKey: requestID)?(nil)
          }
          UIApplication.shared.registerForRemoteNotifications()
        }
      case "requestPermission":
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { allowed, _ in
          DispatchQueue.main.async { result(allowed) }
        }
      case "areNotificationsEnabled":
        UNUserNotificationCenter.current().getNotificationSettings { settings in
          let enabled: Bool
          switch settings.authorizationStatus {
          case .authorized, .provisional, .ephemeral: enabled = true
          default: enabled = false
          }
          DispatchQueue.main.async { result(enabled) }
        }
      case "clearNotifications":
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        if #available(iOS 16.0, *) {
          UNUserNotificationCenter.current().setBadgeCount(0) { _ in
            DispatchQueue.main.async { result(nil) }
          }
        } else {
          DispatchQueue.main.async {
            UIApplication.shared.applicationIconBadgeNumber = 0
            result(nil)
          }
        }
      default: result(FlutterMethodNotImplemented)
      }
    }
    let channel = FlutterMethodChannel(
      name: "app.messenger/storage",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    channel.setMethodCallHandler { call, result in
      if call.method == "excludeFromBackup",
         let args = call.arguments as? [String: Any],
         let path = args["path"] as? String {
        var url = URL(fileURLWithPath: path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
          try url.setResourceValues(values)
          result(nil)
        } catch {
          result(FlutterError(code: "backup_exclude_failed", message: error.localizedDescription, details: nil))
        }
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
  }

  override func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    let value = deviceToken.map { String(format: "%02x", $0) }.joined()
    token = value
    let payload = ["platform": "apns", "token": value]
    if !tokenRequests.isEmpty {
      let requests = tokenRequests
      tokenRequests.removeAll()
      lastDeliveredToken = value
      requests.values.forEach { $0(payload) }
    } else if value != lastDeliveredToken {
      lastDeliveredToken = value
      pushChannel?.invokeMethod("onTokenRefresh", arguments: payload)
    }
  }

  override func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
    let requests = tokenRequests
    tokenRequests.removeAll()
    requests.values.forEach { $0(nil) }
  }

  override func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    if notification.request.content.userInfo["type"] as? String == "inbox" {
      pushChannel?.invokeMethod("onInboxSignal", arguments: nil)
    }
    completionHandler([])
  }

  override func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
    if response.notification.request.content.userInfo["type"] as? String == "inbox" {
      pushChannel?.invokeMethod("onInboxSignal", arguments: nil)
    }
    completionHandler()
  }
}

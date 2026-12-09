import Flutter
import Intents
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  override func scene(
    _ scene: UIScene, willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    // Opened (cold) by a number to call.
    for activity in connectionOptions.userActivities where ClickToCall.open(activity) { break }
    for context in connectionOptions.urlContexts where ClickToCall.open(context.url) { break }
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    for context in URLContexts where ClickToCall.open(context.url) { break }
    super.scene(scene, openURLContexts: URLContexts)
  }

  override func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
    ClickToCall.open(userActivity)
    super.scene(scene, continue: userActivity)
  }

  override func sceneDidBecomeActive(_ scene: UIScene) {
    super.sceneDidBecomeActive(scene)
    // Answered from the lock screen, then opened the app: show the call.
    CallScreenPresenter.present()
  }
}

/// Click-to-call: a number from outside the app. A Medut call tapped in the
/// Phone app's Recents, a contact's call button or Siri come here as an
/// INStartCallIntent; with Medut as the default calling app (iOS 18.2+), a
/// tapped number comes as a `tel:` URL. With "One-tap calls from links" on
/// it is called (PhoneEngine.callFromLink); otherwise, or when a call
/// cannot start, the number is filled in the keypad for the user to call.
enum ClickToCall {
  /// A `tel:` / `telprompt:` URL. False for any other URL.
  @discardableResult
  static func open(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased(), scheme == "tel" || scheme == "telprompt" else { return false }
    var body = url.absoluteString
    body.removeFirst(scheme.count + 1)
    dial(body.removingPercentEncoding ?? body)
    return true
  }

  /// A start-call user activity. False for anything else.
  @discardableResult
  static func open(_ activity: NSUserActivity) -> Bool {
    guard let intent = activity.interaction?.intent as? INStartCallIntent,
          let handle = intent.contacts?.first?.personHandle,
          handle.type != .emailAddress,
          let value = handle.value, !value.isEmpty
    else { return false }
    dial(value)
    return true
  }

  /// To the engine, or else to the keypad (queued until Flutter is ready on
  /// a cold open). A turn later, so a cold scene has its window for the call.
  private static func dial(_ number: String) {
    let fill: (String) -> Void = { n in MedutBridge.shared.toDart("openRoute", ["route": "dial:\(n)"]) }
    DispatchQueue.main.async {
      if !PhoneEngine.shared.callFromLink(number, fill: fill) { fill(Numbers.linkTarget(number)) }
    }
  }
}

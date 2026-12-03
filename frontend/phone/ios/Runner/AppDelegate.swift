import Flutter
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

    // The backend is linked into the app as a static library. Xcode strips
    // its exported names, so Dart can't find clientAPI by name; give Dart its
    // address instead (lib/services/backend.dart). Referencing it here also
    // stops the linker from dropping the backend as unused.
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "NmeBackend") else { return }
    let channel = FlutterMethodChannel(name: "nme/backend", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { call, result in
      if call.method == "clientApiAddress" {
        let fn: @convention(c) (UnsafePointer<CChar>?) -> Int32 = clientAPI
        result(Int(bitPattern: unsafeBitCast(fn, to: UnsafeRawPointer.self)))
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
    private var bridge: IOSFlutterBridge?

    func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
        GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
        guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "NyaDeskNative") else { return }
        let bridge = IOSFlutterBridge()
        bridge.register(registrar)
        self.bridge = bridge
    }
}

import Flutter
import UIKit

/// Flutter channel and UIKit lifecycle wiring; no protocol or storage policy here.
final class IOSFlutterBridge: NSObject, FlutterStreamHandler {
    private var sink: FlutterEventSink?
    private var currentState: IOSClient.Fields?
    private var pendingNotice: IOSClient.Fields?
    private var observers: [NSObjectProtocol] = []
    private var methods: FlutterMethodChannel?
    private var events: FlutterEventChannel?
    private lazy var client = IOSClient(
        directory: URL.applicationSupportDirectory.appendingPathComponent("NyaDesk", isDirectory: true),
        deviceName: UIDevice.current.model,
        version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
        update: { [weak self] payload in
            DispatchQueue.main.async { self?.publish(payload) }
        }
    )

    func register(_ registrar: FlutterPluginRegistrar) {
        let methods = FlutterMethodChannel(name: "nyadesk/native", binaryMessenger: registrar.messenger())
        methods.setMethodCallHandler { [weak self] call, result in
            guard let self else { result(FlutterMethodNotImplemented); return }
            self.client.perform(call.method, arguments: call.arguments as? IOSClient.Fields ?? [:]) { reply in
                switch reply {
                case .success(.value(let value)): result(value)
                case .success(.unsupported): result(FlutterMethodNotImplemented)
                case .failure(let error):
                    let failure = error as? EngineFailure
                    result(FlutterError(code: failure?.code ?? "actionFailed", message: error.localizedDescription, details: nil))
                }
            }
        }
        let events = FlutterEventChannel(name: "nyadesk/state", binaryMessenger: registrar.messenger())
        events.setStreamHandler(self)
        registrar.register(IOSRemoteFactory(client: client), withId: "nyadesk/remote_surface")
        self.methods = methods
        self.events = events
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.client.setForeground(false) },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in self?.client.setForeground(false, disconnectOnBackground: true) },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.client.setForeground(true) },
            center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in self?.client.stop() },
        ]
        client.start()
    }

    private func publish(_ payload: IOSClient.Fields) {
        if payload["type"] as? String == "state" { currentState = payload }
        else if sink == nil { pendingNotice = payload }
        sink?(payload)
    }

    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        sink = events
        if let currentState { events(currentState) }
        if let pendingNotice { events(pendingNotice); self.pendingNotice = nil }
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? { sink = nil; return nil }

    deinit {
        methods?.setMethodCallHandler(nil)
        events?.setStreamHandler(nil)
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        client.stop()
    }
}

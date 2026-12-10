import AVFoundation
import Flutter
import UIKit

final class IOSRemoteFactory: NSObject, FlutterPlatformViewFactory {
    private let client: IOSClient
    init(client: IOSClient) { self.client = client }

    func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
        // Flutter creates iOS platform views on the main thread.
        MainActor.assumeIsolated { IOSRemoteView(frame: frame, client: client) }
    }

    func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol { FlutterStandardMessageCodec.sharedInstance() }
}

final class IOSRemoteView: NSObject, FlutterPlatformView {
    private let surface: IOSVideoSurface
    @MainActor init(frame: CGRect, client: IOSClient) { surface = IOSVideoSurface(frame: frame, client: client) }
    func view() -> UIView { surface }
}

/// AVFoundation decodes AVCC H.264 access units directly into the native layer.
/// UIKit and the sample-buffer renderer are confined to the main queue.
final class IOSVideoSurface: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    private var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    private weak var client: IOSClient?
    private var sps: Data?
    private var pps: Data?
    private var format: CMVideoFormatDescription?
    private var previousSequence: UInt64?
    private var waitingForIDR = true
    private var displaySize = CGSize.zero
    private var presentedSession: UInt64?
    private var screen = 0
    private weak var finger: UITouch?
    private var lastPoint: CGPoint?

    init(frame: CGRect, client: IOSClient) {
        self.client = client
        super.init(frame: frame)
        backgroundColor = .black
        display.videoGravity = .resizeAspect
        isMultipleTouchEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use the Flutter view factory") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { client?.video.attach(self) }
        else {
            client?.video.detach(self)
        }
    }

    func reset() {
        recover()
        sps = nil
        pps = nil
        format = nil
        previousSequence = nil
        displaySize = .zero
    }

    func recover() {
        waitingForIDR = true
        if let presentedSession { client?.videoSurfaceReset(sessionID: presentedSession) }
        presentedSession = nil
        lastPoint = nil
        finger = nil
        display.flushAndRemoveImage()
    }

    /// True for accepted/ignored packets, false when a new H.264 keyframe is needed.
    func enqueue(_ header: IOSFrameHeader, payload: Data) -> Bool {
        guard header.codec == 0 || header.codec == 1 else { return false }
        if let previousSequence, header.sequence != previousSequence &+ 1 { recover() }
        previousSequence = header.sequence
        let size = CGSize(width: header.width, height: header.height)
        if header.changedScreen || size != displaySize || header.screen != screen {
            recover()
            format = nil
            sps = nil
            pps = nil
        }
        displaySize = size
        screen = header.screen

        var accessUnit: [Data] = []
        var hasVCL = false
        var keyframe = false
        for nal in AnnexB.units(payload) {
            guard let type = nal.first.map({ $0 & 31 }) else { continue }
            switch type {
            case 7:
                if nal != sps { sps = nal; format = nil; recover() }
            case 8:
                if nal != pps { pps = nal; format = nil; recover() }
            case 1...5:
                hasVCL = true
                keyframe = keyframe || type == 5
                accessUnit.append(nal)
            case 6: accessUnit.append(nal)
            default: break
            }
        }
        guard hasVCL else { return true } // configuration-only access unit
        if display.status == .failed { recover() }
        guard display.isReadyForMoreMediaData else {
            recover()
            return false
        }
        guard !waitingForIDR || keyframe else { return false }
        if format == nil, let sps, let pps { format = Self.makeFormat(sps: sps, pps: pps) }
        guard let format, let sample = Self.makeSample(AnnexB.lengthPrefixed(accessUnit), format: format, pts: header.pts) else { return false }
        display.enqueue(sample)
        if presentedSession != header.session { client?.firstVideoFrame(header) }
        presentedSession = header.session
        waitingForIDR = false
        return true
    }

    private static func makeFormat(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var desc: CMFormatDescription?
        let status = sps.withUnsafeBytes { (s: UnsafeRawBufferPointer) in
            pps.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
                guard let spsBytes = s.bindMemory(to: UInt8.self).baseAddress,
                      let ppsBytes = p.bindMemory(to: UInt8.self).baseAddress else { return OSStatus(-1) }
                let pointers = [spsBytes, ppsBytes]
                let sizes = [s.count, p.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                    parameterSetCount: 2, parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &desc)
            }
        }
        return status == noErr ? desc : nil
    }

    private static func makeSample(_ bytes: Data, format: CMVideoFormatDescription, pts: UInt64) -> CMSampleBuffer? {
        guard !bytes.isEmpty else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: bytes.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: bytes.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
            let block else { return nil }
        let copyStatus = bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> OSStatus in
            guard let address = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: address, blockBuffer: block, offsetIntoDestination: 0, dataLength: raw.count)
        }
        guard copyStatus == noErr else { return nil }
        var sample: CMSampleBuffer?
        var size = bytes.count
        var timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(clamping: pts), timescale: 1_000_000), decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
            let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    private func position(_ touch: UITouch, clamp: Bool) -> CGPoint? {
        guard displaySize.width > 0, displaySize.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let rect = AVMakeRect(aspectRatio: displaySize, insideRect: bounds)
        let point = touch.location(in: self)
        guard clamp || rect.contains(point) else { return nil }
        return CGPoint(x: min(1, max(0, (point.x - rect.minX) / rect.width)),
                       y: min(1, max(0, (point.y - rect.minY) / rect.height)))
    }

    override var canBecomeFirstResponder: Bool { true }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let presentedSession, finger == nil, let touch = touches.first,
              let point = position(touch, clamp: false) else { return }
        becomeFirstResponder()
        finger = touch
        lastPoint = point
        client?.pointer(point, screen: screen, button: true, sessionID: presentedSession)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let presentedSession, let finger, touches.contains(finger),
              let point = position(finger, clamp: true) else { return }
        lastPoint = point
        client?.pointer(point, screen: screen, button: nil, sessionID: presentedSession)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { endTouch(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { endTouch(touches) }

    private func endTouch(_ touches: Set<UITouch>) {
        guard let presentedSession, let finger, touches.contains(finger) else { return }
        if let point = position(finger, clamp: true) ?? lastPoint {
            client?.pointer(point, screen: screen, button: false, sessionID: presentedSession)
        } else { client?.releaseFromView() }
        self.finger = nil
        lastPoint = nil
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesBegan(presses.filter { press in
            guard let presentedSession, let key = press.key else { return true }
            client?.hardwareKey(key.keyCode.rawValue, down: true, sessionID: presentedSession)
            return false
        }, with: event)
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesEnded(presses.filter { press in
            guard let presentedSession, let key = press.key else { return true }
            client?.hardwareKey(key.keyCode.rawValue, down: false, sessionID: presentedSession)
            return false
        }, with: event)
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        client?.releaseFromView()
        super.pressesCancelled(presses, with: event)
    }
}

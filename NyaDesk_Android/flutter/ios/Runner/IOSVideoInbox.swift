import Foundation

struct IOSFrameHeader {
    static let size = 30
    let session: UInt64
    let sequence: UInt64
    let flags: UInt8
    let screen: Int
    let width: Int
    let height: Int
    let pts: UInt64
    var codec: Int { Int(flags >> 3) & 3 }
    var changedScreen: Bool { flags & 4 != 0 }

    init?(_ bytes: UnsafeRawBufferPointer) {
        guard bytes.count > Self.size else { return nil }
        session = UInt64(littleEndian: bytes.loadUnaligned(as: UInt64.self))
        sequence = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
        flags = bytes[16]
        screen = Int(bytes[17])
        width = Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 18, as: UInt16.self)))
        height = Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: 20, as: UInt16.self)))
        pts = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: 22, as: UInt64.self))
        guard session != 0, (1...8192).contains(width), (1...8192).contains(height) else { return nil }
    }
}

/// Bounded hand-off from the Go video callback to UIKit. No raw pointer or
/// unbounded main-thread work escapes the callback. On loss, request a new IDR.
final class IOSVideoInbox {
    private struct Packet {
        let header: IOSFrameHeader
        let payload: Data
    }
    private let lock = NSLock()
    private var expected: UInt64?
    private var pending: [Packet] = []
    private var scheduled = false
    private var resetPending = false
    private var dropped = false
    private var attached = false
    private weak var surface: IOSVideoSurface? // main queue only
    var onDecoderRecovery: (() -> Void)? // set once before starting the engine

    func expect(session: UInt64?) {
        lock.lock()
        if expected != session {
            expected = session
            pending.removeAll()
            resetPending = true
            dropped = false
            scheduleLocked()
        }
        lock.unlock()
    }

    @MainActor func attach(_ view: IOSVideoSurface) {
        guard surface !== view else { return }
        surface = view
        lock.lock()
        attached = true
        pending.removeAll()
        resetPending = true
        scheduleLocked()
        lock.unlock()
        onDecoderRecovery?()
    }

    @MainActor func detach(_ view: IOSVideoSurface) {
        guard surface === view else { return }
        surface = nil
        lock.lock()
        attached = false
        pending.removeAll()
        lock.unlock()
        view.reset()
    }

    func submit(_ bytes: UnsafePointer<UInt8>, size: Int) {
        guard let header = IOSFrameHeader(UnsafeRawBufferPointer(start: bytes, count: size)) else { return }
        lock.lock()
        defer { lock.unlock() }
        guard attached, header.session == expected else { return }
        if pending.count >= 4 {
            pending.removeAll()
            dropped = true
        }
        pending.append(Packet(header: header, payload: Data(bytes: bytes + IOSFrameHeader.size, count: size - IOSFrameHeader.size)))
        scheduleLocked()
    }

    private func scheduleLocked() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in self?.drain() }
    }

    @MainActor private func drain() {
        lock.lock()
        let reset = resetPending
        let lost = dropped
        let batch = pending
        resetPending = false
        dropped = false
        pending = []
        scheduled = false
        lock.unlock()
        if reset { surface?.reset() }
        if lost {
            surface?.recover()
            onDecoderRecovery?()
        }
        for packet in batch {
            lock.lock()
            let matches = packet.header.session == expected
            lock.unlock()
            if matches, surface?.enqueue(packet.header, payload: packet.payload) == false { onDecoderRecovery?() }
        }
    }
}

enum AnnexB {
    static func units(_ data: Data) -> [Data] {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var result: [Data] = []
            var start: Int?
            var zeros = 0
            for i in 0..<bytes.count {
                if bytes[i] == 0 { zeros += 1; continue }
                if bytes[i] == 1, zeros >= 2 {
                    let end = i - zeros
                    if let start, start < end { result.append(data.subdata(in: start..<end)) }
                    start = i + 1
                }
                zeros = 0
            }
            let end = bytes.count - zeros
            if let start, start < end { result.append(data.subdata(in: start..<end)) }
            return result
        }
    }

    static func lengthPrefixed(_ units: [Data]) -> Data {
        var result = Data()
        for unit in units {
            var size = UInt32(unit.count).bigEndian
            withUnsafeBytes(of: &size) { result.append(contentsOf: $0) }
            result.append(unit)
        }
        return result
    }
}

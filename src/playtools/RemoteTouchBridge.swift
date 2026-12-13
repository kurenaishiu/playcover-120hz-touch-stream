//
//  RemoteTouchBridge.swift
//  PlayTools
//

import Darwin
import Foundation
import QuartzCore
import UIKit

final class RemoteTouchBridge {
    static let shared = RemoteTouchBridge()

    private static let packetMagic: UInt32 = 0x5054_5443 // 'PTTC'
    private static let packetSize = 32
    private static let maxActiveTouches = 16

    private enum EventType: UInt8 {
        case down = 0x01
        case up = 0x02
        case move = 0x03
        case cancel = 0x04
        case cancelAll = 0x05
    }

    private struct TouchPacket {
        let eventType: EventType
        let pointerId: UInt32
        let x: Float
        let y: Float
        let pressure: Float
        let majorRadius: Float
        let seq: UInt32
    }

    private struct ActiveTouch {
        var fakeId: Int
        var lastPoint: CGPoint
        var beganTime: CFTimeInterval
    }

    private let ioQueue = DispatchQueue(label: "playcover.remotetouch.io", qos: .userInteractive)
    private var socketFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var activeTouches: [UInt32: ActiveTouch] = [:]
    private var loggedFirstPacket = false
    private var started = false

    private let socketPath: String = {
        "/Users/\(NSUserName())/Library/Containers/io.playcover.PlayCover/touch_bridge.sock"
    }()

    private init() {}

    func start() {
        if started { return }
        started = true

        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            NSLog("[RemoteTouchBridge] socket() failed: %d (%s)", errno, strerror(errno))
            return
        }

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var rcvBuf: Int32 = 65536
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(socketPath.utf8CString)
        guard pathBytes.count <= maxPathLen else {
            NSLog("[RemoteTouchBridge] socketPath too long: %zu", pathBytes.count)
            close(fd)
            return
        }

        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            rawBuf.initializeMemory(as: CChar.self, repeating: 0)
            for (idx, byte) in pathBytes.enumerated() {
                rawBuf.storeBytes(of: byte, toByteOffset: idx, as: CChar.self)
            }
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

        let bindResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }

        guard bindResult == 0 else {
            NSLog("[RemoteTouchBridge] bind(%s) failed: %d (%s)", socketPath, errno, strerror(errno))
            close(fd)
            return
        }

        chmod(socketPath, 0o600)
        socketFD = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.drainSocket()
        }
        source.setCancelHandler { [weak self] in
            guard let self = self else { return }
            if self.socketFD >= 0 {
                close(self.socketFD)
                self.socketFD = -1
            }
        }
        readSource = source
        source.resume()

        NSLog("[RemoteTouchBridge] Listening on %s", socketPath)
    }

    func stop() {
        ioQueue.sync {
            readSource?.cancel()
            readSource = nil
            unlink(socketPath)
        }
        if Thread.isMainThread {
            cancelAllTouches()
        } else {
            DispatchQueue.main.sync {
                self.cancelAllTouches()
            }
        }
    }

    private func drainSocket() {
        guard socketFD >= 0 else { return }
        var batch: [TouchPacket] = []
        var buffer = [UInt8](repeating: 0, count: Self.packetSize)

        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuf -> ssize_t in
                guard let base = rawBuf.baseAddress else { return -1 }
                return recv(socketFD, base, Self.packetSize, 0)
            }

            if bytesRead < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    break
                }
                if errno == EINTR {
                    continue
                }
                NSLog("[RemoteTouchBridge] recv() error: %d (%s)", errno, strerror(errno))
                break
            }

            guard bytesRead == Self.packetSize else { continue }
            if let pkt = parsePacket(buffer) {
                batch.append(pkt)
            }
        }

        if !batch.isEmpty {
            DispatchQueue.main.async { [weak self] in
                self?.processBatch(batch)
            }
        }
    }

    private func parsePacket(_ buf: [UInt8]) -> TouchPacket? {
        return buf.withUnsafeBytes { raw -> TouchPacket? in
            let magic = raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self)
            guard magic == Self.packetMagic else { return nil }
            let rawType = raw.loadUnaligned(fromByteOffset: 4, as: UInt8.self)
            guard let eventType = EventType(rawValue: rawType) else { return nil }
            let pointerId = raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
            let x = raw.loadUnaligned(fromByteOffset: 12, as: Float.self)
            let y = raw.loadUnaligned(fromByteOffset: 16, as: Float.self)
            let pressure = raw.loadUnaligned(fromByteOffset: 20, as: Float.self)
            let majorRadius = raw.loadUnaligned(fromByteOffset: 24, as: Float.self)
            let seq = raw.loadUnaligned(fromByteOffset: 28, as: UInt32.self)
            return TouchPacket(
                eventType: eventType,
                pointerId: pointerId,
                x: x,
                y: y,
                pressure: pressure,
                majorRadius: majorRadius,
                seq: seq
            )
        }
    }

    private func targetWindow() -> UIWindow? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        if let key = windows.first(where: { $0.isKeyWindow && !$0.isHidden }) {
            return key
        }
        return windows.first(where: { !$0.isHidden && $0.windowLevel == .normal })
            ?? windows.first(where: { !$0.isHidden })
            ?? windows.first
    }

    private func mapPoint(x: Float, y: Float, in window: UIWindow) -> CGPoint {
        let nx = x.isFinite ? min(max(Double(x), 0.0), 1.0) : 0.5
        let ny = y.isFinite ? min(max(Double(y), 0.0), 1.0) : 0.5
        let bounds = window.bounds
        return CGPoint(
            x: bounds.origin.x + CGFloat(nx) * bounds.width,
            y: bounds.origin.y + CGFloat(ny) * bounds.height
        )
    }

    private func processBatch(_ batch: [TouchPacket]) {
        guard let window = targetWindow() else { return }

        if !loggedFirstPacket, let first = batch.first {
            loggedFirstPacket = true
            let pt = mapPoint(x: first.x, y: first.y, in: window)
            NSLog(
                "[RemoteTouchBridge] First packet type=%u id=%u norm=(%.3f, %.3f) -> pt=(%.1f, %.1f) bounds=(%.1f x %.1f)",
                first.eventType.rawValue,
                first.pointerId,
                first.x,
                first.y,
                pt.x,
                pt.y,
                window.bounds.width,
                window.bounds.height
            )
        }

        for pkt in batch {
            switch pkt.eventType {
            case .cancelAll:
                cancelAllTouches(in: window)
            case .down:
                let pt = mapPoint(x: pkt.x, y: pkt.y, in: window)
                beginTouch(pointerId: pkt.pointerId, at: pt, in: window)
            case .move:
                let pt = mapPoint(x: pkt.x, y: pkt.y, in: window)
                moveTouch(pointerId: pkt.pointerId, at: pt, in: window)
            case .up:
                let pt = mapPoint(x: pkt.x, y: pkt.y, in: window)
                endTouch(pointerId: pkt.pointerId, at: pt, phase: .ended, in: window)
            case .cancel:
                let pt = mapPoint(x: pkt.x, y: pkt.y, in: window)
                endTouch(pointerId: pkt.pointerId, at: pt, phase: .cancelled, in: window)
            }
        }
    }

    private func beginTouch(pointerId: UInt32, at pt: CGPoint, in window: UIWindow) {
        if let existing = activeTouches.removeValue(forKey: pointerId) {
            releaseFakeId(existing.fakeId, beganTime: existing.beganTime, at: existing.lastPoint, phase: .ended, in: window)
        }

        guard activeTouches.count < Self.maxActiveTouches else { return }

        let hitView = window.hitTest(pt, with: nil)
        let fakeId = PTFakeMetaTouch.fakeTouchId(-1, at: pt, with: .began, in: window, on: hitView)
        if fakeId >= 0 {
            activeTouches[pointerId] = ActiveTouch(
                fakeId: fakeId,
                lastPoint: pt,
                beganTime: CACurrentMediaTime()
            )
        }
    }

    private func moveTouch(pointerId: UInt32, at pt: CGPoint, in window: UIWindow) {
        guard var existing = activeTouches[pointerId] else {
            beginTouch(pointerId: pointerId, at: pt, in: window)
            return
        }
        let returnedId = PTFakeMetaTouch.fakeTouchId(existing.fakeId, at: pt, with: .moved, in: window, on: nil)
        if returnedId < 0 {
            activeTouches.removeValue(forKey: pointerId)
        } else {
            existing.lastPoint = pt
            activeTouches[pointerId] = existing
        }
    }

    private func endTouch(pointerId: UInt32, at pt: CGPoint, phase: UITouch.Phase, in window: UIWindow) {
        guard let existing = activeTouches.removeValue(forKey: pointerId) else { return }
        releaseFakeId(existing.fakeId, beganTime: existing.beganTime, at: pt, phase: phase, in: window)
    }

    private func cancelAllTouches(in window: UIWindow? = nil) {
        let win = window ?? targetWindow()
        let entries = Array(activeTouches.values)
        activeTouches.removeAll()
        guard let win = win else { return }
        for entry in entries {
            releaseFakeId(entry.fakeId, beganTime: entry.beganTime, at: entry.lastPoint, phase: .cancelled, in: win)
        }
    }

    private func releaseFakeId(
        _ fakeId: Int,
        beganTime: CFTimeInterval,
        at pt: CGPoint,
        phase: UITouch.Phase,
        in window: UIWindow
    ) {
        let elapsed = CACurrentMediaTime() - beganTime
        if elapsed < 0.002 {
            // Ensure UITouchPhaseBegan flushes through CFRunLoop before transitioning to ended/cancelled.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(8)) { [weak self] in
                guard let win = self?.targetWindow() ?? (window as UIWindow?) else { return }
                _ = PTFakeMetaTouch.fakeTouchId(fakeId, at: pt, with: phase, in: win, on: nil)
            }
        } else {
            _ = PTFakeMetaTouch.fakeTouchId(fakeId, at: pt, with: phase, in: window, on: nil)
        }
    }
}

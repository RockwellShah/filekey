// CTAPHID: CTAP2 messages over a USB security key's FIDO HID interface (CTAP 2.1 §11.2), the way Chrome talks to a
// key on a Mac. The interface is opened shared (kIOHIDOptionsTypeNone, as Chromium does), so other apps can use the
// key too and macOS asks for no permission. Every reader of a shared HID device sees every input report, which is why
// CTAPHID gives each app a channel of its own (INIT) and why replies on other channels are skipped here.
//
// A message goes out as one initialization packet (channel, command, length, up to 57 bytes) and as many
// continuation packets (channel, sequence number, up to 59 bytes) as it needs, each a 64-byte report. While a key
// waits for a touch it sends KEEPALIVE packets, which drive "Touch your security key" in FileKey's window; CANCEL
// stops a request that's waiting.
import Foundation
import IOKit
import IOKit.hid

/// 64-byte reports to and from one security key. The IOKit link is the real one; the unit tests plug in a software
/// security key.
protocol HIDReportLink: AnyObject, Sendable {
    /// The key's name as USB gives it ("YubiKey FIDO"), for the log.
    var product: String { get }
    /// Sends one output report, giving up by `deadline` (a key that stops taking reports can't hold FileKey).
    func send(_ report: [UInt8], until deadline: Date) throws
    /// The next input report, or nil if none comes by `deadline`. Throws once the key is unplugged.
    func receive(until deadline: Date) throws -> [UInt8]?
    func close()
}

/// A stop asked for from another thread: the person pressed Cancel, or FileKey stopped everything.
final class CancelSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func cancel() { lock.withLock { flag = true } }
    var isCancelled: Bool { lock.withLock { flag } }
}

enum CTAPHID {
    static let reportSize = 64
    static let broadcast: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF]
    static let initPayload = reportSize - 7 // channel (4), command (1), length (2)
    static let contPayload = reportSize - 5 // channel (4), sequence (1)
    static let maxMessage = initPayload + 128 * contPayload

    static let cmdInit: UInt8 = 0x86
    static let cmdCBOR: UInt8 = 0x90
    static let cmdCancel: UInt8 = 0x91
    static let cmdKeepalive: UInt8 = 0xBB
    static let cmdError: UInt8 = 0xBF

    /// KEEPALIVE's status byte: still working, or waiting for a touch.
    static let processing: UInt8 = 1
    static let upNeeded: UInt8 = 2

    /// The CBOR capability bit of INIT's answer: the key speaks CTAP2.
    static let capabilityCBOR: UInt8 = 0x04

    static let unplugged = FileKeyError("security_key_unplugged", "The security key was unplugged")
    static let noAnswer = FileKeyError("security_key_no_answer", "The security key stopped answering. Unplug it and plug it back in")
    static let busy = FileKeyError("security_key_busy", "The security key is busy with another app. Finish there first, then try again")
    static let cancelled = FileKeyError("cancelled", "Cancelled")
    static func failed(_ code: UInt8) -> FileKeyError {
        FileKeyError("security_key_hid", "The security key couldn't take FileKey's request (HID error \(code)). Unplug it and plug it back in")
    }
}

/// One app's channel to one security key, for one ceremony.
final class CTAPHIDChannel: @unchecked Sendable { // used from one queue at a time
    let link: HIDReportLink
    private(set) var channel = CTAPHID.broadcast
    /// INIT's answer: CTAPHID version, the key's device version, and its capability flags.
    private(set) var capabilities: UInt8 = 0
    private(set) var deviceVersion = ""

    init(link: HIDReportLink) { self.link = link }

    /// Asks the key for a channel of FileKey's own (INIT on the broadcast channel, matched by a random nonce: other
    /// apps' INITs answer there too). A CHANNEL_BUSY on the broadcast channel may be another app's, so it counts only
    /// if no answer of FileKey's own comes: then the key is taken as busy (the session tries again).
    func open() throws {
        let nonce = Array(try secureRandom(8))
        var deadline = Date().addingTimeInterval(3)
        try send(CTAPHID.cmdInit, nonce, on: CTAPHID.broadcast, until: deadline)
        var busySeen = false
        while Date() < deadline {
            guard let r = try link.receive(until: deadline) else { break }
            guard r.count == CTAPHID.reportSize, Array(r[0..<4]) == CTAPHID.broadcast else { continue }
            if r[4] == CTAPHID.cmdError, r[7] == 0x06 {
                if !busySeen { deadline = min(deadline, Date().addingTimeInterval(0.5)) } // a moment more for our own
                busySeen = true
                continue
            }
            guard r[4] == CTAPHID.cmdInit else { continue }
            let length = Int(r[5]) << 8 | Int(r[6])
            guard length >= 17, Array(r[7..<15]) == nonce else { continue }
            let cid = Array(r[15..<19])
            guard cid != CTAPHID.broadcast, cid != [0, 0, 0, 0] else { throw CTAPHID.failed(0) }
            channel = cid
            deviceVersion = "\(r[20]).\(r[21]).\(r[22])"
            capabilities = r[23]
            return
        }
        throw busySeen ? CTAPHID.busy : CTAPHID.noAnswer
    }

    /// One CTAP2 request (`command` then its CBOR parameters) and the key's reply (a status byte, then CBOR). While the
    /// key waits for a touch, `keepalive` hears its status every so often. Once `cancel` is set, CANCEL goes to the
    /// key, which ends the request soon after; whatever it answers then, the request ends as cancelled, so nothing
    /// that comes after a cancel is used. Except by a request that `saves` something on the key: a touch can cross the
    /// cancel, and what's saved then is there to stay, so its success counts. With no answer at all by `timeout`, the key
    /// is taken as stuck.
    func cbor(_ command: UInt8, _ parameters: CBOR?, timeout: TimeInterval, cancel: CancelSignal, saves: Bool = false,
              keepalive: (UInt8) -> Void) throws -> (status: UInt8, body: Data) {
        if cancel.isCancelled { throw CTAPHID.cancelled }
        var message = [command]
        if let parameters { message += Array(parameters.encoded) }
        var deadline = Date().addingTimeInterval(timeout)
        // A cancel while the request is still going out stops it there: the key drops a message cut short. A write
        // that fails once packets have gone may still have reached the key whole, so it gets a CANCEL too.
        var submitted = false
        do {
            try send(CTAPHID.cmdCBOR, message, on: channel, until: deadline, cancel: cancel, submitted: &submitted)
        } catch {
            if submitted { sendCancel() }
            throw cancel.isCancelled ? CTAPHID.cancelled : error
        }
        var cancelSent = false
        while true {
            if cancel.isCancelled, !cancelSent {
                cancelSent = true
                sendCancel()
                deadline = min(deadline, Date().addingTimeInterval(3))
            }
            let now = Date()
            guard now < deadline else {
                if !cancelSent { sendCancel() }
                throw cancelSent ? CTAPHID.cancelled : CTAPHID.noAnswer
            }
            guard let message = try receive(until: min(deadline, now.addingTimeInterval(0.1)), within: deadline) else { continue }
            let (cmd, data) = message
            switch cmd {
            case CTAPHID.cmdKeepalive:
                if let status = data.first, !cancelSent { keepalive(status) }
            case CTAPHID.cmdError:
                if cancelSent { throw CTAPHID.cancelled }
                let code = data.first ?? 0
                if code == 0x06 { throw CTAPHID.busy } // CHANNEL_BUSY: another app's request is in progress
                throw CTAPHID.failed(code)
            case CTAPHID.cmdCBOR:
                if cancelSent || cancel.isCancelled, !(saves && data.first == 0) { throw CTAPHID.cancelled }
                guard let status = data.first else { throw CBOR.malformed }
                return (status, Data(data.dropFirst()))
            default:
                continue
            }
        }
    }

    // MARK: Packets

    /// Sends one message, packet by packet, each by `deadline`; a cancel between packets stops it.
    private func send(_ command: UInt8, _ data: [UInt8], on cid: [UInt8], until deadline: Date, cancel: CancelSignal? = nil) throws {
        var submitted = false
        try send(command, data, on: cid, until: deadline, cancel: cancel, submitted: &submitted)
    }

    /// `submitted` turns true as the first packet is handed to the key.
    private func send(_ command: UInt8, _ data: [UInt8], on cid: [UInt8], until deadline: Date, cancel: CancelSignal?,
                      submitted: inout Bool) throws {
        guard data.count <= CTAPHID.maxMessage else { throw FileKeyError("security_key_request", "FileKey's request is too long for the security key") }
        var packets = [cid + [command, UInt8(data.count >> 8), UInt8(data.count & 0xFF)] + data.prefix(CTAPHID.initPayload)]
        var offset = CTAPHID.initPayload
        var sequence: UInt8 = 0
        while offset < data.count {
            let end = min(offset + CTAPHID.contPayload, data.count)
            packets.append(cid + [sequence] + data[offset..<end])
            offset = end
            sequence += 1
        }
        for packet in packets {
            if cancel?.isCancelled == true { throw CTAPHID.cancelled }
            guard Date() < deadline else { throw CTAPHID.noAnswer }
            submitted = true
            try link.send(padded(packet), until: deadline)
        }
    }

    /// CANCEL for the request in progress: best effort, and never more than half a second.
    private func sendCancel() {
        try? send(CTAPHID.cmdCancel, [], on: channel, until: Date().addingTimeInterval(0.5))
    }

    private func padded(_ packet: [UInt8]) -> [UInt8] {
        packet + [UInt8](repeating: 0, count: CTAPHID.reportSize - packet.count)
    }

    /// The next whole message on this channel, or nil if none starts by `wait`. Another channel's packets are
    /// skipped, but never past `wait`: a flood of them can't keep this from returning. Once a message has started, the
    /// rest must all come within two seconds of its start (and by `limit`, the request's own end), in order.
    private func receive(until wait: Date, within limit: Date) throws -> (UInt8, [UInt8])? {
        while Date() < wait {
            guard let r = try link.receive(until: wait) else { return nil }
            guard r.count == CTAPHID.reportSize, Array(r[0..<4]) == channel, r[4] & 0x80 != 0 else { continue }
            let command = r[4]
            let length = Int(r[5]) << 8 | Int(r[6])
            guard length <= CTAPHID.maxMessage else { throw CBOR.malformed }
            var data = Array(r[7..<min(7 + length, CTAPHID.reportSize)])
            var sequence: UInt8 = 0
            let whole = min(limit, Date().addingTimeInterval(2))
            while data.count < length {
                guard Date() < whole, let c = try link.receive(until: whole) else { throw CTAPHID.noAnswer }
                guard c.count == CTAPHID.reportSize, Array(c[0..<4]) == channel else { continue }
                guard c[4] == sequence else { throw CBOR.malformed } // out of order, or a new message in the middle
                data += c[5..<min(5 + length - data.count, CTAPHID.reportSize)]
                sequence += 1
            }
            return (command, data)
        }
        return nil
    }
}

// MARK: - IOKit

/// The security keys plugged into this Mac's USB ports: FIDO HID interfaces (usage page 0xF1D0, usage 1) with
/// 64-byte reports. Looking needs no touch and makes no key blink.
final class SecurityKeyFinder {
    private let manager: IOHIDManager

    init() {
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, [kIOHIDDeviceUsagePageKey: 0xF1D0, kIOHIDDeviceUsageKey: 0x01] as CFDictionary)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    deinit { IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone)) }

    var devices: [IOHIDDevice] {
        guard let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return [] }
        return set.filter { d in
            let out = IOHIDDeviceGetProperty(d, kIOHIDMaxOutputReportSizeKey as CFString) as? Int
            let input = IOHIDDeviceGetProperty(d, kIOHIDMaxInputReportSizeKey as CFString) as? Int
            return out == CTAPHID.reportSize && input == CTAPHID.reportSize
        }.sorted { Self.location($0) < Self.location($1) }
    }

    static func name(_ device: IOHIDDevice) -> String {
        (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? "Security key"
    }

    private static func location(_ device: IOHIDDevice) -> Int {
        (IOHIDDeviceGetProperty(device, kIOHIDLocationIDKey as CFString) as? Int) ?? 0
    }
}

/// One security key's HID interface, opened shared. Input reports arrive on a thread of its own, whose run loop
/// IOKit delivers them on; send and receive may be called from any one other thread. Close it when done: until then
/// the thread keeps it alive.
final class IOKitHIDLink: HIDReportLink, @unchecked Sendable {
    private let device: IOHIDDevice
    let product: String
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: CTAPHID.reportSize)
    private let condition = NSCondition()
    private var inbox: [[UInt8]] = []
    private var removed = false
    private var closing = false
    private var runLoop: CFRunLoop?
    private let finished = DispatchSemaphore(value: 0)
    private var isOpen = false

    static let cantOpen = FileKeyError("security_key_open", "FileKey couldn't open the security key. Unplug it and plug it back in")

    /// IOHIDDeviceSetReportWithCallback's timeout is in milliseconds (IOHIDDevice.h), unlike most CFTimeIntervals.
    static func ioKitTimeout(_ seconds: TimeInterval) -> CFTimeInterval { (seconds * 1000).rounded(.up) }

    init(_ device: IOHIDDevice) throws {
        self.device = device
        product = SecurityKeyFinder.name(device)
        guard IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            buffer.deallocate()
            throw Self.cantOpen
        }
        isOpen = true
        let started = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            let loop = CFRunLoopGetCurrent()!
            let context = Unmanaged.passUnretained(self).toOpaque()
            IOHIDDeviceRegisterInputReportCallback(device, buffer, CTAPHID.reportSize, { context, _, _, _, _, report, length in
                guard let context else { return }
                Unmanaged<IOKitHIDLink>.fromOpaque(context).takeUnretainedValue()
                    .arrived(Array(UnsafeBufferPointer(start: report, count: max(0, length))))
            }, context)
            IOHIDDeviceRegisterRemovalCallback(device, { context, _, _ in
                guard let context else { return }
                Unmanaged<IOKitHIDLink>.fromOpaque(context).takeUnretainedValue().unplugged()
            }, context)
            IOHIDDeviceScheduleWithRunLoop(device, loop, CFRunLoopMode.defaultMode.rawValue)
            condition.lock()
            runLoop = loop
            condition.unlock()
            started.signal()
            while !condition.withLock({ closing }) {
                CFRunLoopRunInMode(.defaultMode, 0.25, false)
            }
            IOHIDDeviceUnscheduleFromRunLoop(device, loop, CFRunLoopMode.defaultMode.rawValue)
            finished.signal()
        }
        thread.name = "FileKey security key"
        thread.start()
        started.wait()
    }

    private func arrived(_ report: [UInt8]) {
        condition.lock()
        if inbox.count >= 256 { inbox.removeFirst() } // other apps' channels, unread: keep the newest
        inbox.append(report)
        condition.signal()
        condition.unlock()
    }

    private func unplugged() {
        condition.lock()
        removed = true
        condition.broadcast()
        condition.unlock()
    }

    /// The report goes out asynchronously with IOKit's own timeout (the synchronous call has none), and FileKey waits
    /// for it no longer than that. Its buffer belongs to the write until IOKit calls back, however late.
    func send(_ report: [UInt8], until deadline: Date) throws {
        guard report.count == CTAPHID.reportSize else { throw CTAPHID.failed(0) }
        if condition.withLock({ removed }) { throw CTAPHID.unplugged }
        let timeout = max(0.05, min(deadline.timeIntervalSinceNow, 2))
        let write = PendingWrite(report)
        let context = Unmanaged.passRetained(write).toOpaque() // released by the callback
        let started = IOHIDDeviceSetReportWithCallback(device, kIOHIDReportTypeOutput, 0, write.buffer, report.count,
                                                       Self.ioKitTimeout(timeout),
                                                       { context, result, _, _, _, _, _ in
            guard let context else { return }
            Unmanaged<PendingWrite>.fromOpaque(context).takeRetainedValue().finish(result)
        }, context)
        guard started == kIOReturnSuccess else {
            Unmanaged<PendingWrite>.fromOpaque(context).release() // no callback comes for a write that didn't start
            throw condition.withLock({ removed }) ? CTAPHID.unplugged : CTAPHID.noAnswer
        }
        guard let result = write.wait(timeout + 0.5), result == kIOReturnSuccess else {
            throw condition.withLock({ removed }) ? CTAPHID.unplugged : CTAPHID.noAnswer
        }
    }

    func receive(until deadline: Date) throws -> [UInt8]? {
        condition.lock()
        defer { condition.unlock() }
        while inbox.isEmpty, !removed, Date() < deadline {
            _ = condition.wait(until: deadline)
        }
        if !inbox.isEmpty { return inbox.removeFirst() }
        if removed { throw CTAPHID.unplugged }
        return nil
    }

    func close() {
        condition.lock()
        guard isOpen else {
            condition.unlock()
            return
        }
        isOpen = false
        closing = true
        let loop = runLoop
        condition.unlock()
        if let loop { CFRunLoopStop(loop) }
        finished.wait()
        // Unscheduled, so no callback can come now. They're taken off by the context they were added with, which is
        // how IOKit matches them.
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(device, buffer, CTAPHID.reportSize, nil, context)
        IOHIDDeviceRegisterRemovalCallback(device, nil, context)
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        buffer.deallocate()
    }
}

/// One report on its way out, kept (with its bytes) until IOKit says how it went.
private final class PendingWrite: @unchecked Sendable {
    let buffer: UnsafeMutablePointer<UInt8>
    private let count: Int
    private let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var result: IOReturn?

    init(_ report: [UInt8]) {
        count = report.count
        buffer = .allocate(capacity: report.count)
        buffer.initialize(from: report, count: report.count)
    }

    deinit { buffer.deallocate() }

    func finish(_ r: IOReturn) {
        lock.withLock { result = r }
        done.signal()
    }

    /// IOKit's answer, or nil if none came in `seconds`.
    func wait(_ seconds: TimeInterval) -> IOReturn? {
        guard done.wait(timeout: .now() + seconds) == .success else { return nil }
        return lock.withLock { result }
    }
}

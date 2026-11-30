import Cocoa
import SwiftUI
import GameController
import IOKit
import IOKit.hid
import IOBluetooth
import os
import UserNotifications

// MARK: - Persistent DualSense Raw HID Monitor

let dualSenseButtonNames: [String] = [
    "↑", "↓", "←", "→",
    "□", "×", "○", "△",
    "L1", "R1", "L2", "R2",
    "Create", "Options", "L3", "R3",
    "PS", "触控板", "静音"
]

struct HardwareDiagnostics: Codable, Equatable {
    let firmwareVersionHex: String
    let buildDate: String
    let buildTime: String
    let hardwareInfoHex: String
    let bluetoothMAC: String?
    var fromCache: Bool
}

struct InputDelta {
    let buttonCounts: [String: Int]
    let leftStickMeters: Double
    let rightStickMeters: Double

    var isEmpty: Bool {
        buttonCounts.isEmpty && leftStickMeters == 0 && rightStickMeters == 0
    }
}

struct LiveStickSnapshot: Equatable {
    let lx: Int
    let ly: Int
    let rx: Int
    let ry: Int
    let l2: Int
    let r2: Int
    let rawStatusByte: UInt8?
    let adaptiveTriggerActive: Bool
    let buttonMask: UInt32
    let seqNum: UInt8
    let gyroPitch: Int16
    let gyroYaw: Int16
    let gyroRoll: Int16
    let accelX: Int16
    let accelY: Int16
    let accelZ: Int16
    let motionTemp: Int8
    let touch1Active: Bool
    let touch1ID: Int
    let touch1X: Int
    let touch1Y: Int
    let touch2Active: Bool
    let touch2ID: Int
    let touch2X: Int
    let touch2Y: Int
    let atStatus0: UInt8
    let atStatus1: UInt8
    let headphoneConnected: Bool
    let micConnected: Bool

    static let neutral = LiveStickSnapshot(
        lx: 128, ly: 128, rx: 128, ry: 128, l2: 0, r2: 0,
        rawStatusByte: nil, adaptiveTriggerActive: false, buttonMask: 0, seqNum: 0,
        gyroPitch: 0, gyroYaw: 0, gyroRoll: 0, accelX: 0, accelY: 0, accelZ: 0, motionTemp: 0,
        touch1Active: false, touch1ID: 0, touch1X: 0, touch1Y: 0,
        touch2Active: false, touch2ID: 0, touch2X: 0, touch2Y: 0,
        atStatus0: 0, atStatus1: 0, headphoneConnected: false, micConnected: false
    )

    func matchesSticksAndTriggers(_ other: LiveStickSnapshot) -> Bool {
        lx == other.lx && ly == other.ly && rx == other.rx && ry == other.ry
            && l2 == other.l2 && r2 == other.r2
            && rawStatusByte == other.rawStatusByte
            && adaptiveTriggerActive == other.adaptiveTriggerActive
    }

    func matchesTesterLive(_ other: LiveStickSnapshot) -> Bool {
        lx == other.lx && ly == other.ly && rx == other.rx && ry == other.ry
            && l2 == other.l2 && r2 == other.r2 && buttonMask == other.buttonMask
            && gyroPitch == other.gyroPitch && gyroYaw == other.gyroYaw && gyroRoll == other.gyroRoll
            && accelX == other.accelX && accelY == other.accelY && accelZ == other.accelZ
            && motionTemp == other.motionTemp
            && touch1Active == other.touch1Active && touch1ID == other.touch1ID
            && touch1X == other.touch1X && touch1Y == other.touch1Y
            && touch2Active == other.touch2Active && touch2ID == other.touch2ID
            && touch2X == other.touch2X && touch2Y == other.touch2Y
            && atStatus0 == other.atStatus0 && atStatus1 == other.atStatus1
            && headphoneConnected == other.headphoneConnected && micConnected == other.micConnected
    }
}

final class DualSenseHIDMonitor: @unchecked Sendable {
    struct DeviceEntry {
        let device: IOHIDDevice
        let buffer: UnsafeMutablePointer<UInt8>
        let transport: String
        let productID: Int?
    }

    let lock = NSLock()
    let commandQueue = DispatchQueue(label: "com.drago.DS5Bar.HIDCommand")
    private var started = false
    var devices: [UnsafeMutableRawPointer: DeviceEntry] = [:]
    private var latestStatusByte: UInt8?
    private var latestStatusTime: CFAbsoluteTime = 0
    private var lastInputTime: CFAbsoluteTime = 0
    private var lastAdaptiveTriggerTime: CFAbsoluteTime = 0
    var latestHardware: HardwareDiagnostics?
    private var latestSticks: LiveStickSnapshot?
    var latestExtendedFactory: DualSenseFactoryInfo?
    var latestTelemetry: DualSenseTelemetrySnapshot?
    var btOutputSeq: UInt8 = 0
    private var lockedButtonCounts = [Int](repeating: 0, count: 19)
    private var lockedLeftMeters: Double = 0
    private var lockedRightMeters: Double = 0

    // HID thread only
    private var lastSampledTime: CFAbsoluteTime = 0
    private var prevButtonMask: UInt32 = 0
    private var pendingButtonCounts = [Int](repeating: 0, count: 19)
    private var pendingNewPress = false
    private var prevSticks: (lx: Int, ly: Int, rx: Int, ry: Int)?
    private var pendingLeftMeters: Double = 0
    private var pendingRightMeters: Double = 0

    private static let cacheKey = "ds5bar.cachedHardwareDiagnostics"

    func start() {
        lock.lock()
        guard !started else {
            lock.unlock()
            return
        }
        started = true
        lock.unlock()

        let thread = Thread { [weak self] in
            self?.runHIDLoop()
        }
        thread.name = "com.drago.DS5Bar.HIDMonitor"
        thread.qualityOfService = .utility
        thread.start()
    }

    func currentTransportAndPID() -> (transports: [String], productID: Int?) {
        lock.lock()
        defer { lock.unlock() }
        var transports: [String] = []
        var pid: Int?
        for entry in devices.values {
            if !entry.transport.isEmpty {
                transports.append(entry.transport)
            }
            if pid == nil, let p = entry.productID {
                pid = p
            }
        }
        return (transports, pid)
    }

    func lastInputTimestamp() -> CFAbsoluteTime {
        lock.lock()
        let ts = lastInputTime
        lock.unlock()
        return ts
    }

    func isAdaptiveTriggerRecentlyActive(within seconds: TimeInterval = 15.0) -> Bool {
        lock.lock()
        let ts = lastAdaptiveTriggerTime
        lock.unlock()
        return ts > 0 && (CFAbsoluteTimeGetCurrent() - ts) <= seconds
    }

    func latestHardwareDiagnostics() -> HardwareDiagnostics? {
        lock.lock()
        let live = latestHardware
        lock.unlock()
        if let live {
            return live
        }
        if let data = UserDefaults.standard.data(forKey: Self.cacheKey),
           var cached = try? JSONDecoder().decode(HardwareDiagnostics.self, from: data) {
            cached.fromCache = true
            return cached
        }
        return nil
    }

    func latestLiveSticks() -> LiveStickSnapshot? {
        lock.lock()
        let snap = latestSticks
        lock.unlock()
        return snap
    }

    func drainInputDelta() -> InputDelta {
        lock.lock()
        var counts: [String: Int] = [:]
        for i in 0..<19 {
            let c = lockedButtonCounts[i]
            if c > 0 {
                counts[dualSenseButtonNames[i]] = c
                lockedButtonCounts[i] = 0
            }
        }
        let lMeters = lockedLeftMeters
        let rMeters = lockedRightMeters
        lockedLeftMeters = 0
        lockedRightMeters = 0
        lock.unlock()
        return InputDelta(buttonCounts: counts, leftStickMeters: lMeters, rightStickMeters: rMeters)
    }

    func latestParsedBattery() -> (percent: Int, state: GCDeviceBattery.State, rawByte: UInt8)? {
        lock.lock()
        let rawOpt = latestStatusByte
        let ts = latestStatusTime
        lock.unlock()

        guard let status0 = rawOpt, (CFAbsoluteTimeGetCurrent() - ts) < 10.0 else {
            return nil
        }

        let chargingStatus = (status0 >> 4) & 0x0F
        let level = Int(status0 & 0x0F)
        switch chargingStatus {
        case 0x0:
            return (min(level * 10 + 5, 100), .discharging, status0)
        case 0x1:
            return (min(level * 10 + 5, 100), .charging, status0)
        case 0x2:
            return (100, .full, status0)
        default:
            return nil
        }
    }

    private func readFeatureDiagnostics(device: IOHIDDevice) {
        var fw = [UInt8](repeating: 0, count: 64)
        var fwLen = fw.count
        guard IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 0x20, &fw, &fwLen) == kIOReturnSuccess,
              fwLen >= 46 else {
            return
        }
        let buildDate = String(bytes: fw[1..<12].prefix(while: { $0 != 0 }), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let buildTime = String(bytes: fw[12..<20].prefix(while: { $0 != 0 }), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hwInfo = UInt32(fw[24]) | (UInt32(fw[25]) << 8) | (UInt32(fw[26]) << 16) | (UInt32(fw[27]) << 24)
        let fwVer = UInt16(fw[44]) | (UInt16(fw[45]) << 8)

        var btMAC: String?
        var macBuf = [UInt8](repeating: 0, count: 20)
        var macLen = macBuf.count
        if IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 0x09, &macBuf, &macLen) == kIOReturnSuccess,
           macLen >= 7 {
            btMAC = (1...6).reversed().map { String(format: "%02X", macBuf[$0]) }.joined(separator: ":")
        }

        let diag = HardwareDiagnostics(
            firmwareVersionHex: String(format: "0x%04X", fwVer),
            buildDate: buildDate,
            buildTime: buildTime,
            hardwareInfoHex: String(format: "0x%08X", hwInfo),
            bluetoothMAC: btMAC,
            fromCache: false
        )

        lock.lock()
        latestHardware = diag
        lock.unlock()

        if let encoded = try? JSONEncoder().encode(diag) {
            UserDefaults.standard.set(encoded, forKey: Self.cacheKey)
        }
    }

    private func handleDeviceMatched(_ device: IOHIDDevice) {
        let key = Unmanaged.passUnretained(device).toOpaque()
        let transport = (IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String) ?? ""
        let pid = IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 128)

        lock.lock()
        if let existing = devices[key] {
            existing.buffer.deallocate()
        }
        devices[key] = DeviceEntry(device: device, buffer: buf, transport: transport, productID: pid)
        lock.unlock()

        readFeatureDiagnostics(device: device)
        triggerExtendedReadAsync()

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(
            device,
            buf,
            128,
            { ctx, _, _, _, reportID, report, reportLength in
                guard let ctx else { return }
                let monitor = Unmanaged<DualSenseHIDMonitor>.fromOpaque(ctx).takeUnretainedValue()
                monitor.handleInputReport(reportID: reportID, report: report, reportLength: reportLength)
            },
            selfPtr
        )
    }

    private func handleDeviceRemoved(_ device: IOHIDDevice) {
        let key = Unmanaged.passUnretained(device).toOpaque()
        var resetThreadState = false
        lock.lock()
        if let entry = devices.removeValue(forKey: key) {
            IOHIDDeviceRegisterInputReportCallback(device, entry.buffer, 0, nil, nil)
            entry.buffer.deallocate()
        }
        if devices.isEmpty {
            latestStatusByte = nil
            latestStatusTime = 0
            lastInputTime = 0
            lastAdaptiveTriggerTime = 0
            latestHardware = nil
            latestSticks = nil
            latestExtendedFactory = nil
            latestTelemetry = nil
            resetThreadState = true
        }
        lock.unlock()

        if resetThreadState {
            lastSampledTime = 0
            prevButtonMask = 0
            pendingButtonCounts = [Int](repeating: 0, count: 19)
            pendingNewPress = false
            prevSticks = nil
            pendingLeftMeters = 0
            pendingRightMeters = 0
        }
    }

    private func handleInputReport(reportID: UInt32, report: UnsafeMutablePointer<UInt8>, reportLength: CFIndex) {
        let base: Int
        let status0: UInt8
        if reportID == 0x01 && reportLength == 64 {
            base = 1
            status0 = report[53]
        } else if reportID == 0x31 && reportLength >= 55 {
            base = 2
            status0 = report[54]
        } else {
            return
        }

        // Fast 250Hz edge detection (HID thread local only, zero locking)
        let b0 = report[base + 7]
        let b1 = report[base + 8]
        let b2 = report[base + 9]
        let hat = b0 & 0x0F
        var mask: UInt32 = 0
        if hat == 0 || hat == 1 || hat == 7 { mask |= (1 << 0) }
        if hat == 3 || hat == 4 || hat == 5 { mask |= (1 << 1) }
        if hat == 5 || hat == 6 || hat == 7 { mask |= (1 << 2) }
        if hat == 1 || hat == 2 || hat == 3 { mask |= (1 << 3) }
        if (b0 & 0x10) != 0 { mask |= (1 << 4) }
        if (b0 & 0x20) != 0 { mask |= (1 << 5) }
        if (b0 & 0x40) != 0 { mask |= (1 << 6) }
        if (b0 & 0x80) != 0 { mask |= (1 << 7) }
        if (b1 & 0x01) != 0 { mask |= (1 << 8) }
        if (b1 & 0x02) != 0 { mask |= (1 << 9) }
        if (b1 & 0x04) != 0 { mask |= (1 << 10) }
        if (b1 & 0x08) != 0 { mask |= (1 << 11) }
        if (b1 & 0x10) != 0 { mask |= (1 << 12) }
        if (b1 & 0x20) != 0 { mask |= (1 << 13) }
        if (b1 & 0x40) != 0 { mask |= (1 << 14) }
        if (b1 & 0x80) != 0 { mask |= (1 << 15) }
        if (b2 & 0x01) != 0 { mask |= (1 << 16) }
        if (b2 & 0x02) != 0 { mask |= (1 << 17) }
        if (b2 & 0x04) != 0 { mask |= (1 << 18) }

        let newlyPressed = mask & ~prevButtonMask
        prevButtonMask = mask
        if newlyPressed != 0 {
            pendingNewPress = true
            var rem = newlyPressed
            while rem != 0 {
                let bit = rem.trailingZeroBitCount
                if bit < 19 {
                    pendingButtonCounts[bit] += 1
                }
                rem &= (rem - 1)
            }
        }

        // Update live snapshot at full 250Hz HID report rate; only throttle travel calculation to 20Hz
        let now = CFAbsoluteTimeGetCurrent()

        let lx = Int(report[base + 0])
        let ly = Int(report[base + 1])
        let rx = Int(report[base + 2])
        let ry = Int(report[base + 3])
        let l2 = Int(report[base + 4])
        let r2 = Int(report[base + 5])

        if now - lastSampledTime >= 0.05 {
            lastSampledTime = now
            if let prev = prevSticks {
                let dl = hypot(Double(lx - prev.lx), Double(ly - prev.ly))
                if dl > 4.0 {
                    pendingLeftMeters += dl * 0.00009375
                }
                let dr = hypot(Double(rx - prev.rx), Double(ry - prev.ry))
                if dr > 4.0 {
                    pendingRightMeters += dr * 0.00009375
                }
            }
            prevSticks = (lx, ly, rx, ry)
        }

        let seqNum = report[base + 6]
        let gyroPitch = Int16(bitPattern: UInt16(report[base + 15]) | (UInt16(report[base + 16]) << 8))
        let gyroYaw = Int16(bitPattern: UInt16(report[base + 17]) | (UInt16(report[base + 18]) << 8))
        let gyroRoll = Int16(bitPattern: UInt16(report[base + 19]) | (UInt16(report[base + 20]) << 8))
        let accelX = Int16(bitPattern: UInt16(report[base + 21]) | (UInt16(report[base + 22]) << 8))
        let accelY = Int16(bitPattern: UInt16(report[base + 23]) | (UInt16(report[base + 24]) << 8))
        let accelZ = Int16(bitPattern: UInt16(report[base + 25]) | (UInt16(report[base + 26]) << 8))
        let motionTemp = Int8(bitPattern: report[base + 31])

        let t1Raw = report[base + 32]
        let touch1Active = (t1Raw & 0x80) == 0
        let touch1ID = Int(t1Raw & 0x7F)
        let touch1X = ((Int(report[base + 34]) & 0x0F) << 8) | Int(report[base + 33])
        let touch1Y = (Int(report[base + 35]) << 4) | (Int(report[base + 34]) >> 4)

        let t2Raw = report[base + 36]
        let touch2Active = (t2Raw & 0x80) == 0
        let touch2ID = Int(t2Raw & 0x7F)
        let touch2X = ((Int(report[base + 38]) & 0x0F) << 8) | Int(report[base + 37])
        let touch2Y = (Int(report[base + 39]) << 4) | (Int(report[base + 38]) >> 4)

        let atStatus0 = report[base + 41]
        let atStatus1 = report[base + 42]
        let headphoneConnected: Bool
        let micConnected: Bool
        if reportLength > base + 53 {
            let status1 = report[base + 53]
            headphoneConnected = (status1 & 0x01) != 0
            micConnected = (status1 & 0x02) != 0
        } else {
            headphoneConnected = false
            micConnected = false
        }

        let sticksActive = abs(lx - 128) > 28
            || abs(ly - 128) > 28
            || abs(rx - 128) > 28
            || abs(ry - 128) > 28
        let triggersActive = l2 > 18 || r2 > 18
        let touchActive = touch1Active || touch2Active
        let hasInput = pendingNewPress || mask != 0 || sticksActive || triggersActive || touchActive
        let adaptiveActive = (atStatus0 >> 4) != 0 || (atStatus1 >> 4) != 0
        let stickSnapshot = LiveStickSnapshot(
            lx: lx,
            ly: ly,
            rx: rx,
            ry: ry,
            l2: l2,
            r2: r2,
            rawStatusByte: status0,
            adaptiveTriggerActive: adaptiveActive,
            buttonMask: mask,
            seqNum: seqNum,
            gyroPitch: gyroPitch,
            gyroYaw: gyroYaw,
            gyroRoll: gyroRoll,
            accelX: accelX,
            accelY: accelY,
            accelZ: accelZ,
            motionTemp: motionTemp,
            touch1Active: touch1Active,
            touch1ID: touch1ID,
            touch1X: touch1X,
            touch1Y: touch1Y,
            touch2Active: touch2Active,
            touch2ID: touch2ID,
            touch2X: touch2X,
            touch2Y: touch2Y,
            atStatus0: atStatus0,
            atStatus1: atStatus1,
            headphoneConnected: headphoneConnected,
            micConnected: micConnected
        )

        lock.lock()
        latestStatusByte = status0
        latestStatusTime = now
        latestSticks = stickSnapshot
        if hasInput {
            lastInputTime = now
        }
        if adaptiveActive {
            lastAdaptiveTriggerTime = now
        }
        if pendingNewPress {
            for i in 0..<19 where pendingButtonCounts[i] > 0 {
                lockedButtonCounts[i] += pendingButtonCounts[i]
                pendingButtonCounts[i] = 0
            }
            pendingNewPress = false
        }
        if pendingLeftMeters > 0 {
            lockedLeftMeters += pendingLeftMeters
            pendingLeftMeters = 0
        }
        if pendingRightMeters > 0 {
            lockedRightMeters += pendingRightMeters
            pendingRightMeters = 0
        }
        lock.unlock()
    }

    private func runHIDLoop() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matchList: [[String: Any]] = [
            [kIOHIDVendorIDKey: 0x054C, kIOHIDProductIDKey: 0x0CE6],
            [kIOHIDVendorIDKey: 0x054C, kIOHIDProductIDKey: 0x0DF2]
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matchList as CFArray)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(
            manager,
            { ctx, _, _, device in
                guard let ctx else { return }
                let monitor = Unmanaged<DualSenseHIDMonitor>.fromOpaque(ctx).takeUnretainedValue()
                monitor.handleDeviceMatched(device)
            },
            selfPtr
        )
        IOHIDManagerRegisterDeviceRemovalCallback(
            manager,
            { ctx, _, _, device in
                guard let ctx else { return }
                let monitor = Unmanaged<DualSenseHIDMonitor>.fromOpaque(ctx).takeUnretainedValue()
                monitor.handleDeviceRemoved(device)
            },
            selfPtr
        )

        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        CFRunLoopRun()
    }
}

// MARK: - Sony Hardware & USB Power Helper

private struct SonyHardwareInfo {
    let transports: [String]
    let productID: Int?
    let usbPowerAllocationmA: Int?

    var localizedTransport: String {
        if transports.contains(where: { $0.localizedCaseInsensitiveContains("USB") }) {
            return "USB 有线"
        }
        if transports.contains(where: { $0.localizedCaseInsensitiveContains("Bluetooth") }) {
            return "蓝牙"
        }
        return "已连接"
    }
}

private func querySonyHardwareInfo(hidMonitor: DualSenseHIDMonitor) -> SonyHardwareInfo {
    let cached = hidMonitor.currentTransportAndPID()
    let transports = cached.transports
    var productID = cached.productID
    var usbPowermA: Int?

    var iter: io_iterator_t = 0
    if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iter) == KERN_SUCCESS {
        defer { IOObjectRelease(iter) }
        var service = IOIteratorNext(iter)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iter)
            }
            if let vid = IORegistryEntryCreateCFProperty(service, "idVendor" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int,
               vid == 0x054C {
                if productID == nil,
                   let pid = IORegistryEntryCreateCFProperty(service, "idProduct" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int {
                    productID = pid
                }
                if usbPowermA == nil,
                   let alloc = IORegistryEntryCreateCFProperty(service, "UsbPowerSinkAllocation" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int {
                    usbPowermA = alloc
                }
            }
        }
    }

    return SonyHardwareInfo(
        transports: transports,
        productID: productID,
        usbPowerAllocationmA: usbPowermA
    )
}

private func ratedCapacitymAh(productID: Int?, category: String) -> Int? {
    if let pid = productID {
        switch pid {
        case 0x0CE6: return 1560 // DualSense
        case 0x0DF2: return 1050 // DualSense Edge
        case 0x05C4, 0x09CC: return 1000 // DualShock 4
        default: break
        }
    }
    if category.localizedCaseInsensitiveContains("DualSense") {
        return 1560
    }
    return nil
}

private func formatDurationRange(minMinutes: Double, maxMinutes: Double) -> String {
    let lo = max(1, minMinutes)
    let hi = max(lo, maxMinutes)
    if hi < 60 {
        let loInt = Int(round(lo))
        let hiInt = Int(round(hi))
        return loInt == hiInt ? "约 \(loInt) 分钟" : "约 \(loInt)–\(hiInt) 分钟"
    }
    func fmtHour(_ mins: Double) -> String {
        let hrs = (mins / 60.0 * 10.0).rounded() / 10.0
        if abs(hrs.rounded() - hrs) < 0.05 {
            return "\(Int(hrs.rounded()))"
        }
        return String(format: "%.1f", hrs)
    }
    let loStr = fmtHour(lo)
    let hiStr = fmtHour(hi)
    return loStr == hiStr ? "约 \(loStr) 小时" : "约 \(loStr)–\(hiStr) 小时"
}

private func estimateChargeText(
    percent: Int?,
    state: GCDeviceBattery.State,
    ratedmAh: Int?,
    usbPowermA: Int?
) -> String? {
    guard state == .charging, let pct = percent, pct < 100 else { return nil }
    let capacityScale = Double(ratedmAh ?? 1560) / 1560.0
    let effectiveMA = Double(min(1000, max(500, usbPowermA ?? 500)))
    let speedScale = 500.0 / effectiveMA

    let bulkPct = Double(max(0, 80 - pct))
    let tricklePct = Double(min(20, max(0, 100 - pct)))
    let baseMinutes = (bulkPct * 1.8 + tricklePct * 3.0) * capacityScale * speedScale
    let minEst = max(5.0, baseMinutes * 0.85)
    let maxEst = max(minEst + 2.0, baseMinutes * 1.20)
    return formatDurationRange(minMinutes: minEst, maxMinutes: maxEst)
}

private func estimateWirelessText(
    percent: Int?,
    ratedmAh: Int?,
    learnedMinsPer10Pct: Double?,
    lightMode: LightMode,
    brightness: Double,
    adaptiveTriggerActive: Bool = false
) -> String? {
    guard let pct = percent else { return nil }
    if pct == 0 {
        return "即将耗尽"
    }
    let fullMinutes: Double
    let lowFactor: Double
    let highFactor: Double
    if let learned = learnedMinsPer10Pct {
        fullMinutes = learned * 10.0
        lowFactor = 0.90
        highFactor = 1.10
    } else {
        let defaultBase: Double
        switch ratedmAh {
        case 1050: defaultBase = 330.0
        case 1000: defaultBase = 360.0
        default: defaultBase = 480.0
        }
        let lightFactor: Double
        if lightMode == .off {
            lightFactor = 1.05
        } else if (lightMode == .solid || lightMode == .breathing || lightMode == .rainbow) && brightness >= 0.7 {
            lightFactor = 0.92
        } else {
            lightFactor = 1.0
        }
        let triggerFactor = adaptiveTriggerActive ? 0.88 : 1.0
        fullMinutes = defaultBase * lightFactor * triggerFactor
        lowFactor = 0.85
        highFactor = 1.15
    }
    let remaining = fullMinutes * (Double(pct) / 100.0)
    return formatDurationRange(minMinutes: remaining * lowFactor, maxMinutes: remaining * highFactor)
}

// MARK: - CLI Probe

if CommandLine.arguments.contains("--probe") {
    let probeHID = DualSenseHIDMonitor()
    probeHID.start()
    GCController.shouldMonitorBackgroundEvents = true
    GCController.startWirelessControllerDiscovery {}
    RunLoop.main.run(until: Date().addingTimeInterval(1.5))

    let extGroup = DispatchGroup()
    extGroup.enter()
    probeHID.refreshExtendedDiagnostics {
        extGroup.leave()
    }
    _ = extGroup.wait(timeout: .now() + 2.0)

    let hw = querySonyHardwareInfo(hidMonitor: probeHID)
    let rawParsed = probeHID.latestParsedBattery()
    let rawHex = rawParsed.map { String(format: "0x%02X", $0.rawByte) } ?? "nil"
    let transportLabel = hw.localizedTransport
    let controllers = GCController.controllers()
    print("COUNT: \(controllers.count)")
    for c in controllers {
        let name = c.vendorName ?? c.productCategory
        let isDualSense = c.extendedGamepad is GCDualSenseGamepad
            || c.productCategory.localizedCaseInsensitiveContains("DualSense")
            || name.localizedCaseInsensitiveContains("DualSense")
        let pctOpt: Int?
        let state: GCDeviceBattery.State
        if isDualSense, let parsed = rawParsed {
            pctOpt = parsed.percent
            state = parsed.state
        } else {
            pctOpt = c.battery.flatMap { $0.batteryLevel >= 0 ? min(100, max(0, Int(round($0.batteryLevel * 100)))) : nil }
            state = c.battery?.batteryState ?? .unknown
        }
        let hasLight = c.light != nil
        let ratedmAh = ratedCapacitymAh(productID: hw.productID, category: c.productCategory)
        let diag = probeHID.latestHardwareDiagnostics()
        let sticks = probeHID.latestLiveSticks()
        let stickStr = sticks.map { "(\($0.lx),\($0.ly),\($0.rx),\($0.ry))" } ?? "nil"
        let factory = probeHID.latestExtendedFactoryInfo()
        let tel = probeHID.latestTelemetrySnapshot()
        let chargeEst = estimateChargeText(percent: pctOpt, state: state, ratedmAh: ratedmAh, usbPowermA: hw.usbPowerAllocationmA) ?? "nil"
        let wirelessEst = estimateWirelessText(
            percent: pctOpt,
            ratedmAh: ratedmAh,
            learnedMinsPer10Pct: nil,
            lightMode: .system,
            brightness: 0.8,
            adaptiveTriggerActive: probeHID.isAdaptiveTriggerRecentlyActive()
        ) ?? "nil"
        let isUSB = transportLabel == "USB 有线"
        let probeActivity: ActivityState = isUSB ? .usbIdle : .wirelessIdle
        let statsPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DS5Bar/stats.json").path
        let mvStr = factory?.batteryVoltageMV.map(String.init) ?? "nil"
        let snStr = factory?.serialNumber ?? "nil"
        let boardStr = factory?.boardVersion ?? "nil"
        let colorStr = factory?.colorName ?? "nil"
        let nvramAct = tel.map { String($0.totalActiveTimeSec) } ?? "nil"
        let nvramChg = tel.map { String($0.batteryChargeCount) } ?? "nil"
        let nvramCross = tel?.buttons.first(where: { $0.id == "buttonCross" }).map { String($0.count) } ?? "nil"
        print("CONTROLLER: name=\(name) | category=\(c.productCategory) | rawHID=\(rawHex) | battery=\(pctOpt.map { "\($0)%" } ?? "nil") | state=\(state.rawValue) | hasLight=\(hasLight) | transport=\(transportLabel) (\(hw.transports.joined(separator: ","))) | pid=\(hw.productID.map(String.init) ?? "nil") | ratedmAh=\(ratedmAh.map(String.init) ?? "nil") | usbPowermA=\(hw.usbPowerAllocationmA.map(String.init) ?? "nil") | chargeEst=\(chargeEst) | wirelessEst=\(wirelessEst) | activityState=\(probeActivity.rawValue) | fwVer=\(diag?.firmwareVersionHex ?? "nil") | fwDate=\(diag?.buildDate ?? "nil") | hwInfo=\(diag?.hardwareInfoHex ?? "nil") | btMac=\(diag?.bluetoothMAC ?? "nil") | sticks=\(stickStr) | voltage_mV=\(mvStr) | sn=\(snStr) | board=\(boardStr) | color=\(colorStr) | nvramActiveSec=\(nvramAct) | nvramChargeCnt=\(nvramChg) | nvramCrossCnt=\(nvramCross) | statsPath=\(statsPath)")
    }
    exit(0)
}

// Single-instance check
if let bundleID = Bundle.main.bundleIdentifier {
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        .filter { $0 != NSRunningApplication.current }
    if !others.isEmpty {
        exit(0)
    }
}

// MARK: - Models & Presets

enum AppAppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

enum AppUIStyle: String, CaseIterable, Identifiable {
    case liquidGlass
    case frostedGlass

    var id: String { rawValue }

    var title: String {
        switch self {
        case .liquidGlass: return "液态玻璃"
        case .frostedGlass: return "经典毛玻璃"
        }
    }
}

// MARK: - Dual-Style Surface & Liquid Glass Helpers

struct DS5CardSurfaceModifier: ViewModifier {
    let style: AppUIStyle
    let cornerRadius: CGFloat
    let classicRadius: CGFloat
    let tint: Color?
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        switch style {
        case .frostedGlass:
            let shape = RoundedRectangle(cornerRadius: classicRadius, style: .continuous)
            if let tint {
                content
                    .background(shape.fill(tint.opacity(0.08)))
                    .overlay(shape.strokeBorder(tint.opacity(0.28), lineWidth: 0.6))
            } else {
                content.background(shape.fill(Color.primary.opacity(0.04)))
            }
        case .liquidGlass:
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            let isDark = colorScheme == .dark
            let topBorder = isDark ? Color.white.opacity(0.22) : Color.white.opacity(0.72)
            let bottomBorder = isDark ? Color.primary.opacity(0.06) : Color.primary.opacity(0.08)
            content
                .background(
                    shape
                        .fill(.ultraThinMaterial)
                        .overlay(tint.map { shape.fill($0.opacity(0.08)) })
                )
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [tint?.opacity(0.45) ?? topBorder, bottomBorder],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
                )
                .shadow(
                    color: Color.black.opacity(isDark ? 0.22 : 0.06),
                    radius: 6,
                    y: 2
                )
        }
    }
}

struct DS5GlassChipModifier: ViewModifier {
    let style: AppUIStyle
    let selected: Bool
    let tint: Color
    let classicRadius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        switch style {
        case .frostedGlass:
            content
                .background(
                    RoundedRectangle(cornerRadius: classicRadius, style: .continuous)
                        .fill(selected ? tint.opacity(0.22) : Color.primary.opacity(0.055))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: classicRadius, style: .continuous)
                        .strokeBorder(selected ? tint.opacity(0.75) : Color.clear, lineWidth: 1)
                )
                .foregroundColor(selected ? tint : .primary)
        case .liquidGlass:
            if #available(macOS 26.0, *) {
                content
                    .foregroundColor(selected ? tint : .primary)
                    .glassEffect(
                        selected ? .regular.tint(tint.opacity(0.32)).interactive() : .regular.interactive(),
                        in: Capsule()
                    )
            } else {
                let isDark = colorScheme == .dark
                content
                    .foregroundColor(selected ? tint : .primary)
                    .background(
                        Capsule()
                            .fill(.ultraThinMaterial)
                            .overlay(selected ? Capsule().fill(tint.opacity(0.22)) : nil)
                    )
                    .overlay(
                        Capsule().strokeBorder(selected ? tint.opacity(0.6) : Color.white.opacity(isDark ? 0.16 : 0.5), lineWidth: 0.7)
                    )
            }
        }
    }
}

struct DS5GlassActionModifier: ViewModifier {
    let style: AppUIStyle
    let tint: Color?
    let cornerRadius: CGFloat
    let classicRadius: CGFloat
    let capsule: Bool
    @Environment(\.colorScheme) private var colorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        switch style {
        case .frostedGlass:
            let base = tint ?? Color.primary
            if capsule {
                content
                    .background(Capsule().fill(base.opacity(tint != nil ? 0.12 : 0.07)))
                    .overlay(Capsule().strokeBorder(tint?.opacity(0.32) ?? Color.primary.opacity(0.12), lineWidth: 0.8))
            } else {
                content
                    .background(
                        RoundedRectangle(cornerRadius: classicRadius, style: .continuous)
                            .fill(base.opacity(tint != nil ? 0.11 : 0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: classicRadius, style: .continuous)
                            .strokeBorder(tint?.opacity(0.32) ?? Color.primary.opacity(0.10), lineWidth: 0.8)
                    )
            }
        case .liquidGlass:
            if #available(macOS 26.0, *) {
                let g: Glass = {
                    if let tint {
                        return .regular.tint(tint.opacity(0.24)).interactive()
                    } else {
                        return .regular.interactive()
                    }
                }()
                if capsule {
                    content.glassEffect(g, in: Capsule())
                } else {
                    content.glassEffect(g, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                }
            } else {
                let isDark = colorScheme == .dark
                let border = tint?.opacity(0.42) ?? Color.white.opacity(isDark ? 0.18 : 0.55)
                if capsule {
                    content
                        .background(Capsule().fill(.ultraThinMaterial))
                        .overlay(tint.map { Capsule().fill($0.opacity(0.16)) })
                        .overlay(Capsule().strokeBorder(border, lineWidth: 0.75))
                } else {
                    let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    content
                        .background(shape.fill(.ultraThinMaterial))
                        .overlay(tint.map { shape.fill($0.opacity(0.16)) })
                        .overlay(shape.strokeBorder(border, lineWidth: 0.75))
                }
            }
        }
    }
}

struct DS5GlassGroup<Content: View>: View {
    let style: AppUIStyle
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        if style == .liquidGlass {
            if #available(macOS 26.0, *) {
                GlassEffectContainer(spacing: spacing) {
                    content()
                }
            } else {
                content()
            }
        } else {
            content()
        }
    }
}

extension View {
    func ds5CardSurface(style: AppUIStyle, cornerRadius: CGFloat = 14, classicRadius: CGFloat = 10, tint: Color? = nil) -> some View {
        modifier(DS5CardSurfaceModifier(style: style, cornerRadius: cornerRadius, classicRadius: classicRadius, tint: tint))
    }

    func ds5GlassChip(style: AppUIStyle, selected: Bool, tint: Color = .accentColor, classicRadius: CGFloat = 6) -> some View {
        modifier(DS5GlassChipModifier(style: style, selected: selected, tint: tint, classicRadius: classicRadius))
    }

    func ds5GlassAction(style: AppUIStyle, tint: Color? = nil, cornerRadius: CGFloat = 12, classicRadius: CGFloat = 9, capsule: Bool = false) -> some View {
        modifier(DS5GlassActionModifier(style: style, tint: tint, cornerRadius: cornerRadius, classicRadius: classicRadius, capsule: capsule))
    }
}

enum LightMode: String, CaseIterable, Identifiable {
    case system
    case solid
    case breathing
    case rainbow
    case battery
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "默认"
        case .solid: return "常亮"
        case .breathing: return "呼吸"
        case .rainbow: return "彩虹"
        case .battery: return "电量"
        case .off: return "关闭"
        }
    }
}

struct RGBColor: Equatable {
    let r: Float
    let g: Float
    let b: Float

    var swiftUIColor: Color {
        Color(red: Double(r), green: Double(g), blue: Double(b))
    }

    func scaled(by factor: Float) -> GCColor {
        let f = max(0, min(1, factor))
        return GCColor(red: r * f, green: g * f, blue: b * f)
    }

    static func fromHue(_ hue: Double) -> RGBColor {
        let h = ((hue.truncatingRemainder(dividingBy: 1.0)) + 1.0).truncatingRemainder(dividingBy: 1.0) * 6.0
        let x = Float(1.0 - abs(h.truncatingRemainder(dividingBy: 2.0) - 1.0))
        switch Int(h) {
        case 0: return RGBColor(r: 1, g: x, b: 0)
        case 1: return RGBColor(r: x, g: 1, b: 0)
        case 2: return RGBColor(r: 0, g: 1, b: x)
        case 3: return RGBColor(r: 0, g: x, b: 1)
        case 4: return RGBColor(r: x, g: 0, b: 1)
        default: return RGBColor(r: 1, g: 0, b: x)
        }
    }
}

struct PresetColor: Identifiable {
    let id: Int
    let name: String
    let rgb: RGBColor
}

private let lightPresets: [PresetColor] = [
    PresetColor(id: 0, name: "PlayStation 蓝", rgb: RGBColor(r: 0.0, g: 0.27, b: 1.0)),
    PresetColor(id: 1, name: "冰川白", rgb: RGBColor(r: 0.90, g: 0.94, b: 1.0)),
    PresetColor(id: 2, name: "赛博紫", rgb: RGBColor(r: 0.61, g: 0.19, b: 1.0)),
    PresetColor(id: 3, name: "霓虹粉", rgb: RGBColor(r: 1.0, g: 0.16, b: 0.52)),
    PresetColor(id: 4, name: "翡翠绿", rgb: RGBColor(r: 0.0, g: 0.90, b: 0.46)),
    PresetColor(id: 5, name: "琥珀橙", rgb: RGBColor(r: 1.0, g: 0.48, b: 0.0)),
    PresetColor(id: 6, name: "烈焰红", rgb: RGBColor(r: 1.0, g: 0.12, b: 0.12)),
]

private let rainbowSpectrum: [Color] = [
    Color(hue: 0.0, saturation: 1, brightness: 1),
    Color(hue: 0.17, saturation: 1, brightness: 1),
    Color(hue: 0.33, saturation: 1, brightness: 1),
    Color(hue: 0.50, saturation: 1, brightness: 1),
    Color(hue: 0.67, saturation: 1, brightness: 1),
    Color(hue: 0.83, saturation: 1, brightness: 1),
    Color(hue: 1.0, saturation: 1, brightness: 1),
]

enum ActivityState: String {
    case wirelessPlaying
    case wirelessIdle
    case usbPlaying
    case usbIdle

    func label(batteryState: GCDeviceBattery.State, activeAppName: String?) -> String {
        switch self {
        case .wirelessPlaying:
            if let app = activeAppName, !app.isEmpty {
                return "蓝牙 · 游戏中 (\(app))"
            }
            return "蓝牙 · 游戏中"
        case .wirelessIdle:
            return "蓝牙 · 空置"
        case .usbPlaying:
            if let app = activeAppName, !app.isEmpty {
                return "USB 有线 · 游戏中 (\(app))"
            }
            return "USB 有线 · 游戏中"
        case .usbIdle:
            return batteryState == .charging ? "USB 有线 · 空连充电" : "USB 有线 · 已充满空置"
        }
    }
}

struct DrainSample: Codable, Identifiable {
    let id: UUID
    let timestamp: Date
    let gameName: String
    let lightModeRaw: String
    let brightnessPct: Int
    let minutesPer10Pct: Double
    let adaptiveTriggerUsed: Bool

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        gameName: String,
        lightModeRaw: String,
        brightnessPct: Int,
        minutesPer10Pct: Double,
        adaptiveTriggerUsed: Bool
    ) {
        self.id = id
        self.timestamp = timestamp
        self.gameName = gameName
        self.lightModeRaw = lightModeRaw
        self.brightnessPct = brightnessPct
        self.minutesPer10Pct = minutesPer10Pct
        self.adaptiveTriggerUsed = adaptiveTriggerUsed
    }

    var lightModeTitle: String {
        LightMode(rawValue: lightModeRaw)?.title ?? lightModeRaw
    }
}

struct PlaySession: Codable, Identifiable {
    let id: UUID
    let startTime: Date
    var endTime: Date
    let gameName: String
    let transport: String
    let startBatteryPct: Int?
    var endBatteryPct: Int?
    var durationSeconds: Double
    var estimatedWh: Double
    var buttonCounts: [String: Int]
    var leftStickMeters: Double
    var rightStickMeters: Double
    var lightModeRaw: String
    var brightnessPct: Int
    var adaptiveTriggerUsed: Bool
    var hapticActiveSeconds: Double = 0
    var adaptiveTriggerSeconds: Double = 0
    var startVoltageMV: Int? = nil
    var endVoltageMV: Int? = nil

    enum CodingKeys: String, CodingKey {
        case id, startTime, endTime, gameName, transport
        case startBatteryPct, endBatteryPct, durationSeconds, estimatedWh
        case buttonCounts, leftStickMeters, rightStickMeters
        case lightModeRaw, brightnessPct, adaptiveTriggerUsed
        case hapticActiveSeconds, adaptiveTriggerSeconds
        case startVoltageMV, endVoltageMV
    }

    init(
        id: UUID,
        startTime: Date,
        endTime: Date,
        gameName: String,
        transport: String,
        startBatteryPct: Int?,
        endBatteryPct: Int?,
        durationSeconds: Double,
        estimatedWh: Double,
        buttonCounts: [String: Int],
        leftStickMeters: Double,
        rightStickMeters: Double,
        lightModeRaw: String,
        brightnessPct: Int,
        adaptiveTriggerUsed: Bool,
        hapticActiveSeconds: Double = 0,
        adaptiveTriggerSeconds: Double = 0,
        startVoltageMV: Int? = nil,
        endVoltageMV: Int? = nil
    ) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.gameName = gameName
        self.transport = transport
        self.startBatteryPct = startBatteryPct
        self.endBatteryPct = endBatteryPct
        self.durationSeconds = durationSeconds
        self.estimatedWh = estimatedWh
        self.buttonCounts = buttonCounts
        self.leftStickMeters = leftStickMeters
        self.rightStickMeters = rightStickMeters
        self.lightModeRaw = lightModeRaw
        self.brightnessPct = brightnessPct
        self.adaptiveTriggerUsed = adaptiveTriggerUsed
        self.hapticActiveSeconds = hapticActiveSeconds
        self.adaptiveTriggerSeconds = adaptiveTriggerSeconds
        self.startVoltageMV = startVoltageMV
        self.endVoltageMV = endVoltageMV
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        startTime = try c.decode(Date.self, forKey: .startTime)
        endTime = try c.decode(Date.self, forKey: .endTime)
        gameName = try c.decode(String.self, forKey: .gameName)
        transport = try c.decode(String.self, forKey: .transport)
        startBatteryPct = try c.decodeIfPresent(Int.self, forKey: .startBatteryPct)
        endBatteryPct = try c.decodeIfPresent(Int.self, forKey: .endBatteryPct)
        durationSeconds = try c.decodeIfPresent(Double.self, forKey: .durationSeconds) ?? 0
        estimatedWh = try c.decodeIfPresent(Double.self, forKey: .estimatedWh) ?? 0
        buttonCounts = try c.decodeIfPresent([String: Int].self, forKey: .buttonCounts) ?? [:]
        leftStickMeters = try c.decodeIfPresent(Double.self, forKey: .leftStickMeters) ?? 0
        rightStickMeters = try c.decodeIfPresent(Double.self, forKey: .rightStickMeters) ?? 0
        lightModeRaw = try c.decodeIfPresent(String.self, forKey: .lightModeRaw) ?? LightMode.system.rawValue
        brightnessPct = try c.decodeIfPresent(Int.self, forKey: .brightnessPct) ?? 80
        adaptiveTriggerUsed = try c.decodeIfPresent(Bool.self, forKey: .adaptiveTriggerUsed) ?? false
        hapticActiveSeconds = try c.decodeIfPresent(Double.self, forKey: .hapticActiveSeconds) ?? 0
        adaptiveTriggerSeconds = try c.decodeIfPresent(Double.self, forKey: .adaptiveTriggerSeconds) ?? 0
        startVoltageMV = try c.decodeIfPresent(Int.self, forKey: .startVoltageMV)
        endVoltageMV = try c.decodeIfPresent(Int.self, forKey: .endVoltageMV)
    }

    var totalButtons: Int {
        buttonCounts.values.reduce(0, +)
    }

    var apm: Double {
        let mins = max(durationSeconds / 60.0, 1.0 / 60.0)
        return Double(totalButtons) / mins
    }

    var totalStickMeters: Double {
        leftStickMeters + rightStickMeters
    }

    var topButton: (name: String, count: Int)? {
        guard let best = buttonCounts.max(by: { $0.value < $1.value }), best.value > 0 else {
            return nil
        }
        return (best.key, best.value)
    }

    var lightModeTitle: String {
        LightMode(rawValue: lightModeRaw)?.title ?? lightModeRaw
    }
}

struct DailyUsage: Codable {
    var wirelessPlayingSeconds: Double = 0
    var wirelessIdleSeconds: Double = 0
    var usbPlayingSeconds: Double = 0
    var usbIdleSeconds: Double = 0
    var gameSeconds: [String: Double] = [:]
    var wirelessEstimatedWh: Double = 0
    var usbEstimatedWh: Double = 0
    var wirelessDroppedPct: Double = 0
    var lightModeSeconds: [String: Double] = [:]
    var buttonCounts: [String: Int] = [:]
    var leftStickMeters: Double = 0
    var rightStickMeters: Double = 0
    var hapticActiveSeconds: Double = 0
    var adaptiveTriggerSeconds: Double = 0
    var lightEstimatedWh: Double = 0
    var hapticEstimatedWh: Double = 0
    var triggerEstimatedWh: Double = 0

    enum CodingKeys: String, CodingKey {
        case wirelessPlayingSeconds
        case wirelessIdleSeconds
        case usbPlayingSeconds
        case usbIdleSeconds
        case gameSeconds
        case wirelessEstimatedWh
        case usbEstimatedWh
        case wirelessDroppedPct
        case lightModeSeconds
        case buttonCounts
        case leftStickMeters
        case rightStickMeters
        case hapticActiveSeconds
        case adaptiveTriggerSeconds
        case lightEstimatedWh
        case hapticEstimatedWh
        case triggerEstimatedWh
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        wirelessPlayingSeconds = try c.decodeIfPresent(Double.self, forKey: .wirelessPlayingSeconds) ?? 0
        wirelessIdleSeconds = try c.decodeIfPresent(Double.self, forKey: .wirelessIdleSeconds) ?? 0
        usbPlayingSeconds = try c.decodeIfPresent(Double.self, forKey: .usbPlayingSeconds) ?? 0
        usbIdleSeconds = try c.decodeIfPresent(Double.self, forKey: .usbIdleSeconds) ?? 0
        gameSeconds = try c.decodeIfPresent([String: Double].self, forKey: .gameSeconds) ?? [:]
        wirelessEstimatedWh = try c.decodeIfPresent(Double.self, forKey: .wirelessEstimatedWh) ?? 0
        usbEstimatedWh = try c.decodeIfPresent(Double.self, forKey: .usbEstimatedWh) ?? 0
        wirelessDroppedPct = try c.decodeIfPresent(Double.self, forKey: .wirelessDroppedPct) ?? 0
        lightModeSeconds = try c.decodeIfPresent([String: Double].self, forKey: .lightModeSeconds) ?? [:]
        buttonCounts = try c.decodeIfPresent([String: Int].self, forKey: .buttonCounts) ?? [:]
        leftStickMeters = try c.decodeIfPresent(Double.self, forKey: .leftStickMeters) ?? 0
        rightStickMeters = try c.decodeIfPresent(Double.self, forKey: .rightStickMeters) ?? 0
        hapticActiveSeconds = try c.decodeIfPresent(Double.self, forKey: .hapticActiveSeconds) ?? 0
        adaptiveTriggerSeconds = try c.decodeIfPresent(Double.self, forKey: .adaptiveTriggerSeconds) ?? 0
        lightEstimatedWh = try c.decodeIfPresent(Double.self, forKey: .lightEstimatedWh) ?? 0
        hapticEstimatedWh = try c.decodeIfPresent(Double.self, forKey: .hapticEstimatedWh) ?? 0
        triggerEstimatedWh = try c.decodeIfPresent(Double.self, forKey: .triggerEstimatedWh) ?? 0
    }

    var totalPlayingSeconds: Double {
        wirelessPlayingSeconds + usbPlayingSeconds
    }

    var totalIdleSeconds: Double {
        wirelessIdleSeconds + usbIdleSeconds
    }

    var totalEstimatedWh: Double {
        wirelessEstimatedWh + usbEstimatedWh
    }

    var totalButtons: Int {
        buttonCounts.values.reduce(0, +)
    }

    var totalStickMeters: Double {
        leftStickMeters + rightStickMeters
    }

    mutating func merge(_ other: DailyUsage) {
        wirelessPlayingSeconds += other.wirelessPlayingSeconds
        wirelessIdleSeconds += other.wirelessIdleSeconds
        usbPlayingSeconds += other.usbPlayingSeconds
        usbIdleSeconds += other.usbIdleSeconds
        wirelessEstimatedWh += other.wirelessEstimatedWh
        usbEstimatedWh += other.usbEstimatedWh
        wirelessDroppedPct += other.wirelessDroppedPct
        leftStickMeters += other.leftStickMeters
        rightStickMeters += other.rightStickMeters
        hapticActiveSeconds += other.hapticActiveSeconds
        adaptiveTriggerSeconds += other.adaptiveTriggerSeconds
        lightEstimatedWh += other.lightEstimatedWh
        hapticEstimatedWh += other.hapticEstimatedWh
        triggerEstimatedWh += other.triggerEstimatedWh
        for (game, secs) in other.gameSeconds {
            gameSeconds[game, default: 0] += secs
        }
        for (mode, secs) in other.lightModeSeconds {
            lightModeSeconds[mode, default: 0] += secs
        }
        for (btn, cnt) in other.buttonCounts {
            buttonCounts[btn, default: 0] += cnt
        }
    }
}

struct UsageStoreData: Codable {
    var days: [String: DailyUsage] = [:]
    var drainSamples: [DrainSample] = []
    var sessions: [PlaySession] = []

    enum CodingKeys: String, CodingKey {
        case days
        case drainSamples
        case sessions
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        days = try c.decodeIfPresent([String: DailyUsage].self, forKey: .days) ?? [:]
        drainSamples = try c.decodeIfPresent([DrainSample].self, forKey: .drainSamples) ?? []
        sessions = try c.decodeIfPresent([PlaySession].self, forKey: .sessions) ?? []
    }
}

enum EnergyEquivalents {
    static func formatWh(_ wh: Double) -> String {
        if wh < 10 {
            return String(format: "%.2f Wh", wh)
        }
        return String(format: "%.1f Wh", wh)
    }

    static func kwhText(_ totalWh: Double) -> String {
        let kwh = totalWh / 1000.0
        if kwh >= 0.1 {
            return String(format: "%.3f 度", kwh)
        }
        return String(format: "%.4f 度", kwh)
    }

    static func aaBatteriesText(_ totalWh: Double) -> String {
        let count = totalWh / 3.0
        if count < 1.0 {
            return String(format: "%.2f 节 5 号电池", count)
        }
        return String(format: "%.1f 节 5 号电池", count)
    }

    static func kettleText(_ totalWh: Double) -> String {
        let boiledML = totalWh * 9.1
        if boiledML < 1.0 {
            return String(format: "烧开 %.1f mL 热水", boiledML)
        }
        if boiledML < 1500.0 {
            return "烧开 \(Int(round(boiledML))) mL 热水"
        }
        return String(format: "烧开 %.1f 壶水 (1.5L)", boiledML / 1500.0)
    }

    static func fullCyclesText(_ totalWh: Double, ratedWh: Double = 5.7) -> String {
        let cycles = totalWh / max(1.0, ratedWh)
        if cycles < 1.0 {
            return String(format: "%.2f 次 DS5 满电", cycles)
        }
        return String(format: "%.1f 次 DS5 满电", cycles)
    }
}

enum StatsRange: String, CaseIterable, Identifiable {
    case today
    case week
    case all

    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: return "今日"
        case .week: return "近7天"
        case .all: return "累计"
        }
    }
}

func formatStatsDuration(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.rounded()))
    if total < 60 {
        return "\(total) 秒"
    }
    let mins = total / 60
    if mins < 60 {
        return "\(mins) 分钟"
    }
    let hrs = mins / 60
    let rem = mins % 60
    return rem == 0 ? "\(hrs) 小时" : "\(hrs) 小时 \(rem) 分"
}

@MainActor
final class UsageStatsStore: ObservableObject {
    @Published private(set) var data: UsageStoreData = UsageStoreData()
    @Published var statsRange: StatsRange = .today
    @Published var statsSubTab: Int = 0

    let fileURL: URL
    private var isDirty = false
    private var lastSavedAt: Date = .distantPast
    private let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        self.fileURL = appSupport.appendingPathComponent("DS5Bar/stats.json")
        load()
    }

    private func load() {
        guard let raw = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(UsageStoreData.self, from: raw) else {
            return
        }
        data = decoded
    }

    private func saveNow() {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let encoded = try? encoder.encode(data) {
            try? encoded.write(to: fileURL, options: .atomic)
            isDirty = false
            lastSavedAt = Date()
        }
    }

    func flush() {
        if isDirty || !FileManager.default.fileExists(atPath: fileURL.path) {
            saveNow()
        }
    }

    func record(
        state: ActivityState,
        seconds: Double,
        foregroundApp: String?,
        lightMode: LightMode,
        estimatedWh: Double,
        lightWh: Double,
        triggerWh: Double,
        inputDelta: InputDelta
    ) {
        guard seconds > 0 || !inputDelta.isEmpty else { return }
        let key = dayFormatter.string(from: Date())
        var day = data.days[key] ?? DailyUsage()
        switch state {
        case .wirelessPlaying:
            day.wirelessPlayingSeconds += seconds
            day.wirelessEstimatedWh += estimatedWh
        case .wirelessIdle:
            day.wirelessIdleSeconds += seconds
            day.wirelessEstimatedWh += estimatedWh
        case .usbPlaying:
            day.usbPlayingSeconds += seconds
            day.usbEstimatedWh += estimatedWh
        case .usbIdle:
            day.usbIdleSeconds += seconds
            day.usbEstimatedWh += estimatedWh
        }
        day.lightEstimatedWh += lightWh
        day.triggerEstimatedWh += triggerWh
        day.lightModeSeconds[lightMode.rawValue, default: 0] += seconds
        day.leftStickMeters += inputDelta.leftStickMeters
        day.rightStickMeters += inputDelta.rightStickMeters
        for (btn, cnt) in inputDelta.buttonCounts {
            day.buttonCounts[btn, default: 0] += cnt
        }
        if (state == .wirelessPlaying || state == .usbPlaying),
           let app = foregroundApp,
           !app.isEmpty,
           app != "DS5Bar" {
            day.gameSeconds[app, default: 0] += seconds
        }
        data.days[key] = day
        isDirty = true

        if !FileManager.default.fileExists(atPath: fileURL.path) || Date().timeIntervalSince(lastSavedAt) >= 15.0 {
            saveNow()
        }
    }

    func recordHardwareActuatorDelta(hapticSec: Double, triggerSec: Double, isUSB: Bool) {
        guard hapticSec > 0 || triggerSec > 0 else { return }
        let key = dayFormatter.string(from: Date())
        var day = data.days[key] ?? DailyUsage()
        let hapticWh = max(0, hapticSec) * 0.65 / 3600.0
        let triggerWh = max(0, triggerSec) * 0.35 / 3600.0
        day.hapticActiveSeconds += max(0, hapticSec)
        day.adaptiveTriggerSeconds += max(0, triggerSec)
        day.hapticEstimatedWh += hapticWh
        day.triggerEstimatedWh += triggerWh
        if isUSB {
            day.usbEstimatedWh += (hapticWh + triggerWh)
        } else {
            day.wirelessEstimatedWh += (hapticWh + triggerWh)
        }
        data.days[key] = day
        isDirty = true
    }

    func appendSession(_ session: PlaySession) {
        data.sessions.append(session)
        if data.sessions.count > 100 {
            data.sessions.removeFirst(data.sessions.count - 100)
        }
        isDirty = true
        saveNow()
    }

    func sessions(for range: StatsRange) -> [PlaySession] {
        let cal = Calendar.current
        let filtered: [PlaySession]
        switch range {
        case .today:
            let start = cal.startOfDay(for: Date())
            filtered = data.sessions.filter { $0.endTime >= start }
        case .week:
            let cutoff = cal.date(byAdding: .day, value: -7, to: Date()) ?? Date.distantPast
            filtered = data.sessions.filter { $0.endTime >= cutoff }
        case .all:
            filtered = data.sessions
        }
        return filtered.reversed()
    }

    func recordWirelessDrop(droppedPct: Double, sample: DrainSample?) {
        let key = dayFormatter.string(from: Date())
        var day = data.days[key] ?? DailyUsage()
        if droppedPct > 0 {
            day.wirelessDroppedPct += droppedPct
        }
        data.days[key] = day
        if let sample {
            data.drainSamples.append(sample)
            if data.drainSamples.count > 50 {
                data.drainSamples.removeFirst(data.drainSamples.count - 50)
            }
        }
        isDirty = true
        saveNow()
    }

    func learnedMinutesPer10Pct(forGame gameName: String?) -> Double? {
        guard let game = gameName, !game.isEmpty else { return nil }
        let matched = data.drainSamples.filter { $0.gameName == game }
        guard !matched.isEmpty else { return nil }
        let sum = matched.reduce(0.0) { $0 + $1.minutesPer10Pct }
        return sum / Double(matched.count)
    }

    func recentSamples(for range: StatsRange) -> [DrainSample] {
        let cal = Calendar.current
        let filtered: [DrainSample]
        switch range {
        case .today:
            let startOfDay = cal.startOfDay(for: Date())
            filtered = data.drainSamples.filter { $0.timestamp >= startOfDay }
        case .week:
            let cutoff = cal.date(byAdding: .day, value: -7, to: Date()) ?? Date.distantPast
            filtered = data.drainSamples.filter { $0.timestamp >= cutoff }
        case .all:
            filtered = data.drainSamples
        }
        return filtered.reversed()
    }

    func summary(for range: StatsRange) -> DailyUsage {
        var result = DailyUsage()
        let cal = Calendar.current
        switch range {
        case .today:
            let key = dayFormatter.string(from: Date())
            if let today = data.days[key] {
                result.merge(today)
            }
        case .week:
            for offset in 0..<7 {
                if let date = cal.date(byAdding: .day, value: -offset, to: Date()) {
                    let key = dayFormatter.string(from: date)
                    if let d = data.days[key] {
                        result.merge(d)
                    }
                }
            }
        case .all:
            for d in data.days.values {
                result.merge(d)
            }
        }
        return result
    }

    func clearAll() {
        data = UsageStoreData()
        isDirty = true
        saveNow()
    }
}

enum BluetoothDisconnectManager {
    static func disconnectDualSense() -> Bool {
        guard let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else {
            return false
        }
        var disconnectedAny = false
        for device in paired {
            guard device.isConnected() else { continue }
            let name = device.name ?? ""
            if name.localizedCaseInsensitiveContains("DualSense")
                || name.localizedCaseInsensitiveContains("Wireless Controller") {
                if device.closeConnection() == kIOReturnSuccess {
                    disconnectedAny = true
                }
            }
        }
        return disconnectedAny
    }
}

struct ControllerInfo: Identifiable {
    let id: ObjectIdentifier
    let name: String
    let category: String
    let batteryPercent: Int?
    let batteryState: GCDeviceBattery.State
    let hasLight: Bool
    let transport: String
    let connectedAt: Date
    let ratedCapacitymAh: Int?
    let usbPowerAllocationmA: Int?
    let estimatedChargeText: String?
    let estimatedWirelessText: String?
    let isWirelessEstimateLearned: Bool
    let activityState: ActivityState
    let activeAppName: String?
    let idleSeconds: TimeInterval
    let productID: Int?

    var batteryAccentColor: Color {
        if batteryState == .charging {
            return .blue
        }
        guard let pct = batteryPercent else { return .secondary }
        if pct <= 20 { return .red }
        if pct <= 30 { return .orange }
        return .green
    }

    var batterySymbolName: String {
        if batteryState == .charging {
            return "battery.100percent.bolt"
        }
        guard let pct = batteryPercent else { return "battery.50percent" }
        switch pct {
        case 88...100: return "battery.100percent"
        case 63..<88: return "battery.75percent"
        case 38..<63: return "battery.50percent"
        case 13..<38: return "battery.25percent"
        default: return "battery.0percent"
        }
    }

    var batteryStatusText: String {
        switch batteryState {
        case .charging: return "充电中"
        case .full: return "已充满"
        case .discharging: return "使用中"
        default: return "已连接"
        }
    }
}

// MARK: - LaunchAgent Helper

enum LaunchAgentManager {
    static let label = "com.drago.DS5Bar"
    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents")
            .appendingPathComponent("\(label).plist")
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    static func setEnabled(_ enabled: Bool) {
        let fm = FileManager.default
        if enabled {
            guard let executableURL = Bundle.main.executableURL else { return }
            let dir = plistURL.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": [executableURL.path],
                "RunAtLoad": true,
                "KeepAlive": false
            ]
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: plistURL, options: .atomic)
            }
        } else {
            try? fm.removeItem(at: plistURL)
        }
    }
}

@MainActor
final class ControllerNotifications: NSObject, UNUserNotificationCenterDelegate {
    private static let delegate = ControllerNotifications()
    private static let center = UNUserNotificationCenter.current()
    private static var permissionRequest: Task<Void, Never>?

    static func requestPermission() {
        center.delegate = delegate
        permissionRequest = Task {
            do {
                _ = try await center.requestAuthorization(options: [.alert, .sound])
            } catch {
                logError(error)
            }
        }
    }

    static func send(title: String, body: String) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        Task {
            await permissionRequest?.value
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            do {
                try await center.add(request)
            } catch {
                logError(error)
            }
        }
    }

    private static func logError(_ error: Error) {
        Logger(subsystem: "com.drago.DS5Bar", category: "notifications")
            .error("Notification error: \(error.localizedDescription)")
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}

// MARK: - Non-Activating Floating HUD

@MainActor
final class FloatingHUD {
    static var currentUIStyle: AppUIStyle = .liquidGlass
    private static var panel: NSPanel?
    private static var hideWorkItem: DispatchWorkItem?

    static func dismiss() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        panel?.orderOut(nil)
        panel = nil
    }

    static func showConnected(info: ControllerInfo, onTap: @escaping () -> Void) {
        let content = HStack(spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(info.batteryAccentColor.opacity(0.22))
                    .frame(width: 30, height: 30)
                Image(systemName: "gamecontroller.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(info.batteryAccentColor)
            }
            VStack(alignment: .leading, spacing: 1.5) {
                Text(info.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Text("\(info.transport) · \(info.batteryStatusText)")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 8)
            HStack(spacing: 4) {
                Image(systemName: info.batterySymbolName)
                    .font(.system(size: 14))
                    .foregroundColor(info.batteryAccentColor)
                Text(info.batteryPercent.map { "\($0)%" } ?? "--")
                    .font(.system(size: 13, weight: .bold).monospacedDigit())
                    .foregroundColor(info.batteryAccentColor)
            }
        }
        present(content: content, onTap: onTap)
    }

    static func showNotice(title: String, subtitle: String, onTap: @escaping () -> Void) {
        let content = HStack(spacing: 10) {
            Image(systemName: "gamecontroller")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(.primary)
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(.primary)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 4)
        }
        present(content: content, onTap: onTap)
    }

    private static func present<Content: View>(content: Content, onTap: @escaping () -> Void) {
        dismiss()

        let wrapped = content
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .ds5GlassAction(style: currentUIStyle, capsule: true)
            .padding(8)
            .contentShape(Capsule())
            .onTapGesture {
                dismiss()
                onTap()
            }

        let hosting = NSHostingView(rootView: wrapped)
        let fitting = hosting.fittingSize
        hosting.frame = NSRect(origin: .zero, size: fitting)

        let p = NSPanel(
            contentRect: NSRect(origin: .zero, size: fitting),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.appearance = NSApp.appearance
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.ignoresMouseEvents = false
        p.contentView = hosting

        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let vf = screen.visibleFrame
            let x = vf.maxX - fitting.width - 16
            let y = vf.maxY - fitting.height - 12
            p.setFrameOrigin(NSPoint(x: x, y: y))
        }

        p.alphaValue = 0
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            p.animator().alphaValue = 1
        }
        panel = p

        let item = DispatchWorkItem {
            guard let activePanel = panel else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.3
                activePanel.animator().alphaValue = 0
            }, completionHandler: {
                Task { @MainActor in
                    activePanel.orderOut(nil)
                    if panel === activePanel {
                        panel = nil
                    }
                }
            })
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: item)
    }
}

// MARK: - Live Light Preview State

@MainActor
final class LightPreviewState: ObservableObject {
    @Published var color: Color = .accentColor
    @Published var intensity: Double = 1.0
    @Published var isOff: Bool = false
}

enum AppTab: String, CaseIterable, Identifiable {
    case control
    case stats
    case hardware
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .control: return "控制"
        case .stats: return "统计"
        case .hardware: return "硬件"
        case .settings: return "设置"
        }
    }

    var systemImage: String {
        switch self {
        case .control: return "gamecontroller.fill"
        case .stats: return "chart.bar.fill"
        case .hardware: return "cpu"
        case .settings: return "gearshape.fill"
        }
    }
}

struct LiveRenderState {
    var snap: LiveStickSnapshot = .neutral
    var gyroHistory: [(Int16, Int16, Int16)] = []
    var accelHistory: [(Int16, Int16, Int16)] = []
}

@MainActor
final class HardwareLiveInputState: ObservableObject {
    @Published var state = LiveRenderState()
}

@MainActor
final class HardwarePreviewState: ObservableObject {
    @Published var diagnostics: HardwareDiagnostics? = nil
    @Published var factoryInfo: DualSenseFactoryInfo? = nil
    @Published var telemetry: DualSenseTelemetrySnapshot? = nil
    @Published var isLoadingExtended: Bool = false

    @Published var leftTriggerMode: AdaptiveTriggerMode = .off
    @Published var leftStartPos: Int = 40
    @Published var leftEndPos: Int = 100
    @Published var leftForce: Int = 230
    @Published var leftFrequency: Int = 10

    @Published var rightTriggerMode: AdaptiveTriggerMode = .off
    @Published var rightStartPos: Int = 40
    @Published var rightEndPos: Int = 100
    @Published var rightForce: Int = 230
    @Published var rightFrequency: Int = 10

    @Published var rumbleHeavy: Int = 0
    @Published var rumbleSoft: Int = 0
    @Published var playerLED: PlayerLEDPattern = .off
    @Published var playerLEDBrightness: PlayerLEDBrightnessLevel = .high
    @Published var muteLED: MuteLEDMode = .off

    @Published var showQuickTriggerControls: Bool = false
    @Published var testerSelectedTab: HardwareTesterTab = .live
    @Published var lastOutputError: String? = nil
}

// MARK: - macOS Game App Classifier

enum GameAppClassifier {
    private static let cacheLock = NSLock()
    private static var bundleGameCache: [String: Bool] = [:]

    private static let excludedBundleIDs: Set<String> = [
        "com.drago.ds5bar",
        "com.apple.games",
        "com.apple.finder",
        "com.apple.safari",
        "com.apple.music",
        "com.apple.terminal",
        "com.apple.dt.xcode",
        "com.apple.systempreferences",
        "com.google.chrome",
        "com.microsoft.edgemac",
        "org.mozilla.firefox",
        "com.netease.163music",
        "com.spotify.client",
        "com.mitchellh.ghostty",
        "com.googlecode.iterm2",
        "com.tencent.xinwechat",
        "com.tencent.weworkmac",
        "com.alibaba.dingtalkmac",
        "com.electron.lark",
        "com.microsoft.vscode",
        "com.todesktop.230313mzl4w4u92",
        "com.google.antigravity"
    ]

    private static let knownGameBundlePrefixes: [String] = [
        "com.sony.remoteplay", "com.moonlight-stream", "re.chiaki", "tv.parsec",
        "com.nvidia.gfnpc", "org.ryujinx", "org.dolphin-emu", "net.pcsx2",
        "org.ppsspp", "org.openemu", "com.libretro", "io.playcover",
        "com.mihoyo.", "com.hoyoverse.", "com.kurogame.", "com.blizzard.",
        "com.riotgames.", "com.epicgames.", "com.rockstargames.", "com.ea.",
        "com.ubisoft.", "com.capcom.", "com.square-enix.", "com.sega.",
        "com.bandainamco.", "com.fromsoftware.", "com.larian.",
        "com.cdprojektred.", "com.feralinteractive.", "com.aspyr.",
        "com.2k.", "com.supergiantgames.", "com.kleientertainment.",
        "com.teamcherry.", "com.concernedape.", "com.mojang.", "com.roblox."
    ]

    private static let likelyNonGameNames: Set<String> = [
        "antigravity", "google chrome", "chrome", "safari", "网易云音乐", "neteasemusic",
        "finder", "访达", "terminal", "终端", "ghostty", "ds5bar", "微信", "wechat",
        "企业微信", "钉钉", "飞书", "lark", "xcode", "cursor", "visual studio code",
        "code", "qq", "spotify", "music", "音乐", "iterm2", "iterm", "系统设置",
        "system settings", "games", "游戏", "steam", "desktop"
    ]

    static func classify(_ app: NSRunningApplication?) -> (isGame: Bool, name: String?) {
        guard let app else { return (false, nil) }
        let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let validName = name, !validName.isEmpty, validName != "DS5Bar" else {
            return (false, nil)
        }
        let bid = app.bundleIdentifier?.lowercased() ?? ""
        if bid == "com.drago.ds5bar" {
            return (false, nil)
        }
        let isGame = checkIsGame(app: app, bundleIDLower: bid, localizedName: validName)
        return (isGame, validName)
    }

    static func isLikelyNonGameAppName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        return likelyNonGameNames.contains(trimmed.lowercased())
    }

    private static func checkIsGame(app: NSRunningApplication, bundleIDLower: String, localizedName: String) -> Bool {
        let bundlePath = app.bundleURL?.path.lowercased() ?? ""
        let execPath = app.executableURL?.path.lowercased() ?? ""
        let cacheKey = !bundleIDLower.isEmpty ? bundleIDLower : (!bundlePath.isEmpty ? bundlePath : execPath)
        if !cacheKey.isEmpty {
            cacheLock.lock()
            let cached = bundleGameCache[cacheKey]
            cacheLock.unlock()
            if let cached { return cached }
        }

        let result = computeIsGame(
            app: app,
            bundleIDLower: bundleIDLower,
            bundlePathLower: bundlePath,
            execPathLower: execPath,
            localizedName: localizedName
        )

        if !cacheKey.isEmpty {
            cacheLock.lock()
            bundleGameCache[cacheKey] = result
            cacheLock.unlock()
        }
        return result
    }

    private static func computeIsGame(
        app: NSRunningApplication,
        bundleIDLower: String,
        bundlePathLower: String,
        execPathLower: String,
        localizedName: String
    ) -> Bool {
        let info = app.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary }
        let category = (info?["LSApplicationCategoryType"] as? String)?.lowercased() ?? ""
        let categoryIsGame = category.hasPrefix("public.app-category.") && category.contains("games")

        if excludedBundleIDs.contains(bundleIDLower) || bundleIDLower.hasPrefix("com.jetbrains.") {
            return categoryIsGame && bundleIDLower != "com.apple.games"
        }

        if categoryIsGame {
            return true
        }
        if let gm = info?["LSSupportsGameMode"] as? Bool, gm {
            return true
        }
        if let gmNum = info?["LSSupportsGameMode"] as? NSNumber, gmNum.boolValue {
            return true
        }
        if let gc = info?["GCSupportsControllerUserInteraction"] as? Bool, gc {
            return true
        }
        if info?["GCSupportedGameControllers"] != nil {
            return true
        }
        if let getInfo = (info?["CFBundleGetInfoString"] as? String)?.lowercased(),
           getInfo.contains("unity player") || getInfo.contains("unreal engine") || getInfo.contains("godot") {
            return true
        }

        let combinedPath = bundlePathLower + " " + execPathLower
        let gamePathMarkers = [
            "/steamapps/common/", "/epic games/", "/gog games/",
            "/crossover/", "/whisky/", "/playcover/", "/heroic/",
            "wine64-preloader", "wine-preloader"
        ]
        if gamePathMarkers.contains(where: { combinedPath.contains($0) }) {
            return true
        }

        if knownGameBundlePrefixes.contains(where: { bundleIDLower.hasPrefix($0) }) {
            return true
        }

        return !isLikelyNonGameAppName(localizedName) && category.contains("game")
    }
}

// MARK: - Controller Manager

@MainActor
final class ControllerManager: ObservableObject {
    @Published private(set) var controllers: [ControllerInfo] = []
    @Published private(set) var activeSession: PlaySession?
    @Published var selectedTab: AppTab = .control {
        didSet {
            if selectedTab != .settings {
                pendingClearConfirm = false
            }
            syncHardwarePreviewTimer()
        }
    }
    @Published var pendingClearConfirm: Bool = false
    let lightPreview = LightPreviewState()
    let hardwarePreview = HardwarePreviewState()
    let hardwareLive = HardwareLiveInputState()
    let statsStore = UsageStatsStore()
    var isPopoverVisible: Bool = false {
        didSet {
            syncHardwarePreviewTimer()
        }
    }
    var isHardwareTesterWindowOpen: Bool = false {
        didSet {
            syncHardwarePreviewTimer()
        }
    }

    @Published var lightMode: LightMode {
        didSet {
            UserDefaults.standard.set(lightMode.rawValue, forKey: Keys.lightMode)
            if oldValue != .system && lightMode == .system {
                restoreDefaultSystemLight()
            }
            updateLightBar(force: true)
        }
    }

    @Published var selectedPresetIndex: Int {
        didSet {
            UserDefaults.standard.set(selectedPresetIndex, forKey: Keys.selectedPresetIndex)
            if lightMode == .system || lightMode == .off || lightMode == .battery || lightMode == .rainbow {
                lightMode = .solid
            } else {
                updateLightBar(force: true)
            }
        }
    }

    @Published var customHue: Double {
        didSet {
            UserDefaults.standard.set(customHue, forKey: Keys.customHue)
            if selectedPresetIndex != -1 {
                selectedPresetIndex = -1
            }
            if lightMode == .system || lightMode == .off || lightMode == .battery || lightMode == .rainbow {
                lightMode = .solid
            } else {
                updateLightBar(force: true)
            }
        }
    }

    @Published var brightness: Double {
        didSet {
            UserDefaults.standard.set(brightness, forKey: Keys.brightness)
            updateLightBar(force: true)
        }
    }

    @Published var effectSpeed: Double {
        didSet {
            UserDefaults.standard.set(effectSpeed, forKey: Keys.effectSpeed)
        }
    }

    @Published var showPercentInMenuBar: Bool {
        didSet {
            UserDefaults.standard.set(showPercentInMenuBar, forKey: Keys.showPercent)
            onStatusChange?()
        }
    }

    @Published var hideWhenDisconnected: Bool {
        didSet {
            UserDefaults.standard.set(hideWhenDisconnected, forKey: Keys.hideWhenDisconnected)
            onStatusChange?()
        }
    }

    @Published var showConnectHUDEnabled: Bool {
        didSet {
            UserDefaults.standard.set(showConnectHUDEnabled, forKey: Keys.showConnectHUD)
        }
    }

    @Published var lowBatteryAlertEnabled: Bool {
        didSet {
            UserDefaults.standard.set(lowBatteryAlertEnabled, forKey: Keys.lowBatteryAlert)
        }
    }

    @Published var wirelessIdleDisconnectMinutes: Int {
        didSet {
            UserDefaults.standard.set(wirelessIdleDisconnectMinutes, forKey: Keys.wirelessIdleDisconnectMinutes)
        }
    }

    @Published var launchAtLogin: Bool {
        didSet {
            LaunchAgentManager.setEnabled(launchAtLogin)
        }
    }

    @Published var onlyRecordGameApps: Bool {
        didSet {
            UserDefaults.standard.set(onlyRecordGameApps, forKey: Keys.onlyRecordGameApps)
        }
    }

    @Published var appearanceMode: AppAppearanceMode {
        didSet {
            UserDefaults.standard.set(appearanceMode.rawValue, forKey: Keys.appearanceMode)
            onAppearanceChange?()
        }
    }

    @Published var uiStyle: AppUIStyle {
        didSet {
            UserDefaults.standard.set(uiStyle.rawValue, forKey: Keys.uiStyle)
            FloatingHUD.currentUIStyle = uiStyle
        }
    }

    @Published var isDarkAppearanceEffective: Bool = false

    var onStatusChange: (() -> Void)?
    var onAppearanceChange: (() -> Void)?
    var onOpenPopoverRequested: (() -> Void)?
    var onOpenHardwareTesterRequested: (() -> Void)?

    private static var cachedLightIcon: NSImage?
    private static var cachedDarkIcon: NSImage?

    static func bundledAppIcon(dark: Bool) -> NSImage? {
        if dark {
            if let cached = cachedDarkIcon { return cached }
            if let url = Bundle.main.url(forResource: "AppIcon-Dark", withExtension: "png"),
               let img = NSImage(contentsOf: url) {
                cachedDarkIcon = img
                return img
            }
            return nil
        } else {
            if let cached = cachedLightIcon { return cached }
            if let url = Bundle.main.url(forResource: "AppIcon-Light", withExtension: "png"),
               let img = NSImage(contentsOf: url) {
                cachedLightIcon = img
                return img
            }
            return nil
        }
    }

    func currentAppIconImage() -> NSImage? {
        Self.bundledAppIcon(dark: isDarkAppearanceEffective)
    }

    private enum Keys {
        static let lightMode = "ds5bar.lightMode"
        static let selectedPresetIndex = "ds5bar.selectedPresetIndex"
        static let customHue = "ds5bar.customHue"
        static let brightness = "ds5bar.brightness"
        static let effectSpeed = "ds5bar.effectSpeed"
        static let showPercent = "ds5bar.showPercentInMenuBar"
        static let hideWhenDisconnected = "ds5bar.hideWhenDisconnected"
        static let showConnectHUD = "ds5bar.showConnectHUDEnabled"
        static let lowBatteryAlert = "ds5bar.lowBatteryAlertEnabled"
        static let wirelessIdleDisconnectMinutes = "ds5bar.wirelessIdleDisconnectMinutes"
        static let learnedMinutesPer10Pct = "ds5bar.learnedMinutesPer10Pct"
        static let onlyRecordGameApps = "ds5bar.onlyRecordGameApps"
        static let appearanceMode = "ds5bar.appearanceMode"
        static let uiStyle = "ds5bar.uiStyle"
    }

    private struct DischargeInterval {
        var percent: Int
        var date: Date
        var gameCounts: [String: Double] = [:]
        var lightCounts: [String: Double] = [:]
        var brightnessSum: Double = 0
        var sampleCount: Int = 0
        var sawAdaptiveTrigger: Bool = false
    }

    private let hidMonitor = DualSenseHIDMonitor()
    private var connectedDates: [ObjectIdentifier: Date] = [:]
    private var lastTickTime: Date = Date()
    private var lastGCInputTime: [ObjectIdentifier: CFAbsoluteTime] = [:]
    private var wiredGCInputHandlers: Set<ObjectIdentifier> = []
    private var idleAutoDisconnectedIDs: Set<ObjectIdentifier> = []
    private var lastDischargeSample: [ObjectIdentifier: DischargeInterval] = [:]
    private var lastWirelessPercent: [ObjectIdentifier: Int] = [:]
    private var learnedMinutesPer10Pct: Double?
    private var announcedConnectIDs: Set<ObjectIdentifier> = []
    private var notifiedLowBattery: Set<ObjectIdentifier> = []
    private var chargingControllerIDs: Set<ObjectIdentifier> = []
    private var pollTimer: Timer?
    private var effectTimer: Timer?
    private var hardwarePreviewTimer: Timer?
    private var activePreviewInterval: TimeInterval? = nil
    private var lastSensorHistoryAppend: CFAbsoluteTime = 0
    private var sessionIdleGraceSeconds: Double = 0
    private var effectStart: Date = Date()
    private var observers: [NSObjectProtocol] = []
    private var lastBackgroundTelemetryRefresh: Date = .distantPast
    private var lastTelemetryBaseline: (serial: String, hapticSec: Int, atLeftSec: Int, atRightSec: Int)?

    init() {
        let ud = UserDefaults.standard
        if let raw = ud.string(forKey: Keys.lightMode), let m = LightMode(rawValue: raw) {
            self.lightMode = m
        } else {
            self.lightMode = .system
        }

        if ud.object(forKey: Keys.selectedPresetIndex) != nil {
            self.selectedPresetIndex = ud.integer(forKey: Keys.selectedPresetIndex)
        } else {
            self.selectedPresetIndex = 0
        }

        if ud.object(forKey: Keys.customHue) != nil {
            self.customHue = ud.double(forKey: Keys.customHue)
        } else {
            self.customHue = 0.62
        }

        if ud.object(forKey: Keys.brightness) != nil {
            self.brightness = max(0.1, min(1.0, ud.double(forKey: Keys.brightness)))
        } else {
            self.brightness = 0.8
        }

        if ud.object(forKey: Keys.effectSpeed) != nil {
            self.effectSpeed = max(0.25, min(3.0, ud.double(forKey: Keys.effectSpeed)))
        } else {
            self.effectSpeed = 1.0
        }

        if ud.object(forKey: Keys.showPercent) != nil {
            self.showPercentInMenuBar = ud.bool(forKey: Keys.showPercent)
        } else {
            self.showPercentInMenuBar = false
        }

        if ud.object(forKey: Keys.hideWhenDisconnected) != nil {
            self.hideWhenDisconnected = ud.bool(forKey: Keys.hideWhenDisconnected)
        } else {
            self.hideWhenDisconnected = false
        }

        if ud.object(forKey: Keys.showConnectHUD) != nil {
            self.showConnectHUDEnabled = ud.bool(forKey: Keys.showConnectHUD)
        } else {
            self.showConnectHUDEnabled = true
        }

        if ud.object(forKey: Keys.lowBatteryAlert) != nil {
            self.lowBatteryAlertEnabled = ud.bool(forKey: Keys.lowBatteryAlert)
        } else {
            self.lowBatteryAlertEnabled = true
        }

        if ud.object(forKey: Keys.wirelessIdleDisconnectMinutes) != nil {
            self.wirelessIdleDisconnectMinutes = ud.integer(forKey: Keys.wirelessIdleDisconnectMinutes)
        } else {
            self.wirelessIdleDisconnectMinutes = 0
        }

        if let learned = ud.object(forKey: Keys.learnedMinutesPer10Pct) as? Double, (10.0...180.0).contains(learned) {
            self.learnedMinutesPer10Pct = learned
        }

        if ud.object(forKey: Keys.onlyRecordGameApps) != nil {
            self.onlyRecordGameApps = ud.bool(forKey: Keys.onlyRecordGameApps)
        } else {
            self.onlyRecordGameApps = true
        }

        if let rawAppearance = ud.string(forKey: Keys.appearanceMode),
           let mode = AppAppearanceMode(rawValue: rawAppearance) {
            self.appearanceMode = mode
        } else {
            self.appearanceMode = .system
        }

        if let rawUIStyle = ud.string(forKey: Keys.uiStyle),
           let style = AppUIStyle(rawValue: rawUIStyle) {
            self.uiStyle = style
        } else {
            self.uiStyle = .liquidGlass
        }

        self.launchAtLogin = LaunchAgentManager.isEnabled
        FloatingHUD.currentUIStyle = self.uiStyle

        hidMonitor.start()
        GCController.shouldMonitorBackgroundEvents = true

        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        })
        observers.append(center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.lastDischargeSample.removeAll()
                self?.refresh()
            }
        })

        GCController.startWirelessControllerDiscovery {}

        pollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
        refresh()
    }

    deinit {
        pollTimer?.invalidate()
        effectTimer?.invalidate()
        hardwarePreviewTimer?.invalidate()
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func selectTesterTab(_ tab: HardwareTesterTab) {
        if hardwarePreview.testerSelectedTab != tab {
            hardwarePreview.testerSelectedTab = tab
            syncHardwarePreviewTimer()
        }
    }

    func syncHardwarePreviewTimer() {
        let wantTesterLive = isHardwareTesterWindowOpen && hardwarePreview.testerSelectedTab == .live && !controllers.isEmpty
        let wantPopoverLive = isPopoverVisible && selectedTab == .hardware && !controllers.isEmpty
        let shouldRun = wantTesterLive || wantPopoverLive

        if isHardwareTesterWindowOpen || isPopoverVisible {
            let latestDiag = hidMonitor.latestHardwareDiagnostics()
            if hardwarePreview.diagnostics != latestDiag {
                hardwarePreview.diagnostics = latestDiag
            }
            let latestFactory = hidMonitor.latestExtendedFactoryInfo()
            if hardwarePreview.factoryInfo != latestFactory {
                hardwarePreview.factoryInfo = latestFactory
            }
            let latestTel = hidMonitor.latestTelemetrySnapshot()
            if hardwarePreview.telemetry != latestTel {
                hardwarePreview.telemetry = latestTel
            }
            if hardwarePreview.factoryInfo == nil && !hardwarePreview.isLoadingExtended && !controllers.isEmpty {
                refreshHardwareDiagnosticsNow()
            }
        }

        let targetInterval: TimeInterval?
        if shouldRun {
            let displayFPS = max(60, min(120, NSScreen.main?.maximumFramesPerSecond ?? 60))
            targetInterval = 1.0 / Double(displayFPS)
        } else {
            targetInterval = nil
        }

        if activePreviewInterval == targetInterval && (targetInterval == nil || hardwarePreviewTimer != nil) {
            return
        }

        hardwarePreviewTimer?.invalidate()
        hardwarePreviewTimer = nil
        activePreviewInterval = targetInterval

        if let interval = targetInterval {
            refreshHardwarePreviewNow()
            let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshHardwarePreviewNow()
                }
            }
            timer.tolerance = 0
            RunLoop.main.add(timer, forMode: .common)
            hardwarePreviewTimer = timer
        }
    }

    private func refreshHardwarePreviewNow() {
        guard let snap = hidMonitor.latestLiveSticks() else { return }

        if isHardwareTesterWindowOpen && hardwarePreview.testerSelectedTab == .live {
            let now = CFAbsoluteTimeGetCurrent()
            let shouldAppendHistory = (now - lastSensorHistoryAppend >= 0.033)
            var current = hardwareLive.state
            if !shouldAppendHistory && snap.matchesTesterLive(current.snap) {
                return
            }
            current.snap = snap
            if shouldAppendHistory {
                lastSensorHistoryAppend = now
                current.gyroHistory.append((snap.gyroPitch, snap.gyroYaw, snap.gyroRoll))
                if current.gyroHistory.count > 60 {
                    current.gyroHistory.removeFirst(current.gyroHistory.count - 60)
                }
                current.accelHistory.append((snap.accelX, snap.accelY, snap.accelZ))
                if current.accelHistory.count > 60 {
                    current.accelHistory.removeFirst(current.accelHistory.count - 60)
                }
            }
            hardwareLive.state = current
        } else if !snap.matchesSticksAndTriggers(hardwareLive.state.snap) {
            hardwareLive.state.snap = snap
        }
    }

    func finalizeActiveSession() {
        sessionIdleGraceSeconds = 0
        guard let session = activeSession else { return }
        activeSession = nil
        if session.durationSeconds > 0 || session.totalButtons > 0 {
            statsStore.appendSession(session)
        }
        let isUSB = session.transport == "USB 有线"
        triggerBackgroundVoltageAndTelemetryRefresh(minInterval: 10.0, isUSB: isUSB)
    }

    var activeBaseRGB: RGBColor {
        if selectedPresetIndex >= 0 && selectedPresetIndex < lightPresets.count {
            return lightPresets[selectedPresetIndex].rgb
        }
        return RGBColor.fromHue(customHue)
    }

    var activeDisplayRGB: RGBColor? {
        switch lightMode {
        case .system, .rainbow:
            return nil
        case .off:
            return RGBColor(r: 0, g: 0, b: 0)
        case .solid, .breathing:
            return activeBaseRGB
        case .battery:
            guard let first = controllers.first else { return RGBColor(r: 0, g: 0.90, b: 0.45) }
            return batteryRGB(for: first.batteryPercent, state: first.batteryState)
        }
    }

    func selectPreset(_ index: Int) {
        selectedPresetIndex = index
    }

    func setCustomHue(_ hue: Double) {
        customHue = max(0, min(1, hue))
    }

    private func estimatedPowerBreakdown(
        activityState: ActivityState,
        batteryState: GCDeviceBattery.State,
        percent: Int?,
        voltageMV: Int?,
        usbPowermA: Int?,
        lightMode: LightMode,
        brightness: Double,
        ratedmAh: Int?,
        learnedMinsPer10Pct: Double?,
        adaptiveTriggerNow: Bool,
        hasTelemetryBaseline: Bool
    ) -> (totalW: Double, lightW: Double, triggerW: Double) {
        let clampedB = max(0.1, min(1.0, brightness))
        let lightW: Double
        switch lightMode {
        case .off: lightW = 0.0
        case .system: lightW = 0.04
        case .breathing: lightW = 0.09 * clampedB
        case .rainbow: lightW = 0.16 * clampedB
        case .solid, .battery: lightW = 0.14 * clampedB
        }

        // Exact actuator energy is added via NVRAM deltas when available; fallback only if baseline is missing
        let fallbackTriggerW = (!hasTelemetryBaseline && adaptiveTriggerNow) ? 0.35 : 0.0

        switch activityState {
        case .usbPlaying, .usbIdle:
            if batteryState == .charging {
                let effectiveMA = Double(min(1000, max(500, usbPowermA ?? 500)))
                let maxUSBW = effectiveMA * 5.0 / 1000.0
                let isTrickle = (percent ?? 0) >= 90 || (voltageMV ?? 0) >= 4120
                let totalW = maxUSBW * (isTrickle ? 0.40 : 0.88)
                return (totalW, lightW, fallbackTriggerW)
            }
            let baseW = activityState == .usbPlaying ? 0.68 : 0.30
            return (baseW + lightW + fallbackTriggerW, lightW, fallbackTriggerW)
        case .wirelessPlaying:
            if let learned = learnedMinsPer10Pct, learned > 0 {
                let ratedWh = Double(ratedmAh ?? 1560) * 3.65 / 1000.0
                let totalW = (ratedWh * 0.10) / (learned / 60.0)
                return (totalW, lightW, fallbackTriggerW)
            }
            return (0.58 + lightW + fallbackTriggerW, lightW, fallbackTriggerW)
        case .wirelessIdle:
            return (0.28 + lightW, lightW, 0.0)
        }
    }

    private func triggerBackgroundVoltageAndTelemetryRefresh(minInterval: TimeInterval, isUSB: Bool) {
        let now = Date()
        guard now.timeIntervalSince(lastBackgroundTelemetryRefresh) >= minInterval else { return }
        lastBackgroundTelemetryRefresh = now
        hidMonitor.refreshVoltageAndTelemetryAsync { [weak self] mv, tel in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let mv {
                    if var f = self.hardwarePreview.factoryInfo {
                        f.batteryVoltageMV = mv
                        self.hardwarePreview.factoryInfo = f
                    }
                    if var s = self.activeSession {
                        s.endVoltageMV = mv
                        self.activeSession = s
                    }
                }
                if let tel {
                    self.hardwarePreview.telemetry = tel
                    if !tel.isPartialOnly {
                        let curSerial = tel.peripheralSerialNumber
                        if let prev = self.lastTelemetryBaseline, prev.serial == curSerial {
                            let dHaptic = tel.hapticActiveTimeSec - prev.hapticSec
                            let dAT = max(0, tel.adaptiveTriggerLeftSec - prev.atLeftSec)
                                + max(0, tel.adaptiveTriggerRightSec - prev.atRightSec)
                            let safeHaptic = (0...600).contains(dHaptic) ? Double(dHaptic) : 0
                            let safeAT = (0...1200).contains(dAT) ? Double(dAT) : 0
                            if safeHaptic > 0 || safeAT > 0 {
                                self.statsStore.recordHardwareActuatorDelta(
                                    hapticSec: safeHaptic,
                                    triggerSec: safeAT,
                                    isUSB: isUSB
                                )
                                if var s = self.activeSession {
                                    s.hapticActiveSeconds += safeHaptic
                                    s.adaptiveTriggerSeconds += safeAT
                                    if safeAT > 0 {
                                        s.adaptiveTriggerUsed = true
                                    }
                                    self.activeSession = s
                                }
                            }
                        }
                        self.lastTelemetryBaseline = (
                            serial: curSerial,
                            hapticSec: tel.hapticActiveTimeSec,
                            atLeftSec: tel.adaptiveTriggerLeftSec,
                            atRightSec: tel.adaptiveTriggerRightSec
                        )
                    }
                }
            }
        }
    }

    private func updateDrainLearning(
        oid: ObjectIdentifier,
        percent: Int?,
        state: GCDeviceBattery.State,
        activityState: ActivityState,
        activeAppName: String?,
        dt: Double,
        now: Date
    ) {
        let isWireless = (activityState == .wirelessPlaying || activityState == .wirelessIdle)
        guard isWireless, state == .discharging, let pct = percent else {
            lastDischargeSample.removeValue(forKey: oid)
            lastWirelessPercent.removeValue(forKey: oid)
            return
        }

        let prevWirelessPct = lastWirelessPercent[oid]
        lastWirelessPercent[oid] = pct

        if activityState == .wirelessPlaying {
            let gameKey = (activeAppName?.isEmpty == false) ? activeAppName! : "通用/未识别"
            if var current = lastDischargeSample[oid] {
                if pct < current.percent {
                    let elapsedMinutes = now.timeIntervalSince(current.date) / 60.0
                    let stepsOf10 = Double(current.percent - pct) / 10.0
                    var producedSample: DrainSample?
                    if stepsOf10 > 0 {
                        let minsPer10 = elapsedMinutes / stepsOf10
                        if (10.0...180.0).contains(minsPer10) {
                            let updated = learnedMinutesPer10Pct.map { $0 * 0.65 + minsPer10 * 0.35 } ?? minsPer10
                            learnedMinutesPer10Pct = updated
                            UserDefaults.standard.set(updated, forKey: Keys.learnedMinutesPer10Pct)

                            let domGame = current.gameCounts.max(by: { $0.value < $1.value })?.key ?? gameKey
                            let domLight = current.lightCounts.max(by: { $0.value < $1.value })?.key ?? lightMode.rawValue
                            let avgBright = current.sampleCount > 0 ? Int(round((current.brightnessSum / Double(current.sampleCount)) * 100)) : Int(round(brightness * 100))
                            producedSample = DrainSample(
                                timestamp: now,
                                gameName: domGame,
                                lightModeRaw: domLight,
                                brightnessPct: avgBright,
                                minutesPer10Pct: minsPer10,
                                adaptiveTriggerUsed: current.sawAdaptiveTrigger
                            )
                        }
                    }
                    let dropped = Double(max(0, (prevWirelessPct ?? current.percent) - pct))
                    statsStore.recordWirelessDrop(droppedPct: dropped, sample: producedSample)
                    lastDischargeSample[oid] = DischargeInterval(percent: pct, date: now)
                } else if pct > current.percent {
                    lastDischargeSample[oid] = DischargeInterval(percent: pct, date: now)
                } else {
                    current.gameCounts[gameKey, default: 0] += max(0.1, dt)
                    current.lightCounts[lightMode.rawValue, default: 0] += max(0.1, dt)
                    current.brightnessSum += brightness
                    current.sampleCount += 1
                    if hidMonitor.isAdaptiveTriggerRecentlyActive() {
                        current.sawAdaptiveTrigger = true
                    }
                    lastDischargeSample[oid] = current
                }
            } else {
                var initial = DischargeInterval(percent: pct, date: now)
                initial.gameCounts[gameKey, default: 0] += max(0.1, dt)
                initial.lightCounts[lightMode.rawValue, default: 0] += max(0.1, dt)
                initial.brightnessSum += brightness
                initial.sampleCount += 1
                if hidMonitor.isAdaptiveTriggerRecentlyActive() {
                    initial.sawAdaptiveTrigger = true
                }
                lastDischargeSample[oid] = initial
            }
        } else {
            lastDischargeSample.removeValue(forKey: oid)
            if let prev = prevWirelessPct, pct < prev {
                statsStore.recordWirelessDrop(droppedPct: Double(prev - pct), sample: nil)
            }
        }
    }

    private func attachInputWatcherIfNeeded(for c: GCController, oid: ObjectIdentifier) {
        guard !wiredGCInputHandlers.contains(oid), let gp = c.extendedGamepad else { return }
        wiredGCInputHandlers.insert(oid)
        c.handlerQueue = .main
        gp.valueChangedHandler = { [weak self] gamepad, _ in
            let active = abs(gamepad.leftThumbstick.xAxis.value) > 0.22
                || abs(gamepad.leftThumbstick.yAxis.value) > 0.22
                || abs(gamepad.rightThumbstick.xAxis.value) > 0.22
                || abs(gamepad.rightThumbstick.yAxis.value) > 0.22
                || gamepad.leftTrigger.value > 0.1
                || gamepad.rightTrigger.value > 0.1
                || gamepad.buttonA.isPressed
                || gamepad.buttonB.isPressed
                || gamepad.buttonX.isPressed
                || gamepad.buttonY.isPressed
                || gamepad.leftShoulder.isPressed
                || gamepad.rightShoulder.isPressed
                || gamepad.dpad.up.isPressed
                || gamepad.dpad.down.isPressed
                || gamepad.dpad.left.isPressed
                || gamepad.dpad.right.isPressed
                || gamepad.buttonMenu.isPressed
                || (gamepad.buttonOptions?.isPressed ?? false)
            if active {
                Task { @MainActor [weak self] in
                    self?.lastGCInputTime[oid] = CFAbsoluteTimeGetCurrent()
                }
            }
        }
    }

    private func isDualSenseController(_ c: GCController) -> Bool {
        let name = c.vendorName ?? ""
        return c.extendedGamepad is GCDualSenseGamepad
            || c.productCategory.localizedCaseInsensitiveContains("DualSense")
            || name.localizedCaseInsensitiveContains("DualSense")
    }

    private func resolvedBattery(for c: GCController) -> (percent: Int?, state: GCDeviceBattery.State) {
        if isDualSenseController(c), let parsed = hidMonitor.latestParsedBattery() {
            return (parsed.percent, parsed.state)
        }
        let pct: Int? = c.battery.flatMap { bat in
            bat.batteryLevel >= 0 ? min(100, max(0, Int(round(bat.batteryLevel * 100)))) : nil
        }
        let state = c.battery?.batteryState ?? .unknown
        return (pct, state)
    }

    private func makeControllerInfo(for c: GCController, hw: SonyHardwareInfo, now: Date) -> ControllerInfo {
        let oid = ObjectIdentifier(c)
        let (pct, state) = resolvedBattery(for: c)
        let name = (c.vendorName?.isEmpty == false ? c.vendorName! : c.productCategory)
        let isDualSense = isDualSenseController(c)
        let transport = isDualSense ? hw.localizedTransport : "已连接"
        let ratedmAh = isDualSense ? ratedCapacitymAh(productID: hw.productID, category: c.productCategory) : nil
        let usbPowermA = (isDualSense && transport == "USB 有线") ? hw.usbPowerAllocationmA : nil
        let connectedAt = connectedDates[oid] ?? now
        let lastInput = max(isDualSense ? hidMonitor.lastInputTimestamp() : 0, lastGCInputTime[oid] ?? 0)
        let idleSeconds: TimeInterval = lastInput > 0 ? max(0, CFAbsoluteTimeGetCurrent() - lastInput) : now.timeIntervalSince(connectedAt)
        let isPlaying = (lastInput > 0) && (idleSeconds <= 60.0)
        let isUSB = (transport == "USB 有线")
        let activityState: ActivityState
        if isUSB {
            activityState = isPlaying ? .usbPlaying : .usbIdle
        } else {
            activityState = isPlaying ? .wirelessPlaying : .wirelessIdle
        }

        let frontInfo: (isGame: Bool, name: String?) = isPlaying
            ? GameAppClassifier.classify(NSWorkspace.shared.frontmostApplication)
            : (isGame: false, name: nil)
        let activeAppName: String? = (frontInfo.name != nil && (!onlyRecordGameApps || frontInfo.isGame))
            ? frontInfo.name
            : nil

        let effectiveLearned = statsStore.learnedMinutesPer10Pct(forGame: activeAppName) ?? learnedMinutesPer10Pct
        let adaptiveNow = isDualSense ? hidMonitor.isAdaptiveTriggerRecentlyActive() : false
        let chargeEst = estimateChargeText(
            percent: pct,
            state: state,
            ratedmAh: ratedmAh,
            usbPowermA: usbPowermA
        )
        let wirelessEst = estimateWirelessText(
            percent: pct,
            ratedmAh: ratedmAh,
            learnedMinsPer10Pct: effectiveLearned,
            lightMode: lightMode,
            brightness: brightness,
            adaptiveTriggerActive: adaptiveNow
        )

        return ControllerInfo(
            id: oid,
            name: name,
            category: c.productCategory,
            batteryPercent: pct,
            batteryState: state,
            hasLight: c.light != nil,
            transport: transport,
            connectedAt: connectedAt,
            ratedCapacitymAh: ratedmAh,
            usbPowerAllocationmA: usbPowermA,
            estimatedChargeText: chargeEst,
            estimatedWirelessText: wirelessEst,
            isWirelessEstimateLearned: effectiveLearned != nil,
            activityState: activityState,
            activeAppName: activeAppName,
            idleSeconds: idleSeconds,
            productID: isDualSense ? hw.productID : nil
        )
    }

    func manualDisconnectBluetooth() {
        if BluetoothDisconnectManager.disconnectDualSense() {
            FloatingHUD.showNotice(
                title: "已断开 DualSense 蓝牙",
                subtitle: "按手柄 PS 键可随时自动回连"
            ) { [weak self] in
                self?.onOpenPopoverRequested?()
            }
        }
        refresh()
    }

    func openHardwareTesterWindow() {
        onOpenHardwareTesterRequested?()
    }

    func refreshHardwareDiagnosticsNow() {
        hardwarePreview.isLoadingExtended = true
        hidMonitor.refreshExtendedDiagnostics { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.hardwarePreview.diagnostics = self.hidMonitor.latestHardwareDiagnostics()
                self.hardwarePreview.factoryInfo = self.hidMonitor.latestExtendedFactoryInfo()
                self.hardwarePreview.telemetry = self.hidMonitor.latestTelemetrySnapshot()
                self.hardwarePreview.isLoadingExtended = false
            }
        }
    }

    private func triggerParams(mode: AdaptiveTriggerMode, start: Int, end: Int, force: Int, freq: Int) -> [UInt8] {
        switch mode {
        case .off:
            return []
        case .resistance:
            return [UInt8(clamping: start), UInt8(clamping: force)]
        case .trigger:
            return [UInt8(clamping: start), UInt8(clamping: end), UInt8(clamping: force)]
        case .autoTrigger:
            return [UInt8(clamping: freq), UInt8(clamping: force), UInt8(clamping: start)]
        }
    }

    func applyAdaptiveTriggers() {
        let lMode = hardwarePreview.leftTriggerMode
        let rMode = hardwarePreview.rightTriggerMode
        let lParams = triggerParams(
            mode: lMode,
            start: hardwarePreview.leftStartPos,
            end: hardwarePreview.leftEndPos,
            force: hardwarePreview.leftForce,
            freq: hardwarePreview.leftFrequency
        )
        let rParams = triggerParams(
            mode: rMode,
            start: hardwarePreview.rightStartPos,
            end: hardwarePreview.rightEndPos,
            force: hardwarePreview.rightForce,
            freq: hardwarePreview.rightFrequency
        )
        hidMonitor.sendAdaptiveTriggers(
            leftMode: lMode.rawValue,
            leftParams: lParams,
            rightMode: rMode.rawValue,
            rightParams: rParams
        ) { [weak self] errMsg in
            Task { @MainActor [weak self] in
                self?.hardwarePreview.lastOutputError = errMsg
            }
        }
    }

    func applyQuickTriggerPreset(_ mode: AdaptiveTriggerMode) {
        hardwarePreview.leftTriggerMode = mode
        hardwarePreview.rightTriggerMode = mode
        switch mode {
        case .off:
            break
        case .resistance:
            hardwarePreview.leftStartPos = 40
            hardwarePreview.leftForce = 230
            hardwarePreview.rightStartPos = 40
            hardwarePreview.rightForce = 230
        case .trigger:
            hardwarePreview.leftStartPos = 15
            hardwarePreview.leftEndPos = 100
            hardwarePreview.leftForce = 255
            hardwarePreview.rightStartPos = 15
            hardwarePreview.rightEndPos = 100
            hardwarePreview.rightForce = 255
        case .autoTrigger:
            hardwarePreview.leftStartPos = 20
            hardwarePreview.leftForce = 255
            hardwarePreview.leftFrequency = 10
            hardwarePreview.rightStartPos = 20
            hardwarePreview.rightForce = 255
            hardwarePreview.rightFrequency = 10
        }
        applyAdaptiveTriggers()
    }

    func applyRumble() {
        let heavy = UInt8(clamping: hardwarePreview.rumbleHeavy)
        let soft = UInt8(clamping: hardwarePreview.rumbleSoft)
        hidMonitor.sendRumble(heavy: heavy, soft: soft) { [weak self] errMsg in
            Task { @MainActor [weak self] in
                self?.hardwarePreview.lastOutputError = errMsg
            }
        }
    }

    func stopRumble() {
        hardwarePreview.rumbleHeavy = 0
        hardwarePreview.rumbleSoft = 0
        applyRumble()
    }

    func pulseRumble() {
        hardwarePreview.rumbleHeavy = 200
        hardwarePreview.rumbleSoft = 160
        applyRumble()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.stopRumble()
        }
    }

    func applyPlayerLED(_ pattern: PlayerLEDPattern) {
        hardwarePreview.playerLED = pattern
        hidMonitor.sendPlayerLEDs(pattern.rawValue) { [weak self] errMsg in
            Task { @MainActor [weak self] in
                self?.hardwarePreview.lastOutputError = errMsg
            }
        }
    }

    func applyPlayerLEDBrightness(_ level: PlayerLEDBrightnessLevel) {
        hardwarePreview.playerLEDBrightness = level
        hidMonitor.sendPlayerLEDBrightness(level.rawValue) { [weak self] errMsg in
            Task { @MainActor [weak self] in
                self?.hardwarePreview.lastOutputError = errMsg
            }
        }
    }

    func applyMuteLED(_ mode: MuteLEDMode) {
        hardwarePreview.muteLED = mode
        hidMonitor.sendMuteLED(mode.rawValue) { [weak self] errMsg in
            Task { @MainActor [weak self] in
                self?.hardwarePreview.lastOutputError = errMsg
            }
        }
    }

    func refresh() {
        let all = GCController.controllers()
        let filtered = all.filter { c in
            isDualSenseController(c) || c.battery != nil
        }

        let hw = querySonyHardwareInfo(hidMonitor: hidMonitor)
        let now = Date()
        let dt = min(10.0, max(0.0, now.timeIntervalSince(lastTickTime)))
        lastTickTime = now
        let inputDelta = hidMonitor.drainInputDelta()

        var activeIDs = Set<ObjectIdentifier>()
        var nextList: [ControllerInfo] = []

        for (index, c) in filtered.enumerated() {
            let oid = ObjectIdentifier(c)
            activeIDs.insert(oid)
            if connectedDates[oid] == nil {
                connectedDates[oid] = now
            }
            attachInputWatcherIfNeeded(for: c, oid: oid)

            let info = makeControllerInfo(for: c, hw: hw, now: now)
            updateDrainLearning(
                oid: oid,
                percent: info.batteryPercent,
                state: info.batteryState,
                activityState: info.activityState,
                activeAppName: info.activeAppName,
                dt: dt,
                now: now
            )
            nextList.append(info)

            if index == 0 {
                let effectiveLearned = statsStore.learnedMinutesPer10Pct(forGame: info.activeAppName) ?? learnedMinutesPer10Pct
                let adaptiveNow = hidMonitor.isAdaptiveTriggerRecentlyActive()
                let liveVoltageMV = hardwarePreview.factoryInfo?.batteryVoltageMV ?? hidMonitor.latestExtendedFactoryInfo()?.batteryVoltageMV
                let breakdown = estimatedPowerBreakdown(
                    activityState: info.activityState,
                    batteryState: info.batteryState,
                    percent: info.batteryPercent,
                    voltageMV: liveVoltageMV,
                    usbPowermA: info.usbPowerAllocationmA,
                    lightMode: lightMode,
                    brightness: brightness,
                    ratedmAh: info.ratedCapacitymAh,
                    learnedMinsPer10Pct: effectiveLearned,
                    adaptiveTriggerNow: adaptiveNow,
                    hasTelemetryBaseline: lastTelemetryBaseline != nil
                )
                let hours = dt / 3600.0
                let estWh = breakdown.totalW * hours
                let lightWh = breakdown.lightW * hours
                let triggerWh = breakdown.triggerW * hours
                statsStore.record(
                    state: info.activityState,
                    seconds: dt,
                    foregroundApp: info.activeAppName,
                    lightMode: lightMode,
                    estimatedWh: estWh,
                    lightWh: lightWh,
                    triggerWh: triggerWh,
                    inputDelta: inputDelta
                )

                let isUSB = (info.activityState == .usbPlaying || info.activityState == .usbIdle)
                if isDualSenseController(c) {
                    triggerBackgroundVoltageAndTelemetryRefresh(minInterval: 45.0, isUSB: isUSB)
                }

                let isPlaying = (info.activityState == .wirelessPlaying || info.activityState == .usbPlaying)
                if isPlaying {
                    let game = (info.activeAppName?.isEmpty == false)
                        ? info.activeAppName!
                        : (onlyRecordGameApps ? "非游戏 / 测试操作" : "桌面/通用")
                    let brightPct = Int(round(brightness * 100))
                    if var s = activeSession, s.gameName == game, s.transport == info.transport {
                        s.endTime = now
                        s.endBatteryPct = info.batteryPercent
                        if let liveVoltageMV {
                            s.endVoltageMV = liveVoltageMV
                        }
                        s.durationSeconds += dt
                        s.estimatedWh += estWh
                        s.leftStickMeters += inputDelta.leftStickMeters
                        s.rightStickMeters += inputDelta.rightStickMeters
                        for (btn, cnt) in inputDelta.buttonCounts {
                            s.buttonCounts[btn, default: 0] += cnt
                        }
                        s.lightModeRaw = lightMode.rawValue
                        s.brightnessPct = brightPct
                        if adaptiveNow {
                            s.adaptiveTriggerUsed = true
                        }
                        activeSession = s
                        sessionIdleGraceSeconds = 0
                    } else {
                        finalizeActiveSession()
                        activeSession = PlaySession(
                            id: UUID(),
                            startTime: now.addingTimeInterval(-dt),
                            endTime: now,
                            gameName: game,
                            transport: info.transport,
                            startBatteryPct: info.batteryPercent,
                            endBatteryPct: info.batteryPercent,
                            durationSeconds: dt,
                            estimatedWh: estWh,
                            buttonCounts: inputDelta.buttonCounts,
                            leftStickMeters: inputDelta.leftStickMeters,
                            rightStickMeters: inputDelta.rightStickMeters,
                            lightModeRaw: lightMode.rawValue,
                            brightnessPct: brightPct,
                            adaptiveTriggerUsed: adaptiveNow,
                            hapticActiveSeconds: 0,
                            adaptiveTriggerSeconds: 0,
                            startVoltageMV: liveVoltageMV,
                            endVoltageMV: liveVoltageMV
                        )
                        sessionIdleGraceSeconds = 0
                    }
                } else if activeSession != nil {
                    sessionIdleGraceSeconds += dt
                    if sessionIdleGraceSeconds >= 180.0 {
                        finalizeActiveSession()
                    }
                }
            }

            if !announcedConnectIDs.contains(oid) {
                announcedConnectIDs.insert(oid)
                if showConnectHUDEnabled {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                        guard let self, self.showConnectHUDEnabled else { return }
                        guard let live = GCController.controllers().first(where: { ObjectIdentifier($0) == oid }) else { return }
                        let freshHW = querySonyHardwareInfo(hidMonitor: self.hidMonitor)
                        let freshInfo = self.makeControllerInfo(for: live, hw: freshHW, now: Date())
                        FloatingHUD.showConnected(info: freshInfo) { [weak self] in
                            self?.onOpenPopoverRequested?()
                        }
                    }
                }
            }

            if info.batteryState == .charging {
                chargingControllerIDs.insert(oid)
            } else if info.batteryState == .full {
                if chargingControllerIDs.remove(oid) != nil {
                    ControllerNotifications.send(title: "\(info.name) 已充满", body: "手柄充电完成。")
                }
            } else if info.batteryState == .discharging {
                chargingControllerIDs.remove(oid)
            }

            if info.batteryState == .charging || info.batteryState == .full ||
                info.batteryPercent.map({ $0 > 20 }) == true {
                notifiedLowBattery.remove(oid)
            } else if lowBatteryAlertEnabled, let percent = info.batteryPercent,
                      notifiedLowBattery.insert(oid).inserted {
                ControllerNotifications.send(title: "\(info.name) 电量低", body: "剩余 \(percent)%，请及时充电。")
            }

            if wirelessIdleDisconnectMinutes > 0,
               info.activityState == .wirelessIdle,
               info.idleSeconds >= Double(wirelessIdleDisconnectMinutes) * 60.0,
               !idleAutoDisconnectedIDs.contains(oid) {
                idleAutoDisconnectedIDs.insert(oid)
                let mins = wirelessIdleDisconnectMinutes
                if BluetoothDisconnectManager.disconnectDualSense() {
                    FloatingHUD.showNotice(
                        title: "已自动断开 DualSense 蓝牙",
                        subtitle: "空置满 \(mins) 分钟 · 按 PS 键可随时回连"
                    ) { [weak self] in
                        self?.onOpenPopoverRequested?()
                    }
                }
            }
        }

        var hadDisconnect = false
        for existingID in Array(connectedDates.keys) where !activeIDs.contains(existingID) {
            if let disconnected = controllers.first(where: { $0.id == existingID }) {
                ControllerNotifications.send(title: "\(disconnected.name) 已断开", body: "手柄与 Mac 的连接已断开。")
            }
            chargingControllerIDs.remove(existingID)
            connectedDates.removeValue(forKey: existingID)
            lastDischargeSample.removeValue(forKey: existingID)
            lastWirelessPercent.removeValue(forKey: existingID)
            lastGCInputTime.removeValue(forKey: existingID)
            wiredGCInputHandlers.remove(existingID)
            announcedConnectIDs.remove(existingID)
            notifiedLowBattery.remove(existingID)
            idleAutoDisconnectedIDs.remove(existingID)
            hadDisconnect = true
        }
        if hadDisconnect {
            finalizeActiveSession()
            statsStore.flush()
            lastTelemetryBaseline = nil
        }
        if nextList.isEmpty {
            lastTelemetryBaseline = nil
        }

        controllers = nextList
        updateLightBar(force: false)
        syncHardwarePreviewTimer()
        onStatusChange?()
    }

    private func batteryRGB(for percent: Int?, state: GCDeviceBattery.State) -> RGBColor {
        if state == .charging {
            return RGBColor(r: 0.0, g: 0.72, b: 1.0)
        }
        if state == .full {
            return RGBColor(r: 0.0, g: 0.90, b: 0.45)
        }
        let p = percent ?? 100
        if p >= 60 {
            return RGBColor(r: 0.0, g: 0.90, b: 0.45)
        } else if p >= 30 {
            return RGBColor(r: 1.0, g: 0.78, b: 0.0)
        } else if p >= 20 {
            return RGBColor(r: 1.0, g: 0.42, b: 0.0)
        } else {
            return RGBColor(r: 1.0, g: 0.12, b: 0.12)
        }
    }

    private func restoreDefaultSystemLight() {
        for c in GCController.controllers() {
            c.light?.color = GCColor(red: 0.02, green: 0.02, blue: 0.50)
        }
    }

    private func stopEffectTimer() {
        effectTimer?.invalidate()
        effectTimer = nil
    }

    private func syncLightPreview(rgb: RGBColor?, intensity: Double, isOff: Bool) {
        guard isPopoverVisible else { return }
        lightPreview.color = rgb?.swiftUIColor ?? (isOff ? .secondary : .accentColor)
        lightPreview.intensity = max(0, min(1, intensity))
        lightPreview.isOff = isOff
    }

    func syncPreviewNow() {
        switch lightMode {
        case .system:
            syncLightPreview(rgb: nil, intensity: 1.0, isOff: false)
        case .off:
            syncLightPreview(rgb: nil, intensity: 0.35, isOff: true)
        case .solid:
            syncLightPreview(rgb: activeBaseRGB, intensity: brightness, isOff: false)
        case .battery:
            let first = controllers.first
            let rgb = batteryRGB(for: first?.batteryPercent, state: first?.batteryState ?? .unknown)
            syncLightPreview(rgb: rgb, intensity: brightness, isOff: false)
        case .breathing, .rainbow:
            tickEffect()
        }
    }

    private func updateLightBar(force: Bool) {
        let activeControllers = GCController.controllers().filter { $0.light != nil }
        let needsEffectTimer = (lightMode == .breathing || lightMode == .rainbow) && !activeControllers.isEmpty
        if !needsEffectTimer {
            stopEffectTimer()
        }

        switch lightMode {
        case .system:
            syncLightPreview(rgb: nil, intensity: 1.0, isOff: false)
            return
        case .off:
            syncLightPreview(rgb: nil, intensity: 0.35, isOff: true)
            let off = GCColor(red: 0, green: 0, blue: 0)
            for c in activeControllers {
                c.light?.color = off
            }
        case .solid:
            syncLightPreview(rgb: activeBaseRGB, intensity: brightness, isOff: false)
            let color = activeBaseRGB.scaled(by: Float(brightness))
            for c in activeControllers {
                c.light?.color = color
            }
        case .battery:
            let first = controllers.first
            let previewRGB = batteryRGB(for: first?.batteryPercent, state: first?.batteryState ?? .unknown)
            syncLightPreview(rgb: previewRGB, intensity: brightness, isOff: false)
            for c in activeControllers {
                let (pct, state) = resolvedBattery(for: c)
                let rgb = batteryRGB(for: pct, state: state)
                c.light?.color = rgb.scaled(by: Float(brightness))
            }
        case .breathing, .rainbow:
            guard !activeControllers.isEmpty else { return }
            if effectTimer == nil || force {
                if effectTimer == nil {
                    effectStart = Date()
                    effectTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                        Task { @MainActor in
                            self?.tickEffect()
                        }
                    }
                }
                tickEffect()
            }
        }
    }

    private func tickEffect() {
        let activeControllers = GCController.controllers().filter { $0.light != nil }
        guard !activeControllers.isEmpty else {
            stopEffectTimer()
            return
        }

        let speed = max(0.25, min(3.0, effectSpeed))
        let elapsed = Date().timeIntervalSince(effectStart)

        switch lightMode {
        case .breathing:
            let cycle = 3.2 / speed
            let phase = (elapsed.truncatingRemainder(dividingBy: cycle)) / cycle * 2.0 * Double.pi
            let wave = 0.5 - 0.5 * cos(phase)
            let factor = Float((0.08 + 0.92 * wave) * brightness)
            let base = activeBaseRGB
            let color = base.scaled(by: factor)
            for c in activeControllers {
                c.light?.color = color
            }
            syncLightPreview(rgb: base, intensity: Double(factor), isOff: false)
        case .rainbow:
            let cycleDuration = 8.0 / speed
            let hue = (elapsed / cycleDuration).truncatingRemainder(dividingBy: 1.0)
            let liveRGB = RGBColor.fromHue(hue)
            let color = liveRGB.scaled(by: Float(brightness))
            for c in activeControllers {
                c.light?.color = color
            }
            syncLightPreview(rgb: liveRGB, intensity: brightness, isOff: false)
        default:
            stopEffectTimer()
        }
    }
}

// MARK: - SwiftUI Views

struct HueSliderView: View {
    let hue: Double
    let onChange: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let clamped = max(0, min(1, hue))
            let knobSize: CGFloat = 17
            let xOffset = clamped * (w - knobSize)

            ZStack(alignment: .leading) {
                LinearGradient(gradient: Gradient(colors: rainbowSpectrum), startPoint: .leading, endPoint: .trailing)
                    .frame(height: 12)
                    .clipShape(Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))

                Circle()
                    .fill(Color(hue: clamped, saturation: 1, brightness: 1))
                    .frame(width: knobSize, height: knobSize)
                    .overlay(Circle().strokeBorder(Color.white, lineWidth: 2))
                    .shadow(color: Color.black.opacity(0.28), radius: 1.5, y: 0.5)
                    .offset(x: xOffset)
            }
            .frame(height: 22)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let next = max(0, min(1, value.location.x / w))
                        onChange(next)
                    }
            )
        }
        .frame(height: 22)
    }
}

struct SettingToggleRow: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        HStack {
            Text(title)
                .font(.system(size: 12))
            Spacer()
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
        }
    }
}

struct ControllerBadgeView: View {
    let hasLight: Bool
    @ObservedObject var preview: LightPreviewState

    var body: some View {
        if !hasLight {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.accentColor.opacity(0.16))
                    .frame(width: 40, height: 40)
                Image(systemName: "gamecontroller.fill")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundColor(.accentColor)
            }
        } else if preview.isOff {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.08))
                    .frame(width: 40, height: 40)
                Image(systemName: "gamecontroller.fill")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundColor(.secondary.opacity(0.7))
            }
        } else {
            let level = max(0, min(1, preview.intensity))
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(preview.color.opacity(0.08 + 0.22 * level))
                    .frame(width: 40, height: 40)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(preview.color.opacity(0.15 + 0.45 * level), lineWidth: 0.75)
                    )
                Image(systemName: "gamecontroller.fill")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundColor(preview.color.opacity(0.28 + 0.72 * level))
                    .shadow(color: preview.color.opacity(0.55 * level), radius: 2 + 5 * level)
            }
        }
    }
}

struct ControllerCardView: View {
    let info: ControllerInfo
    let lightPreview: LightPreviewState
    var voltageMV: Int? = nil
    var uiStyle: AppUIStyle = .liquidGlass
    let onDisconnectBluetooth: () -> Void

    private var accentColor: Color { info.batteryAccentColor }
    private var batterySymbolName: String { info.batterySymbolName }
    private var statusText: String { info.batteryStatusText }

    private var durationText: String {
        let mins = Int(Date().timeIntervalSince(info.connectedAt) / 60)
        if mins < 1 { return "刚刚" }
        if mins < 60 { return "\(mins) 分钟" }
        let hrs = mins / 60
        let rem = mins % 60
        return rem == 0 ? "\(hrs) 小时" : "\(hrs) 小时 \(rem) 分"
    }

    private var hasExtraSpecs: Bool {
        info.ratedCapacitymAh != nil
            || info.usbPowerAllocationmA != nil
            || info.estimatedChargeText != nil
            || info.estimatedWirelessText != nil
            || voltageMV != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                ControllerBadgeView(hasLight: info.hasLight, preview: lightPreview)

                VStack(alignment: .leading, spacing: 3) {
                    Text(info.name)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    Text("\(info.activityState.label(batteryState: info.batteryState, activeAppName: info.activeAppName)) · \(durationText)")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: 2) {
                    HStack(spacing: 4) {
                        Image(systemName: batterySymbolName)
                            .font(.system(size: 16))
                            .foregroundColor(accentColor)
                        Text(info.batteryPercent.map { "\($0)%" } ?? "--")
                            .font(.system(size: 18, weight: .bold).monospacedDigit())
                    }
                    Text(statusText)
                        .font(.system(size: 11))
                        .foregroundColor(info.batteryState == .charging ? .blue : .secondary)
                }
                .help("DualSense 硬件按 10% 分档上报电量（5% / 15% … 85% / 95% / 100%）")
            }

            GeometryReader { geo in
                let fraction = CGFloat(info.batteryPercent ?? 0) / 100.0
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(accentColor)
                        .frame(width: max(4, geo.size.width * fraction))
                }
            }
            .frame(height: 7)

            if hasExtraSpecs || info.transport == "蓝牙" {
                Divider()
                    .opacity(0.6)

                VStack(alignment: .leading, spacing: 5.5) {
                    if info.ratedCapacitymAh != nil || info.usbPowerAllocationmA != nil {
                        HStack(spacing: 6) {
                            if let rated = info.ratedCapacitymAh {
                                if let pct = info.batteryPercent {
                                    let approx = Int(round(Double(rated) * Double(pct) / 100.0))
                                    Text("额定 \(rated) mAh（约 \(approx) mAh）")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(.secondary)
                                } else {
                                    Text("额定 \(rated) mAh")
                                        .font(.system(size: 11.5))
                                        .foregroundColor(.secondary)
                                }
                            }
                            Spacer()
                            if let mA = info.usbPowerAllocationmA {
                                let watts = String(format: "%.1fW", Double(mA) * 5.0 / 1000.0)
                                Text("USB 配额 \(mA)mA · \(watts)")
                                    .font(.system(size: 11.5).monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                        }
                    }

                    if let mv = voltageMV {
                        Text(String(format: "电芯 ADC 电压：%.2f V (%d mV)", Double(mv) / 1000.0, mv))
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundColor(.secondary)
                    }

                    if let chargeEst = info.estimatedChargeText {
                        HStack(spacing: 4) {
                            Text("预计充满：")
                                .font(.system(size: 11.5))
                                .foregroundColor(.secondary)
                            Text(chargeEst)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(.blue)
                        }
                    }

                    HStack(spacing: 4) {
                        if let wirelessEst = info.estimatedWirelessText {
                            Text(info.batteryState == .charging || info.transport == "USB 有线" ? "拔线预计续航：" : "预计可用续航：")
                                .font(.system(size: 11.5))
                                .foregroundColor(.secondary)
                            Text(wirelessEst)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(.primary.opacity(0.88))
                            if info.isWirelessEstimateLearned {
                                Text("· 已校准")
                                    .font(.system(size: 10.5))
                                    .foregroundColor(.secondary)
                            }
                        }
                        Spacer()
                        if info.transport == "蓝牙" {
                            if uiStyle == .liquidGlass {
                                Button {
                                    onDisconnectBluetooth()
                                } label: {
                                    Text("断开蓝牙")
                                        .font(.system(size: 11, weight: .medium))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 4)
                                        .ds5GlassAction(style: uiStyle, capsule: true)
                                }
                                .buttonStyle(.plain)
                            } else {
                                Button("断开蓝牙") {
                                    onDisconnectBluetooth()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .font(.system(size: 11))
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .ds5CardSurface(style: uiStyle, cornerRadius: 14, classicRadius: 10)
    }
}

struct UsageStatCell: View {
    let title: String
    let seconds: Double
    var uiStyle: AppUIStyle = .liquidGlass

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10))
                .foregroundColor(.secondary)
            Text(formatStatsDuration(seconds))
                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .ds5CardSurface(style: uiStyle, cornerRadius: 10, classicRadius: 6)
    }
}

private let sessionTimeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm"
    return f
}()

struct SessionRowView: View {
    let session: PlaySession
    let isLive: Bool
    var uiStyle: AppUIStyle = .liquidGlass

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if isLive {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 7, height: 7)
                }
                Text(session.gameName)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                let rangeText = isLive
                    ? "\(sessionTimeFormatter.string(from: session.startTime))–进行中 (\(formatStatsDuration(session.durationSeconds)))"
                    : "\(sessionTimeFormatter.string(from: session.startTime))–\(sessionTimeFormatter.string(from: session.endTime)) (\(formatStatsDuration(session.durationSeconds)))"
                Text(rangeText)
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundColor(isLive ? .green : .secondary)
            }

            HStack(spacing: 4) {
                Text(session.transport)
                if let s = session.startBatteryPct, let e = session.endBatteryPct {
                    Text("· 电量 \(s)%→\(e)%")
                }
                if let sv = session.startVoltageMV, let ev = session.endVoltageMV, abs(sv - ev) >= 15 {
                    Text(String(format: "· %.2fV→%.2fV", Double(sv) / 1000.0, Double(ev) / 1000.0))
                }
                Text("· \(EnergyEquivalents.formatWh(session.estimatedWh))")
                Text("· \(session.lightModeTitle) \(session.brightnessPct)%")
                if session.adaptiveTriggerSeconds > 0 {
                    Text("· 扳机 \(formatStatsDuration(session.adaptiveTriggerSeconds))")
                        .foregroundColor(.accentColor)
                } else if session.adaptiveTriggerUsed {
                    Text("· 自适应扳机")
                        .foregroundColor(.accentColor)
                }
            }
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundColor(.secondary)
            .lineLimit(1)

            HStack(spacing: 6) {
                Text("\(session.totalButtons) 键 (\(Int(round(session.apm))) APM)")
                if let top = session.topButton {
                    Text("· 最常 \(top.name)(\(top.count))")
                }
                if session.hapticActiveSeconds > 0 {
                    Text("· 震动 \(formatStatsDuration(session.hapticActiveSeconds))")
                }
                if session.totalStickMeters >= 0.05 {
                    Text(String(format: "· 摇杆 %.1fm", session.totalStickMeters))
                }
            }
            .font(.system(size: 10.5).monospacedDigit())
            .foregroundColor(.primary.opacity(0.85))
            .lineLimit(1)
        }
        .padding(9)
        .ds5CardSurface(
            style: uiStyle,
            cornerRadius: 12,
            classicRadius: 8,
            tint: isLive ? .green : nil
        )
    }
}

struct StickCirclePlot: View {
    let label: String
    let x: Int
    let y: Int
    var uiStyle: AppUIStyle = .liquidGlass

    private var dx: Double { Double(x - 128) }
    private var dy: Double { Double(y - 128) }
    private var deflectionPct: Int {
        min(100, Int(round(hypot(dx, dy) / 128.0 * 100.0)))
    }
    private var healthText: String {
        if deflectionPct <= 8 { return "居中良好" }
        if deflectionPct <= 18 { return "轻微偏移" }
        return "偏移/推动"
    }
    private var healthColor: Color {
        if deflectionPct <= 8 { return .green }
        if deflectionPct <= 18 { return .orange }
        return .blue
    }

    var body: some View {
        VStack(spacing: 5) {
            Canvas { ctx, size in
                let rect = CGRect(origin: .zero, size: size)
                let outer = Path(ellipseIn: rect.insetBy(dx: 0.5, dy: 0.5))
                ctx.fill(outer, with: .color(.primary.opacity(0.04)))
                ctx.stroke(outer, with: .color(.primary.opacity(0.14)), lineWidth: 0.75)

                var cross = Path()
                cross.move(to: CGPoint(x: size.width / 2, y: 6))
                cross.addLine(to: CGPoint(x: size.width / 2, y: size.height - 6))
                cross.move(to: CGPoint(x: 6, y: size.height / 2))
                cross.addLine(to: CGPoint(x: size.width - 6, y: size.height / 2))
                ctx.stroke(cross, with: .color(.primary.opacity(0.12)), lineWidth: 0.6)

                let ox = max(-27.0, min(27.0, dx / 128.0 * 27.0))
                let oy = max(-27.0, min(27.0, dy / 128.0 * 27.0))
                let cx = size.width / 2 + CGFloat(ox)
                let cy = size.height / 2 + CGFloat(oy)
                let dot = Path(ellipseIn: CGRect(x: cx - 4.5, y: cy - 4.5, width: 9, height: 9))
                ctx.fill(dot, with: .color(healthColor))
                ctx.stroke(dot, with: .color(.white.opacity(0.65)), lineWidth: 0.75)
            }
            .frame(width: 68, height: 68)

            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
            Text("(\(x), \(y)) · \(deflectionPct)%")
                .font(.system(size: 10).monospacedDigit())
                .foregroundColor(.secondary)
                .lineLimit(1)
            Text(healthText)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(healthColor)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .ds5CardSurface(style: uiStyle, cornerRadius: 12, classicRadius: 8)
    }
}

private struct HardwareRawBatteryRow: View {
    @ObservedObject var live: HardwareLiveInputState

    var body: some View {
        if let raw = live.state.snap.rawStatusByte {
            let statusNibble = (raw >> 4) & 0x0F
            let levelNibble = raw & 0x0F
            HStack {
                Text("原始电量字节")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Spacer()
                Text(String(format: "0x%02X (状态 %d · 档位 %d)", raw, statusNibble, levelNibble))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .lineLimit(1)
            }
        }
    }
}

private struct HardwareAdaptiveTriggerPill: View {
    @ObservedObject var preview: HardwarePreviewState
    @ObservedObject var live: HardwareLiveInputState
    var uiStyle: AppUIStyle = .liquidGlass

    var body: some View {
        let isManualActive = preview.leftTriggerMode != .off || preview.rightTriggerMode != .off
        let activeNow = live.state.snap.adaptiveTriggerActive || isManualActive
        Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                preview.showQuickTriggerControls.toggle()
            }
        } label: {
            HStack(spacing: 4) {
                Text(activeNow ? "自适应扳机：激活中" : "自适应扳机：手动开启")
                Image(systemName: preview.showQuickTriggerControls ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8.5, weight: .bold))
            }
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .ds5GlassChip(style: uiStyle, selected: activeNow, tint: .accentColor, classicRadius: 12)
        }
        .buttonStyle(.plain)
        .help("点击展开/收起手动自适应扳机快捷开关")
    }
}

private struct HardwareLiveSticksCard: View {
    @ObservedObject var live: HardwareLiveInputState
    var uiStyle: AppUIStyle = .liquidGlass

    var body: some View {
        let snap = live.state.snap
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                StickCirclePlot(label: "左摇杆 (L)", x: snap.lx, y: snap.ly, uiStyle: uiStyle)
                StickCirclePlot(label: "右摇杆 (R)", x: snap.rx, y: snap.ry, uiStyle: uiStyle)
            }

            VStack(spacing: 5) {
                popoverTriggerBar(label: "L2", value: snap.l2)
                popoverTriggerBar(label: "R2", value: snap.r2)
            }
            .padding(9)
            .ds5CardSurface(style: uiStyle, cornerRadius: 12, classicRadius: 8)
        }
    }

    private func popoverTriggerBar(label: String, value: Int) -> some View {
        let pct = min(100, max(0, Int(round(Double(value) / 255.0 * 100.0))))
        return HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .frame(width: 22, alignment: .leading)
            Canvas { ctx, size in
                let track = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height / 2)
                ctx.fill(track, with: .color(.primary.opacity(0.08)))
                let fillW = max(2, size.width * CGFloat(pct) / 100.0)
                let fill = Path(roundedRect: CGRect(x: 0, y: 0, width: fillW, height: size.height), cornerRadius: size.height / 2)
                ctx.fill(fill, with: .color(.accentColor))
            }
            .frame(height: 6)
            Text("\(pct)%")
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundColor(.secondary)
                .lineLimit(1)
                .frame(width: 34, alignment: .trailing)
        }
    }
}

struct HardwareStickCheckView: View {
    @ObservedObject var manager: ControllerManager
    @ObservedObject var preview: HardwarePreviewState
    let primaryController: ControllerInfo?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("设备与固件信息", systemImage: "cpu")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    if let diag = preview.diagnostics, diag.fromCache {
                        Text("蓝牙模式 · 缓存自上次 USB 读取")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    if let c = primaryController {
                        let pidHex = c.productID.map { String(format: "054C:%04X", $0) } ?? "054C:0CE6"
                        hardwareRow("型号 / USB ID", "\(c.category) (\(pidHex))")
                    }
                    if let factory = preview.factoryInfo {
                        let boardParts = [factory.boardVersion, factory.colorName].compactMap { $0 }
                        if !boardParts.isEmpty {
                            hardwareRow("主板 / 外观配色", boardParts.joined(separator: " · "))
                        }
                        if let sn = factory.serialNumber, !sn.isEmpty {
                            hardwareRow("出厂序列号", sn)
                        }
                    }
                    if let diag = preview.diagnostics {
                        hardwareRow("固件版本", diag.firmwareVersionHex)
                        hardwareRow("编译日期", "\(diag.buildDate) \(diag.buildTime)")
                        hardwareRow("硬件代号", diag.hardwareInfoHex)
                        if let mac = diag.bluetoothMAC {
                            hardwareRow("蓝牙 MAC", mac)
                        }
                    } else {
                        Text("插一次 USB-C 数据线即可读取固件版本、编译日期与硬件代号")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    if let c = primaryController {
                        if let mA = c.usbPowerAllocationmA {
                            let watts = String(format: "%.1fW", Double(mA) * 5.0 / 1000.0)
                            hardwareRow("USB 供电配额", "\(mA) mA · \(watts)")
                        }
                        if let mv = preview.factoryInfo?.batteryVoltageMV {
                            hardwareRow("电池实时电压", String(format: "%.2f V (%d mV)", Double(mv) / 1000.0, mv))
                        }
                        HardwareRawBatteryRow(live: manager.hardwareLive)
                    }
                    if let tel = preview.telemetry {
                        hardwareRow("芯片累计时长", "\(formatStatsDuration(Double(tel.totalActiveTimeSec))) · 充电 \(tel.batteryChargeCount) 次")
                    }
                }
                .padding(9)
                .ds5CardSurface(style: manager.uiStyle, cornerRadius: 12, classicRadius: 8)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label("摇杆与扳机实时体检", systemImage: "scope")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    HardwareAdaptiveTriggerPill(preview: preview, live: manager.hardwareLive, uiStyle: manager.uiStyle)
                }

                if preview.showQuickTriggerControls {
                    VStack(alignment: .leading, spacing: 6) {
                        DS5GlassGroup(style: manager.uiStyle, spacing: 5) {
                            HStack(spacing: 5) {
                                ForEach(AdaptiveTriggerMode.allCases) { mode in
                                    let selected = preview.leftTriggerMode == mode && preview.rightTriggerMode == mode
                                    Button {
                                        manager.applyQuickTriggerPreset(mode)
                                    } label: {
                                        Text(mode.shortTitle)
                                            .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 5)
                                            .ds5GlassChip(style: manager.uiStyle, selected: selected, tint: .accentColor, classicRadius: 6)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(primaryController == nil)
                                }
                            }
                        }
                        HStack {
                            Text("一键作用于 L2/R2，详细分段参数可在完整测试页调整")
                                .font(.system(size: 9.5))
                                .foregroundColor(.secondary)
                            Spacer()
                            if let err = preview.lastOutputError {
                                Text(err)
                                    .font(.system(size: 9.5))
                                    .foregroundColor(.red)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .padding(8)
                    .ds5CardSurface(style: manager.uiStyle, cornerRadius: 12, classicRadius: 8, tint: .accentColor)
                }

                if primaryController == nil {
                    Text("连接手柄后可实时检测左右摇杆归中偏差、L2/R2 行程与手动触发自适应扳机")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .ds5CardSurface(style: manager.uiStyle, cornerRadius: 12, classicRadius: 8)
                } else {
                    HardwareLiveSticksCard(live: manager.hardwareLive, uiStyle: manager.uiStyle)
                }
            }

            Button {
                manager.openHardwareTesterWindow()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "wrench.and.screwdriver.fill")
                        .font(.system(size: 13))
                        .foregroundColor(.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("打开完整硬件测试中心")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.primary)
                        Text("全按键 · 双指触控板 · 六轴陀螺仪 · 扳机精调 · 出厂数据 · 芯片历史次数")
                            .font(.system(size: 9.5))
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.accentColor)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .ds5GlassAction(style: manager.uiStyle, tint: .accentColor, cornerRadius: 12, classicRadius: 9)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func hardwareRow(_ key: String, _ value: String) -> some View {
        HStack {
            Text(key)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .lineLimit(1)
        }
    }

    private func triggerBar(label: String, value: Int) -> some View {
        let pct = min(100, max(0, Int(round(Double(value) / 255.0 * 100.0))))
        return HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .frame(width: 22, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule().fill(Color.accentColor)
                        .frame(width: max(2, geo.size.width * CGFloat(pct) / 100.0))
                }
            }
            .frame(height: 6)
            Text("\(pct)%")
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: 34, alignment: .trailing)
        }
    }
}

struct ChipLifetimeStatsView: View {
    @ObservedObject var manager: ControllerManager
    @ObservedObject var preview: HardwarePreviewState

    private func fmtNum(_ v: Int) -> String {
        sharedDecimalFormatter.string(from: NSNumber(value: v)) ?? "\(v)"
    }

    var body: some View {
        let tel = preview.telemetry
        let voltageMV = preview.factoryInfo?.batteryVoltageMV

        VStack(alignment: .leading, spacing: 10) {
            if voltageMV != nil || (tel != nil && !(tel?.isPartialOnly ?? true)) {
                VStack(alignment: .leading, spacing: 5) {
                    Label("电池与充电原始记录 (芯片 NVRAM)", systemImage: "battery.100percent")
                        .font(.system(size: 11.5, weight: .semibold))
                    if let mv = voltageMV {
                        row("实时电压读数 (ADC)", String(format: "%.2f V (%d mV)", Double(mv) / 1000.0, mv))
                    }
                    if let t = tel, !t.isPartialOnly {
                        row("充电次数 / 充满次数", "\(t.batteryChargeCount) 次 / \(t.batteryFullChargeCount) 次")
                        row("芯片总充电时长", formatLifetimeDuration(t.totalChargeTimeSec))
                        row("异常保护计数", "电压 \(t.voltageErrorCount) · 温度 \(t.tempErrorCount) · PMIC \(t.pmicErrorCount)")
                    }
                    Text("以上均为手柄芯片 NVRAM / ADC 原始读数。DualSense 无电池健康百分比寄存器，实际续航变化请以「无线耗电分析」实测为准。")
                        .font(.system(size: 9.5))
                        .foregroundColor(.secondary)
                }
                .padding(9)
                .ds5CardSurface(style: manager.uiStyle, cornerRadius: 12, classicRadius: 8)
            }

            if let t = tel {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("芯片出厂累计时长", systemImage: "cpu")
                            .font(.system(size: 11.5, weight: .semibold))
                        Spacer()
                        if t.fromCache {
                            Text("缓存")
                                .font(.system(size: 9.5))
                                .foregroundColor(.secondary)
                        }
                    }
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                        lifetimeCell("总活动时间", formatLifetimeDuration(t.totalActiveTimeSec))
                        lifetimeCell("总充电时间", t.isPartialOnly ? "--" : formatLifetimeDuration(t.totalChargeTimeSec))
                        lifetimeCell("触感马达时间", t.isPartialOnly ? "--" : formatLifetimeDuration(t.hapticActiveTimeSec))
                        lifetimeCell("左扳机发力", t.isPartialOnly ? "--" : formatLifetimeDuration(t.adaptiveTriggerLeftSec))
                        lifetimeCell("右扳机发力", t.isPartialOnly ? "--" : formatLifetimeDuration(t.adaptiveTriggerRightSec))
                        lifetimeCell("NVRAM 记录", t.isPartialOnly ? "部分支持" : "\(fmtNum(t.totalRecordCount)) 条")
                    }
                }

                if !t.isPartialOnly && !t.buttons.isEmpty {
                    let sortedButtons = t.buttons.sorted { $0.count > $1.count }
                    let maxCount = max(1, sortedButtons.first?.count ?? 1)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Label("全按键历史累计", systemImage: "hand.tap.fill")
                                .font(.system(size: 11.5, weight: .semibold))
                            Spacer()
                            Text("共 \(fmtNum(t.totalHardwareButtonPresses)) 次")
                                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                .foregroundColor(.accentColor)
                        }
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 5) {
                            ForEach(sortedButtons) { item in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 4) {
                                        Text(item.label)
                                            .font(.system(size: 10.5))
                                            .lineLimit(1)
                                        Spacer()
                                        Text(fmtNum(item.count))
                                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                    }
                                    GeometryReader { geo in
                                        ZStack(alignment: .leading) {
                                            Capsule().fill(Color.primary.opacity(0.07))
                                            Capsule().fill(Color.accentColor.opacity(0.75))
                                                .frame(width: max(2, geo.size.width * CGFloat(item.count) / CGFloat(maxCount)))
                                        }
                                    }
                                    .frame(height: 3)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 5)
                                .ds5CardSurface(style: manager.uiStyle, cornerRadius: 9, classicRadius: 6)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        Label("摇杆磨损与连接详情", systemImage: "circle.circle")
                            .font(.system(size: 11.5, weight: .semibold))
                        VStack(alignment: .leading, spacing: 4) {
                            row("左摇杆 X / Y 循环", "\(fmtNum(t.leftXRoundTrip)) / \(fmtNum(t.leftYRoundTrip)) (范围 \(t.leftXDynamicRange)/\(t.leftYDynamicRange))")
                            row("右摇杆 X / Y 循环", "\(fmtNum(t.rightXRoundTrip)) / \(fmtNum(t.rightYRoundTrip)) (范围 \(t.rightXDynamicRange)/\(t.rightYDynamicRange))")
                            row("USB / 蓝牙连接", "\(t.usbConnectCount) 次 / \(t.bluetoothConnectCount) 次 (超时 \(t.bluetoothTimeoutCount))")
                            row("充电器 / 耳机 / 耳麦", "\(t.batteryChargerConnectCount) / \(t.headphoneDetectCount) / \(t.headsetDetectCount) 次")
                            row("USB 协议 (SDP/CDP/DCP/1.5A/3A)", "\(t.usbSdpCount)/\(t.usbCdpCount)/\(t.usbDcpCount)/\(t.usbTypeC15Count)/\(t.usbTypeC30Count)")
                            row("副CPU错 / 加密认证", "\(t.subcpuErrorCount) 次 · 成功 \(t.authSuccessCount)/失败 \(t.authFailCount)/质询 \(t.authChallengeCount)")
                        }
                        .padding(9)
                        .ds5CardSurface(style: manager.uiStyle, cornerRadius: 12, classicRadius: 8)
                    }
                }
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "cpu")
                        .font(.system(size: 22))
                        .foregroundColor(.secondary)
                    Text("尚未读取到芯片 NVRAM 终生统计")
                        .font(.system(size: 12, weight: .medium))
                    Text("连接手柄后会自动读取或点击右上角「刷新」（需固件支持 0x70 遥测块）")
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            }
        }
    }

    private func row(_ key: String, _ val: String) -> some View {
        HStack(spacing: 6) {
            Text(key)
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .lineLimit(1)
            Spacer()
            Text(val)
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .lineLimit(1)
        }
    }

    private func lifetimeCell(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10))
                .foregroundColor(.secondary)
            Text(value)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .ds5CardSurface(style: manager.uiStyle, cornerRadius: 9, classicRadius: 6)
    }
}

struct ControlQuickHardwareCard: View {
    @ObservedObject var manager: ControllerManager
    @ObservedObject var preview: HardwarePreviewState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("快捷手感与指示灯", systemImage: "slider.horizontal.3")
                .font(.system(size: 13, weight: .semibold))

            VStack(alignment: .leading, spacing: 4) {
                Text("自适应扳机 (L2 / R2)")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                DS5GlassGroup(style: manager.uiStyle, spacing: 5) {
                    HStack(spacing: 5) {
                        ForEach(AdaptiveTriggerMode.allCases) { mode in
                            let selected = preview.leftTriggerMode == mode && preview.rightTriggerMode == mode
                            chipButton(mode.shortTitle, selected: selected) {
                                manager.applyQuickTriggerPreset(mode)
                            }
                        }
                    }
                }
            }

            HStack(spacing: 10) {
                Text("静音按键灯")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize()
                DS5GlassGroup(style: manager.uiStyle, spacing: 5) {
                    HStack(spacing: 5) {
                        ForEach(MuteLEDMode.allCases) { mode in
                            chipButton(mode.title, selected: preview.muteLED == mode) {
                                manager.applyMuteLED(mode)
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .ds5CardSurface(style: manager.uiStyle, cornerRadius: 14, classicRadius: 10)
    }

    private func chipButton(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: selected ? .semibold : .medium))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .ds5GlassChip(style: manager.uiStyle, selected: selected, tint: .accentColor, classicRadius: 6)
        }
        .buttonStyle(.plain)
    }
}

struct PopoverView: View {
    @ObservedObject var manager: ControllerManager
    @ObservedObject var statsStore: UsageStatsStore

    private var hasAnyLightController: Bool {
        manager.controllers.contains(where: \.hasLight)
    }

    private var brightnessSliderRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "sun.min")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            Slider(value: $manager.brightness, in: 0.1...1.0)
            Image(systemName: "sun.max.fill")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
        }
    }

    private var speedSliderRow: some View {
        HStack(spacing: 8) {
            Text("速度")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            Slider(value: $manager.effectSpeed, in: 0.25...3.0)
            Text(String(format: "%.1fx", manager.effectSpeed))
                .font(.system(size: 12).monospacedDigit())
                .foregroundColor(.secondary)
                .frame(width: 34, alignment: .trailing)
        }
    }

    private var presetRow: some View {
        HStack(spacing: 0) {
            ForEach(lightPresets) { preset in
                let isSelected = manager.selectedPresetIndex == preset.id
                Button {
                    manager.selectPreset(preset.id)
                } label: {
                    Circle()
                        .fill(preset.rgb.swiftUIColor)
                        .frame(width: 26, height: 26)
                        .overlay(
                            Circle().strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5)
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(Color.primary, lineWidth: isSelected ? 2 : 0)
                                .padding(-3)
                        )
                }
                .buttonStyle(.plain)
                .help(preset.name)
                if preset.id != lightPresets.last?.id {
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private var controlTabContent: some View {
        let voltageMV = manager.hardwarePreview.factoryInfo?.batteryVoltageMV

        VStack(alignment: .leading, spacing: 11) {
            if manager.controllers.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "gamecontroller")
                        .font(.system(size: 32))
                        .foregroundColor(.secondary)
                    Text("未检测到 DualSense 手柄")
                        .font(.system(size: 14, weight: .medium))
                    Text("通过蓝牙或 USB-C 连接手柄后将自动显示")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 42)
                .ds5CardSurface(style: manager.uiStyle, cornerRadius: 14, classicRadius: 10)
            } else {
                ForEach(Array(manager.controllers.enumerated()), id: \.element.id) { idx, info in
                    ControllerCardView(
                        info: info,
                        lightPreview: manager.lightPreview,
                        voltageMV: idx == 0 ? voltageMV : nil,
                        uiStyle: manager.uiStyle,
                        onDisconnectBluetooth: { manager.manualDisconnectBluetooth() }
                    )
                }
            }

            if hasAnyLightController {
                VStack(alignment: .leading, spacing: 11) {
                    HStack {
                        Label("灯条控制", systemImage: "lightbulb.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.primary)
                        Spacer()
                        if manager.lightMode != .system && manager.lightMode != .off {
                            Text("\(Int(round(manager.brightness * 100)))%")
                                .font(.system(size: 12).monospacedDigit())
                                .foregroundColor(.secondary)
                        }
                    }

                    Picker("", selection: $manager.lightMode) {
                        ForEach(LightMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    if manager.lightMode == .solid {
                        presetRow
                        HueSliderView(hue: manager.customHue) { nextHue in
                            manager.setCustomHue(nextHue)
                        }
                        brightnessSliderRow
                    } else if manager.lightMode == .breathing {
                        presetRow
                        HueSliderView(hue: manager.customHue) { nextHue in
                            manager.setCustomHue(nextHue)
                        }
                        speedSliderRow
                        brightnessSliderRow
                    } else if manager.lightMode == .rainbow {
                        Text("平滑全彩 RGB 循环")
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                        speedSliderRow
                        brightnessSliderRow
                    } else if manager.lightMode == .battery {
                        Text("满电绿 · 中电黄 · 低电红 · 充电蓝")
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                        brightnessSliderRow
                    } else if manager.lightMode == .system {
                        Text("交由系统或游戏控制灯条颜色")
                            .font(.system(size: 11.5))
                            .foregroundColor(.secondary)
                    }
                }
                .padding(12)
                .ds5CardSurface(style: manager.uiStyle, cornerRadius: 14, classicRadius: 10)
            }

            if !manager.controllers.isEmpty {
                ControlQuickHardwareCard(manager: manager, preview: manager.hardwarePreview)
            }
        }
    }

    @ViewBuilder
    private var statsTabContent: some View {
        let activeSummary = statsStore.summary(for: statsStore.statsRange)
        let samples = statsStore.recentSamples(for: statsStore.statsRange)
        let ratedWh = Double(manager.controllers.first?.ratedCapacitymAh ?? 1560) * 3.65 / 1000.0
        let totalWh = activeSummary.totalEstimatedWh

        VStack(alignment: .leading, spacing: 10) {
            VStack(spacing: 6) {
                Picker("", selection: $statsStore.statsSubTab) {
                    Text("总览").tag(0)
                    Text("游玩时段").tag(1)
                    Text("芯片终生").tag(2)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if statsStore.statsSubTab != 2 {
                    Picker("", selection: $statsStore.statsRange) {
                        ForEach(StatsRange.allCases) { r in
                            Text(r.title).tag(r)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                } else {
                    HStack {
                        Text("跨 PS5 / PC / Mac 出厂硬件 NVRAM 累计")
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                        Spacer()
                        Button {
                            manager.refreshHardwareDiagnosticsNow()
                        } label: {
                            Label(manager.hardwarePreview.isLoadingExtended ? "读取中" : "刷新", systemImage: "arrow.clockwise")
                                .font(.system(size: 10.5))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(manager.hardwarePreview.isLoadingExtended || manager.controllers.isEmpty)
                    }
                }
            }

            if statsStore.statsSubTab == 0 {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                    UsageStatCell(title: "无线游玩", seconds: activeSummary.wirelessPlayingSeconds, uiStyle: manager.uiStyle)
                    UsageStatCell(title: "无线空置", seconds: activeSummary.wirelessIdleSeconds, uiStyle: manager.uiStyle)
                    UsageStatCell(title: "有线游玩", seconds: activeSummary.usbPlayingSeconds, uiStyle: manager.uiStyle)
                    UsageStatCell(title: "有线充/空置", seconds: activeSummary.usbIdleSeconds, uiStyle: manager.uiStyle)
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("累计估算耗电")
                            .font(.system(size: 11, weight: .semibold))
                        Spacer()
                        if totalWh >= 1.0 {
                            Text("\(EnergyEquivalents.formatWh(totalWh)) · \(EnergyEquivalents.kwhText(totalWh))")
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .foregroundColor(.accentColor)
                        } else {
                            Text(EnergyEquivalents.formatWh(totalWh))
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .foregroundColor(.accentColor)
                        }
                    }

                    HStack(spacing: 4) {
                        Text("无线 \(EnergyEquivalents.formatWh(activeSummary.wirelessEstimatedWh))")
                        if activeSummary.wirelessDroppedPct > 0 {
                            Text("(实测掉电 \(Int(round(activeSummary.wirelessDroppedPct)))%)")
                        }
                        Text("|")
                        Text("有线 \(EnergyEquivalents.formatWh(activeSummary.usbEstimatedWh))")
                    }
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundColor(.secondary)

                    if activeSummary.lightEstimatedWh > 0 || activeSummary.hapticActiveSeconds > 0 || activeSummary.adaptiveTriggerSeconds > 0 {
                        Text("明细：灯效 \(EnergyEquivalents.formatWh(activeSummary.lightEstimatedWh)) · 震动 \(formatStatsDuration(activeSummary.hapticActiveSeconds))(\(EnergyEquivalents.formatWh(activeSummary.hapticEstimatedWh))) · 扳机 \(formatStatsDuration(activeSummary.adaptiveTriggerSeconds))(\(EnergyEquivalents.formatWh(activeSummary.triggerEstimatedWh)))")
                            .font(.system(size: 9.5).monospacedDigit())
                            .foregroundColor(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 2.5) {
                        Text("🔋 约等于 \(EnergyEquivalents.aaBatteriesText(totalWh))")
                        Text("🫖 约等于 \(EnergyEquivalents.kettleText(totalWh))")
                        Text("🎮 约等于 \(EnergyEquivalents.fullCyclesText(totalWh, ratedWh: ratedWh))")
                    }
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundColor(.primary.opacity(0.86))
                }
                .padding(9)
                .ds5CardSurface(style: manager.uiStyle, cornerRadius: 12, classicRadius: 8)

                VStack(alignment: .leading, spacing: 6) {
                    let playMins = max(activeSummary.totalPlayingSeconds / 60.0, 1.0 / 60.0)
                    let apm = activeSummary.totalButtons > 0 ? Int(round(Double(activeSummary.totalButtons) / playMins)) : 0
                    let l2Count = activeSummary.buttonCounts["L2"] ?? 0
                    let r2Count = activeSummary.buttonCounts["R2"] ?? 0
                    HStack {
                        Text("操控战报")
                            .font(.system(size: 11, weight: .semibold))
                        Spacer()
                        Text("总按键 \(activeSummary.totalButtons) 次 · \(apm) APM")
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundColor(.accentColor)
                    }
                    HStack(spacing: 6) {
                        Text("扳机 L2 \(l2Count) / R2 \(r2Count) 次")
                        Spacer()
                        Text(String(format: "摇杆 左 %.1fm · 右 %.1fm", activeSummary.leftStickMeters, activeSummary.rightStickMeters))
                    }
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundColor(.secondary)

                    let topBtns = activeSummary.buttonCounts
                        .filter { $0.value > 0 }
                        .sorted { $0.value > $1.value }
                        .prefix(4)
                    if !topBtns.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(Array(topBtns), id: \.key) { item in
                                Text("\(item.key) \(item.value)")
                                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(Color.primary.opacity(0.06)))
                            }
                        }
                    }
                }
                .padding(9)
                .ds5CardSurface(style: manager.uiStyle, cornerRadius: 12, classicRadius: 8)

                let lightEntries = activeSummary.lightModeSeconds
                    .filter { $0.value >= 1 }
                    .sorted { $0.value > $1.value }
                if !lightEntries.isEmpty {
                    let lightSummaryText = lightEntries.map { entry in
                        let title = LightMode(rawValue: entry.key)?.title ?? entry.key
                        return "\(title) \(formatStatsDuration(entry.value))"
                    }.joined(separator: " · ")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("灯效分布")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(.secondary)
                        Text(lightSummaryText)
                            .font(.system(size: 10.5))
                            .foregroundColor(.primary.opacity(0.85))
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("无线耗电分析")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(.secondary)
                    if samples.isEmpty {
                        Text("无线游玩掉电满 10% 后自动生成灯效/游戏耗电对比")
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(samples.prefix(3)) { s in
                            HStack {
                                let triggerTag = s.adaptiveTriggerUsed ? " · 自适应扳机" : ""
                                Text("\(s.gameName) · \(s.lightModeTitle) \(s.brightnessPct)%\(triggerTag)")
                                    .font(.system(size: 10.5))
                                    .lineLimit(1)
                                Spacer()
                                Text("每10% 约 \(Int(round(s.minutesPer10Pct))) 分钟")
                                    .font(.system(size: 10.5).monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }

                let topGames = activeSummary.gameSeconds
                    .filter { !manager.onlyRecordGameApps || !GameAppClassifier.isLikelyNonGameAppName($0.key) }
                    .sorted { $0.value > $1.value }
                    .prefix(4)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("游戏分布")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(.secondary)
                        if manager.onlyRecordGameApps {
                            Text("仅游戏")
                                .font(.system(size: 9, weight: .medium))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                                .foregroundColor(.accentColor)
                        }
                    }
                    if topGames.isEmpty {
                        Text("打开支持手柄的游戏后将自动识别并统计各游戏时长")
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(Array(topGames), id: \.key) { item in
                            HStack {
                                Text(item.key)
                                    .font(.system(size: 11))
                                    .lineLimit(1)
                                Spacer()
                                Text(formatStatsDuration(item.value))
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }
            } else if statsStore.statsSubTab == 1 {
                let sessions = statsStore.sessions(for: statsStore.statsRange)
                if let live = manager.activeSession, statsStore.statsRange == .today {
                    SessionRowView(session: live, isLive: true, uiStyle: manager.uiStyle)
                }
                if sessions.isEmpty && (manager.activeSession == nil || statsStore.statsRange != .today) {
                    VStack(spacing: 6) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 22))
                            .foregroundColor(.secondary)
                        Text("暂无完整游玩时段记录")
                            .font(.system(size: 12, weight: .medium))
                        Text("只要用手柄操作，结束后就会自动生成每段游玩战报")
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
                } else {
                    ForEach(sessions) { s in
                        SessionRowView(session: s, isLive: false, uiStyle: manager.uiStyle)
                    }
                }
            } else {
                ChipLifetimeStatsView(manager: manager, preview: manager.hardwarePreview)
            }
        }
    }

    @ViewBuilder
    private var settingsTabContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 10) {
                    if let icon = manager.currentAppIconImage() {
                        Image(nsImage: icon)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 40, height: 40)
                            .id(manager.isDarkAppearanceEffective ? "dark" : "light")
                    } else {
                        Image(systemName: "gamecontroller.fill")
                            .font(.system(size: 22))
                            .foregroundColor(.accentColor)
                            .frame(width: 40, height: 40)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("外观与图标")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text("\(manager.uiStyle.title) · \(manager.isDarkAppearanceEffective ? "深色暗夜次元" : "浅色白昼次元")")
                            .font(.system(size: 10.5))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("外观模式")
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                    Picker("外观模式", selection: $manager.appearanceMode) {
                        ForEach(AppAppearanceMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("界面材质")
                        .font(.system(size: 10.5))
                        .foregroundColor(.secondary)
                    Picker("界面材质", selection: $manager.uiStyle) {
                        ForEach(AppUIStyle.allCases) { style in
                            Text(style.title).tag(style)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                }
            }
            .padding(10)
            .ds5CardSurface(style: manager.uiStyle, cornerRadius: 14, classicRadius: 10)

            VStack(alignment: .leading, spacing: 9) {
                SettingToggleRow(title: "菜单栏显示电量", isOn: $manager.showPercentInMenuBar)
                SettingToggleRow(title: "未连接时隐藏菜单栏图标", isOn: $manager.hideWhenDisconnected)
                SettingToggleRow(title: "连接手柄时弹出悬浮窗", isOn: $manager.showConnectHUDEnabled)
                SettingToggleRow(title: "低电量系统通知 (≤20%)", isOn: $manager.lowBatteryAlertEnabled)
                SettingToggleRow(title: "游戏分布仅识别游戏应用", isOn: $manager.onlyRecordGameApps)
                HStack {
                    Text("无线空置自动断连")
                        .font(.system(size: 12))
                    Spacer()
                    Picker("", selection: $manager.wirelessIdleDisconnectMinutes) {
                        Text("关闭").tag(0)
                        Text("5 分钟").tag(5)
                        Text("10 分钟").tag(10)
                        Text("15 分钟").tag(15)
                        Text("30 分钟").tag(30)
                        Text("60 分钟").tag(60)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .frame(width: 96, alignment: .trailing)
                }
                SettingToggleRow(title: "开机自动启动", isOn: $manager.launchAtLogin)
            }
            .padding(10)
            .ds5CardSurface(style: manager.uiStyle, cornerRadius: 14, classicRadius: 10)

            VStack(alignment: .leading, spacing: 8) {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([statsStore.fileURL])
                } label: {
                    HStack {
                        Label("在 Finder 中显示统计文件…", systemImage: "folder")
                        Spacer()
                        Image(systemName: "arrow.up.forward")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))

                Divider().opacity(0.5)

                Button {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Game-Controller-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    HStack {
                        Label("打开 macOS 游戏控制器设置…", systemImage: "gear")
                        Spacer()
                        Image(systemName: "arrow.up.forward")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))

                Divider().opacity(0.5)

                if manager.pendingClearConfirm {
                    HStack(spacing: 8) {
                        Text("确认清空全部历史统计？")
                            .font(.system(size: 11.5))
                            .foregroundColor(.red)
                        Spacer()
                        Button("取消") {
                            manager.pendingClearConfirm = false
                        }
                        .controlSize(.small)
                        Button("确认清空") {
                            statsStore.clearAll()
                            manager.pendingClearConfirm = false
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    }
                } else {
                    Button {
                        manager.pendingClearConfirm = true
                    } label: {
                        HStack {
                            Label("清空历史统计数据", systemImage: "trash")
                                .foregroundColor(.orange)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                }
            }
            .padding(10)
            .ds5CardSurface(style: manager.uiStyle, cornerRadius: 14, classicRadius: 10)

            Button {
                NSApp.terminate(nil)
            } label: {
                Text("退出 DS5Bar")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.red)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .ds5GlassAction(
                        style: manager.uiStyle,
                        tint: .red,
                        cornerRadius: 12,
                        classicRadius: 8,
                        capsule: manager.uiStyle == .liquidGlass
                    )
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var popoverTabContent: some View {
        switch manager.selectedTab {
        case .control:
            controlTabContent
        case .stats:
            statsTabContent
        case .hardware:
            HardwareStickCheckView(
                manager: manager,
                preview: manager.hardwarePreview,
                primaryController: manager.controllers.first
            )
        case .settings:
            settingsTabContent
        }
    }

    @ViewBuilder
    private var floatingGlassDock: some View {
        let dockContent = DS5GlassGroup(style: .liquidGlass, spacing: 4) {
            HStack(spacing: 4) {
                ForEach(AppTab.allCases) { tab in
                    let isSelected = manager.selectedTab == tab
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            manager.selectedTab = tab
                        }
                    } label: {
                        VStack(spacing: 2.5) {
                            Image(systemName: tab.systemImage)
                                .font(.system(size: 15.5, weight: isSelected ? .semibold : .regular))
                            Text(tab.title)
                                .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                        }
                        .foregroundColor(isSelected ? .accentColor : .secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(isSelected ? Color.accentColor.opacity(0.20) : Color.clear)
                        )
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }

        if #available(macOS 26.0, *) {
            dockContent
                .glassEffect(.regular, in: Capsule())
        } else {
            dockContent
                .background(
                    Capsule()
                        .fill(.regularMaterial)
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.75))
                )
        }
    }

    var body: some View {
        Group {
            if manager.uiStyle == .liquidGlass {
                ZStack(alignment: .bottom) {
                    ScrollView(.vertical, showsIndicators: true) {
                        popoverTabContent
                            .padding(.horizontal, 14)
                            .padding(.top, 14)
                            .padding(.bottom, 76)
                    }
                    .frame(height: 484)

                    LinearGradient(
                        colors: [
                            Color(NSColor.windowBackgroundColor).opacity(0.0),
                            Color(NSColor.windowBackgroundColor).opacity(0.70)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 68)
                    .allowsHitTesting(false)

                    floatingGlassDock
                        .padding(.horizontal, 12)
                        .padding(.bottom, 10)
                }
            } else {
                VStack(spacing: 0) {
                    ScrollView(.vertical, showsIndicators: true) {
                        popoverTabContent
                            .padding(14)
                    }
                    .frame(height: 430)

                    Divider()

                    HStack(spacing: 4) {
                        ForEach(AppTab.allCases) { tab in
                            let isSelected = manager.selectedTab == tab
                            Button {
                                manager.selectedTab = tab
                            } label: {
                                VStack(spacing: 3) {
                                    Image(systemName: tab.systemImage)
                                        .font(.system(size: 16, weight: isSelected ? .semibold : .regular))
                                    Text(tab.title)
                                        .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                                }
                                .foregroundColor(isSelected ? .accentColor : .secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(height: 54)
                }
            }
        }
        .frame(width: 386)
    }
}

// MARK: - Compact Menu Bar Battery Image

private func makeMenuBarBatteryImage(percent: Int, isCharging: Bool) -> NSImage {
    let clampedPct = max(0, min(100, percent))
    let isLowRed = clampedPct <= 20 && !isCharging
    let baseColor: NSColor = isLowRed ? .systemRed : .black
    let gamepadColor: NSColor = isLowRed ? .labelColor : .black

    let gpConfig = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
        .applying(NSImage.SymbolConfiguration(paletteColors: [gamepadColor]))
    let gpImage = NSImage(systemSymbolName: "gamecontroller.fill", accessibilityDescription: "DualSense")?
        .withSymbolConfiguration(gpConfig)
    let gpSize = gpImage?.size ?? NSSize(width: 14, height: 10)

    let bodyX = ceil(gpSize.width) + 2.5
    let bodyWidth: CGFloat = (isCharging || clampedPct >= 100) ? 26.5 : 23.0
    let bodyHeight: CGFloat = 12.5
    let bodyY: CGFloat = (18.0 - bodyHeight) / 2.0
    let bodyRect = NSRect(x: bodyX, y: bodyY, width: bodyWidth, height: bodyHeight)
    let nubRect = NSRect(x: bodyRect.maxX + 1.0, y: (18.0 - 4.4) / 2.0, width: 1.5, height: 4.4)
    let totalWidth = ceil(nubRect.maxX + 1.0)

    let image = NSImage(size: NSSize(width: totalWidth, height: 18.0), flipped: false) { _ in
        if let gpImage {
            let gpRect = NSRect(x: 0, y: (18.0 - gpSize.height) / 2.0, width: gpSize.width, height: gpSize.height)
            gpImage.draw(in: gpRect)
        }

        let bodyPath = NSBezierPath(roundedRect: bodyRect, xRadius: 3.2, yRadius: 3.2)
        let nubPath = NSBezierPath(roundedRect: nubRect, xRadius: 0.75, yRadius: 0.75)

        let font = NSFont.monospacedDigitSystemFont(ofSize: 9.2, weight: .bold)
        let label = "\(clampedPct)" as NSString
        let measureAttrs: [NSAttributedString.Key: Any] = [.font: font]
        let textSize = label.size(withAttributes: measureAttrs)
        let textY = bodyRect.midY - textSize.height / 2.0 + 0.3

        let boltW: CGFloat = 4.6
        let boltH: CGFloat = 8.2
        let boltGap: CGFloat = 0.8
        let groupW = isCharging ? (textSize.width + boltGap + boltW) : textSize.width
        let startX = bodyRect.midX - groupW / 2.0

        func drawBolt(color: NSColor) {
            guard isCharging else { return }
            let bx = startX + textSize.width + boltGap
            let by = bodyRect.midY - boltH / 2.0
            let bolt = NSBezierPath()
            bolt.move(to: NSPoint(x: bx + 0.62 * boltW, y: by + boltH))
            bolt.line(to: NSPoint(x: bx, y: by + 0.44 * boltH))
            bolt.line(to: NSPoint(x: bx + 0.46 * boltW, y: by + 0.44 * boltH))
            bolt.line(to: NSPoint(x: bx + 0.38 * boltW, y: by))
            bolt.line(to: NSPoint(x: bx + boltW, y: by + 0.56 * boltH))
            bolt.line(to: NSPoint(x: bx + 0.54 * boltW, y: by + 0.56 * boltH))
            bolt.close()
            color.setFill()
            bolt.fill()
        }

        if clampedPct >= 50 {
            baseColor.withAlphaComponent(0.36).setFill()
            bodyPath.fill()

            if let ctx = NSGraphicsContext.current {
                ctx.saveGraphicsState()
                bodyPath.addClip()
                baseColor.setFill()
                NSRect(
                    x: bodyRect.minX,
                    y: bodyRect.minY,
                    width: bodyRect.width * CGFloat(clampedPct) / 100.0,
                    height: bodyRect.height
                ).fill()
                ctx.restoreGraphicsState()
            }

            baseColor.withAlphaComponent(0.45).setStroke()
            bodyPath.lineWidth = 0.55
            bodyPath.stroke()

            baseColor.withAlphaComponent(clampedPct >= 100 ? 0.9 : 0.45).setFill()
            nubPath.fill()

            if let cg = NSGraphicsContext.current?.cgContext {
                cg.saveGState()
                cg.setBlendMode(.destinationOut)
                label.draw(at: NSPoint(x: startX, y: textY), withAttributes: [.font: font, .foregroundColor: NSColor.black])
                drawBolt(color: .black)
                cg.restoreGState()
            }
        } else {
            baseColor.withAlphaComponent(0.14).setFill()
            bodyPath.fill()

            if let ctx = NSGraphicsContext.current {
                ctx.saveGraphicsState()
                bodyPath.addClip()
                baseColor.withAlphaComponent(0.35).setFill()
                NSRect(
                    x: bodyRect.minX,
                    y: bodyRect.minY,
                    width: bodyRect.width * CGFloat(clampedPct) / 100.0,
                    height: bodyRect.height
                ).fill()
                ctx.restoreGraphicsState()
            }

            baseColor.withAlphaComponent(0.85).setStroke()
            bodyPath.lineWidth = 1.05
            bodyPath.stroke()

            baseColor.withAlphaComponent(0.65).setFill()
            nubPath.fill()

            label.draw(at: NSPoint(x: startX, y: textY), withAttributes: [.font: font, .foregroundColor: baseColor])
            drawBolt(color: baseColor)
        }
        return true
    }

    image.isTemplate = !isLowRed
    return image
}

// MARK: - AppDelegate & Status Item

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var manager: ControllerManager!
    private var temporarilyVisible = false
    private var isStartingUp = true
    private var fallbackAnchorWindow: NSWindow?
    private var hardwareTesterWindowController: HardwareTesterWindowController?
    private var themeObserver: NSObjectProtocol?
    private var lastAppliedIconIsDark: Bool?
    private var isApplyingAppearance = false

    nonisolated override init() {
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        if Bundle.main.bundleURL.pathExtension == "app" {
            ControllerNotifications.requestPermission()
        }
        manager = ControllerManager()
        manager.onStatusChange = { [weak self] in
            self?.updateStatusItem()
        }
        manager.onAppearanceChange = { [weak self] in
            self?.applyAppearance()
        }
        manager.onOpenPopoverRequested = { [weak self] in
            self?.showPopover()
        }
        manager.onOpenHardwareTesterRequested = { [weak self] in
            self?.openHardwareTesterWindow()
        }

        themeObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.applyAppearance()
            }
        }

        let ud = UserDefaults.standard
        for posKey in ["NSStatusItem Preferred Position DS5BarStatusItem", "NSStatusItem Preferred Position Item-0"] {
            if ud.object(forKey: posKey) == nil {
                ud.set(380.0, forKey: posKey)
            }
        }
        for visKey in ["NSStatusItem VisibleCC DS5BarStatusItem", "NSStatusItem VisibleCC Item-0"] {
            if ud.object(forKey: visKey) == nil {
                ud.set(true, forKey: visKey)
            }
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "DS5BarStatusItem"
        if let button = statusItem.button {
            let img = NSImage(systemSymbolName: "gamecontroller.fill", accessibilityDescription: "DualSense")
            img?.isTemplate = true
            button.image = img
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(togglePopover(_:))
        }

        let hosting = NSHostingController(rootView: PopoverView(manager: manager, statsStore: manager.statsStore))
        hosting.sizingOptions = .preferredContentSize

        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = hosting

        applyAppearance()
        updateStatusItem()

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, let btn = self.statusItem.button else { return }
            let winFrame = btn.window?.frame ?? .zero
            let winVisible = btn.window?.isVisible ?? false
            let screenFrame = (btn.window?.screen ?? NSScreen.main)?.frame ?? .zero
            let imgWidth = btn.image?.size.width ?? 0
            let msg = "DS5Bar statusItem check: itemVisible=\(self.statusItem.isVisible ? 1 : 0) winVisible=\(winVisible ? 1 : 0) winFrame=\(NSStringFromRect(winFrame)) screenFrame=\(NSStringFromRect(screenFrame)) imgWidth=\(imgWidth)"
            Logger(subsystem: "com.drago.DS5Bar", category: "statusItem").notice("\(msg, privacy: .public)")
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.isStartingUp = false
            self?.updateStatusItem()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        manager.finalizeActiveSession()
        manager.statsStore.flush()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if manager.controllers.isEmpty {
            temporarilyVisible = true
            updateStatusItem()
        }
        showPopover()
        return true
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        if popover.isShown {
            popover.performClose(sender)
        } else {
            showPopover()
        }
    }

    private func isStatusButtonOnScreen(_ button: NSStatusBarButton) -> Bool {
        guard let win = button.window, win.isVisible, win.frame.width > 0 else {
            return false
        }
        let screen = win.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let sf = screen?.frame else { return false }
        return win.frame.minX >= sf.minX
            && win.frame.maxX <= sf.maxX
            && win.frame.minY >= sf.maxY - 60
    }

    private func applyAppearance() {
        guard !isApplyingAppearance else { return }
        isApplyingAppearance = true
        defer { isApplyingAppearance = false }

        let target = manager.appearanceMode.nsAppearance
        if NSApp.appearance?.name != target?.name {
            NSApp.appearance = target
        }
        if popover?.appearance?.name != target?.name {
            popover?.appearance = target
        }
        if let popWin = popover?.contentViewController?.view.window, popWin.appearance?.name != target?.name {
            popWin.appearance = target
        }
        hardwareTesterWindowController?.applyAppearance(target)

        let isDark: Bool
        switch manager.appearanceMode {
        case .light:
            isDark = false
        case .dark:
            isDark = true
        case .system:
            if target == nil {
                let style = UserDefaults.standard.string(forKey: "AppleInterfaceStyle")
                isDark = (style == "Dark") || (NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
            } else {
                isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            }
        }

        if manager.isDarkAppearanceEffective != isDark {
            manager.isDarkAppearanceEffective = isDark
        }

        if lastAppliedIconIsDark != isDark, let img = manager.currentAppIconImage() {
            lastAppliedIconIsDark = isDark
            NSApp.applicationIconImage = img
        }
    }

    private func openHardwareTesterWindow() {
        if popover.isShown {
            popover.performClose(nil)
        }
        if hardwareTesterWindowController == nil {
            hardwareTesterWindowController = HardwareTesterWindowController(manager: manager)
        }
        hardwareTesterWindowController?.showWindow()
    }

    private func cleanupFallbackAnchor() {
        fallbackAnchorWindow?.orderOut(nil)
        fallbackAnchorWindow = nil
    }

    private func showPopover() {
        manager.isPopoverVisible = true
        manager.refresh()
        manager.syncPreviewNow()
        cleanupFallbackAnchor()
        NSApp.activate(ignoringOtherApps: true)

        if let button = statusItem.button, isStatusButtonOnScreen(button) {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        } else if let screen = NSScreen.main ?? NSScreen.screens.first {
            let vf = screen.visibleFrame
            let anchorRect = NSRect(x: vf.maxX - 180, y: vf.maxY, width: 1, height: 1)
            let anchorWin = NSWindow(
                contentRect: anchorRect,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            anchorWin.isOpaque = false
            anchorWin.backgroundColor = .clear
            anchorWin.level = .statusBar
            anchorWin.isReleasedWhenClosed = false
            anchorWin.orderFront(nil)
            fallbackAnchorWindow = anchorWin

            if let cv = anchorWin.contentView {
                popover.show(relativeTo: cv.bounds, of: cv, preferredEdge: .minY)
            }
        }
        popover.contentViewController?.view.window?.makeKey()
    }

    func popoverDidClose(_ notification: Notification) {
        manager.isPopoverVisible = false
        manager.pendingClearConfirm = false
        cleanupFallbackAnchor()
        if temporarilyVisible {
            temporarilyVisible = false
            updateStatusItem()
        }
    }

    private func updateStatusItem() {
        let connected = !manager.controllers.isEmpty
        statusItem.isVisible = !manager.hideWhenDisconnected || connected || temporarilyVisible || isStartingUp

        guard let button = statusItem.button else { return }
        button.title = ""
        button.imagePosition = .imageOnly

        if manager.showPercentInMenuBar, let first = manager.controllers.first, let pct = first.batteryPercent {
            button.image = makeMenuBarBatteryImage(
                percent: pct,
                isCharging: first.batteryState == .charging
            )
        } else {
            let img = NSImage(systemSymbolName: "gamecontroller.fill", accessibilityDescription: "DualSense")
            img?.isTemplate = true
            button.image = img
        }

        if let first = manager.controllers.first {
            let pctText = first.batteryPercent.map { "\($0)%" } ?? "--"
            let stateText = first.batteryState == .charging ? " (充电中)" : ""
            button.toolTip = "\(first.name): \(pctText)\(stateText)"
        } else {
            button.toolTip = "DS5Bar — 未连接手柄"
        }
    }
}

// MARK: - Entry Point

let app = NSApplication.shared
let appDelegate = AppDelegate()
app.delegate = appDelegate
app.run()

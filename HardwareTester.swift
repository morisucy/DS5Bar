import Cocoa
import SwiftUI
import GameController
import IOKit
import IOKit.hid

// MARK: - Enums & Models for Full Hardware Tester

enum AdaptiveTriggerMode: UInt8, CaseIterable, Identifiable {
    case off = 0x00
    case resistance = 0x01
    case trigger = 0x02
    case autoTrigger = 0x06

    var id: UInt8 { rawValue }

    var title: String {
        switch self {
        case .off: return "关闭"
        case .resistance: return "阻尼 (Resistance)"
        case .trigger: return "扳机段位 (Weapon)"
        case .autoTrigger: return "自动步枪 (Auto)"
        }
    }

    var shortTitle: String {
        switch self {
        case .off: return "关闭"
        case .resistance: return "阻尼"
        case .trigger: return "扳机"
        case .autoTrigger: return "连发"
        }
    }
}

enum PlayerLEDPattern: UInt8, CaseIterable, Identifiable {
    case off = 0x00
    case p1 = 0x04
    case p2 = 0x0A
    case p3 = 0x15
    case p4 = 0x1B
    case all = 0x1F

    var id: UInt8 { rawValue }

    var title: String {
        switch self {
        case .off: return "关"
        case .p1: return "1"
        case .p2: return "2"
        case .p3: return "3"
        case .p4: return "4"
        case .all: return "全亮"
        }
    }
}

enum PlayerLEDBrightnessLevel: UInt8, CaseIterable, Identifiable {
    case high = 0
    case medium = 1
    case low = 2

    var id: UInt8 { rawValue }

    var title: String {
        switch self {
        case .high: return "高"
        case .medium: return "中"
        case .low: return "暗"
        }
    }
}

enum MuteLEDMode: UInt8, CaseIterable, Identifiable {
    case off = 0
    case on = 1
    case blink = 2

    var id: UInt8 { rawValue }

    var title: String {
        switch self {
        case .off: return "关"
        case .on: return "常亮"
        case .blink: return "闪烁"
        }
    }
}

enum HardwareTesterTab: String, CaseIterable, Identifiable {
    case live
    case output
    case factory
    case telemetry

    var id: String { rawValue }

    var title: String {
        switch self {
        case .live: return "实时体检"
        case .output: return "扳机与输出"
        case .factory: return "出厂硬件"
        case .telemetry: return "芯片历史统计"
        }
    }

    var systemImage: String {
        switch self {
        case .live: return "gamecontroller.fill"
        case .output: return "slider.horizontal.3"
        case .factory: return "cpu.fill"
        case .telemetry: return "list.number"
        }
    }
}

struct DualSenseFactoryInfo: Codable, Equatable {
    let buildDate: String
    let buildTime: String
    let fwTypeHex: String
    let swSeriesHex: String
    let hwInfoHex: String
    let hwInfoRaw: UInt32
    let updateVersion: UInt16
    let updateVersionText: String
    let mainFwVersionText: String
    let sblFwVersionText: String
    let dspFwVersionText: String
    let spiderDspFwVersionText: String
    let deviceInfoHex: String
    let btPatchVersionHex: String?

    let serialNumber: String?
    let colorName: String?
    let boardVersion: String?
    let pcbaId: String?
    let uniqueIdHex: String?
    let bdMacAddress: String?
    let assemblePartsHex: String?
    let batteryBarcode: String?
    let vcmLeftBarcode: String?
    let vcmRightBarcode: String?
    let atLeftSerial: String?
    let atLeftMotor: String?
    let atRightSerial: String?
    let atRightMotor: String?
    let touchpadIdHex: String?
    let touchpadFwHex: String?
    var batteryVoltageMV: Int?
    var fromCache: Bool
}

struct TelemetryButtonCount: Codable, Equatable, Identifiable {
    let id: String
    let label: String
    let count: Int
}

struct DualSenseTelemetrySnapshot: Codable, Equatable {
    let isEdge: Bool
    let isPartialOnly: Bool
    var fromCache: Bool
    let peripheralSerialNumber: String

    let totalRecordCount: Int
    let totalActiveTimeSec: Int
    let totalChargeTimeSec: Int
    let hapticActiveTimeSec: Int
    let adaptiveTriggerLeftSec: Int
    let adaptiveTriggerRightSec: Int

    let usbConnectCount: Int
    let bluetoothConnectCount: Int
    let bluetoothTimeoutCount: Int
    let batteryChargerConnectCount: Int
    let batteryChargeCount: Int
    let batteryFullChargeCount: Int
    let usbSdpCount: Int
    let usbCdpCount: Int
    let usbDcpCount: Int
    let usbTypeC15Count: Int
    let usbTypeC30Count: Int
    let usbUnknownCount: Int
    let headsetDetectCount: Int
    let headphoneDetectCount: Int
    let voltageErrorCount: Int
    let tempErrorCount: Int
    let pmicErrorCount: Int
    let subcpuErrorCount: Int
    let authChallengeCount: Int
    let authSuccessCount: Int
    let authFailCount: Int

    let buttons: [TelemetryButtonCount]

    let leftXRoundTrip: Int
    let leftXDynamicRange: Int
    let leftYRoundTrip: Int
    let leftYDynamicRange: Int
    let rightXRoundTrip: Int
    let rightXDynamicRange: Int
    let rightYRoundTrip: Int
    let rightYDynamicRange: Int

    let leftModuleSerial: String?
    let leftModuleBtnCount: Int?
    let leftModuleFnCount: Int?
    let rightModuleSerial: String?
    let rightModuleBtnCount: Int?
    let rightModuleFnCount: Int?

    var totalHardwareButtonPresses: Int {
        buttons.reduce(0) { $0 + $1.count }
    }
}

func formatLifetimeDuration(_ seconds: Int) -> String {
    let s = max(0, seconds)
    if s >= 86400 {
        let days = s / 86400
        let hours = (s % 86400) / 3600
        return "\(days)天 \(hours)小时"
    }
    return formatStatsDuration(Double(s))
}

// MARK: - DualSense Color Lookup

private let dualSenseColorNames: [String: String] = [
    "00": "白色",
    "01": "午夜黑",
    "02": "星辰红",
    "03": "新星粉",
    "04": "银河紫",
    "05": "星光蓝",
    "06": "深灰迷彩",
    "07": "火山红",
    "08": "亮灰银",
    "09": "钴晶蓝",
    "10": "净彩凫绿",
    "11": "净彩靛青",
    "12": "净彩珠白",
    "13": "泰克诺红",
    "30": "30周年纪念版",
    "Z1": "战神：诸神黄昏",
    "Z2": "漫威蜘蛛侠2",
    "Z3": "宇宙机器人",
    "Z4": "堡垒之夜",
    "Z5": "怪物猎人荒野",
    "Z6": "最后生还者",
    "Z7": "羊蹄山之魂",
    "ZB": "Icon Blue 特别版",
    "ZC": "宇宙机器人 欢乐版",
    "ZE": "原神"
]

// MARK: - CRC32 & DualSenseHIDMonitor Protocol Extension

private let dsCRC32Table: [UInt32] = {
    (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }
}()

private func dsCRC32(prefix: [UInt8], slice: ArraySlice<UInt8>) -> UInt32 {
    var crc: UInt32 = 0xFFFFFFFF
    for b in prefix {
        crc = (crc >> 8) ^ dsCRC32Table[Int((crc ^ UInt32(b)) & 0xFF)]
    }
    for b in slice {
        crc = (crc >> 8) ^ dsCRC32Table[Int((crc ^ UInt32(b)) & 0xFF)]
    }
    return crc ^ 0xFFFFFFFF
}

extension DualSenseHIDMonitor {
    private static let extendedFactoryCacheKey = "ds5bar.cachedExtendedFactory"
    private static let extendedTelemetryCacheKey = "ds5bar.cachedTelemetry"

    func latestExtendedFactoryInfo() -> DualSenseFactoryInfo? {
        lock.lock()
        let live = latestExtendedFactory
        lock.unlock()
        if let live {
            return live
        }
        if let data = UserDefaults.standard.data(forKey: Self.extendedFactoryCacheKey),
           var cached = try? JSONDecoder().decode(DualSenseFactoryInfo.self, from: data) {
            cached.fromCache = true
            return cached
        }
        return nil
    }

    func latestTelemetrySnapshot() -> DualSenseTelemetrySnapshot? {
        lock.lock()
        let live = latestTelemetry
        lock.unlock()
        if let live {
            return live
        }
        if let data = UserDefaults.standard.data(forKey: Self.extendedTelemetryCacheKey),
           var cached = try? JSONDecoder().decode(DualSenseTelemetrySnapshot.self, from: data) {
            cached.fromCache = true
            return cached
        }
        return nil
    }

    private func activeDeviceEntry() -> (device: IOHIDDevice, isBluetooth: Bool, productID: Int?)? {
        lock.lock()
        defer { lock.unlock() }
        if let usb = devices.values.first(where: { $0.transport.localizedCaseInsensitiveContains("USB") }) {
            return (usb.device, false, usb.productID)
        }
        if let first = devices.values.first {
            let isBT = first.transport.localizedCaseInsensitiveContains("Bluetooth")
            return (first.device, isBT, first.productID)
        }
        return nil
    }

    private func isDeviceConnected(_ device: IOHIDDevice) -> Bool {
        let key = Unmanaged.passUnretained(device).toOpaque()
        lock.lock()
        let exists = devices[key] != nil
        lock.unlock()
        return exists
    }

    func triggerExtendedReadAsync() {
        refreshExtendedDiagnostics(completion: nil)
    }

    func refreshExtendedDiagnostics(completion: (() -> Void)?) {
        commandQueue.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            guard let entry = self.activeDeviceEntry(), self.isDeviceConnected(entry.device) else {
                completion?()
                return
            }
            let factory = self.readExtendedFactorySync(device: entry.device, isBT: entry.isBluetooth)
            let isEdge = (entry.productID == 0x0DF2)
            let telemetry = self.readTelemetrySync(
                device: entry.device,
                isBT: entry.isBluetooth,
                isEdge: isEdge,
                updateVersion: factory?.updateVersion ?? 0
            )
            self.lock.lock()
            if let factory {
                self.latestExtendedFactory = factory
            }
            if let telemetry {
                self.latestTelemetry = telemetry
            }
            self.lock.unlock()

            if let factory, let data = try? JSONEncoder().encode(factory) {
                UserDefaults.standard.set(data, forKey: Self.extendedFactoryCacheKey)
            }
            if let telemetry, let data = try? JSONEncoder().encode(telemetry) {
                UserDefaults.standard.set(data, forKey: Self.extendedTelemetryCacheKey)
            }
            completion?()
        }
    }

    func refreshVoltageAndTelemetryAsync(completion: ((Int?, DualSenseTelemetrySnapshot?) -> Void)?) {
        commandQueue.async { [weak self] in
            guard let self else {
                completion?(nil, nil)
                return
            }
            guard let entry = self.activeDeviceEntry(), self.isDeviceConnected(entry.device) else {
                completion?(nil, nil)
                return
            }

            var voltageMV: Int? = nil
            if let rawVolt = self.sendFeatureTestCommand(
                device: entry.device,
                isBT: entry.isBluetooth,
                deviceId: 4,
                actionId: 3,
                resultLength: 4
            ) {
                voltageMV = Int(self.le16(rawVolt, 0))
            }

            let updateVer: UInt16
            self.lock.lock()
            updateVer = self.latestExtendedFactory?.updateVersion ?? 0
            self.lock.unlock()

            let isEdge = (entry.productID == 0x0DF2)
            let telemetry = self.readTelemetrySync(
                device: entry.device,
                isBT: entry.isBluetooth,
                isEdge: isEdge,
                updateVersion: updateVer
            )

            self.lock.lock()
            if let mv = voltageMV, var f = self.latestExtendedFactory {
                f.batteryVoltageMV = mv
                self.latestExtendedFactory = f
            }
            if let telemetry {
                self.latestTelemetry = telemetry
            }
            self.lock.unlock()

            if let telemetry, let data = try? JSONEncoder().encode(telemetry) {
                UserDefaults.standard.set(data, forKey: Self.extendedTelemetryCacheKey)
            }
            completion?(voltageMV, telemetry)
        }
    }

    // MARK: - Output Reports (Adaptive Triggers / Rumble / LEDs)

    func sendAdaptiveTriggers(
        leftMode: UInt8,
        leftParams: [UInt8],
        rightMode: UInt8,
        rightParams: [UInt8],
        completion: ((String?) -> Void)? = nil
    ) {
        var payload = [UInt8](repeating: 0, count: 47)
        payload[0] = 0x0C // validFlag0 bit 2 (right trigger) + bit 3 (left trigger)
        payload[10] = rightMode
        for i in 0..<min(10, rightParams.count) {
            payload[11 + i] = rightParams[i]
        }
        payload[21] = leftMode
        for i in 0..<min(10, leftParams.count) {
            payload[22 + i] = leftParams[i]
        }
        sendRawOutputPayload(payload, completion: completion)
    }

    func sendRumble(heavy: UInt8, soft: UInt8, completion: ((String?) -> Void)? = nil) {
        var payload = [UInt8](repeating: 0, count: 47)
        payload[0] = 0x03 // validFlag0 bit 0 + bit 1 (rumble)
        payload[2] = soft
        payload[3] = heavy
        sendRawOutputPayload(payload, completion: completion)
    }

    func sendMuteLED(_ mode: UInt8, completion: ((String?) -> Void)? = nil) {
        var payload = [UInt8](repeating: 0, count: 47)
        payload[1] = 0x01 // validFlag1 bit 0
        payload[8] = mode
        sendRawOutputPayload(payload, completion: completion)
    }

    func sendPlayerLEDs(_ pattern: UInt8, completion: ((String?) -> Void)? = nil) {
        var payload = [UInt8](repeating: 0, count: 47)
        payload[1] = 0x10 // validFlag1 bit 4
        payload[43] = pattern
        sendRawOutputPayload(payload, completion: completion)
    }

    func sendPlayerLEDBrightness(_ level: UInt8, completion: ((String?) -> Void)? = nil) {
        var payload = [UInt8](repeating: 0, count: 47)
        payload[38] = 0x01 // validFlag2 bit 0
        payload[42] = level
        sendRawOutputPayload(payload, completion: completion)
    }

    private func sendRawOutputPayload(_ payload: [UInt8], completion: ((String?) -> Void)?) {
        commandQueue.async { [weak self] in
            guard let self else {
                completion?(nil)
                return
            }
            guard let entry = self.activeDeviceEntry(), self.isDeviceConnected(entry.device) else {
                completion?("未检测到手柄 HID 设备")
                return
            }
            let kr: IOReturn
            if !entry.isBluetooth {
                var buf = [UInt8](repeating: 0, count: 48)
                buf[0] = 0x02
                for i in 0..<min(47, payload.count) {
                    buf[1 + i] = payload[i]
                }
                kr = IOHIDDeviceSetReport(entry.device, kIOHIDReportTypeOutput, 0x02, buf, buf.count)
            } else {
                var buf = [UInt8](repeating: 0, count: 78)
                buf[0] = 0x31
                buf[1] = (self.btOutputSeq & 0x0F) << 4
                self.btOutputSeq &+= 1
                buf[2] = 0x10
                for i in 0..<min(47, payload.count) {
                    buf[3 + i] = payload[i]
                }
                let crc = dsCRC32(prefix: [0xA2], slice: buf[0..<74])
                buf[74] = UInt8(crc & 0xFF)
                buf[75] = UInt8((crc >> 8) & 0xFF)
                buf[76] = UInt8((crc >> 16) & 0xFF)
                buf[77] = UInt8((crc >> 24) & 0xFF)
                kr = IOHIDDeviceSetReport(entry.device, kIOHIDReportTypeOutput, 0x31, buf, buf.count)
            }
            if kr == kIOReturnSuccess {
                completion?(nil)
            } else {
                completion?(String(format: "HID 写入失败 (0x%08X)", UInt32(bitPattern: kr)))
            }
        }
    }

    // MARK: - Feature Report Test Commands (0x80 / 0x81)

    private func sendFeatureTestCommand(
        device: IOHIDDevice,
        isBT: Bool,
        deviceId: UInt8,
        actionId: UInt8,
        params: [UInt8] = [],
        resultLength: Int
    ) -> [UInt8]? {
        guard isDeviceConnected(device) else { return nil }
        var buf = [UInt8](repeating: 0, count: 64)
        buf[0] = 0x80
        buf[1] = deviceId
        buf[2] = actionId
        for (i, b) in params.prefix(57).enumerated() {
            buf[3 + i] = b
        }
        if isBT {
            let crc = dsCRC32(prefix: [0x53], slice: buf[0..<60])
            buf[60] = UInt8(crc & 0xFF)
            buf[61] = UInt8((crc >> 8) & 0xFF)
            buf[62] = UInt8((crc >> 16) & 0xFF)
            buf[63] = UInt8((crc >> 24) & 0xFF)
        }
        guard IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 0x80, buf, buf.count) == kIOReturnSuccess else {
            return nil
        }

        var result = [UInt8](repeating: 0, count: max(resultLength, 56))
        var chunkIndex = 0
        let deadline = CFAbsoluteTimeGetCurrent() + 0.9
        while CFAbsoluteTimeGetCurrent() < deadline {
            guard isDeviceConnected(device) else { return nil }
            var r = [UInt8](repeating: 0, count: 64)
            var rlen = r.count
            let kr = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 0x81, &r, &rlen)
            if kr == kIOReturnSuccess, rlen >= 4, r[0] == 0x81, r[1] == deviceId, r[2] == actionId {
                let status = r[3]
                if status == 2 {
                    let remaining = resultLength - 56 * chunkIndex
                    if remaining > 0 {
                        let copyCount = min(remaining, max(0, rlen - 4))
                        for i in 0..<copyCount {
                            result[56 * chunkIndex + i] = r[4 + i]
                        }
                    }
                    return Array(result.prefix(resultLength))
                } else if status == 3 {
                    let copyCount = min(56, max(0, rlen - 4))
                    for i in 0..<copyCount where (56 * chunkIndex + i) < result.count {
                        result[56 * chunkIndex + i] = r[4 + i]
                    }
                    chunkIndex += 1
                    continue
                }
            }
            usleep(8_000)
        }
        return nil
    }

    private func readPagedTelemetryBlock(device: IOHIDDevice, isBT: Bool, maxPages: Int) -> [UInt8]? {
        guard isDeviceConnected(device) else { return nil }
        var buf = [UInt8](repeating: 0, count: 64)
        buf[0] = 0x80
        buf[1] = 0x70
        buf[2] = 0x01
        if isBT {
            let crc = dsCRC32(prefix: [0x53], slice: buf[0..<60])
            buf[60] = UInt8(crc & 0xFF)
            buf[61] = UInt8((crc >> 8) & 0xFF)
            buf[62] = UInt8((crc >> 16) & 0xFF)
            buf[63] = UInt8((crc >> 24) & 0xFF)
        }
        guard IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 0x80, buf, buf.count) == kIOReturnSuccess else {
            return nil
        }

        var buffer = [UInt8](repeating: 0, count: maxPages * 56)
        var page = 0
        var received = false
        let maxAttempts = maxPages * 4 + 8
        for _ in 0..<maxAttempts {
            if page >= maxPages || !isDeviceConnected(device) { break }
            var r = [UInt8](repeating: 0, count: 64)
            var rlen = r.count
            let kr = IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 0x81, &r, &rlen)
            guard kr == kIOReturnSuccess, rlen >= 60 else { break }
            if r[0] == 0x81, r[1] == 0x70, r[2] == 0x01 {
                let status = r[3]
                if status == 2 || status == 3 {
                    for i in 0..<56 {
                        buffer[page * 56 + i] = r[4 + i]
                    }
                    page += 1
                    received = true
                    if status == 2 {
                        break
                    }
                    continue
                }
            } else if received {
                break
            }
            usleep(8_000)
        }
        return received ? buffer : nil
    }

    private func readExtendedFactorySync(device: IOHIDDevice, isBT: Bool) -> DualSenseFactoryInfo? {
        var fw = [UInt8](repeating: 0, count: 64)
        var fwLen = fw.count
        guard IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 0x20, &fw, &fwLen) == kIOReturnSuccess,
              fwLen >= 60 else {
            return nil
        }

        let buildDate = String(bytes: fw[1..<12].prefix(while: { $0 != 0 }), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let buildTime = String(bytes: fw[12..<20].prefix(while: { $0 != 0 }), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fwType = le16(fw, 20)
        let swSeries = le16(fw, 22)
        let hwInfo = le32(fw, 24)
        let mainFw = le32(fw, 28)
        let deviceInfoHex = "0x" + fw[32..<44].map { String(format: "%02X", $0) }.joined()
        let updateVer = le16(fw, 44)
        let sblFw = le32(fw, 48)
        let dspFw = le32(fw, 52)
        let spiderFw = le32(fw, 56)

        var btPatchHex: String?
        var r22 = [UInt8](repeating: 0, count: 64)
        var r22Len = r22.count
        if IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 0x22, &r22, &r22Len) == kIOReturnSuccess,
           r22Len >= 35, r22[0] == 0x22 {
            btPatchHex = String(format: "0x%08X", le32(r22, 31))
        }

        var serialNumber: String?
        var colorName: String?
        var boardVersion: String?
        var pcbaId: String?
        var uniqueIdHex: String?
        var bdMac: String?
        var assemblePartsHex: String?
        var batteryBarcode: String?
        var vcmLeft: String?
        var vcmRight: String?
        var atLeftSerial: String?
        var atLeftMotor: String?
        var atRightSerial: String?
        var atRightMotor: String?
        var touchpadIdHex: String?
        var touchpadFwHex: String?
        var batteryVoltageMV: Int?

        let enableNewTrace = (hwInfo & 0xFFFF) >= 777 && mainFw >= 65655
        let hasAtTrace = (hwInfo & 0xFFFF) >= 777

        if fwType == 2 || fwType == 3 {
            if enableNewTrace {
                if let rawPcba = sendFeatureTestCommand(device: device, isBT: isBT, deviceId: 1, actionId: 17, resultLength: 24) {
                    let s = decodeCleanASCII(rawPcba).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty {
                        pcbaId = String(s.reversed())
                    }
                }
                if let rawSN = sendFeatureTestCommand(device: device, isBT: isBT, deviceId: 1, actionId: 19, resultLength: 32) {
                    let sn = decodeCleanASCII(rawSN)
                    if !sn.isEmpty {
                        serialNumber = sn
                        if sn.count >= 6 {
                            let start = sn.index(sn.startIndex, offsetBy: 4)
                            let end = sn.index(sn.startIndex, offsetBy: 6)
                            let code = String(sn[start..<end])
                            colorName = dualSenseColorNames[code]
                        }
                        if sn.count >= 2 {
                            let ch = sn[sn.index(sn.startIndex, offsetBy: 1)]
                            if "12345".contains(ch) {
                                boardVersion = "BDM-0\(ch)0"
                            }
                        }
                    }
                }
                if let rawAsm = sendFeatureTestCommand(device: device, isBT: isBT, deviceId: 1, actionId: 21, resultLength: 32) {
                    assemblePartsHex = "0x" + rawAsm.map { String(format: "%02X", $0) }.joined()
                }
                if let rawBat = sendFeatureTestCommand(device: device, isBT: isBT, deviceId: 1, actionId: 24, resultLength: 32) {
                    let s = decodeCleanASCII(rawBat)
                    if !s.isEmpty { batteryBarcode = s }
                }
                if let rawVcmL = sendFeatureTestCommand(device: device, isBT: isBT, deviceId: 1, actionId: 26, resultLength: 32) {
                    let s = decodeCleanASCII(rawVcmL)
                    if !s.isEmpty { vcmLeft = s }
                }
                if let rawVcmR = sendFeatureTestCommand(device: device, isBT: isBT, deviceId: 1, actionId: 28, resultLength: 32) {
                    let s = decodeCleanASCII(rawVcmR)
                    if !s.isEmpty { vcmRight = s }
                }
            } else if let rawPcba = sendFeatureTestCommand(device: device, isBT: isBT, deviceId: 1, actionId: 4, resultLength: 6) {
                let hex = rawPcba.reversed().map { String(format: "%02X", $0) }.joined()
                pcbaId = "0x\(hex)"
            }

            if let rawUID = sendFeatureTestCommand(device: device, isBT: isBT, deviceId: 1, actionId: 9, resultLength: 9),
               rawUID[0] == 0 {
                let v = le64(rawUID, 1)
                uniqueIdHex = String(format: "0x%016llX", v)
            }
            if let rawMac = sendFeatureTestCommand(device: device, isBT: isBT, deviceId: 9, actionId: 2, resultLength: 6) {
                bdMac = rawMac.reversed().map { String(format: "%02X", $0) }.joined(separator: ":")
            }

            if hasAtTrace {
                if let rawL = sendFeatureTestCommand(device: device, isBT: isBT, deviceId: 7, actionId: 37, params: [1], resultLength: 43),
                   rawL[0] == 0 {
                    atLeftSerial = rawL[12..<19].map { String(format: "%02X", $0) }.joined()
                    atLeftMotor = decodeCleanASCII(Array(rawL[19..<27]))
                }
                if let rawR = sendFeatureTestCommand(device: device, isBT: isBT, deviceId: 7, actionId: 37, params: [2], resultLength: 43),
                   rawR[0] == 0 {
                    atRightSerial = rawR[12..<19].map { String(format: "%02X", $0) }.joined()
                    atRightMotor = decodeCleanASCII(Array(rawR[19..<27]))
                }
            }

            if !isBT {
                if let tpID = sendFeatureTestCommand(device: device, isBT: false, deviceId: 5, actionId: 2, resultLength: 8) {
                    touchpadIdHex = "0x" + tpID.map { String(format: "%02X", $0) }.joined()
                }
                if let tpFW = sendFeatureTestCommand(device: device, isBT: false, deviceId: 5, actionId: 4, resultLength: 8) {
                    touchpadFwHex = "0x" + tpFW.map { String(format: "%02X", $0) }.joined()
                }
            }

            if let rawVolt = sendFeatureTestCommand(device: device, isBT: isBT, deviceId: 4, actionId: 3, resultLength: 4) {
                batteryVoltageMV = Int(le16(rawVolt, 0))
            }
        }

        return DualSenseFactoryInfo(
            buildDate: buildDate,
            buildTime: buildTime,
            fwTypeHex: String(format: "0x%04X", fwType),
            swSeriesHex: String(format: "0x%04X", swSeries),
            hwInfoHex: String(format: "0x%08X", hwInfo),
            hwInfoRaw: hwInfo,
            updateVersion: updateVer,
            updateVersionText: String(format: "%02X.%02X", (updateVer >> 8) & 0xFF, updateVer & 0xFF),
            mainFwVersionText: fmtThreePart(mainFw),
            sblFwVersionText: fmtThreePart(sblFw),
            dspFwVersionText: String(format: "%04X_%04X", (dspFw >> 16) & 0xFFFF, dspFw & 0xFFFF),
            spiderDspFwVersionText: fmtThreePart(spiderFw),
            deviceInfoHex: deviceInfoHex,
            btPatchVersionHex: btPatchHex,
            serialNumber: serialNumber,
            colorName: colorName,
            boardVersion: boardVersion,
            pcbaId: pcbaId,
            uniqueIdHex: uniqueIdHex,
            bdMacAddress: bdMac,
            assemblePartsHex: assemblePartsHex,
            batteryBarcode: batteryBarcode,
            vcmLeftBarcode: vcmLeft,
            vcmRightBarcode: vcmRight,
            atLeftSerial: atLeftSerial,
            atLeftMotor: atLeftMotor,
            atRightSerial: atRightSerial,
            atRightMotor: atRightMotor,
            touchpadIdHex: touchpadIdHex,
            touchpadFwHex: touchpadFwHex,
            batteryVoltageMV: batteryVoltageMV,
            fromCache: false
        )
    }

    private func readTelemetrySync(
        device: IOHIDDevice,
        isBT: Bool,
        isEdge: Bool,
        updateVersion: UInt16
    ) -> DualSenseTelemetrySnapshot? {
        let maxPages = isEdge ? 6 : 4
        guard let block = readPagedTelemetryBlock(device: device, isBT: isBT, maxPages: maxPages),
              block.count > 26 else {
            return nil
        }
        // First byte of paged telemetry block is status byte
        let d = Array(block.dropFirst())
        let minVer: UInt16 = isEdge ? 374 : 1106
        let fullSupported = (updateVersion == 0) || (updateVersion > minVer)

        if !fullSupported || d.count < 190 {
            let activeSec = read24Masked(d, 21)
            return DualSenseTelemetrySnapshot(
                isEdge: isEdge,
                isPartialOnly: true,
                fromCache: false,
                peripheralSerialNumber: "",
                totalRecordCount: 0,
                totalActiveTimeSec: activeSec,
                totalChargeTimeSec: 0,
                hapticActiveTimeSec: 0,
                adaptiveTriggerLeftSec: 0,
                adaptiveTriggerRightSec: 0,
                usbConnectCount: 0,
                bluetoothConnectCount: 0,
                bluetoothTimeoutCount: 0,
                batteryChargerConnectCount: 0,
                batteryChargeCount: 0,
                batteryFullChargeCount: 0,
                usbSdpCount: 0,
                usbCdpCount: 0,
                usbDcpCount: 0,
                usbTypeC15Count: 0,
                usbTypeC30Count: 0,
                usbUnknownCount: 0,
                headsetDetectCount: 0,
                headphoneDetectCount: 0,
                voltageErrorCount: 0,
                tempErrorCount: 0,
                pmicErrorCount: 0,
                subcpuErrorCount: 0,
                authChallengeCount: 0,
                authSuccessCount: 0,
                authFailCount: 0,
                buttons: [],
                leftXRoundTrip: 0,
                leftXDynamicRange: 0,
                leftYRoundTrip: 0,
                leftYDynamicRange: 0,
                rightXRoundTrip: 0,
                rightXDynamicRange: 0,
                rightYRoundTrip: 0,
                rightYDynamicRange: 0,
                leftModuleSerial: nil,
                leftModuleBtnCount: nil,
                leftModuleFnCount: nil,
                rightModuleSerial: nil,
                rightModuleBtnCount: nil,
                rightModuleFnCount: nil
            )
        }

        let serial = decodeCleanASCII(Array(d[0..<17]))
        let totalRecords = isEdge ? readEdgeRecord(d, 17) : Int(le32(d, 17))
        let totalActive = read24Masked(d, 21)
        let totalCharge = read24Masked(d, 25)
        let hapticActive = read24Masked(d, 29)
        let atLeft = readBtnCount(d, 33)
        let atRight = readBtnCount(d, 37)
        let chargeCnt = readUshort(d, 41)
        let usbSdp = Int(le16(d, 43))
        let usbCdp = readUshort(d, 45)
        let usbDcp = Int(le16(d, 47))
        let usbC15 = Int(le16(d, 49))
        let usbC30 = Int(le16(d, 51))
        let usbUnk = Int(le16(d, 53))
        let chargerConn = Int(le16(d, 55))
        let vErr = Int(d[57])
        let tErr = Int(d[58])
        let pErr = Int(d[59])
        let fullCharge = Int(le16(d, 60))
        let headsetCnt = Int(le16(d, 62))
        let headphoneCnt = Int(le16(d, 64))
        let usbCnt = Int(le16(d, 66))
        let btCnt = Int(le16(d, 68))
        let btTimeout = Int(le16(d, 70))
        let subcpuErr = Int(le16(d, 72))
        let authChal = readBtnCount(d, 74)
        let authSucc = readBtnCount(d, 78)
        let authFail = readBtnCount(d, 82)

        var buttons: [TelemetryButtonCount] = []
        var lxRT = 0, lxDR = 0, lyRT = 0, lyDR = 0
        var rxRT = 0, rxDR = 0, ryRT = 0, ryDR = 0
        var lModSN: String? = nil, lModBtn: Int? = nil, lModFn: Int? = nil
        var rModSN: String? = nil, rModBtn: Int? = nil, rModFn: Int? = nil

        if !isEdge {
            lxRT = Int(le32(d, 86))
            lxDR = Int(le16(d, 90))
            lyRT = Int(le32(d, 92))
            lyDR = Int(le16(d, 96))
            rxRT = Int(le32(d, 98))
            rxDR = Int(le16(d, 102))
            ryRT = Int(le32(d, 104))
            ryDR = Int(le16(d, 108))

            let specs: [(String, String, Int)] = [
                ("buttonCross", "× 叉", 130),
                ("buttonCircle", "○ 圆圈", 138),
                ("buttonSquare", "□ 方块", 134),
                ("buttonTriangle", "△ 三角", 126),
                ("buttonR2", "R2 扳机", 158),
                ("buttonL2", "L2 扳机", 146),
                ("buttonR1", "R1 肩键", 154),
                ("buttonL1", "L1 肩键", 142),
                ("buttonDPadUp", "方向 ↑", 110),
                ("buttonDPadDown", "方向 ↓", 114),
                ("buttonDPadLeft", "方向 ←", 118),
                ("buttonDPadRight", "方向 →", 122),
                ("buttonL3", "L3 摇杆按压", 150),
                ("buttonR3", "R3 摇杆按压", 162),
                ("touchpadTouchDetect", "触控板触摸", 166),
                ("touchpadPress", "触控板按压", 170),
                ("buttonOption", "Options", 174),
                ("buttonCreate", "Create", 178),
                ("buttonPs", "PS 键", 182),
                ("buttonMute", "静音键", 186)
            ]
            buttons = specs.map { TelemetryButtonCount(id: $0.0, label: $0.1, count: readBtnCount(d, $0.2)) }
        } else if d.count >= 256 {
            let specs: [(String, String, Int)] = [
                ("buttonCross", "× 叉", 106),
                ("buttonCircle", "○ 圆圈", 114),
                ("buttonSquare", "□ 方块", 110),
                ("buttonTriangle", "△ 三角", 102),
                ("buttonL1", "L1 肩键", 118),
                ("buttonR1", "R1 肩键", 134),
                ("buttonDPadUp", "方向 ↑", 86),
                ("buttonDPadDown", "方向 ↓", 90),
                ("buttonDPadLeft", "方向 ←", 94),
                ("buttonDPadRight", "方向 →", 98),
                ("touchpadTouchDetect", "触控板触摸", 150),
                ("touchpadPress", "触控板按压", 154),
                ("buttonOption", "Options", 158),
                ("buttonCreate", "Create", 162),
                ("buttonPs", "PS 键", 166)
            ]
            buttons = specs.map { TelemetryButtonCount(id: $0.0, label: $0.1, count: readBtnCount(d, $0.2)) }
            buttons.append(TelemetryButtonCount(id: "buttonL2Short", label: "L2 轻按", count: readEdgeStroke(d, 122)))
            buttons.append(TelemetryButtonCount(id: "buttonL2Mid", label: "L2 中按", count: readEdgeStroke(d, 126)))
            buttons.append(TelemetryButtonCount(id: "buttonL2Full", label: "L2 全按", count: readEdgeStroke(d, 130)))
            buttons.append(TelemetryButtonCount(id: "buttonR2Short", label: "R2 轻按", count: readEdgeStroke(d, 138)))
            buttons.append(TelemetryButtonCount(id: "buttonR2Mid", label: "R2 中按", count: readEdgeStroke(d, 142)))
            buttons.append(TelemetryButtonCount(id: "buttonR2Full", label: "R2 全按", count: readEdgeStroke(d, 146)))
            buttons.append(TelemetryButtonCount(id: "buttonMute", label: "静音键", count: readBtnHigh(d, 170)))
            buttons.append(TelemetryButtonCount(id: "buttonBackLeft", label: "左背键", count: readBtnHigh(d, 174)))
            buttons.append(TelemetryButtonCount(id: "buttonBackRight", label: "右背键", count: readBtnHigh(d, 178)))

            lModSN = readAlphaNumPrefix(d, 182, 17)
            lxRT = Int(le32(d, 199))
            lxDR = Int(le16(d, 203))
            lyRT = Int(le32(d, 205))
            lyDR = Int(le16(d, 209))
            lModBtn = Int(le32(d, 211))
            lModFn = Int(le32(d, 215))

            rModSN = readAlphaNumPrefix(d, 219, 17)
            rxRT = Int(le32(d, 236))
            rxDR = Int(le16(d, 240))
            ryRT = Int(le32(d, 242))
            ryDR = Int(le16(d, 246))
            rModBtn = Int(le32(d, 248))
            rModFn = Int(le32(d, 252))
        }

        return DualSenseTelemetrySnapshot(
            isEdge: isEdge,
            isPartialOnly: false,
            fromCache: false,
            peripheralSerialNumber: serial,
            totalRecordCount: totalRecords,
            totalActiveTimeSec: totalActive,
            totalChargeTimeSec: totalCharge,
            hapticActiveTimeSec: hapticActive,
            adaptiveTriggerLeftSec: atLeft,
            adaptiveTriggerRightSec: atRight,
            usbConnectCount: usbCnt,
            bluetoothConnectCount: btCnt,
            bluetoothTimeoutCount: btTimeout,
            batteryChargerConnectCount: chargerConn,
            batteryChargeCount: chargeCnt,
            batteryFullChargeCount: fullCharge,
            usbSdpCount: usbSdp,
            usbCdpCount: usbCdp,
            usbDcpCount: usbDcp,
            usbTypeC15Count: usbC15,
            usbTypeC30Count: usbC30,
            usbUnknownCount: usbUnk,
            headsetDetectCount: headsetCnt,
            headphoneDetectCount: headphoneCnt,
            voltageErrorCount: vErr,
            tempErrorCount: tErr,
            pmicErrorCount: pErr,
            subcpuErrorCount: subcpuErr,
            authChallengeCount: authChal,
            authSuccessCount: authSucc,
            authFailCount: authFail,
            buttons: buttons,
            leftXRoundTrip: lxRT,
            leftXDynamicRange: lxDR,
            leftYRoundTrip: lyRT,
            leftYDynamicRange: lyDR,
            rightXRoundTrip: rxRT,
            rightXDynamicRange: rxDR,
            rightYRoundTrip: ryRT,
            rightYDynamicRange: ryDR,
            leftModuleSerial: lModSN,
            leftModuleBtnCount: lModBtn,
            leftModuleFnCount: lModFn,
            rightModuleSerial: rModSN,
            rightModuleBtnCount: rModBtn,
            rightModuleFnCount: rModFn
        )
    }

    // MARK: - Little-Endian & NVRAM Decoding Helpers

    private func le16(_ d: [UInt8], _ off: Int) -> UInt16 {
        UInt16(d[off]) | (UInt16(d[off + 1]) << 8)
    }

    private func le32(_ d: [UInt8], _ off: Int) -> UInt32 {
        UInt32(d[off])
            | (UInt32(d[off + 1]) << 8)
            | (UInt32(d[off + 2]) << 16)
            | (UInt32(d[off + 3]) << 24)
    }

    private func le64(_ d: [UInt8], _ off: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 {
            v |= UInt64(d[off + i]) << UInt64(i * 8)
        }
        return v
    }

    private func fmtThreePart(_ ver: UInt32) -> String {
        "\((ver >> 24) & 0xFF).\((ver >> 16) & 0xFF).\(ver & 0xFFFF)"
    }

    private func decodeCleanASCII(_ bytes: [UInt8]) -> String {
        let clipped = bytes.prefix(while: { $0 != 0 })
        return String(bytes: clipped, encoding: .utf8)?
            .trimmingCharacters(in: .controlCharacters.union(.whitespaces)) ?? ""
    }

    private func readAlphaNumPrefix(_ d: [UInt8], _ off: Int, _ maxLen: Int) -> String {
        var s = ""
        for i in 0..<maxLen {
            let c = d[off + i]
            let isDigit = c >= 0x30 && c <= 0x39
            let isUpper = c >= 0x41 && c <= 0x5A
            if !isDigit && !isUpper { break }
            s.append(Character(UnicodeScalar(c)))
        }
        return s
    }

    private func readBtnCount(_ d: [UInt8], _ i: Int) -> Int {
        let v = le32(d, i)
        let low = v & 0xFFFF
        let high = (v >> 16) & 0xFFFF
        if high == 0 { return Int(low) }
        if high >= 0xFF00 && low >= 0xFF00 { return 0 }
        return Int(low)
    }

    private func readBtnHigh(_ d: [UInt8], _ i: Int) -> Int {
        let v = le16(d, i + 2)
        return v < 0xFF00 ? Int(v) : 0
    }

    private func read24Masked(_ d: [UInt8], _ i: Int) -> Int {
        let v = le32(d, i) & 0xFFFFFF
        return v < 0xFFFF00 ? Int(v) : 0
    }

    private func readUshort(_ d: [UInt8], _ i: Int) -> Int {
        return d[i + 1] < 0xE0 ? Int(le16(d, i)) : Int(d[i])
    }

    private func readEdgeRecord(_ d: [UInt8], _ i: Int) -> Int {
        let v = le32(d, i)
        if v == 0xFFFFFFFF || v < 0xEDF00000 { return 0 }
        return Int(v - 0xEDF00000)
    }

    private func readEdgeStroke(_ d: [UInt8], _ i: Int) -> Int {
        let v = le32(d, i)
        let low = v & 0xFFFF
        let high = (v >> 16) & 0xFFFF
        if low >= 0xFF00 {
            let base = high * 0x10000 + 0xFF00
            if v >= base && (v - base) < 100000 {
                return Int(v - base)
            }
        }
        return high == 0 ? Int(low) : Int(v)
    }
}

// MARK: - Secondary Window Controller

@MainActor
final class HardwareTesterWindowController: NSObject, NSWindowDelegate {
    private let manager: ControllerManager
    private var window: NSWindow?

    init(manager: ControllerManager) {
        self.manager = manager
        super.init()
    }

    func showWindow() {
        if window == nil {
            let hosting = NSHostingController(
                rootView: HardwareTesterView(
                    manager: manager,
                    preview: manager.hardwarePreview,
                    live: manager.hardwareLive
                )
            )
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 920, height: 700),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            win.title = "DualSense 完整硬件测试中心"
            win.minSize = NSSize(width: 820, height: 600)
            win.appearance = NSApp.appearance
            win.contentViewController = hosting
            win.delegate = self
            win.isReleasedWhenClosed = false
            win.center()
            window = win
        }
        window?.appearance = NSApp.appearance
        manager.isHardwareTesterWindowOpen = true
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func applyAppearance(_ appearance: NSAppearance?) {
        window?.appearance = appearance
    }

    func windowWillClose(_ notification: Notification) {
        manager.isHardwareTesterWindowOpen = false
        manager.stopRumble()
    }
}

// MARK: - Secondary Window SwiftUI Views

let sharedDecimalFormatter: NumberFormatter = {
    let nf = NumberFormatter()
    nf.numberStyle = .decimal
    return nf
}()

private struct TesterSectionCard<Content: View>: View {
    let title: String
    let icon: String
    var uiStyle: AppUIStyle = .liquidGlass
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon)
                .font(.system(size: 12.5, weight: .semibold))
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ds5CardSurface(style: uiStyle, cornerRadius: 14, classicRadius: 10)
    }
}

private struct HardwareTesterHeaderPeripheralsView: View {
    @ObservedObject var live: HardwareLiveInputState

    var body: some View {
        let snap = live.state.snap
        HStack(spacing: 10) {
            Text(String(format: "SEQ #%03d", snap.seqNum))
                .font(.system(size: 11).monospacedDigit())
                .foregroundColor(.secondary)
                .lineLimit(1)
                .frame(width: 66, alignment: .leading)
                .fixedSize()
            Text(snap.headphoneConnected ? "耳机: 已插" : "耳机: 无")
                .font(.system(size: 11))
                .foregroundColor(snap.headphoneConnected ? .green : .secondary)
                .lineLimit(1)
                .fixedSize()
            Text(snap.micConnected ? "麦: 通" : "麦: 无")
                .font(.system(size: 11))
                .foregroundColor(snap.micConnected ? .green : .secondary)
                .lineLimit(1)
                .fixedSize()
        }
    }
}

struct HardwareTesterView: View {
    @ObservedObject var manager: ControllerManager
    @ObservedObject var preview: HardwarePreviewState
    let live: HardwareLiveInputState

    private var primaryController: ControllerInfo? {
        manager.controllers.first
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            ScrollView(.vertical, showsIndicators: true) {
                Group {
                    switch preview.testerSelectedTab {
                    case .live:
                        HardwareTesterLiveTabView(live: live, uiStyle: manager.uiStyle)
                    case .output:
                        outputTabView
                    case .factory:
                        factoryTabView
                    case .telemetry:
                        telemetryTabView
                    }
                }
                .padding(16)
            }
        }
        .frame(minWidth: 820, minHeight: 600)
    }

    // MARK: Header

    private var headerBar: some View {
        let tabBinding = Binding<HardwareTesterTab>(
            get: { preview.testerSelectedTab },
            set: { manager.selectTesterTab($0) }
        )

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if let icon = manager.currentAppIconImage() {
                    Image(nsImage: icon)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 28, height: 28)
                        .id(manager.isDarkAppearanceEffective ? "dark" : "light")
                } else {
                    Image(systemName: "gamecontroller.fill")
                        .font(.system(size: 16))
                        .foregroundColor(.accentColor)
                }
                Text(primaryController?.name ?? "未连接 DualSense 手柄")
                    .font(.system(size: 14.5, weight: .bold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(primaryController?.name ?? "未连接 DualSense 手柄")
                if let c = primaryController {
                    statusPill(c.transport, color: c.transport.contains("USB") ? .blue : .indigo)
                    if let pct = c.batteryPercent {
                        let chg = c.batteryState == .charging ? " ⚡" : (c.batteryState == .full ? " 满" : "")
                        statusPill("\(pct)%\(chg)", color: pct <= 20 ? .red : .green)
                    }
                    if let mv = preview.factoryInfo?.batteryVoltageMV {
                        statusPill(String(format: "%.2fV", Double(mv) / 1000.0), color: .teal)
                    }
                }
                Spacer(minLength: 12)
                if manager.uiStyle == .liquidGlass {
                    Button {
                        manager.refreshHardwareDiagnosticsNow()
                    } label: {
                        Group {
                            if preview.isLoadingExtended {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Label("刷新", systemImage: "arrow.clockwise")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .ds5GlassAction(style: .liquidGlass, capsule: true)
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .disabled(preview.isLoadingExtended || primaryController == nil)
                } else {
                    Button {
                        manager.refreshHardwareDiagnosticsNow()
                    } label: {
                        if preview.isLoadingExtended {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Label("刷新", systemImage: "arrow.clockwise")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(preview.isLoadingExtended || primaryController == nil)
                }
            }
            .frame(minHeight: 24)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    controllerDetails
                    Spacer(minLength: 8)
                    testerTabs(selection: tabBinding)
                }
                VStack(alignment: .leading, spacing: 8) {
                    controllerDetails
                    testerTabs(selection: tabBinding)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(
            Group {
                if manager.uiStyle == .liquidGlass {
                    Rectangle().fill(.ultraThinMaterial)
                } else {
                    Color(NSColor.windowBackgroundColor)
                }
            }
        )
    }

    private var controllerDetails: some View {
        HStack(spacing: 10) {
            if let sn = preview.factoryInfo?.serialNumber, !sn.isEmpty {
                Text("S/N: \(sn)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            if let board = preview.factoryInfo?.boardVersion {
                Text(board)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            if let color = preview.factoryInfo?.colorName {
                Text(color)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            if primaryController != nil {
                HardwareTesterHeaderPeripheralsView(live: live)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func testerTabs(selection: Binding<HardwareTesterTab>) -> some View {
        if manager.uiStyle == .liquidGlass {
            DS5GlassGroup(style: .liquidGlass, spacing: 6) {
                HStack(spacing: 6) {
                    ForEach(HardwareTesterTab.allCases) { tab in
                        let isSelected = preview.testerSelectedTab == tab
                        Button {
                            manager.selectTesterTab(tab)
                        } label: {
                            Label(tab.title, systemImage: tab.systemImage)
                                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                                .lineLimit(1)
                                .fixedSize()
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5.5)
                                .ds5GlassChip(style: .liquidGlass, selected: isSelected)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        } else {
            Picker("", selection: selection) {
                ForEach(HardwareTesterTab.allCases) { tab in
                    Label(tab.title, systemImage: tab.systemImage).tag(tab)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 380)
            .fixedSize()
        }
    }

    private func statusPill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(color.opacity(0.15)))
            .foregroundColor(color)
    }

    // MARK: Tab 2 — Adaptive Triggers & Outputs

    private var outputTabView: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let err = preview.lastOutputError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                    Text(err)
                        .font(.system(size: 11.5))
                        .foregroundColor(.red)
                    Spacer()
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.10)))
            }

            testerCard(title: "一键体验预设（同时作用于 L2 & R2）", icon: "bolt.fill") {
                DS5GlassGroup(style: manager.uiStyle, spacing: 8) {
                    HStack(spacing: 8) {
                        presetBtn("全部关闭", mode: .off, subtitle: "恢复零阻力")
                        presetBtn("弓弦阻尼", mode: .resistance, subtitle: "起阻40 · 强度230")
                        presetBtn("手枪扳机", mode: .trigger, subtitle: "段位15-100 · 全力")
                        presetBtn("冲锋枪连发", mode: .autoTrigger, subtitle: "频率10 · 强度255")
                    }
                }
            }

            HStack(alignment: .top, spacing: 14) {
                triggerControlCard(isLeft: true)
                triggerControlCard(isLeft: false)
            }

            HStack(alignment: .top, spacing: 14) {
                testerCard(title: "双马达震动测试", icon: "waveform.path.ecg") {
                    VStack(spacing: 10) {
                        intSliderRow(title: "重震动马达 (左 Heavy)", value: $preview.rumbleHeavy, range: 0...255) {
                            manager.applyRumble()
                        }
                        intSliderRow(title: "轻震动马达 (右 Soft)", value: $preview.rumbleSoft, range: 0...255) {
                            manager.applyRumble()
                        }
                        HStack(spacing: 10) {
                            if manager.uiStyle == .liquidGlass {
                                DS5GlassGroup(style: .liquidGlass, spacing: 8) {
                                    HStack(spacing: 8) {
                                        Button {
                                            manager.pulseRumble()
                                        } label: {
                                            Text("脉冲测试 (0.4s)")
                                                .font(.system(size: 11.5, weight: .semibold))
                                                .foregroundColor(.accentColor)
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 5)
                                                .ds5GlassAction(style: .liquidGlass, tint: .accentColor, capsule: true)
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(primaryController == nil)

                                        Button {
                                            manager.stopRumble()
                                        } label: {
                                            Text("立即停止震动")
                                                .font(.system(size: 11.5, weight: .medium))
                                                .padding(.horizontal, 12)
                                                .padding(.vertical, 5)
                                                .ds5GlassAction(style: .liquidGlass, capsule: true)
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(primaryController == nil)
                                    }
                                }
                            } else {
                                Button("脉冲测试 (0.4s)") {
                                    manager.pulseRumble()
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(primaryController == nil)

                                Button("立即停止震动") {
                                    manager.stopRumble()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(primaryController == nil)
                            }
                            Spacer()
                        }
                    }
                }

                testerCard(title: "玩家指示灯 & 静音按键灯", icon: "lightbulb.led.fill") {
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("玩家指示灯 (Player LED)")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                            DS5GlassGroup(style: manager.uiStyle, spacing: 5) {
                                HStack(spacing: 5) {
                                    ForEach(PlayerLEDPattern.allCases) { pat in
                                        selectablePill(pat.title, selected: preview.playerLED == pat) {
                                            manager.applyPlayerLED(pat)
                                        }
                                    }
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("玩家灯亮度")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                            DS5GlassGroup(style: manager.uiStyle, spacing: 5) {
                                HStack(spacing: 5) {
                                    ForEach(PlayerLEDBrightnessLevel.allCases) { lvl in
                                        selectablePill(lvl.title, selected: preview.playerLEDBrightness == lvl) {
                                            manager.applyPlayerLEDBrightness(lvl)
                                        }
                                    }
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("静音键指示灯")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                            DS5GlassGroup(style: manager.uiStyle, spacing: 5) {
                                HStack(spacing: 5) {
                                    ForEach(MuteLEDMode.allCases) { mode in
                                        selectablePill(mode.title, selected: preview.muteLED == mode) {
                                            manager.applyMuteLED(mode)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func presetBtn(_ title: String, mode: AdaptiveTriggerMode, subtitle: String) -> some View {
        let active = preview.leftTriggerMode == mode && preview.rightTriggerMode == mode
        return Button {
            manager.applyQuickTriggerPreset(mode)
        } label: {
            VStack(spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 9.5))
                    .foregroundColor(active ? .accentColor.opacity(0.9) : .secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .ds5GlassAction(
                style: manager.uiStyle,
                tint: active ? .accentColor : nil,
                cornerRadius: 12,
                classicRadius: 8
            )
            .foregroundColor(active ? .accentColor : .primary)
        }
        .buttonStyle(.plain)
        .disabled(primaryController == nil)
    }

    private func triggerControlCard(isLeft: Bool) -> some View {
        let modeBinding = isLeft ? $preview.leftTriggerMode : $preview.rightTriggerMode
        let startBinding = isLeft ? $preview.leftStartPos : $preview.rightStartPos
        let endBinding = isLeft ? $preview.leftEndPos : $preview.rightEndPos
        let forceBinding = isLeft ? $preview.leftForce : $preview.rightForce
        let freqBinding = isLeft ? $preview.leftFrequency : $preview.rightFrequency
        let mode = modeBinding.wrappedValue

        let modePickerBinding = Binding<AdaptiveTriggerMode>(
            get: { modeBinding.wrappedValue },
            set: { newMode in
                modeBinding.wrappedValue = newMode
                if newMode == .resistance {
                    startBinding.wrappedValue = 40
                    forceBinding.wrappedValue = 230
                } else if newMode == .trigger {
                    startBinding.wrappedValue = 15
                    endBinding.wrappedValue = 100
                    forceBinding.wrappedValue = 255
                } else if newMode == .autoTrigger {
                    startBinding.wrappedValue = 20
                    forceBinding.wrappedValue = 255
                    freqBinding.wrappedValue = 10
                }
                manager.applyAdaptiveTriggers()
            }
        )

        return testerCard(title: isLeft ? "左自适应扳机 (L2)" : "右自适应扳机 (R2)", icon: "l2.button.angledtop.horizontal.left.fill") {
            VStack(alignment: .leading, spacing: 10) {
                Picker("模式", selection: modePickerBinding) {
                    ForEach(AdaptiveTriggerMode.allCases) { m in
                        Text(m.title).tag(m)
                    }
                }
                .pickerStyle(.menu)

                if mode == .resistance || mode == .trigger || mode == .autoTrigger {
                    intSliderRow(title: "起始位置", value: startBinding, range: 0...255) {
                        manager.applyAdaptiveTriggers()
                    }
                }
                if mode == .trigger {
                    intSliderRow(title: "结束位置", value: endBinding, range: 0...255) {
                        manager.applyAdaptiveTriggers()
                    }
                }
                if mode == .resistance || mode == .trigger || mode == .autoTrigger {
                    intSliderRow(title: "阻力强度", value: forceBinding, range: 0...255) {
                        manager.applyAdaptiveTriggers()
                    }
                }
                if mode == .autoTrigger {
                    intSliderRow(title: "脉冲频率", value: freqBinding, range: 0...15) {
                        manager.applyAdaptiveTriggers()
                    }
                }
                if mode == .off {
                    Text("当前无附加阻力；选择上方模式或预设即可立即在手柄扳机上体验效果。")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .padding(.vertical, 8)
                }
            }
        }
    }

    private func intSliderRow(title: String, value: Binding<Int>, range: ClosedRange<Int>, onCommit: @escaping () -> Void) -> some View {
        let doubleBinding = Binding<Double>(
            get: { Double(value.wrappedValue) },
            set: { newVal in
                let iv = Int(newVal.rounded())
                if iv != value.wrappedValue {
                    value.wrappedValue = iv
                    onCommit()
                }
            }
        )
        return HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .frame(width: 118, alignment: .leading)
            Slider(value: doubleBinding, in: Double(range.lowerBound)...Double(range.upperBound), step: 1)
                .controlSize(.small)
                .disabled(primaryController == nil)
            Text("\(value.wrappedValue)")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .frame(width: 34, alignment: .trailing)
        }
    }

    private func selectablePill(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .ds5GlassChip(style: manager.uiStyle, selected: selected, tint: .accentColor, classicRadius: 6)
        }
        .buttonStyle(.plain)
        .disabled(primaryController == nil)
    }

    // MARK: Tab 3 — Factory Hardware Info

    private var factoryTabView: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let f = preview.factoryInfo {
                if f.fromCache {
                    infoBanner("当前处于断开/只读缓存视图，展示上次连接时读取的出厂数据。")
                }
                HStack(alignment: .top, spacing: 14) {
                    testerCard(title: "身份与主板信息", icon: "cpu") {
                        VStack(spacing: 6) {
                            kvRow("出厂序列号", f.serialNumber ?? "--")
                            kvRow("主板代号", f.boardVersion ?? "--")
                            kvRow("外观配色", f.colorName ?? "--")
                            kvRow("蓝牙 MAC", f.bdMacAddress ?? preview.diagnostics?.bluetoothMAC ?? "--")
                            kvRow("MCU 唯一 ID", f.uniqueIdHex ?? "--")
                            kvRow("PCBA ID", f.pcbaId ?? "--")
                            kvRow("电池电压", f.batteryVoltageMV.map { String(format: "%.2f V (%d mV)", Double($0) / 1000.0, $0) } ?? "--")
                            kvRow("电池条码", f.batteryBarcode ?? "--")
                        }
                    }

                    testerCard(title: "固件版本与模组追踪", icon: "memorychip") {
                        VStack(spacing: 6) {
                            kvRow("更新版本 (Update)", "\(f.updateVersionText) (0x\(String(format: "%04X", f.updateVersion)))")
                            kvRow("编译时间", "\(f.buildDate) \(f.buildTime)")
                            kvRow("硬件信息 (HW Info)", f.hwInfoHex)
                            kvRow("固件类型 / 软件系列", "\(f.fwTypeHex) · \(f.swSeriesHex)")
                            kvRow("主固件 (Main FW)", f.mainFwVersionText)
                            kvRow("SBL 固件", f.sblFwVersionText)
                            kvRow("DSP 固件", f.dspFwVersionText)
                            kvRow("MCU DSP (Spider)", f.spiderDspFwVersionText)
                            kvRow("BT 补丁版本", f.btPatchVersionHex ?? "--")
                            kvRow("触摸板 ID / 固件", "\(f.touchpadIdHex ?? "仅USB") / \(f.touchpadFwHex ?? "仅USB")")
                        }
                    }
                }

                testerCard(title: "执行器与零部件条码", icon: "barcode.viewfinder") {
                    VStack(spacing: 6) {
                        kvRow("震动电机条码 (L / R)", "\(f.vcmLeftBarcode ?? "--")  |  \(f.vcmRightBarcode ?? "--")")
                        kvRow("AT 扳机序列号 (L / R)", "\(f.atLeftSerial ?? "--")  |  \(f.atRightSerial ?? "--")")
                        kvRow("AT 电机信息 (L / R)", "\(f.atLeftMotor ?? "--")  |  \(f.atRightMotor ?? "--")")
                        kvRow("组装部件信息", f.assemblePartsHex ?? "--")
                        kvRow("设备信息 (DeviceInfo)", f.deviceInfoHex)
                    }
                }
            } else {
                emptyPlaceholderCard(
                    title: "尚未读取到完整出厂硬件信息",
                    subtitle: "连接 DualSense（建议 USB 或有效蓝牙 HID 通道）并点击右上角「刷新」即可读取。"
                )
            }
        }
    }

    // MARK: Tab 4 — Chip NVRAM Telemetry

    private var telemetryTabView: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let t = preview.telemetry {
                infoBanner(
                    t.fromCache
                        ? "以下数据来自芯片 NVRAM 持久化缓存（跨 PS5 / PC / Mac 全平台出厂累计值）。"
                        : "已直连读取手柄芯片 NVRAM 全生命周期遥测记录（跨 PS5 / PC / Mac 出厂累计，独立于 DS5Bar 本地统计）。"
                )

                HStack(alignment: .top, spacing: 14) {
                    testerCard(title: "使用时长与硬件寿命", icon: "clock.fill") {
                        VStack(spacing: 6) {
                            kvRow("NVRAM 记录次数", "\(t.totalRecordCount)")
                            kvRow("芯片总活动时间", formatStatsDuration(Double(t.totalActiveTimeSec)))
                            if !t.isPartialOnly {
                                kvRow("芯片总充电时间", formatStatsDuration(Double(t.totalChargeTimeSec)))
                                kvRow("触感马达活动时间", formatStatsDuration(Double(t.hapticActiveTimeSec)))
                                kvRow("左自适应扳机时间", formatStatsDuration(Double(t.adaptiveTriggerLeftSec)))
                                kvRow("右自适应扳机时间", formatStatsDuration(Double(t.adaptiveTriggerRightSec)))
                            }
                        }
                    }

                    if !t.isPartialOnly {
                        testerCard(title: "连接与电池充电统计", icon: "battery.100percent.bolt") {
                            VStack(spacing: 6) {
                                kvRow("USB 连接次数", "\(t.usbConnectCount)")
                                kvRow("蓝牙连接 / 超时", "\(t.bluetoothConnectCount) 次  /  超时 \(t.bluetoothTimeoutCount) 次")
                                kvRow("充电器插拔次数", "\(t.batteryChargerConnectCount)")
                                kvRow("充电循环 / 充满次数", "\(t.batteryChargeCount) 次  /  充满 \(t.batteryFullChargeCount) 次")
                                kvRow("耳机 / 耳麦检测", "\(t.headphoneDetectCount) 次  /  \(t.headsetDetectCount) 次")
                                kvRow("USB 协议 (SDP/CDP/DCP/1.5A/3A)", "\(t.usbSdpCount)/\(t.usbCdpCount)/\(t.usbDcpCount)/\(t.usbTypeC15Count)/\(t.usbTypeC30Count)")
                                kvRow("异常错误 (电压/温度/PMIC/副CPU)", "\(t.voltageErrorCount)/\(t.tempErrorCount)/\(t.pmicErrorCount)/\(t.subcpuErrorCount)")
                                kvRow("加密认证 (成功/失败/质询)", "\(t.authSuccessCount) / \(t.authFailCount) / \(t.authChallengeCount)")
                            }
                        }
                    }
                }

                if !t.isPartialOnly && !t.buttons.isEmpty {
                    let maxCount = max(1, t.buttons.map(\.count).max() ?? 1)
                    let sortedButtons = t.buttons.sorted { $0.count > $1.count }
                    testerCard(
                        title: "芯片历史全按键累计次数（总计 \(formatCount(t.totalHardwareButtonPresses)) 次）",
                        icon: "hand.tap.fill"
                    ) {
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                            ForEach(sortedButtons) { item in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(item.label)
                                            .font(.system(size: 11, weight: .medium))
                                            .lineLimit(1)
                                        Spacer()
                                        Text(formatCount(item.count))
                                            .font(.system(size: 11, weight: .bold).monospacedDigit())
                                    }
                                    GeometryReader { geo in
                                        ZStack(alignment: .leading) {
                                            Capsule().fill(Color.primary.opacity(0.07))
                                            Capsule().fill(Color.accentColor.opacity(0.8))
                                                .frame(width: max(2, geo.size.width * CGFloat(item.count) / CGFloat(maxCount)))
                                        }
                                    }
                                    .frame(height: 4)
                                }
                                .padding(7)
                                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.035)))
                            }
                        }
                    }

                    testerCard(title: "摇杆磨损往返统计", icon: "circle.circle") {
                        HStack(spacing: 14) {
                            VStack(spacing: 5) {
                                if let sn = t.leftModuleSerial, !sn.isEmpty {
                                    kvRow("左模块序列号", sn)
                                }
                                kvRow("左摇杆 X 循环 / 范围", "\(t.leftXRoundTrip)  /  \(t.leftXDynamicRange)")
                                kvRow("左摇杆 Y 循环 / 范围", "\(t.leftYRoundTrip)  /  \(t.leftYDynamicRange)")
                                if let b = t.leftModuleBtnCount {
                                    kvRow("左模块按键 / Fn", "\(b)  /  \(t.leftModuleFnCount ?? 0)")
                                }
                            }
                            Divider()
                            VStack(spacing: 5) {
                                if let sn = t.rightModuleSerial, !sn.isEmpty {
                                    kvRow("右模块序列号", sn)
                                }
                                kvRow("右摇杆 X 循环 / 范围", "\(t.rightXRoundTrip)  /  \(t.rightXDynamicRange)")
                                kvRow("右摇杆 Y 循环 / 范围", "\(t.rightYRoundTrip)  /  \(t.rightYDynamicRange)")
                                if let b = t.rightModuleBtnCount {
                                    kvRow("右模块按键 / Fn", "\(b)  /  \(t.rightModuleFnCount ?? 0)")
                                }
                            }
                        }
                    }
                }
            } else {
                emptyPlaceholderCard(
                    title: "尚未读取到芯片 NVRAM 历史统计",
                    subtitle: "连接 DualSense 手柄并点击右上角「刷新」读取芯片持久化按键/充放电记录（需固件支持 0x70 遥测块）。"
                )
            }
        }
    }

    // MARK: Shared Card Helpers

    private func formatCount(_ v: Int) -> String {
        sharedDecimalFormatter.string(from: NSNumber(value: v)) ?? "\(v)"
    }

    private func testerCard<Content: View>(title: String, icon: String, @ViewBuilder content: @escaping () -> Content) -> some View {
        TesterSectionCard(title: title, icon: icon, uiStyle: manager.uiStyle, content: content)
    }

    private func kvRow(_ key: String, _ val: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(key)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .lineLimit(1)
            Spacer()
            Text(val)
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }

    private func infoBanner(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundColor(.accentColor)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)
            Spacer()
        }
        .padding(10)
        .ds5CardSurface(style: manager.uiStyle, cornerRadius: 12, classicRadius: 8, tint: .accentColor)
    }

    private func emptyPlaceholderCard(title: String, subtitle: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "cpu")
                .font(.system(size: 28))
                .foregroundColor(.secondary)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
            Text(subtitle)
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 48)
        .ds5CardSurface(style: manager.uiStyle, cornerRadius: 14, classicRadius: 10)
    }
}

// MARK: - Subviews for Live Visualizers

private struct HardwareTesterLiveTabView: View {
    @ObservedObject var live: HardwareLiveInputState
    var uiStyle: AppUIStyle = .liquidGlass

    var body: some View {
        let state = live.state
        let snap = state.snap

        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 12) {
                TesterSectionCard(title: "19 键实时按键响应", icon: "square.grid.3x3.fill", uiStyle: uiStyle) {
                    LiveButtonMatrixCard(buttonMask: snap.buttonMask)
                }

                TesterSectionCard(title: "双指触控板坐标 (1920 × 1080)", icon: "hand.point.up.left.fill", uiStyle: uiStyle) {
                    TouchpadCanvasView(
                        t1Active: snap.touch1Active,
                        t1ID: snap.touch1ID,
                        t1X: snap.touch1X,
                        t1Y: snap.touch1Y,
                        t2Active: snap.touch2Active,
                        t2ID: snap.touch2ID,
                        t2X: snap.touch2X,
                        t2Y: snap.touch2Y
                    )
                }

                TesterSectionCard(title: "L2 / R2 线性行程与自适应状态", icon: "chevron.right.to.line", uiStyle: uiStyle) {
                    VStack(spacing: 8) {
                        LiveTriggerRow(label: "L2", value: snap.l2, statusByte: snap.atStatus1)
                        LiveTriggerRow(label: "R2", value: snap.r2, statusByte: snap.atStatus0)
                    }
                }
            }
            .frame(maxWidth: .infinity)

            VStack(spacing: 12) {
                TesterSectionCard(title: "双摇杆精度与归中校验", icon: "scope", uiStyle: uiStyle) {
                    HStack(spacing: 12) {
                        LargeStickPlotView(label: "左摇杆 (L)", x: snap.lx, y: snap.ly)
                        LargeStickPlotView(label: "右摇杆 (R)", x: snap.rx, y: snap.ry)
                    }
                }

                TesterSectionCard(title: "陀螺仪 (Gyroscope)", icon: "gyroscope", uiStyle: uiStyle) {
                    VStack(spacing: 6) {
                        SignedAxisBar(label: "Pitch", value: snap.gyroPitch, scale: 16000, color: .accentColor)
                        SignedAxisBar(label: "Yaw", value: snap.gyroYaw, scale: 16000, color: .red)
                        SignedAxisBar(label: "Roll", value: snap.gyroRoll, scale: 16000, color: .orange)
                        ThreeAxisHistoryGraph(samples: state.gyroHistory, scale: 16000)
                            .frame(height: 82)
                    }
                }

                TesterSectionCard(title: "加速度计 (Accelerometer) · 传感器温度 \(snap.motionTemp)", icon: "move.3d", uiStyle: uiStyle) {
                    VStack(spacing: 6) {
                        SignedAxisBar(label: "X", value: snap.accelX, scale: 16000, color: .accentColor)
                        SignedAxisBar(label: "Y", value: snap.accelY, scale: 16000, color: .red)
                        SignedAxisBar(label: "Z", value: snap.accelZ, scale: 16000, color: .orange)
                        ThreeAxisHistoryGraph(samples: state.accelHistory, scale: 16000)
                            .frame(height: 82)
                    }
                }
            }
            .frame(maxWidth: .infinity)
        }
    }
}

private struct LiveButtonMatrixCard: View {
    let buttonMask: UInt32

    private func pressed(_ bit: Int) -> Bool {
        (buttonMask & (1 << bit)) != 0
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                keyCap("L2", pressed: pressed(10))
                keyCap("L1", pressed: pressed(8))
                keyCap("Create", pressed: pressed(12))
                keyCap("触控按压", pressed: pressed(17))
                keyCap("Options", pressed: pressed(13))
                keyCap("R1", pressed: pressed(9))
                keyCap("R2", pressed: pressed(11))
            }
            HStack(spacing: 10) {
                VStack(spacing: 4) {
                    keyCap("↑", pressed: pressed(0)).frame(width: 44)
                    HStack(spacing: 4) {
                        keyCap("←", pressed: pressed(2)).frame(width: 44)
                        keyCap("↓", pressed: pressed(1)).frame(width: 44)
                        keyCap("→", pressed: pressed(3)).frame(width: 44)
                    }
                }
                Spacer()
                VStack(spacing: 4) {
                    keyCap("L3", pressed: pressed(14)).frame(width: 58)
                    HStack(spacing: 4) {
                        keyCap("PS", pressed: pressed(16)).frame(width: 48)
                        keyCap("静音", pressed: pressed(18)).frame(width: 48)
                    }
                    keyCap("R3", pressed: pressed(15)).frame(width: 58)
                }
                Spacer()
                VStack(spacing: 4) {
                    keyCap("△", pressed: pressed(7)).frame(width: 44)
                    HStack(spacing: 4) {
                        keyCap("□", pressed: pressed(4)).frame(width: 44)
                        keyCap("×", pressed: pressed(5)).frame(width: 44)
                        keyCap("○", pressed: pressed(6)).frame(width: 44)
                    }
                }
            }
        }
    }

    private func keyCap(_ title: String, pressed: Bool) -> some View {
        Text(title)
            .font(.system(size: 11, weight: pressed ? .bold : .medium))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(pressed ? Color.accentColor : Color.primary.opacity(0.06))
            )
            .foregroundColor(pressed ? .white : .primary)
    }
}

private struct LiveTriggerRow: View {
    let label: String
    let value: Int
    let statusByte: UInt8

    var body: some View {
        let pct = min(100, max(0, Int(round(Double(value) / 255.0 * 100.0))))
        let activeMode = (statusByte >> 4) & 0x0F
        let phase = statusByte & 0x0F
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11.5, weight: .bold).monospacedDigit())
                .frame(width: 24, alignment: .leading)
            Canvas { ctx, size in
                let track = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height / 2)
                ctx.fill(track, with: .color(.primary.opacity(0.08)))
                let fillW = max(2, size.width * CGFloat(pct) / 100.0)
                let fill = Path(roundedRect: CGRect(x: 0, y: 0, width: fillW, height: size.height), cornerRadius: size.height / 2)
                ctx.fill(fill, with: .color(.accentColor))
            }
            .frame(height: 8)
            Text("\(value)/255 (\(pct)%)")
                .font(.system(size: 10.5).monospacedDigit())
                .lineLimit(1)
                .frame(width: 88, alignment: .trailing)
            Text(String(format: "M:%X P:%X", activeMode, phase))
                .font(.system(size: 10).monospacedDigit())
                .foregroundColor(activeMode > 0 ? .accentColor : .secondary)
                .lineLimit(1)
                .frame(width: 56, alignment: .trailing)
        }
    }
}

struct LargeStickPlotView: View {
    let label: String
    let x: Int
    let y: Int

    private var normX: Double { (2.0 * Double(x) / 255.0) - 1.0 }
    private var normY: Double { (2.0 * Double(y) / 255.0) - 1.0 }
    private var deflectionPct: Int {
        min(100, Int(round(hypot(Double(x - 128), Double(y - 128)) / 128.0 * 100.0)))
    }
    private var dotColor: Color {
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
                ctx.stroke(outer, with: .color(.primary.opacity(0.16)), lineWidth: 1)

                let inner = Path(ellipseIn: rect.insetBy(dx: 21, dy: 21))
                ctx.stroke(inner, with: .color(.primary.opacity(0.08)), style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]))

                var cross = Path()
                cross.move(to: CGPoint(x: size.width / 2, y: 6))
                cross.addLine(to: CGPoint(x: size.width / 2, y: size.height - 6))
                cross.move(to: CGPoint(x: 6, y: size.height / 2))
                cross.addLine(to: CGPoint(x: size.width - 6, y: size.height / 2))
                ctx.stroke(cross, with: .color(.primary.opacity(0.12)), lineWidth: 0.7)

                let ox = max(-40.0, min(40.0, normX * 40.0))
                let oy = max(-40.0, min(40.0, normY * 40.0))
                let cx = size.width / 2 + CGFloat(ox)
                let cy = size.height / 2 + CGFloat(oy)
                let dot = Path(ellipseIn: CGRect(x: cx - 5, y: cy - 5, width: 10, height: 10))
                ctx.fill(dot, with: .color(dotColor))
                ctx.stroke(dot, with: .color(.white.opacity(0.75)), lineWidth: 1)
            }
            .frame(width: 96, height: 96)

            Text(label)
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
            Text(String(format: "X:%03d Y:%03d (%d%%)", x, y, deflectionPct))
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundColor(.secondary)
                .lineLimit(1)
            Text(String(format: "(%+.2f, %+.2f)", normX, normY))
                .font(.system(size: 10).monospacedDigit())
                .foregroundColor(dotColor)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.03)))
    }
}

struct TouchpadCanvasView: View {
    let t1Active: Bool
    let t1ID: Int
    let t1X: Int
    let t1Y: Int
    let t2Active: Bool
    let t2ID: Int
    let t2X: Int
    let t2Y: Int

    var body: some View {
        VStack(spacing: 6) {
            Canvas { ctx, size in
                let w = size.width
                let h = size.height
                let rect = CGRect(origin: .zero, size: size)
                let bgPath = Path(roundedRect: rect, cornerRadius: 8)
                ctx.fill(bgPath, with: .color(.primary.opacity(0.05)))
                ctx.stroke(bgPath, with: .color(.primary.opacity(0.15)), lineWidth: 1)

                var grid = Path()
                grid.move(to: CGPoint(x: w / 2, y: 0))
                grid.addLine(to: CGPoint(x: w / 2, y: h))
                grid.move(to: CGPoint(x: 0, y: h / 2))
                grid.addLine(to: CGPoint(x: w, y: h / 2))
                ctx.stroke(grid, with: .color(.primary.opacity(0.09)), lineWidth: 0.75)

                if t1Active {
                    let px = max(7, min(w - 7, CGFloat(t1X) / 1920.0 * w))
                    let py = max(7, min(h - 7, CGFloat(t1Y) / 1080.0 * h))
                    let dot = Path(ellipseIn: CGRect(x: px - 7, y: py - 7, width: 14, height: 14))
                    ctx.fill(dot, with: .color(.blue))
                    ctx.stroke(dot, with: .color(.white), lineWidth: 1.5)
                }
                if t2Active {
                    let px = max(7, min(w - 7, CGFloat(t2X) / 1920.0 * w))
                    let py = max(7, min(h - 7, CGFloat(t2Y) / 1080.0 * h))
                    let dot = Path(ellipseIn: CGRect(x: px - 7, y: py - 7, width: 14, height: 14))
                    ctx.fill(dot, with: .color(.orange))
                    ctx.stroke(dot, with: .color(.white), lineWidth: 1.5)
                }
            }
            .frame(height: 112)

            HStack {
                Text(t1Active ? "指1 #\(t1ID): (\(t1X), \(t1Y))" : "指1: 未接触")
                    .foregroundColor(t1Active ? .blue : .secondary)
                    .lineLimit(1)
                Spacer()
                Text(t2Active ? "指2 #\(t2ID): (\(t2X), \(t2Y))" : "指2: 未接触")
                    .foregroundColor(t2Active ? .orange : .secondary)
                    .lineLimit(1)
            }
            .font(.system(size: 10.5).monospacedDigit())
            .frame(height: 14)
        }
    }
}

struct SignedAxisBar: View {
    let label: String
    let value: Int16
    let scale: Double
    let color: Color

    var body: some View {
        let ratio = max(-1.0, min(1.0, Double(value) / scale))
        return HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 10.5, weight: .semibold))
                .frame(width: 34, alignment: .leading)
            GeometryReader { geo in
                let mid = geo.size.width / 2
                let barW = abs(ratio) * mid
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.07))
                    Rectangle()
                        .fill(Color.primary.opacity(0.22))
                        .frame(width: 1)
                        .offset(x: mid)
                    RoundedRectangle(cornerRadius: 2)
                        .fill(color)
                        .frame(width: max(2, barW), height: 5)
                        .offset(x: ratio >= 0 ? mid : (mid - barW))
                }
            }
            .frame(height: 6)
            Text(String(format: "%+6d", Int(value)))
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundColor(.secondary)
                .lineLimit(1)
                .frame(width: 58, alignment: .trailing)
        }
    }
}

struct ThreeAxisHistoryGraph: View {
    let samples: [(Int16, Int16, Int16)]
    let scale: Double

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let bg = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 6)
            ctx.fill(bg, with: .color(.primary.opacity(0.035)))

            var zeroLine = Path()
            zeroLine.move(to: CGPoint(x: 0, y: h / 2))
            zeroLine.addLine(to: CGPoint(x: w, y: h / 2))
            ctx.stroke(zeroLine, with: .color(.primary.opacity(0.1)), lineWidth: 0.6)

            let n = samples.count
            guard n >= 2 else { return }
            let dx = w / CGFloat(max(1, n - 1))

            var p0 = Path()
            var p1 = Path()
            var p2 = Path()
            for idx in 0..<n {
                let s = samples[idx]
                let x = CGFloat(idx) * dx
                let y0 = h / 2.0 - CGFloat(max(-1.0, min(1.0, Double(s.0) / scale))) * (h / 2.0 - 4.0)
                let y1 = h / 2.0 - CGFloat(max(-1.0, min(1.0, Double(s.1) / scale))) * (h / 2.0 - 4.0)
                let y2 = h / 2.0 - CGFloat(max(-1.0, min(1.0, Double(s.2) / scale))) * (h / 2.0 - 4.0)
                if idx == 0 {
                    p0.move(to: CGPoint(x: x, y: y0))
                    p1.move(to: CGPoint(x: x, y: y1))
                    p2.move(to: CGPoint(x: x, y: y2))
                } else {
                    p0.addLine(to: CGPoint(x: x, y: y0))
                    p1.addLine(to: CGPoint(x: x, y: y1))
                    p2.addLine(to: CGPoint(x: x, y: y2))
                }
            }
            ctx.stroke(p0, with: .color(.accentColor), lineWidth: 1.2)
            ctx.stroke(p1, with: .color(.red), lineWidth: 1.2)
            ctx.stroke(p2, with: .color(.orange), lineWidth: 1.2)
        }
    }
}

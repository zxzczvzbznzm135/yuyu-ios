import Foundation
import CoreBluetooth
import CryptoKit
import CommonCrypto

// 洗澡蓝牙水控协议，移植自余屿 Android 版 data/shower/ble/（MIT，
// 帧/GATT/签名/AES 实现 adapted from yehu-imei/linyu）。
//
// iOS 与 Android 的关键差异：CoreBluetooth 不暴露外设 MAC 地址，也不能按 MAC 直连。
// 因此控制连接改为「扫描 → 按持久化的外设 UUID 连接」；首次使用某台设备前，
// 需在洗澡页扫描附近设备并由用户确认把扫描到的外设关联到已绑定设备（见 ShowerView）。
// 服务端接口仍使用设备信息里的 controlMac，与原版一致。

// MARK: - 帧协议（对照 BleFrame.kt）

/// 二进制帧：[0]=0x60 [1]=0 [2]=len+3 [3]=0x80 [4]=cmd [5]=0 [6…]=data [6+n]=crc [7+n]=0x16
/// crc = (sum(data) + 0x80 + cmd) % 256，总长 = data.count + 8。
/// 线上帧（真正写入 BLE 特征的字节）= 0x23('#') + 二进制帧大写 HEX 文本(ASCII) + 0x0A('\n')。
/// ⚠️ 发的是 HEX 文本而不是原始二进制，直接写二进制设备会静默不理。
enum ShowerBleFrame {
    static let head: UInt8 = 0x60
    static let tail: UInt8 = 0x16
    static let wireStart: UInt8 = 0x23 // '#'
    static let wireEnd: UInt8 = 0x0A   // '\n'
    private static let flag: UInt8 = 0x80

    static func build(cmd: UInt8, data: Data = Data()) -> Data {
        var frame = Data(count: data.count + 8)
        frame[0] = head
        frame[1] = 0
        frame[2] = UInt8(truncatingIfNeeded: data.count + 3)
        frame[3] = flag
        frame[4] = cmd
        frame[5] = 0
        frame.replaceSubrange(6..<(6 + data.count), with: data)
        let sum = data.reduce(0) { $0 + Int($1) }
        frame[6 + data.count] = UInt8((sum + Int(flag) + Int(cmd)) % 256)
        frame[7 + data.count] = tail
        return frame
    }

    /// 二进制帧 → 线上帧（`#` + 大写 HEX + `\n`）
    static func toWire(_ frame: Data) -> Data {
        var out = Data([wireStart])
        out.append(Data(toHex(frame).utf8))
        out.append(wireEnd)
        return out
    }

    static func cmdToWire(cmd: UInt8, data: Data = Data()) -> Data {
        toWire(build(cmd: cmd, data: data))
    }

    /// 解析一条完整的线上帧（必须以 0x0A 结尾）；格式或 CRC 不合法返回 nil。
    static func parseWire(_ wire: Data) -> Data? {
        guard let last = wire.last, last == wireEnd else { return nil }
        let start = wire.first == wireStart ? 1 : 0
        let hexCount = wire.count - start - 1
        guard hexCount > 0, hexCount % 2 == 0,
              let hex = String(data: wire.subdata(in: start..<(start + hexCount)), encoding: .ascii),
              let frame = fromHex(hex), verify(frame) else { return nil }
        return frame
    }

    /// 校验二进制帧的魔数、长度、结尾与 CRC。
    static func verify(_ frame: Data) -> Bool {
        guard frame.count >= 8, frame[0] == head else { return false }
        let len = Int(frame[2])
        guard frame.count == len + 5 else { return false } // 总长 = (len-3)+8
        guard frame.last == tail else { return false }
        let dataLen = len - 3
        guard dataLen >= 0 else { return false }
        var sum = 0
        for index in 0..<dataLen { sum += Int(frame[6 + index]) }
        let expected = (sum + Int(frame[3]) + Int(frame[4])) % 256
        return Int(frame[frame.count - 2]) == expected
    }

    /// 取载荷（下标 6 起的 data 区）；帧不合法返回 nil。
    static func payload(of frame: Data) -> Data? {
        guard verify(frame) else { return nil }
        let dataLen = Int(frame[2]) - 3
        guard dataLen >= 0 else { return nil }
        return frame.subdata(in: 6..<(6 + dataLen))
    }

    static func cmd(of frame: Data) -> UInt8 { frame[4] }

    /// 字节数组 → 大写 HEX 字符串。
    static func toHex(_ bytes: Data) -> String {
        bytes.map { String(format: "%02X", $0) }.joined()
    }

    /// HEX 字符串 → 字节数组（大小写都认）；非法输入返回 nil。
    static func fromHex(_ hex: String) -> Data? {
        let chars = Array(hex)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var index = 0
        while index < chars.count {
            guard let hi = hexValue(chars[index]), let lo = hexValue(chars[index + 1]) else { return nil }
            out.append(UInt8((hi << 4) | lo))
            index += 2
        }
        return out
    }

    private static func hexValue(_ char: Character) -> Int? {
        switch char {
        case "0"..."9": return Int(String(char))
        case "a"..."f": return Int(char.unicodeScalars.first!.value - 97) + 10
        case "A"..."F": return Int(char.unicodeScalars.first!.value - 65) + 10
        default: return nil
        }
    }

    /// 取 4 字节大端整数（协议里金额、accountId 等都是这个序）。
    static func intAt(_ data: Data, offset: Int) -> Int {
        var value = 0
        for index in 0..<4 { value = (value << 8) | Int(data[offset + index]) }
        return value
    }
}

// MARK: - 设备状态帧解析（对照 DeviceQueryState.kt）

struct ShowerDeviceQueryState: Equatable {
    /// 长布局的协议字节大写 hex；28 字节短布局无此字段，为空串。
    let protocolType: String
    /// 设备挑战随机数 hex，保留 2 或 4 字节宽度。
    let randomNumber: String
    /// 用水状态（onCharge），与设备故障/状态字段不同。0 空闲，3/6 有遗留待结算。
    let state: Int
    /// 设备主/子类型，用于构造 macType。
    let devType: Int
    let a1: Int
}

enum ShowerDeviceQueryParser {
    /// KRWMCore.krGetStateOfDevice 使用单个零字节，不是空载荷。
    static func requestData() -> Data { Data([0]) }

    static func parse(payload: Data) -> ShowerDeviceQueryState? {
        guard let first = payload.first, first == 0x80 else { return nil }
        switch payload.count {
        case 28:
            // KRStateObject 短布局；只有完整的 28 字节变体在此水表上抓到过。
            return ShowerDeviceQueryState(
                protocolType: "",
                randomNumber: ShowerBleFrame.toHex(payload.subdata(in: 21..<23)),
                state: Int(payload[19]),
                devType: Int(payload[23]),
                a1: Int(payload[24])
            )
        case 31...:
            return ShowerDeviceQueryState(
                protocolType: String(format: "%02X", payload[19]),
                randomNumber: ShowerBleFrame.toHex(payload.subdata(in: 24..<28)),
                state: Int(payload[28]),
                devType: Int(payload[29]),
                a1: Int(payload[30])
            )
        default:
            return nil
        }
    }
}

// MARK: - 签名（对照 BleSignBuilder.kt + KlcxkjSigner.kt）

enum ShowerBleSigner {
    /// 外层固定密钥（自带 &key= 前缀，是算法的一部分；协议常量，来自原项目源码）。
    private static let outerKey = "&key=sign-kailu-855c74a88b8b494187c99b08b8c9a744"

    /// 内层 = MD5(raw + "&key=" + sessionKey)；签名 = MD5(内层 + 外层固定 key)。
    static func signParams(sessionKey: String, raw: String) -> String? {
        guard !sessionKey.isEmpty else { return nil }
        let inner = md5Hex(raw + "&key=" + sessionKey)
        return md5Hex(inner + outerKey)
    }

    static func md5Hex(_ value: String) -> String {
        Insecure.MD5.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

enum ShowerBleSignBuilder {
    /// key 升序拼接成签名原文；value 为 nil 时跳过整个字段（连 key 一起不拼）。
    private static func rawOf(_ params: [String: String?]) -> String {
        params.keys.sorted().map { key in
            guard let value = params[key] ?? nil else { return "" }
            return key + value
        }.joined()
    }

    /// macType：两个字节的小写 hex 拼接，各补足 2 位。首字节来自状态帧协议版本，次字节为 a1。
    static func macType(type: Int, a1: Int) -> String {
        String(format: "%02x%02x", type & 0xFF, a1 & 0xFF)
    }

    /// 下费率签名，字段：telephone、deviceId、xfModel、randomNumber。
    /// randomNumber 从设备状态帧取（8 位 hex），不是本地生成的。
    static func signRateOrder(loginCode: String, telephone: String, deviceId: String,
                              xfModel: String, randomNumber: String) -> String? {
        ShowerBleSigner.signParams(sessionKey: loginCode, raw: rawOf([
            "telephone": telephone,
            "deviceId": deviceId,
            "xfModel": xfModel,
            "randomNumber": randomNumber.lowercased()
        ]))
    }

    /// 上传消费数据签名，字段：loginCode、telephone、xfData。
    /// ⚠️ xfData 必须小写参与签名且上传字段也用小写，否则服务端报 170「签名错误」。
    static func signUpload(loginCode: String, telephone: String, xfData: String) -> String? {
        ShowerBleSigner.signParams(sessionKey: loginCode, raw: rawOf([
            "loginCode": loginCode,
            "telephone": telephone,
            "xfData": xfData.lowercased()
        ]))
    }

    /// 上报失败订单签名，字段：consumeDate、loginCode、telephone。
    /// consumeDate 来自下费率响应，开阀成功时就要存下来。
    static func signFail(loginCode: String, telephone: String, consumeDate: String) -> String? {
        ShowerBleSigner.signParams(sessionKey: loginCode, raw: rawOf([
            "consumeDate": consumeDate,
            "loginCode": loginCode,
            "telephone": telephone
        ]))
    }
}

// MARK: - 设备域 AES（对照 KlcxkjCrypto.kt）

/// 结算写回 clData 的解密：AES-128-ECB，密钥为协议固定串，密文标准 Base64。
/// 缺了写回，设备侧离线记录清不掉，会停在 state=3，下次开阀报「设备正在使用中」。
enum ShowerKlcxkjCrypto {
    private static let aesKey = "20210118klcx@002"

    /// 解密 clData；明文格式是 `<前缀>-<dataHex>`，取 `-` 之后那段才是 0x86 写回数据。失败返回 nil。
    static func decryptByAes(_ cipher: String) -> String? {
        guard !cipher.isEmpty else { return nil }
        let decoded = base64Decode(cipher)
        // native 行为：长度不是 16 倍数时解密直接失败，去填充作用在密文上。
        let decrypted: Data
        if decoded.count % 16 == 0, !decoded.isEmpty {
            decrypted = aesEcbDecrypt(decoded) ?? decoded
        } else {
            decrypted = decoded
        }
        let text = stripPaddingToText(decrypted)
        return text.isEmpty ? nil : text
    }

    private static func aesEcbDecrypt(_ data: Data) -> Data? {
        let key = Array(aesKey.utf8)
        var output = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let status = output.withUnsafeMutableBytes { outputBuffer in
            data.withUnsafeBytes { dataBuffer in
                CCCrypt(
                    CCOperation(kCCDecrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionECBMode), // NoPadding，填充由 stripPaddingToText 处理
                    key, key.count,
                    nil,
                    dataBuffer.baseAddress, data.count,
                    outputBuffer.baseAddress, outputBuffer.count,
                    &moved
                )
            }
        }
        guard status == kCCSuccess else { return nil }
        output.count = moved
        return output
    }

    /// 去填充 + 转文本（对齐 native 语义）：末字节 last 在 1...n 时校验 PKCS#7，
    /// 不满足返回空串；last==0 或 >n 视为无填充；最后按 C 字符串截断到第一个 0x00。
    private static func stripPaddingToText(_ decrypted: Data) -> String {
        let count = decrypted.count
        guard count > 0 else { return "" }
        let last = Int(decrypted[count - 1])
        var effective = decrypted
        if last >= 1, last <= count {
            let start = count - last
            for index in stride(from: count - 1, through: start, by: -1) {
                if Int(decrypted[index]) != last { return "" }
            }
            effective = decrypted.subdata(in: 0..<(count - last))
        }
        if let zeroIndex = effective.firstIndex(of: 0) {
            effective = effective.subdata(in: 0..<zeroIndex)
        }
        return String(data: effective, encoding: .utf8) ?? ""
    }

    /// 对齐 native 所用 Base64：标准字母表、'=' 填充、遇 '=' 或非法字符停止。
    private static func base64Decode(_ input: String) -> Data {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
        var out = Data()
        var quad: [Int] = []
        for char in input {
            if char == "=" || !alphabet.contains(char) { break }
            quad.append(alphabet.firstIndex(of: char)!)
            if quad.count == 4 {
                out.append(UInt8(((quad[0] << 2) | ((quad[1] & 0x30) >> 4)) & 0xFF))
                out.append(UInt8((((quad[1] & 0x0F) << 4) | ((quad[2] & 0x3C) >> 2)) & 0xFF))
                out.append(UInt8((((quad[2] & 0x03) << 6) | quad[3]) & 0xFF))
                quad.removeAll()
            }
        }
        if quad.count == 2 {
            out.append(UInt8(((quad[0] << 2) | ((quad[1] & 0x30) >> 4)) & 0xFF))
        } else if quad.count == 3 {
            out.append(UInt8(((quad[0] << 2) | ((quad[1] & 0x30) >> 4)) & 0xFF))
            out.append(UInt8((((quad[1] & 0x0F) << 4) | ((quad[2] & 0x3C) >> 2)) & 0xFF))
        }
        return out
    }
}

// MARK: - 会话与结果类型（对照 ShowerBleController.kt）

/// 本地交易详情，在可能开阀的命令发出前落盘。
struct ShowerBleSession: Codable, Equatable {
    var sn: String
    var mac: String
    var consumeDate: String
    var orderNo: String
    var accountPhone: String = ""
}

enum ShowerBleOpenResult {
    case opened(ShowerBleSession)
    case resumed(ShowerBleSession)
    case recovered(String)
    case unconfirmed(String)
    case failed(String)
}

enum ShowerBleInspection: Equatable {
    case running
    case settled
    case pending(String)
}

struct ShowerNearbyDevice: Identifiable, Equatable {
    let id: UUID // CoreBluetooth 外设标识（iOS 拿不到 MAC）
    var name: String
    var rssi: Int
}

// MARK: - CoreBluetooth 控制器（对照 BleController.kt + ShowerScanner.kt + ShowerBleController.kt）

@MainActor
final class ShowerBLEController: NSObject, ObservableObject {
    // GATT 服务/特征（FF00 服务、FF01 通知、FF02 写入）
    private static let serviceUUID = CBUUID(string: "0000FF00-0000-1000-8000-00805F9B34FB")
    private static let notifyUUID = CBUUID(string: "0000FF01-0000-1000-8000-00805F9B34FB")
    private static let writeUUID = CBUUID(string: "0000FF02-0000-1000-8000-00805F9B34FB")

    private static let cmdQuery: UInt8 = 0x23
    private static let cmdRate: UInt8 = 0x21
    private static let cmdClose: UInt8 = 0x22
    private static let cmdCollect: UInt8 = 0x85
    private static let cmdWriteBack: UInt8 = 0x86
    private static let ackOK: UInt8 = 0x80
    /// 单次写入分片大小：BLE 默认 MTU 23，减去 3 字节头就是 20。
    private static let chunkSize = 20
    private static let defaultTimeout: TimeInterval = 8

    @Published private(set) var bluetoothOn = false
    @Published private(set) var bluetoothStateText = "蓝牙状态未知"
    @Published private(set) var scanning = false
    @Published private(set) var nearby: [ShowerNearbyDevice] = []
    @Published private(set) var connectedName: String?

    /// 延迟创建：打开洗澡页不立即弹蓝牙权限，首次扫描/连接时才初始化。
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var ready = false
    private var sawNoService = false

    private var rxBuffer = Data()
    private var incoming: [(cmd: UInt8, payload: Data)] = []
    private var frameWaiters: [(id: UUID, cmd: UInt8, continuation: CheckedContinuation<Data?, Never>)] = []
    private var connectWaiter: (id: UUID, continuation: CheckedContinuation<Bool, Never>)?
    private var writeWaiter: (id: UUID, continuation: CheckedContinuation<Bool, Never>)?
    private var scanWaiter: (id: UUID, target: UUID, continuation: CheckedContinuation<CBPeripheral?, Never>)?
    private var discoveredPeripherals: [UUID: CBPeripheral] = [:]
    private var scanStopTask: Task<Void, Never>?

    @discardableResult
    private func ensureCentral() -> CBCentralManager {
        if let central { return central }
        let manager = CBCentralManager(delegate: self, queue: .main)
        central = manager
        return manager
    }

    // MARK: 外设关联（sn → 外设 UUID，iOS 替代 Android 的 MAC 直连）

    static func associatedPeripheralId(sn: String) -> UUID? {
        UserDefaults.standard.string(forKey: "shower.blePeripheral.\(sn)").flatMap(UUID.init(uuidString:))
    }

    static func associate(sn: String, peripheralId: UUID) {
        UserDefaults.standard.set(peripheralId.uuidString, forKey: "shower.blePeripheral.\(sn)")
    }

    // MARK: 扫描附近设备（对照 ShowerScanner.kt：广播名含 KLCXKJ-Water）

    static func isShowerBroadcast(name: String) -> Bool {
        name.range(of: "KLCXKJ-Water", options: .caseInsensitive) != nil
    }

    func startScan(timeout: TimeInterval = 5) {
        let central = ensureCentral()
        nearby = []
        scanning = true
        scanStopTask?.cancel()
        scanStopTask = Task { @MainActor in
            // 首次创建 CBCentralManager 时状态为 unknown，需等系统回调后再扫描。
            guard await self.waitForPoweredOn(central: central, timeout: 3) else {
                self.scanning = false
                return
            }
            central.scanForPeripherals(withServices: nil,
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self.stopScan()
        }
    }

    private func waitForPoweredOn(central: CBCentralManager, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while central.state == .unknown || central.state == .resetting {
            guard Date() < deadline else { return false }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return central.state == .poweredOn
    }

    func stopScan() {
        scanStopTask?.cancel()
        scanStopTask = nil
        if central?.isScanning == true { central?.stopScan() }
        scanning = false
    }

    // MARK: 连接

    private enum ConnectOutcome {
        case ready
        case noService
        case failed(String)
    }

    /// 连接已关联的外设并等到「服务发现 + 通知开启」全部就绪。
    /// 只有 .ready 才能发命令；刚 connected 就写会静默失败。
    private func connect(peripheralId: UUID, timeout: TimeInterval = 15) async -> ConnectOutcome {
        let central = ensureCentral()
        guard await waitForPoweredOn(central: central, timeout: 3) else {
            return .failed(bluetoothOn ? "蓝牙暂不可用" : "请先开启蓝牙，再靠近设备重试")
        }
        disconnect()
        ready = false
        sawNoService = false

        var target = central.retrievePeripherals(withIdentifiers: [peripheralId]).first
            ?? discoveredPeripherals[peripheralId]
        if target == nil {
            // 系统缓存里没有时扫描寻找同一 UUID。
            target = await scanForPeripheral(id: peripheralId, timeout: timeout)
        }
        guard let target else {
            return .failed("未找到已关联的热水器，请靠近设备后重试，或重新扫描关联")
        }
        peripheral = target
        target.delegate = self
        connectedName = target.name

        let ok = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let id = UUID()
            connectWaiter = (id, continuation)
            central.connect(target, options: nil)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                self.resumeConnectWaiter(id: id, value: false)
            }
        }
        if ok, ready { return .ready }
        let noService = sawNoService
        disconnect()
        return noService ? .noService : .failed("连接超时，请靠近设备后重试")
    }

    private func scanForPeripheral(id: UUID, timeout: TimeInterval) async -> CBPeripheral? {
        let central = ensureCentral()
        return await withCheckedContinuation { (continuation: CheckedContinuation<CBPeripheral?, Never>) in
            let waiterId = UUID()
            scanWaiter = (waiterId, id, continuation)
            central.scanForPeripherals(withServices: nil,
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let waiter = self.scanWaiter, waiter.id == waiterId else { return }
                self.scanWaiter = nil
                if self.central?.isScanning == true, !self.scanning { self.central?.stopScan() }
                waiter.continuation.resume(returning: nil)
            }
        }
    }

    private func resumeConnectWaiter(id: UUID? = nil, value: Bool) {
        guard let waiter = connectWaiter, id == nil || waiter.id == id else { return }
        connectWaiter = nil
        waiter.continuation.resume(returning: value)
    }

    func disconnect() {
        ready = false
        connectedName = nil
        if let peripheral {
            central?.cancelPeripheralConnection(peripheral)
        }
        peripheral = nil
        writeCharacteristic = nil
        rxBuffer.removeAll()
        incoming.removeAll()
        resumeConnectWaiter(value: false)
        if let waiter = writeWaiter {
            writeWaiter = nil
            waiter.continuation.resume(returning: false)
        }
        for waiter in frameWaiters { waiter.continuation.resume(returning: nil) }
        frameWaiters.removeAll()
    }

    // MARK: 收发

    /// 发一条命令并等对应 cmd 的应答帧；超时或写入失败返回 nil。
    private func sendAndAwait(cmd: UInt8, data: Data = Data(),
                              timeout: TimeInterval = ShowerBLEController.defaultTimeout) async -> Data? {
        guard ready else { return nil }
        // ⚠️ 先清残留、再发命令——顺序不能反。设备会主动推上一笔未结算交易的帧，
        // 若误当成本次应答上传，服务端对不上账报 170「签名错误」。
        incoming.removeAll()
        guard await writeWire(ShowerBleFrame.cmdToWire(cmd: cmd, data: data)) else { return nil }
        return await awaitFrame(cmd: cmd, timeout: timeout)
    }

    private func awaitFrame(cmd: UInt8, timeout: TimeInterval) async -> Data? {
        if let index = incoming.firstIndex(where: { $0.cmd == cmd }) {
            return incoming.remove(at: index).payload
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            let id = UUID()
            frameWaiters.append((id, cmd, continuation))
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let index = self.frameWaiters.firstIndex(where: { $0.id == id }) else { return }
                let waiter = self.frameWaiters.remove(at: index)
                waiter.continuation.resume(returning: nil)
            }
        }
    }

    /// 查询设备状态（0x23，载荷为单个零字节）。
    private func query(timeout: TimeInterval = ShowerBLEController.defaultTimeout) async -> ShowerDeviceQueryState? {
        guard let payload = await sendAndAwait(cmd: Self.cmdQuery,
                                               data: ShowerDeviceQueryParser.requestData(),
                                               timeout: timeout) else { return nil }
        return ShowerDeviceQueryParser.parse(payload: payload)
    }

    /// 下发费率包（0x21），这是真正开阀的一步；downData 必须来自服务端 rateOrder 应答。
    private func writeRate(_ downData: Data) async -> Bool {
        guard let payload = await sendAndAwait(cmd: Self.cmdRate, data: downData) else { return false }
        return payload.first == Self.ackOK
    }

    /// 关阀（0x22，单个零字节表示无参数）。
    private func closeValve() async -> Bool {
        guard let payload = await sendAndAwait(cmd: Self.cmdClose, data: Data([0])) else { return false }
        return payload.first == Self.ackOK
    }

    /// 采集消费数据（0x85），payload 即上传用的 xfData 原始字节。
    private func collect() async -> Data? {
        await sendAndAwait(cmd: Self.cmdCollect, data: Data([0]))
    }

    /// 把结算结果写回设备存储（0x86）。
    private func writeBack(_ data: Data) async -> Bool {
        guard let payload = await sendAndAwait(cmd: Self.cmdWriteBack, data: data) else { return false }
        return payload.first == Self.ackOK
    }

    /// 分片写入并逐片等回执：单次上限 MTU-3（默认 20 字节），连续写不等回执设备会丢片。
    private func writeWire(_ wire: Data) async -> Bool {
        guard let peripheral, let characteristic = writeCharacteristic else { return false }
        let withResponse = characteristic.properties.contains(.write)
        var offset = 0
        while offset < wire.count {
            let length = min(Self.chunkSize, wire.count - offset)
            let chunk = wire.subdata(in: offset..<(offset + length))
            if withResponse {
                let ok = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    let id = UUID()
                    writeWaiter = (id, continuation)
                    peripheral.writeValue(chunk, for: characteristic, type: .withResponse)
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        guard let waiter = self.writeWaiter, waiter.id == id else { return }
                        self.writeWaiter = nil
                        waiter.continuation.resume(returning: false)
                    }
                }
                guard ok else { return false }
            } else {
                peripheral.writeValue(chunk, for: characteristic, type: .withoutResponse)
            }
            offset += length
            if offset < wire.count {
                try? await Task.sleep(nanoseconds: 20_000_000) // 分片间隔 20ms
            }
        }
        return true
    }

    /// 累积通知字节并按 0x0A 切出完整帧。
    private func appendAndDispatch(_ bytes: Data) {
        rxBuffer.append(bytes)
        while let endIndex = rxBuffer.firstIndex(of: ShowerBleFrame.wireEnd) {
            let wire = rxBuffer.subdata(in: 0...endIndex)
            rxBuffer.removeSubrange(0...endIndex)
            guard let frame = ShowerBleFrame.parseWire(wire),
                  let payload = ShowerBleFrame.payload(of: frame) else { continue }
            let cmd = ShowerBleFrame.cmd(of: frame)
            if let index = frameWaiters.firstIndex(where: { $0.cmd == cmd }) {
                let waiter = frameWaiters.remove(at: index)
                waiter.continuation.resume(returning: payload)
            } else {
                incoming.append((cmd, payload))
            }
        }
    }

    // MARK: 开关水结算流程（对照 ShowerBleController.kt）

    private func connectForControl(sn: String) async -> String? {
        guard let peripheralId = Self.associatedPeripheralId(sn: sn) else {
            return "尚未关联这台热水器的蓝牙外设，请在下方扫描附近设备并确认关联后再开关水"
        }
        switch await connect(peripheralId: peripheralId) {
        case .ready: return nil
        case .noService: return "设备没有蓝牙水控服务，请检查绑定的设备"
        case .failed(let reason): return reason
        }
    }

    func open(device: ShowerDevice, auth: ShowerAuth, previous: ShowerBleSession?,
              api: ShowerService, onPrepared: (ShowerBleSession) -> Void) async throws -> ShowerBleOpenResult {
        if let previous, !previous.accountPhone.isEmpty, previous.accountPhone != auth.phone {
            throw ShowerServiceError.message("请使用开水时的账户")
        }
        guard device.controlMac.range(of: "^[0-9A-F]{12}$", options: .regularExpression) != nil else {
            return .failed("设备蓝牙地址无效，请重新绑定")
        }
        if let error = await connectForControl(sn: device.sn) { return .failed(error) }
        guard let state = await query() else { return .failed("设备未响应，请靠近热水器重试") }
        if state.state == 3 || state.state == 6 {
            let result = try await settle(state: state, auth: auth, api: api)
            disconnect()
            return result == nil ? .recovered("上一笔用水已结算，请再点一次开水") : .failed(result!)
        }
        if state.state != 0 {
            if previous?.sn == device.sn, let previous { return .resumed(previous) }
            return .failed("设备正在使用中")
        }
        if previous != nil { return .failed("上次开水结果待确认，请先刷新状态") }
        let rate: ShowerBleRate
        do {
            rate = try await api.bleRate(auth: auth, device: device, state: state)
        } catch let error as ShowerServiceError where error.isSessionExpired {
            throw error
        } catch {
            return .failed(error.localizedDescription.isEmpty ? "获取蓝牙费率失败" : error.localizedDescription)
        }
        let session = ShowerBleSession(sn: device.sn, mac: device.controlMac,
                                       consumeDate: rate.consumeDate, orderNo: rate.orderNo,
                                       accountPhone: auth.phone)
        onPrepared(session)
        // 从这里起超时即结果未知，绝不能当作可安全重试。
        return await writeRate(rate.data)
            ? .opened(session)
            : .unconfirmed("开水指令已发送，但设备未确认。请核对水流后刷新状态")
    }

    /// 只读确认：等待期间不重发费率、不结算。
    func confirmRunning(session: ShowerBleSession, auth: ShowerAuth) async throws -> Bool {
        if !session.accountPhone.isEmpty, session.accountPhone != auth.phone {
            throw ShowerServiceError.message("请使用开水时的账户")
        }
        guard await connectForControl(sn: session.sn) == nil else { return false }
        guard let state = await query(timeout: 1) else { return false }
        return state.state != 0 && state.state != 3 && state.state != 6
    }

    func inspect(session: ShowerBleSession, auth: ShowerAuth, api: ShowerService) async throws -> ShowerBleInspection {
        if !session.accountPhone.isEmpty, session.accountPhone != auth.phone {
            throw ShowerServiceError.message("请使用开水时的账户")
        }
        if let error = await connectForControl(sn: session.sn) { return .pending(error) }
        guard let state = await query() else { return .pending("设备未响应，请靠近后重试") }
        switch state.state {
        case 0:
            return .settled
        case 3, 6:
            let error = try await settle(state: state, auth: auth, api: api)
            return error == nil ? .settled : .pending(error!)
        default:
            return .running
        }
    }

    func close(session: ShowerBleSession, auth: ShowerAuth, api: ShowerService) async throws -> ShowerBleInspection {
        if !session.accountPhone.isEmpty, session.accountPhone != auth.phone {
            throw ShowerServiceError.message("请使用开水时的账户")
        }
        if let error = await connectForControl(sn: session.sn) { return .pending(error) }
        guard let before = await query() else { return .pending("设备未响应，未发送关水指令") }
        if before.state == 0 { return .settled }
        if before.state == 3 || before.state == 6 {
            let error = try await settle(state: before, auth: auth, api: api)
            return error == nil ? .settled : .pending(error!)
        }
        guard await closeValve() else { return .pending("关水未确认，请检查水流并重试") }
        // 原连接上采集可能产生无效账单，断开重连后再结算。
        disconnect()
        var error = await connectForControl(sn: session.sn)
        if error != nil {
            try? await Task.sleep(nanoseconds: 500_000_000)
            error = await connectForControl(sn: session.sn)
        }
        if error != nil { return .pending("水已关闭，但结算未完成；靠近设备后点击重试") }
        guard let after = await query() else { return .pending("水已关闭，但结算状态未确认") }
        if let settleError = try await settle(state: after, auth: auth, api: api) {
            try? await api.bleFail(auth: auth, consumeDate: session.consumeDate)
            return .pending("水已关闭，但结算未完成：\(settleError)")
        }
        return .settled
    }

    /// 采集 → 上传结算 → AES 解密 clData → 0x86 写回。返回 nil 表示成功，否则为错误文案。
    private func settle(state: ShowerDeviceQueryState, auth: ShowerAuth, api: ShowerService) async throws -> String? {
        guard let payload = await collect(), !payload.isEmpty else {
            return "未能读取设备消费数据"
        }
        let upload: ShowerBleUpload
        do {
            upload = try await api.bleUpload(auth: auth, state: state, payload: payload)
        } catch let error as ShowerServiceError where error.isSessionExpired {
            throw error
        } catch {
            return error.localizedDescription.isEmpty ? "结算上传失败" : error.localizedDescription
        }
        guard let plain = ShowerKlcxkjCrypto.decryptByAes(upload.clData),
              let separator = plain.firstIndex(of: "-"),
              let back = ShowerBleFrame.fromHex(String(plain[plain.index(after: separator)...])),
              !back.isEmpty else {
            return "结算已上传，但写回数据无效，请重试"
        }
        return await writeBack(back) ? nil : "结算已上传，但设备写回失败，请重试"
    }
}

// MARK: - CBCentralManagerDelegate

extension ShowerBLEController: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        Task { @MainActor in
            self.bluetoothOn = state == .poweredOn
            switch state {
            case .poweredOn: self.bluetoothStateText = "蓝牙已开启"
            case .poweredOff: self.bluetoothStateText = "请先开启蓝牙，再扫描附近设备"
            case .unauthorized: self.bluetoothStateText = "未允许蓝牙权限，请在系统设置中开启"
            case .unsupported: self.bluetoothStateText = "此设备不支持蓝牙，可扫码或手动绑定"
            case .resetting: self.bluetoothStateText = "蓝牙正在重置"
            default: self.bluetoothStateText = "蓝牙状态未知"
            }
            if state != .poweredOn {
                self.scanning = false
                self.ready = false
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        let serviceUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        let identifier = peripheral.identifier
        let rssi = RSSI.intValue
        Task { @MainActor in
            self.discoveredPeripherals[identifier] = peripheral
            if let waiter = self.scanWaiter, waiter.target == identifier {
                self.scanWaiter = nil
                if self.central?.isScanning == true, !self.scanning { self.central?.stopScan() }
                waiter.continuation.resume(returning: peripheral)
            }
            guard ShowerBLEController.isShowerBroadcast(name: name)
                    || serviceUUIDs.contains(ShowerBLEController.serviceUUID) else { return }
            let displayName = name.isEmpty ? "KLCXKJ-Water" : name
            self.nearby.removeAll { $0.id == identifier }
            self.nearby.append(ShowerNearbyDevice(id: identifier, name: displayName, rssi: rssi))
            self.nearby.sort { $0.rssi > $1.rssi }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            peripheral.discoverServices([ShowerBLEController.serviceUUID])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                                    error: Error?) {
        Task { @MainActor in
            self.ready = false
            self.resumeConnectWaiter(value: false)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                                    error: Error?) {
        Task { @MainActor in
            if self.peripheral?.identifier == peripheral.identifier {
                self.ready = false
                self.connectedName = nil
                self.resumeConnectWaiter(value: false)
            }
        }
    }
}

// MARK: - CBPeripheralDelegate

extension ShowerBLEController: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            guard error == nil,
                  let service = peripheral.services?.first(where: { $0.uuid == ShowerBLEController.serviceUUID }) else {
                // 连上了但没有 FF00 水控服务 → 它根本不是水控表，与普通连接失败区分。
                self.sawNoService = true
                self.resumeConnectWaiter(value: false)
                return
            }
            peripheral.discoverCharacteristics(
                [ShowerBLEController.notifyUUID, ShowerBLEController.writeUUID], for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor in
            let characteristics = service.characteristics ?? []
            guard error == nil,
                  let notify = characteristics.first(where: { $0.uuid == ShowerBLEController.notifyUUID }),
                  let write = characteristics.first(where: { $0.uuid == ShowerBLEController.writeUUID }) else {
                self.sawNoService = true
                self.resumeConnectWaiter(value: false)
                return
            }
            self.writeCharacteristic = write
            peripheral.setNotifyValue(true, for: notify)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            let ok = error == nil && characteristic.isNotifying
            self.ready = ok
            self.resumeConnectWaiter(value: ok)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            guard let waiter = self.writeWaiter else { return }
            self.writeWaiter = nil
            waiter.continuation.resume(returning: error == nil)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let value = characteristic.value else { return }
        Task { @MainActor in
            self.appendAndDispatch(value)
        }
    }
}

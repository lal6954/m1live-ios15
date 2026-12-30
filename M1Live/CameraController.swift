import Foundation
import CoreBluetooth
import Network
import NetworkExtension
import UIKit

/// YI M1 遥控核心：BLE 配对/解锁 -> 开相机 WiFi -> 加入 WiFi -> HTTP 命令 + UDP 取景。
/// 协议来源见仓库 README 引用的开源协议文档（bullbin / m1-revive）。
final class CameraController: NSObject, ObservableObject {

    // MARK: - 对外状态（界面绑定）

    @Published var statusText: String = "打开相机电源，点「连接相机」开始"
    @Published var isBusy: Bool = false
    @Published var isLive: Bool = false
    @Published var frameImage: UIImage?
    @Published var batteryLevel: Int?
    @Published var surplusPhotos: Int?
    @Published var hasSavedPairing: Bool = UserDefaults.standard.string(forKey: Keys.token) != nil
    @Published var isExternalDisplayConnected: Bool = false

    var batteryText: String {
        if let level = batteryLevel { return "电量 \(level)%" }
        return "电量 --"
    }

    var surplusText: String {
        if let count = surplusPhotos { return "剩余 \(count) 张" }
        return "剩余 -- 张"
    }

    // MARK: - 常量

    private enum Keys {
        static let pairingKey = "m1.pairingKey"
        static let token = "m1.token"
    }

    private static let serviceUUID = CBUUID(string: "41106DD9-25AD-477B-A884-5038B6DE4649")
    private static let cameraHost = "192.168.0.10"
    private static let liveViewPort: UInt16 = 54321

    // MARK: - BLE 状态

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var characteristics: [String: CBCharacteristic] = [:] // key 为 UUID 前 8 位小写，如 "41106da0"
    private var protocolVersion: String?
    private var pendingKey: Int?
    private var awaitingPairNotify = false
    private var triedSavedSession = false
    private var userInitiatedDisconnect = false
    private var scanTimeout: DispatchWorkItem?

    // MARK: - WiFi / HTTP / UDP 状态

    private var cameraSSID: String?
    private var cameraPassword: String?
    private var commandInFlight = false
    private var udpListener: NWListener?
    private var udpConnections: [NWConnection] = []
    private let udpQueue = DispatchQueue(label: "local.m1film.live.udp")

    private struct FrameBuffer {
        var packetCount: Int
        var packets: [Int: Data] = [:]
    }
    private var frameBuffers: [UInt32: FrameBuffer] = [:] // 仅在 udpQueue 上访问
    private var lastFramePublish = Date.distantPast

    // MARK: - AirPlay / 外接屏状态

    private var externalWindow: UIWindow?
    private var externalImageView: UIImageView?

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(screenDidConnect(_:)),
            name: UIScreen.didConnectNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(screenDidDisconnect(_:)),
            name: UIScreen.didDisconnectNotification, object: nil)
        // App 启动时若已在镜像，立即接管外接屏
        if let screen = Self.externalScreen() {
            attachExternalDisplay(screen)
        }
    }

    private static func externalScreen() -> UIScreen? {
        return UIScreen.screens.first { $0 != UIScreen.main }
    }

    @objc private func screenDidConnect(_ notification: Notification) {
        guard let screen = notification.object as? UIScreen else { return }
        attachExternalDisplay(screen)
    }

    @objc private func screenDidDisconnect(_ notification: Notification) {
        externalWindow?.isHidden = true
        externalWindow = nil
        externalImageView = nil
        isExternalDisplayConnected = false
    }

    /// 外接屏（AirPlay 镜像 / 有线投屏）全屏显示取景画面，手机端保留控制界面。
    private func attachExternalDisplay(_ screen: UIScreen) {
        let window = UIWindow(frame: screen.bounds)
        window.screen = screen
        let viewController = UIViewController()
        viewController.view.backgroundColor = .black
        let imageView = UIImageView(frame: screen.bounds)
        imageView.contentMode = .scaleAspectFit
        imageView.backgroundColor = .black
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageView.image = frameImage
        viewController.view.addSubview(imageView)
        window.rootViewController = viewController
        window.isHidden = false
        externalWindow = window
        externalImageView = imageView
        isExternalDisplayConnected = true
    }

    // MARK: - 公开操作

    func startConnect() {
        guard !isBusy, !isLive else { return }
        userInitiatedDisconnect = false
        triedSavedSession = false
        isBusy = true
        statusText = "正在启动蓝牙…"
        if central == nil {
            central = CBCentralManager(delegate: self, queue: nil)
        } else {
            beginScanIfReady()
        }
    }

    func disconnect() {
        userInitiatedDisconnect = true
        scanTimeout?.cancel()
        if isLive {
            sendCommand("RCStopRemoteCtl", params: [:]) { _ in }
        }
        stopUDP()
        if let ssid = cameraSSID {
            NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
        }
        if let peripheral = peripheral {
            central?.cancelPeripheralConnection(peripheral)
        }
        cleanupConnectionState()
        statusText = "已断开"
    }

    func forgetPairing() {
        UserDefaults.standard.removeObject(forKey: Keys.pairingKey)
        UserDefaults.standard.removeObject(forKey: Keys.token)
        hasSavedPairing = false
        statusText = "已清除配对，下次连接需在相机上重新确认"
    }

    func shoot() {
        guard isLive, !commandInFlight else { return }
        statusText = "拍摄中…"
        sendCommand("RCDoShooting", params: [:]) { [weak self] success in
            self?.statusText = success ? "已拍摄" : "拍摄命令失败，请重试"
        }
    }

    func focus() {
        guard isLive, !commandInFlight else { return }
        statusText = "对焦中…"
        sendCommand("RCDoFocus", params: ["Mode": "Auto"]) { [weak self] success in
            self?.statusText = success ? "对焦完成" : "对焦失败（手动对焦模式下相机会拒绝）"
        }
    }

    // MARK: - BLE 流程

    private func beginScanIfReady() {
        guard let central = central else { return }
        switch central.state {
        case .poweredOn:
            statusText = "正在搜索相机…"
            central.scanForPeripherals(withServices: [Self.serviceUUID], options: nil)
            let timeout = DispatchWorkItem { [weak self] in
                guard let self = self, self.isBusy, self.peripheral == nil else { return }
                self.central?.stopScan()
                self.fail("没找到相机：确认相机已开机、蓝牙开启，且没被其他 App 占用")
            }
            scanTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)
        case .unauthorized:
            fail("蓝牙权限被拒绝，请到系统设置里允许 M1Live 使用蓝牙")
        case .poweredOff:
            fail("蓝牙未开启，请先打开蓝牙")
        default:
            statusText = "等待蓝牙就绪…"
        }
    }

    private func characteristic(_ prefix: String) -> CBCharacteristic? {
        return characteristics[prefix]
    }

    private func writeBLE(_ prefix: String, _ string: String) {
        guard let peripheral = peripheral, let ch = characteristic(prefix) else {
            fail("相机蓝牙特征 \(prefix) 不存在，协议可能不匹配")
            return
        }
        peripheral.writeValue(Data(string.utf8), for: ch, type: .withResponse)
    }

    private func readBLE(_ prefix: String) {
        guard let peripheral = peripheral, let ch = characteristic(prefix) else {
            fail("相机蓝牙特征 \(prefix) 不存在，协议可能不匹配")
            return
        }
        peripheral.readValue(for: ch)
    }

    /// 读到固件信息后：有保存的 key/token 先试 session，否则走配对。
    private func afterFirmwareInfo() {
        let defaults = UserDefaults.standard
        if let token = defaults.string(forKey: Keys.token),
           defaults.object(forKey: Keys.pairingKey) != nil {
            triedSavedSession = true
            startSession(key: defaults.integer(forKey: Keys.pairingKey), token: token)
        } else {
            startPairing()
        }
    }

    private func startPairing() {
        guard let protocolVersion = protocolVersion else { return }
        let key = Int.random(in: 0...99998)
        pendingKey = key
        statusText = "请在相机屏幕上点 Accept 确认配对…"
        // 先订阅 a7 的通知，订阅成功后再写 a0 发起配对
        if let peripheral = peripheral, let ch = characteristic("41106da7") {
            awaitingPairNotify = true
            peripheral.setNotifyValue(true, for: ch)
        } else {
            writeBLE("41106da0", "\(protocolVersion),\(key),android")
        }
    }

    private func startSession(key: Int, token: String) {
        guard let protocolVersion = protocolVersion else { return }
        statusText = "正在解锁相机 WiFi…"
        let crc = CRC32.checksum("1\(key)\(token)")
        writeBLE("41106da4", "\(protocolVersion),\(key),\(crc)")
    }

    /// session 写成功后：订阅事件、进遥控模式、同步时钟、读 WiFi 凭据。
    private func afterSessionStarted() {
        if let peripheral = peripheral {
            if let af = characteristic("41106daf") { peripheral.setNotifyValue(true, for: af) }
            if let ae = characteristic("41106dae") { peripheral.setNotifyValue(true, for: ae) }
        }
        if characteristic("41106dad") != nil {
            writeBLE("41106dad", "3")
        }
        if characteristic("41106dac") != nil {
            let localSeconds = Int(Date().timeIntervalSince1970) + TimeZone.current.secondsFromGMT()
            writeBLE("41106dac", "\(localSeconds)")
        }
        readBLE("41106da6")
    }

    // MARK: - WiFi 加入与遥控启动

    private func joinCameraWiFi() {
        guard let ssid = cameraSSID, let password = cameraPassword else {
            fail("没拿到相机 WiFi 名称/密码")
            return
        }
        statusText = "正在加入相机 WiFi「\(ssid)」…"
        let config = NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
        config.joinOnce = false
        NEHotspotConfigurationManager.shared.apply(config) { [weak self] error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let error = error as NSError?,
                   !(error.domain == NEHotspotConfigurationErrorDomain
                     && error.code == NEHotspotConfigurationError.alreadyAssociated.rawValue) {
                    self.fail("加入相机 WiFi 失败：\(error.localizedDescription)。可手动到系统设置连接「\(ssid)」，再点连接重试")
                    return
                }
                self.waitForCameraHTTP(attemptsLeft: 15)
            }
        }
    }

    private func waitForCameraHTTP(attemptsLeft: Int) {
        statusText = "等待相机网络就绪…"
        sendCommand("GetCameraStatus", params: [:]) { [weak self] success in
            guard let self = self else { return }
            if success {
                self.startRemoteControl()
            } else if attemptsLeft > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    self.waitForCameraHTTP(attemptsLeft: attemptsLeft - 1)
                }
            } else {
                self.fail("连不上相机（192.168.0.10）。确认手机已连上相机 WiFi，且没有其他设备先连了相机")
            }
        }
    }

    private func startRemoteControl() {
        statusText = "正在启动实时取景…"
        startUDP()
        sendCommand("RCStartRemoteCtl", params: [:]) { [weak self] success in
            guard let self = self else { return }
            if success {
                self.isBusy = false
                self.isLive = true
                self.statusText = "已连接"
            } else {
                self.stopUDP()
                self.fail("启动遥控失败，请断开后重试")
            }
        }
    }

    // MARK: - HTTP 命令

    /// GET http://192.168.0.10/?data=<json>，回复 JSON 里 code==200 为成功。
    private func sendCommand(_ cmd: String, params: [String: String], completion: @escaping (Bool) -> Void) {
        var json = "{\"cmd\":\"\(cmd)\""
        for (key, value) in params {
            json += ",\"\(key)\":\"\(value)\""
        }
        json += "}"
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~:,")
        guard let encoded = json.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: "http://\(Self.cameraHost)/?data=\(encoded)") else {
            DispatchQueue.main.async { completion(false) }
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        commandInFlight = true
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        session.dataTask(with: request) { [weak self] data, _, error in
            session.finishTasksAndInvalidate()
            var success = false
            var battery: Int?
            var surplus: Int?
            if error == nil, let data = data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                success = (obj["code"] as? Int) == 200
                battery = Self.intValue(obj["batteryLevel"])
                surplus = Self.intValue(obj["SurplusPhotoCnts"])
            }
            DispatchQueue.main.async {
                self?.commandInFlight = false
                if let battery = battery { self?.batteryLevel = battery }
                if let surplus = surplus { self?.surplusPhotos = surplus }
                completion(success)
            }
        }.resume()
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let int = value as? Int { return int }
        if let string = value as? String { return Int(string) }
        if let double = value as? Double { return Int(double) }
        return nil
    }

    // MARK: - UDP 实时取景

    private func startUDP() {
        stopUDP()
        do {
            let listener = try NWListener(using: .udp, on: NWEndpoint.Port(rawValue: Self.liveViewPort)!)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self = self else { return }
                self.udpConnections.append(connection)
                connection.start(queue: self.udpQueue)
                self.receiveLoop(on: connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                if case .failed(let error) = state {
                    DispatchQueue.main.async {
                        self?.statusText = "取景端口监听失败：\(error.localizedDescription)"
                    }
                }
            }
            listener.start(queue: udpQueue)
            udpListener = listener
        } catch {
            statusText = "取景端口监听失败：\(error.localizedDescription)"
        }
    }

    private func stopUDP() {
        udpListener?.cancel()
        udpListener = nil
        for connection in udpConnections { connection.cancel() }
        udpConnections.removeAll()
        udpQueue.async { [weak self] in self?.frameBuffers.removeAll() }
    }

    private func receiveLoop(on connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                self.handleDatagram(data)
            }
            if error == nil {
                self.receiveLoop(on: connection)
            }
        }
    }

    /// 每包 12 字节大端头：frame id / packet count / packet index，其后为帧数据分片。
    private func handleDatagram(_ data: Data) {
        guard data.count > 12 else { return }
        let header = [UInt8](data.prefix(12))
        func be32(_ offset: Int) -> UInt32 {
            return (UInt32(header[offset]) << 24) | (UInt32(header[offset + 1]) << 16)
                | (UInt32(header[offset + 2]) << 8) | UInt32(header[offset + 3])
        }
        let frameID = be32(0)
        let packetCount = Int(be32(4))
        let packetIndex = Int(be32(8))
        guard packetCount > 0, packetCount < 512 else { return }

        var buffer = frameBuffers[frameID] ?? FrameBuffer(packetCount: packetCount)
        buffer.packetCount = packetCount
        buffer.packets[packetIndex] = data.subdata(in: 12..<data.count)
        frameBuffers[frameID] = buffer

        // 只保留最近两帧，丢弃残帧
        if frameBuffers.count > 2 {
            let sortedIDs = frameBuffers.keys.sorted()
            for id in sortedIDs.dropLast(2) { frameBuffers.removeValue(forKey: id) }
        }

        if buffer.packets.count >= packetCount {
            frameBuffers.removeValue(forKey: frameID)
            var frame = Data()
            for index in buffer.packets.keys.sorted() {
                if let packet = buffer.packets[index] { frame.append(packet) }
            }
            handleFrame(frame)
        }
    }

    /// 完整帧 = 2048 字节 NUL 填充 JSON 状态块 + JPEG。
    private func handleFrame(_ frame: Data) {
        guard frame.count > 2048 else { return }
        let statusData = frame.subdata(in: 0..<2048).prefix { $0 != 0 }
        var battery: Int?
        var surplus: Int?
        if let obj = try? JSONSerialization.jsonObject(with: Data(statusData)) as? [String: Any] {
            battery = Self.intValue(obj["BatteryLevel"])
            surplus = Self.intValue(obj["SurplusPhotoCnts"])
        }
        let jpeg = frame.subdata(in: 2048..<frame.count)
        guard let image = UIImage(data: jpeg) else { return }

        let now = Date()
        guard now.timeIntervalSince(lastFramePublish) > 0.05 else { return }
        lastFramePublish = now
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isLive else { return }
            self.frameImage = image
            self.externalImageView?.image = image
            if let battery = battery { self.batteryLevel = battery }
            if let surplus = surplus { self.surplusPhotos = surplus }
        }
    }

    // MARK: - 清理与失败

    private func cleanupConnectionState() {
        scanTimeout?.cancel()
        peripheral = nil
        characteristics.removeAll()
        protocolVersion = nil
        pendingKey = nil
        awaitingPairNotify = false
        isBusy = false
        isLive = false
        frameImage = nil
        externalImageView?.image = nil
    }

    private func fail(_ message: String) {
        stopUDP()
        if let peripheral = peripheral {
            central?.cancelPeripheralConnection(peripheral)
        }
        cleanupConnectionState()
        statusText = message
    }
}

// MARK: - CBCentralManagerDelegate

extension CameraController: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if isBusy && peripheral == nil {
            beginScanIfReady()
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        scanTimeout?.cancel()
        central.stopScan()
        self.peripheral = peripheral
        peripheral.delegate = self
        statusText = "找到相机，正在连接…"
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        statusText = "已连接蓝牙，正在读取相机信息…"
        peripheral.discoverServices([Self.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        fail("蓝牙连接失败：\(error?.localizedDescription ?? "未知错误")")
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        if userInitiatedDisconnect { return }
        if isBusy || isLive {
            stopUDP()
            cleanupConnectionState()
            statusText = "相机蓝牙已断开"
        }
    }
}

// MARK: - CBPeripheralDelegate

extension CameraController: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error {
            fail("读取相机服务失败：\(error.localizedDescription)")
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            fail("这台设备不是 YI M1（没有相机蓝牙服务）")
            return
        }
        peripheral.discoverCharacteristics(nil, for: service)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        if let error = error {
            fail("读取相机特征失败：\(error.localizedDescription)")
            return
        }
        for ch in service.characteristics ?? [] {
            let prefix = String(ch.uuid.uuidString.lowercased().prefix(8))
            characteristics[prefix] = ch
        }
        readBLE("41106da2") // 固件信息，首字段为协议版本
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        let prefix = String(characteristic.uuid.uuidString.lowercased().prefix(8))
        if prefix == "41106da7", awaitingPairNotify {
            awaitingPairNotify = false
            guard let protocolVersion = protocolVersion, let key = pendingKey else { return }
            writeBLE("41106da0", "\(protocolVersion),\(key),android")
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        let prefix = String(characteristic.uuid.uuidString.lowercased().prefix(8))
        if let error = error {
            fail("读取相机数据失败：\(error.localizedDescription)")
            return
        }
        let value = characteristic.value.flatMap { String(data: $0, encoding: .utf8) } ?? ""

        switch prefix {
        case "41106da2":
            // "<protocol>,<body fw>,<variant>[,<lens fw>]"
            protocolVersion = value.split(separator: ",").first.map(String.init)
            guard protocolVersion != nil else {
                fail("相机固件信息无法解析：\(value)")
                return
            }
            afterFirmwareInfo()

        case "41106da7":
            // 配对结果：token，或空（相机上点了 Decline）
            let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if token.isEmpty {
                fail("配对被相机拒绝，请重新连接并在相机上点 Accept")
                return
            }
            guard let key = pendingKey else { return }
            UserDefaults.standard.set(key, forKey: Keys.pairingKey)
            UserDefaults.standard.set(token, forKey: Keys.token)
            hasSavedPairing = true
            statusText = "配对成功"
            startSession(key: key, token: token)

        case "41106da6":
            // "<SSID>,<8位密码>"
            let parts = value.split(separator: ",", maxSplits: 1).map(String.init)
            guard parts.count == 2 else {
                fail("相机 WiFi 信息无法解析：\(value)")
                return
            }
            cameraSSID = parts[0].trimmingCharacters(in: .whitespaces)
            cameraPassword = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            writeBLE("41106da5", "ON") // 打开相机 WiFi

        case "41106daf":
            // 相机事件 "ac,<n>"，3/7/8/9 表示遥控会话结束
            if value.hasPrefix("ac,") {
                let code = value.dropFirst(3).trimmingCharacters(in: .whitespacesAndNewlines)
                if ["3", "7", "8", "9"].contains(code), isLive {
                    disconnect()
                    statusText = "相机结束了遥控会话"
                }
            }

        default:
            break
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        let prefix = String(characteristic.uuid.uuidString.lowercased().prefix(8))
        switch prefix {
        case "41106da4":
            // session 结果
            if error != nil {
                if triedSavedSession {
                    // 保存的配对失效（相机只存一个配对），清掉重新配对
                    triedSavedSession = false
                    forgetPairing()
                    statusText = "旧配对失效，重新配对中…"
                    startPairing()
                } else {
                    fail("解锁相机失败，请重试")
                }
                return
            }
            afterSessionStarted()

        case "41106da5":
            // WiFi 已打开，等相机 AP 起来再加入
            if let error = error {
                fail("打开相机 WiFi 失败：\(error.localizedDescription)")
                return
            }
            statusText = "相机 WiFi 已打开，准备加入…"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.joinCameraWiFi()
            }

        default:
            if let error = error, prefix == "41106da0" {
                fail("发起配对失败：\(error.localizedDescription)")
            }
        }
    }
}

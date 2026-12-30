import Foundation
import CoreBluetooth
import Network
import NetworkExtension
import Photos
import UIKit

/// 相机上的一张照片（GetFileList 的一条）。
struct CameraPhoto: Identifiable {
    let path: String
    let date: String
    let filetype: String
    let protectStatus: String
    var id: String { path + "|" + date }
    var fileName: String { (path as NSString).lastPathComponent }
    var isVideo: Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "avi"].contains(ext) || filetype.lowercased().contains("video")
    }
}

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

    // 照片列表 / 传图片
    @Published var photos: [CameraPhoto] = []
    @Published var thumbnails: [String: UIImage] = [:] // key 为 CameraPhoto.id
    @Published var isLoadingPhotos: Bool = false
    @Published var canLoadMorePhotos: Bool = false
    @Published var photoStatusText: String = ""
    @Published var downloadingPhotoID: String?
    @Published var downloadProgress: Double = 0 // 0...1，相机不给总大小时为 0

    // 接收模式：轮询新照片并自动下载到相册
    @Published var receiveModeOn: Bool = false
    @Published var receivedCount: Int = 0
    @Published var receiveStatusText: String = ""
    /// 取景已暂停（看照片或接收模式时），界面据此提示。
    @Published var isRemotePaused: Bool = false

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
    /// 相机 HTTP 一次只能处理一个请求，所有请求都走这条串行队列。
    private let httpQueue = DispatchQueue(label: "local.m1film.live.http")
    private var photosOpen = false
    private var photoPageLoaded = 0 // 已加载到的 range_end
    private var thumbnailGeneration = 0 // 关闭照片页时递增，作废排队中的缩略图
    private var receiveTimer: Timer?
    private var receiveBaselineDone = false
    private var seenPhotoKeys: Set<String> = []
    private var receiveRetryCounts: [String: Int] = [:]
    private var pollInFlight = false
    private var udpListener: NWListener?
    private var udpConnections: [NWConnection] = []
    private let udpQueue = DispatchQueue(label: "local.m1film.live.udp")

    private struct FrameBuffer {
        var packetCount: Int
        var packets: [Int: Data] = [:]
    }
    private var frameBuffers: [UInt32: FrameBuffer] = [:] // 仅在 udpQueue 上访问
    private var lastFramePublish = Date.distantPast
    private var udpPacketCount = 0 // 仅在 udpQueue 上访问
    private var lastPacketStatusUpdate = Date.distantPast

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
        receiveTimer?.invalidate()
        receiveTimer = nil
        receiveModeOn = false
        thumbnailGeneration += 1
        if isLive, !isRemotePaused {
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
        guard isLive, !isRemotePaused, !commandInFlight else { return }
        statusText = "拍摄中…"
        sendCommand("RCDoShooting", params: [:]) { [weak self] success in
            self?.statusText = success ? "已拍摄" : "拍摄命令失败，请重试"
        }
    }

    func focus() {
        guard isLive, !isRemotePaused, !commandInFlight else { return }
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
                self.statusText = "已连接，等待取景画面…"
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                    guard let self = self, self.isLive, self.frameImage == nil else { return }
                    self.udpQueue.async {
                        let count = self.udpPacketCount
                        DispatchQueue.main.async {
                            guard self.isLive, self.frameImage == nil else { return }
                            self.statusText = count == 0
                                ? "已连接，但没收到取景数据。确认手机连的是相机 WiFi，关掉 VPN/代理后断开重连"
                                : "已连接，收到 \(count) 个取景包但组帧失败，断开重连试试"
                        }
                    }
                }
            } else {
                self.stopUDP()
                self.fail("启动遥控失败，请断开后重试")
            }
        }
    }

    // MARK: - HTTP 命令

    /// 原厂 URL 编码：只编码 % 空格 " ' < > # +，其余字符原样保留。
    private static func encodeCommandJSON(_ json: String) -> String {
        var result = ""
        for ch in json {
            switch ch {
            case "%": result += "%25"
            case " ": result += "%20"
            case "\"": result += "%22"
            case "'": result += "%27"
            case "<": result += "%3C"
            case ">": result += "%3E"
            case "#": result += "%23"
            case "+": result += "%2B"
            case "{": result += "%7B"
            case "}": result += "%7D"
            default: result.append(ch)
            }
        }
        return result
    }

    private static func jsonEscaped(_ value: String) -> String {
        return value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// 所有相机 HTTP 请求的唯一入口：串行队列逐个发，completion 在主线程回调。
    /// GET http://192.168.0.10/?data=<json>，json 形如 {"command":"...","参数":"值"}。
    private func performHTTP(_ cmd: String, params: [String: String], timeout: TimeInterval = 10,
                             progress: ((Double) -> Void)? = nil,
                             completion: @escaping (Data?) -> Void) {
        var json = "{\"command\":\"\(Self.jsonEscaped(cmd))\""
        for key in params.keys.sorted() {
            json += ",\"\(Self.jsonEscaped(key))\":\"\(Self.jsonEscaped(params[key] ?? ""))\""
        }
        json += "}"
        guard let url = URL(string: "http://\(Self.cameraHost)/?data=\(Self.encodeCommandJSON(json))") else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        commandInFlight = true
        httpQueue.async { [weak self] in
            var request = URLRequest(url: url)
            request.timeoutInterval = timeout
            let config = URLSessionConfiguration.ephemeral
            config.waitsForConnectivity = false
            config.allowsCellularAccess = false
            config.timeoutIntervalForRequest = timeout
            config.timeoutIntervalForResource = timeout
            let semaphore = DispatchSemaphore(value: 0)
            let delegate = HTTPDataDelegate(progress: progress) { semaphore.signal() }
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            session.dataTask(with: request).resume()
            _ = semaphore.wait(timeout: .now() + timeout + 5)
            session.finishTasksAndInvalidate()
            let resultData = delegate.resultData
            DispatchQueue.main.async {
                self?.commandInFlight = false
                completion(resultData)
            }
        }
    }

    /// 发命令并按回复 JSON 的 code==200 判断成功（主线程回调）。
    private func sendCommand(_ cmd: String, params: [String: String], completion: @escaping (Bool) -> Void) {
        performHTTP(cmd, params: params, timeout: 5) { [weak self] data in
            var success = false
            if let data = data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                success = Self.intValue(obj["code"]) == 200
                if let battery = Self.intValue(obj["batteryLevel"]) { self?.batteryLevel = battery }
                if let surplus = Self.intValue(obj["SurplusPhotoCnts"]) { self?.surplusPhotos = surplus }
            }
            completion(success)
        }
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
            let params = NWParameters.udp
            params.requiredInterfaceType = .wifi
            params.allowLocalEndpointReuse = true
            params.includePeerToPeer = true
            let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: Self.liveViewPort)!)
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
        guard packetCount > 0, packetCount < 512, packetIndex >= 0, packetIndex < packetCount else { return }

        udpPacketCount += 1
        if frameImage == nil, Date().timeIntervalSince(lastPacketStatusUpdate) > 1 {
            lastPacketStatusUpdate = Date()
            let count = udpPacketCount
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.isLive, self.frameImage == nil else { return }
                self.statusText = "已连接，收到取景数据包 \(count) 个，组帧中…"
            }
        }

        // 新帧开始时，旧帧若丢包无法补齐，把已收到的连续部分拼成残帧显示（补 JPEG 结束标记）
        if frameBuffers[frameID] == nil {
            for oldID in frameBuffers.keys.sorted() where oldID < frameID {
                if let old = frameBuffers.removeValue(forKey: oldID) {
                    var partial = Data()
                    var index = 0
                    while let packet = old.packets[index] {
                        partial.append(packet)
                        index += 1
                    }
                    if partial.count > 2048 + 4096 {
                        partial.append(contentsOf: [0xFF, 0xD9])
                        handleFrame(partial)
                    }
                }
            }
        }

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

    // MARK: - 照片列表 / 传图片 / 接收模式
    //
    // 相机 HTTP 单请求串行，且遥控取景时传图不可靠：打开照片页或开启接收模式时
    // 先 RCStopRemoteCtl 暂停取景，关闭后自动 RCStartRemoteCtl 恢复。

    private static let photoPageSize = 60
    private static let receiveScanLimit = 500

    private func pauseRemote(completion: @escaping () -> Void) {
        guard isLive, !isRemotePaused else { completion(); return }
        isRemotePaused = true
        stopUDP()
        frameImage = nil
        externalImageView?.image = nil
        sendCommand("RCStopRemoteCtl", params: [:]) { _ in completion() }
    }

    private func resumeRemoteIfNeeded() {
        guard isLive, isRemotePaused, !photosOpen, !receiveModeOn else { return }
        isRemotePaused = false
        statusText = "正在恢复实时取景…"
        startUDP()
        sendCommand("RCStartRemoteCtl", params: [:]) { [weak self] success in
            self?.statusText = success ? "已连接" : "恢复取景失败，断开重连试试"
        }
    }

    /// 打开照片页：暂停取景后加载第一页。
    func openPhotos() {
        guard isLive else { return }
        photosOpen = true
        thumbnailGeneration += 1
        pauseRemote { [weak self] in self?.loadPhotoPage(reset: true) }
    }

    /// 关闭照片页：作废排队中的缩略图，恢复取景（接收模式开着则不恢复）。
    func closePhotos() {
        photosOpen = false
        thumbnailGeneration += 1
        resumeRemoteIfNeeded()
    }

    func loadMorePhotos() {
        guard isLive, !isLoadingPhotos, canLoadMorePhotos else { return }
        loadPhotoPage(reset: false)
    }

    private func loadPhotoPage(reset: Bool) {
        let start = reset ? 1 : photoPageLoaded + 1
        let end = start + Self.photoPageSize - 1
        isLoadingPhotos = true
        photoStatusText = reset ? "正在读取相机照片…" : "正在加载更多…"
        fetchFileList(start: start, end: end) { [weak self] list in
            guard let self = self else { return }
            self.isLoadingPhotos = false
            guard let list = list else {
                self.photoStatusText = "读取照片列表失败，确认手机连的是相机 WiFi 后重试"
                return
            }
            if reset {
                self.photos = list
                self.thumbnails.removeAll()
            } else {
                let known = Set(self.photos.map { $0.id })
                self.photos += list.filter { !known.contains($0.id) }
            }
            self.photoPageLoaded = end
            self.canLoadMorePhotos = list.count >= Self.photoPageSize
            self.photoStatusText = self.photos.isEmpty
                ? "相机里没有照片"
                : "共 \(self.photos.count) 张，点一张下载原图到相册（下载时取景暂停）"
            self.loadThumbnails(for: list, generation: self.thumbnailGeneration)
        }
    }

    /// GetFileList，range 为 1-based inclusive。失败回调 nil。
    private func fetchFileList(start: Int, end: Int, completion: @escaping ([CameraPhoto]?) -> Void) {
        performHTTP("GetFileList",
                    params: ["range_start": "\(start)", "range_end": "\(end)", "filetype": "all"],
                    timeout: 15) { data in
            guard let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Self.intValue(obj["code"]) == 200 else {
                completion(nil)
                return
            }
            let items = obj["data"] as? [[String: Any]] ?? []
            let list = items.compactMap { item -> CameraPhoto? in
                guard let path = Self.stringValue(item["path"]), !path.isEmpty else { return nil }
                return CameraPhoto(path: path,
                                   date: Self.stringValue(item["date"]) ?? "",
                                   filetype: Self.stringValue(item["filetype"]) ?? "",
                                   protectStatus: Self.stringValue(item["protectStatus"]) ?? "")
            }
            completion(list)
        }
    }

    /// 缩略图逐个串行加载（相机单请求），generation 变了就停。
    private func loadThumbnails(for list: [CameraPhoto], generation: Int) {
        var queue = list.filter { thumbnails[$0.id] == nil }
        func next() {
            guard generation == self.thumbnailGeneration, self.photosOpen, !queue.isEmpty else { return }
            let photo = queue.removeFirst()
            self.performHTTP("GetFile",
                             params: ["path": photo.path, "date": photo.date, "resulotion": "Thumbnail"],
                             timeout: 10) { [weak self] data in
                guard let self = self else { return }
                if let data = data, let image = UIImage(data: data) {
                    self.thumbnails[photo.id] = image
                }
                next()
            }
        }
        next()
    }

    /// 手动下载一张原图并保存到相册。
    func downloadPhoto(_ photo: CameraPhoto) {
        guard isLive, downloadingPhotoID == nil else { return }
        downloadingPhotoID = photo.id
        downloadProgress = 0
        photoStatusText = "正在下载 \(photo.fileName)…"
        downloadOriginal(photo) { [weak self] ok, message in
            guard let self = self else { return }
            self.downloadingPhotoID = nil
            self.downloadProgress = 0
            self.photoStatusText = ok ? "已保存到相册：\(photo.fileName)" : message
        }
    }

    /// 下载 Original 并存入相册。completion(ok, 失败原因)。
    private func downloadOriginal(_ photo: CameraPhoto, completion: @escaping (Bool, String) -> Void) {
        performHTTP("GetFile",
                    params: ["path": photo.path, "date": photo.date, "resulotion": "Original"],
                    timeout: 180,
                    progress: { [weak self] fraction in
                        DispatchQueue.main.async { self?.downloadProgress = fraction }
                    }) { [weak self] data in
            guard let self = self else { return }
            guard let data = data, !data.isEmpty,
                  photo.isVideo || UIImage(data: data) != nil else {
                completion(false, "下载失败：相机没返回图片数据")
                return
            }
            self.saveToPhotoLibrary(data: data, isVideo: photo.isVideo) { ok, message in
                completion(ok, message)
            }
        }
    }

    private func saveToPhotoLibrary(data: Data, isVideo: Bool, completion: @escaping (Bool, String) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { completion(false, "相册权限被拒绝，请到系统设置里允许 M1Live 添加照片") }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: isVideo ? .video : .photo, data: data, options: nil)
            }) { success, error in
                DispatchQueue.main.async {
                    completion(success, success ? "" : "保存到相册失败：\(error?.localizedDescription ?? "未知错误")")
                }
            }
        }
    }

    // MARK: 接收模式

    /// 开关接收模式：开启后暂停取景、定时轮询，相机新拍的照片自动进相册。
    func setReceiveMode(_ on: Bool) {
        guard on != receiveModeOn else { return }
        if on {
            guard isLive else { return }
            receiveModeOn = true
            receiveBaselineDone = false
            seenPhotoKeys.removeAll()
            receiveRetryCounts.removeAll()
            receiveStatusText = "接收模式开启中，正在登记相机现有照片…"
            pauseRemote { [weak self] in
                guard let self = self, self.receiveModeOn else { return }
                self.pollForNewPhotos()
                self.receiveTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
                    self?.pollForNewPhotos()
                }
            }
        } else {
            receiveModeOn = false
            receiveTimer?.invalidate()
            receiveTimer = nil
            receiveStatusText = receivedCount > 0 ? "接收已关闭，本次共收到 \(receivedCount) 张" : "接收已关闭"
            resumeRemoteIfNeeded()
        }
    }

    private func pollForNewPhotos() {
        guard receiveModeOn, isLive, !pollInFlight, downloadingPhotoID == nil else { return }
        pollInFlight = true
        fetchFileList(start: 1, end: Self.receiveScanLimit) { [weak self] list in
            guard let self = self else { return }
            self.pollInFlight = false
            guard self.receiveModeOn else { return }
            guard let list = list else {
                self.receiveStatusText = "接收中：读取相机照片失败，稍后自动重试（已收到 \(self.receivedCount) 张）"
                return
            }
            if !self.receiveBaselineDone {
                // 首次开启只登记现有照片，不下载，避免把整卡全下下来
                self.seenPhotoKeys = Set(list.map { $0.id })
                self.receiveBaselineDone = true
                self.receiveStatusText = "接收中：在相机上拍照/点发送，新照片会自动进相册（已收到 \(self.receivedCount) 张）"
                return
            }
            let fresh = list.filter {
                !self.seenPhotoKeys.contains($0.id) && (self.receiveRetryCounts[$0.id] ?? 0) < 3
            }
            if fresh.isEmpty {
                self.receiveStatusText = "接收中：在相机上拍照/点发送，新照片会自动进相册（已收到 \(self.receivedCount) 张）"
                return
            }
            self.receiveNewPhotos(fresh)
        }
    }

    /// 逐张串行下载新照片到相册。
    private func receiveNewPhotos(_ queue: [CameraPhoto]) {
        guard receiveModeOn, let photo = queue.first else { return }
        downloadingPhotoID = photo.id
        downloadProgress = 0
        receiveStatusText = "正在接收 \(photo.fileName)…（已收到 \(receivedCount) 张）"
        downloadOriginal(photo) { [weak self] ok, message in
            guard let self = self else { return }
            self.downloadingPhotoID = nil
            self.downloadProgress = 0
            if ok {
                self.seenPhotoKeys.insert(photo.id)
                self.receivedCount += 1
                self.receiveStatusText = "已收到 \(photo.fileName)，共 \(self.receivedCount) 张，继续接收中…"
            } else {
                self.receiveRetryCounts[photo.id, default: 0] += 1
                self.receiveStatusText = "接收 \(photo.fileName) 失败：\(message)（已收到 \(self.receivedCount) 张）"
            }
            self.receiveNewPhotos(Array(queue.dropFirst()))
        }
    }

    private static func stringValue(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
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
        receiveTimer?.invalidate()
        receiveTimer = nil
        receiveModeOn = false
        receiveBaselineDone = false
        pollInFlight = false
        photosOpen = false
        isRemotePaused = false
        downloadingPhotoID = nil
        downloadProgress = 0
        isLoadingPhotos = false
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

/// 累积响应数据并回调下载进度（相机给了 Content-Length 时才有比例）。
private final class HTTPDataDelegate: NSObject, URLSessionDataDelegate {
    private let progress: ((Double) -> Void)?
    private let finished: () -> Void
    private var buffer = Data()
    private var expectedLength: Int64 = 0
    private(set) var resultData: Data?

    init(progress: ((Double) -> Void)?, finished: @escaping () -> Void) {
        self.progress = progress
        self.finished = finished
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        expectedLength = response.expectedContentLength
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buffer.append(data)
        if expectedLength > 0 {
            progress?(Double(buffer.count) / Double(expectedLength))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        resultData = error == nil ? buffer : nil
        finished()
    }
}

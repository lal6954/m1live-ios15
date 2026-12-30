import Foundation
import CoreBluetooth
import Network
import NetworkExtension
import Photos
import UIKit
import AVFoundation
import ImageIO

/// 相机上的一张照片（GetFileList 的一条）。
struct CameraPhoto: Identifiable {
    let path: String
    let date: String
    let filetype: String
    let protectStatus: String
    var pairedPath: String? = nil // GetMLFileList 条目可能直接给出配对视频路径
    var fromMLList: Bool = false // 来自 GetMLFileList（相机已选/动图列表）
    var id: String { path + "|" + date }
    /// 配对键：去扩展名的文件名小写，同名 JPG+MP4/MOV 靠它配对。
    var stem: String {
        ((path as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
    }
    var fileName: String { (path as NSString).lastPathComponent }
    /// 文件名末尾数字（如 PC280119 -> 280119），动图 JPG/MP4 可能相邻编号而非同名。
    var numericSuffix: Int? {
        let digits = stem.reversed().prefix { $0.isNumber }
        return digits.isEmpty ? nil : Int(String(digits.reversed()))
    }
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
    @Published var isLive: Bool = false // 已连接（BLE/WiFi/HTTP），不代表遥控取景中
    @Published var isRemoteOn: Bool = false // 遥控取景中（相机屏幕锁定）；默认连接不进遥控
    @Published var isWiFiOn: Bool = false // 相机 WiFi 热点已开（此时相机屏幕锁定）；待机时为 false，相机可正常操作
    @Published var frameImage: UIImage?
    /// 相机当前对焦位置（归一化 0...1）。协议状态块已知键只有 FocusMode/FocusSupport，
    /// 没有对焦坐标（见 PROTOCOL.md 第 4 节）；若固件实际带坐标字段则解析为精确值，
    /// 否则为 nil，界面在中心画绿点表示中心对焦，不假装精确。
    @Published var focusPoint: CGPoint?
    @Published var focusPointIsExact: Bool = false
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
        static let seenFiles = "m1.seenFiles"
        static let baselineDone = "m1.baselineDone"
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
    private var wifiOpening = false // 正在读凭据/开热点/加入 WiFi
    private var pendingAfterWiFi: (() -> Void)? // WiFi 就绪后要做的事（接收轮询/取景/照片页）
    private var idlePolls = 0 // WiFi 开着且无新文件连续轮询次数，够了就关 WiFi 回待机解锁
    private var lastEventTrigger = Date.distantPast // 相机事件触发接收的防抖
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
        if isRemoteOn, !isRemotePaused {
            sendCommand("RCStopRemoteCtl", params: [:]) { _ in }
        }
        stopUDP()
        if isWiFiOn {
            // 只关相机热点解锁，不删手机已保存的 WiFi 配置（joinOnce=false），
            // 否则下次连接又要输密码。热点关后手机会自动切回原 WiFi。
            sendCommand("CloseAP", params: [:]) { _ in }
        }
        isWiFiOn = false
        wifiOpening = false
        pendingAfterWiFi = nil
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
        guard isRemoteOn, !isRemotePaused, !commandInFlight else { return }
        statusText = "拍摄中…"
        let surplusBefore = surplusPhotos
        // 实测：相机实际拍上但回执可能超时/非 200。宽容判定：
        // 任意响应都先不当失败，超时后查 GetCameraStatus 剩余张数是否减少。
        performHTTP("RCDoShooting", params: [:], timeout: 15) { [weak self] data in
            guard let self = self else { return }
            if let data = data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               Self.intValue(obj["code"]) == 200 {
                self.statusText = "已拍摄"
                return
            }
            self.verifyShot(surplusBefore: surplusBefore, attemptsLeft: 3)
        }
    }

    private func verifyShot(surplusBefore: Int?, attemptsLeft: Int) {
        performHTTP("GetCameraStatus", params: [:], timeout: 5) { [weak self] data in
            guard let self = self else { return }
            var surplus: Int?
            if let data = data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                surplus = Self.intValue(obj["SurplusPhotoCnts"])
                if let battery = Self.intValue(obj["batteryLevel"]) { self.batteryLevel = battery }
                if let surplus = surplus { self.surplusPhotos = surplus }
            }
            if let before = surplusBefore, let now = surplus, now < before {
                self.statusText = "已拍摄"
            } else if attemptsLeft > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    self.verifyShot(surplusBefore: surplusBefore, attemptsLeft: attemptsLeft - 1)
                }
            } else if surplus != nil {
                // 相机有响应但张数没变：命令已送达，不误报失败
                self.statusText = "拍摄命令已发送（相机未确认张数变化）"
            } else {
                self.statusText = "拍摄命令失败，请重试"
            }
        }
    }

    func focus() {
        guard isRemoteOn, !isRemotePaused, !commandInFlight else { return }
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
        statusText = "正在建立蓝牙待机连接…"
        let crc = CRC32.checksum("1\(key)\(token)")
        writeBLE("41106da4", "\(protocolVersion),\(key),\(crc)")
    }

    /// session 写成功后进 BLE 待机：只订阅事件、同步时钟，
    /// 不读 a6、不写 a5 开 WiFi、不写 ad "3" 遥控——实测开 WiFi 热点本身
    /// 就把相机锁在「Wi-Fi已连接」界面。原包 strings 只有 DA0/DA7/DD9，
    /// 推断原版平时只 BLE 待机，相机选图发送（事件通知）或用户点接收时
    /// 才临时开 WiFi 传输，传完关热点，相机界面平时正常操作。
    private func afterSessionStarted() {
        if let peripheral = peripheral {
            if let af = characteristic("41106daf") { peripheral.setNotifyValue(true, for: af) }
            if let ae = characteristic("41106dae") { peripheral.setNotifyValue(true, for: ae) }
            if let a7 = characteristic("41106da7") { peripheral.setNotifyValue(true, for: a7) }
        }
        if characteristic("41106dac") != nil {
            let localSeconds = Int(Date().timeIntervalSince1970) + TimeZone.current.secondsFromGMT()
            writeBLE("41106dac", "\(localSeconds)")
        }
        enterStandby()
    }

    /// BLE 待机：不开 WiFi，相机不锁，可正常选照片/动图发送。
    private func enterStandby() {
        isBusy = false
        isLive = true
        isRemoteOn = false
        isRemotePaused = false
        isWiFiOn = false
        wifiOpening = false
        pendingAfterWiFi = nil
        idlePolls = 0
        receiveModeOn = false // 默认手动：打开 App/连接后不自动接收、不传输数据
        seenPhotoKeys = Set(UserDefaults.standard.stringArray(forKey: Keys.seenFiles) ?? [])
        receiveBaselineDone = UserDefaults.standard.bool(forKey: Keys.baselineDone)
        statusText = "待机中（相机可正常操作）：点「接收图片」才开始接收"
        receiveStatusText = "手动接收（已收到 \(receivedCount) 个），点「接收图片」后临时开 WiFi 传输"
    }

    /// 临时开 WiFi 传输：读 a6 凭据 -> 写 a5 ON -> 加入 -> HTTP 就绪后执行 action。
    /// 已在 WiFi 上则直接执行。开 WiFi 期间相机屏幕锁定，属预期，传完关掉。
    private func openWiFiForTransfer(_ action: @escaping () -> Void) {
        guard isLive else { return }
        if isWiFiOn { action(); return }
        pendingAfterWiFi = action
        guard !wifiOpening else { return }
        wifiOpening = true
        idlePolls = 0
        statusText = "正在打开相机 WiFi 准备传输…（相机屏幕将短暂锁定）"
        readBLE("41106da6")
    }

    /// 传完关 WiFi 回待机：发固件命令 CloseAP 关热点（尽力而为，热点关了
    /// 响应可能回不来），相机解锁回正常界面。
    /// 注意：不要 removeConfiguration 删手机已保存的 WiFi 配置
    /// （joinOnce=false），删了下次连接又要输密码；保留配置后下次
    /// apply 静默加入。热点关闭后手机会自动切回原 WiFi。
    private func closeWiFiToStandby() {
        guard isWiFiOn || wifiOpening else { return }
        receiveModeOn = false // 传输会话结束回手动，af 事件不再自动触发下一次传输
        isWiFiOn = false
        wifiOpening = false
        pendingAfterWiFi = nil
        idlePolls = 0
        pollInFlight = false
        receiveTimer?.invalidate()
        receiveTimer = nil
        sendCommand("CloseAP", params: [:]) { _ in }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self = self, self.isLive, !self.isRemoteOn else { return }
            self.statusText = "待机中（相机可正常操作）：点「接收图片」才开始接收"
            self.receiveStatusText = "手动接收（已收到 \(self.receivedCount) 个），点「接收图片」后临时开 WiFi 传输"
        }
    }

    /// 仅用户点「接收图片」触发一次传输会话（af 事件只在已点接收时才续传）。
    func triggerReceive() {
        guard isLive, !isRemoteOn else { return }
        receiveModeOn = true
        openWiFiForTransfer { [weak self] in self?.pollForNewPhotos() }
    }

    // MARK: - WiFi 加入与遥控启动

    private func joinCameraWiFi() {
        guard let ssid = cameraSSID, let password = cameraPassword else {
            wifiOpening = false
            pendingAfterWiFi = nil
            statusText = "没拿到相机 WiFi 名称/密码，仍在待机（相机可正常操作）"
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
                    self.wifiOpening = false
                    self.pendingAfterWiFi = nil
                    self.statusText = "加入相机 WiFi 失败：\(error.localizedDescription)。仍在待机，可手动到系统设置连接「\(ssid)」后点「接收图片」重试"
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
                self.isWiFiOn = true
                self.wifiOpening = false
                self.idlePolls = 0
                let action = self.pendingAfterWiFi
                self.pendingAfterWiFi = nil
                if let action = action { action() }
                else if self.receiveModeOn { self.pollForNewPhotos() }
            } else if attemptsLeft > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    self.waitForCameraHTTP(attemptsLeft: attemptsLeft - 1)
                }
            } else {
                self.closeWiFiToStandby()
                self.statusText = "连不上相机（192.168.0.10），已回待机。确认没有其他设备先连了相机，再点「接收图片」重试"
            }
        }
    }

    /// 用户点「开始取景」才进遥控模式（此时相机屏幕锁定属正常）。
    func enterLiveView() {
        guard isLive, !isRemoteOn else { return }
        guard isWiFiOn else {
            openWiFiForTransfer { [weak self] in self?.enterLiveView() }
            return
        }
        statusText = "正在启动实时取景…"
        if characteristic("41106dad") != nil {
            writeBLE("41106dad", "3")
        }
        startUDP()
        sendCommand("RCStartRemoteCtl", params: [:]) { [weak self] success in
            guard let self = self else { return }
            if success {
                self.isRemoteOn = true
                self.isRemotePaused = false
                self.statusText = "取景中（相机屏幕锁定，点「退出取景」恢复）"
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                    guard let self = self, self.isRemoteOn, self.frameImage == nil else { return }
                    self.udpQueue.async {
                        let count = self.udpPacketCount
                        DispatchQueue.main.async {
                            guard self.isRemoteOn, self.frameImage == nil else { return }
                            self.statusText = count == 0
                                ? "取景中，但没收到取景数据。确认手机连的是相机 WiFi，关掉 VPN/代理后重试"
                                : "取景中，收到 \(count) 个取景包但组帧失败，退出取景重进试试"
                        }
                    }
                }
            } else {
                self.stopUDP()
                self.closeWiFiToStandby()
                self.statusText = "启动取景失败，已回待机（相机可正常操作）"
            }
        }
    }

    /// 退出取景：RCStopRemoteCtl 回到不锁相机的接收模式。
    func exitLiveView() {
        guard isRemoteOn else { return }
        isRemoteOn = false
        isRemotePaused = false
        stopUDP()
        frameImage = nil
        focusPoint = nil
        focusPointIsExact = false
        externalImageView?.image = nil
        statusText = "正在退出取景并关 WiFi…"
        sendCommand("RCStopRemoteCtl", params: [:]) { [weak self] _ in
            self?.closeWiFiToStandby()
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

    private static func doubleValue(_ value: Any?) -> Double? {
        if let double = value as? Double { return double }
        if let int = value as? Int { return Double(int) }
        if let string = value as? String { return Double(string) }
        return nil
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
                guard let self = self, self.isRemoteOn, self.frameImage == nil else { return }
                self.statusText = "已连接，收到取景数据包 \(count) 个，组帧中…"
            }
        }

        // 新帧开始时，旧帧若丢包无法补齐直接丢弃：只显示完整帧，
        // 显示残帧（partial）会造成取景闪烁/撕裂。大概画面即可，不补残帧。
        if frameBuffers[frameID] == nil {
            for oldID in frameBuffers.keys.sorted() where oldID < frameID {
                frameBuffers.removeValue(forKey: oldID)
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
            var complete = true
            for index in 0..<packetCount {
                if let packet = buffer.packets[index] { frame.append(packet) }
                else { complete = false; break }
            }
            if complete { handleFrame(frame) } // 不完整帧丢弃，不显示
        }
    }

    /// 完整帧 = 2048 字节 NUL 填充 JSON 状态块 + JPEG。
    private func handleFrame(_ frame: Data) {
        guard frame.count > 2048 else { return }
        let statusData = frame.subdata(in: 0..<2048).prefix { $0 != 0 }
        var battery: Int?
        var surplus: Int?
        var parsedFocus: CGPoint?
        if let obj = try? JSONSerialization.jsonObject(with: Data(statusData)) as? [String: Any] {
            battery = Self.intValue(obj["BatteryLevel"])
            surplus = Self.intValue(obj["SurplusPhotoCnts"])
            // 已知状态键只有 FocusMode/FocusSupport，无对焦坐标；防御性兼容
            // 固件可能带的坐标字段，有才算精确位置，没有则界面画中心点。
            let fx = Self.doubleValue(obj["FocusPosx"] ?? obj["FocusPosX"] ?? obj["FocusX"] ?? obj["AFPosx"])
            let fy = Self.doubleValue(obj["FocusPosy"] ?? obj["FocusPosY"] ?? obj["FocusY"] ?? obj["AFPosy"])
            if let fx = fx, let fy = fy {
                // <=1 视为归一化；>1 按 RCDoFocus 的 720x480 网格（超界再按 800x600）
                let nx = fx <= 1 ? fx : fx / (fx > 720 ? 800 : 720)
                let ny = fy <= 1 ? fy : fy / (fy > 480 ? 600 : 480)
                parsedFocus = CGPoint(x: min(max(nx, 0), 1), y: min(max(ny, 0), 1))
            }
        }
        // 约 10fps：大概画面即可，降帧率减少闪烁与解码负担
        let now = Date()
        guard now.timeIntervalSince(lastFramePublish) > 0.1 else { return }
        let jpeg = frame.subdata(in: 2048..<frame.count)
        guard let image = UIImage(data: jpeg) else { return }
        lastFramePublish = now
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isRemoteOn else { return }
            self.frameImage = image
            self.focusPoint = parsedFocus
            self.focusPointIsExact = parsedFocus != nil
            self.externalImageView?.image = image
            if let battery = battery { self.batteryLevel = battery }
            if let surplus = surplus { self.surplusPhotos = surplus }
        }
    }

    // MARK: - 照片列表 / 传图片 / 接收模式
    //
    // 相机 HTTP 单请求串行。默认接收模式不进遥控、相机不锁；
    // 仅当用户已进取景时，打开照片页/下载才 RCStopRemoteCtl 暂停，完后恢复。

    private static let photoPageSize = 60
    private static let receiveScanLimit = 500

    private func pauseRemote(completion: @escaping () -> Void) {
        guard isRemoteOn, !isRemotePaused else { completion(); return }
        isRemotePaused = true
        stopUDP()
        frameImage = nil
        externalImageView?.image = nil
        sendCommand("RCStopRemoteCtl", params: [:]) { _ in completion() }
    }

    private func resumeRemoteIfNeeded(force: Bool = false) {
        guard isRemoteOn, isRemotePaused, !photosOpen, force || !receiveModeOn else { return }
        isRemotePaused = false
        statusText = "正在恢复实时取景…"
        startUDP()
        sendCommand("RCStartRemoteCtl", params: [:]) { [weak self] success in
            self?.statusText = success ? "取景中（相机屏幕锁定，点「退出取景」恢复）" : "恢复取景失败，退出取景重进试试"
        }
    }

    /// 打开照片页：暂停取景后加载第一页。
    func openPhotos() {
        guard isLive else { return }
        photosOpen = true
        thumbnailGeneration += 1
        if isWiFiOn {
            pauseRemote { [weak self] in self?.loadPhotoPage(reset: true) }
        } else {
            photoStatusText = "正在打开相机 WiFi…（相机屏幕短暂锁定，关掉本页自动解锁）"
            openWiFiForTransfer { [weak self] in
                guard let self = self, self.photosOpen else { return }
                self.pauseRemote { [weak self] in self?.loadPhotoPage(reset: true) }
            }
        }
    }

    /// 关闭照片页：作废排队中的缩略图，恢复取景（接收模式开着则不恢复）。
    func closePhotos() {
        photosOpen = false
        thumbnailGeneration += 1
        if isRemoteOn {
            if downloadingPhotoID == nil { resumeRemoteIfNeeded(force: true) }
        } else if downloadingPhotoID == nil {
            closeWiFiToStandby() // 关照片页即关热点，相机解锁
        }
    }

    func loadMorePhotos() {
        guard isLive, isWiFiOn, !isLoadingPhotos, canLoadMorePhotos else { return }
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
                // 合并 GetMLFileList：条目标记为动图，列表里能看出哪张是动图
                self.fetchFileList(start: 1, end: Self.receiveScanLimit,
                                   command: "GetMLFileList") { [weak self] mlList in
                    guard let self = self, let mlList = mlList, !mlList.isEmpty else { return }
                    let mlIDs = Set(mlList.map { $0.id })
                    self.photos = self.photos.map { photo in
                        var photo = photo
                        if mlIDs.contains(photo.id) { photo.fromMLList = true }
                        return photo
                    }
                    let known = Set(self.photos.map { $0.id })
                    self.photos += mlList.filter { !known.contains($0.id) }
                }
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

    /// GetFileList / GetMLFileList，range 为 1-based inclusive。失败回调 nil。
    /// GetMLFileList 为固件命令表中的动图/已选发送列表，条目格式按 GetFileList 推导，
    /// 并兼容条目里直接带配对视频路径的字段名。
    private func fetchFileList(start: Int, end: Int, command: String = "GetFileList",
                               completion: @escaping ([CameraPhoto]?) -> Void) {
        performHTTP(command,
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
                let pairedKeys = ["movPath", "videoPath", "moviePath", "clipPath",
                                  "pairedPath", "livePath", "mp4Path"]
                return CameraPhoto(path: path,
                                   date: Self.stringValue(item["date"]) ?? "",
                                   filetype: Self.stringValue(item["filetype"]) ?? "",
                                   protectStatus: Self.stringValue(item["protectStatus"]) ?? "",
                                   pairedPath: pairedKeys.lazy.compactMap { Self.stringValue(item[$0]) }.first,
                                   fromMLList: command == "GetMLFileList")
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
            if ok { self.markSeen([photo]) }
            self.photoStatusText = ok ? "已保存到相册：\(photo.fileName)" : message
        }
    }

    /// 下载 Original 原始数据。completion(data)。
    private func downloadData(_ photo: CameraPhoto, completion: @escaping (Data?) -> Void) {
        performHTTP("GetFile",
                    params: ["path": photo.path, "date": photo.date, "resulotion": "Original"],
                    timeout: 180,
                    progress: { [weak self] fraction in
                        DispatchQueue.main.async { self?.downloadProgress = fraction }
                    }) { data in
            completion(data.flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    /// 下载一组文件（单图 / 单视频 / 动图照片+视频配对）并存入相册。
    private func downloadGroup(_ group: [CameraPhoto], completion: @escaping (Bool, String) -> Void) {
        var datas: [(CameraPhoto, Data)] = []
        func next(_ index: Int) {
            if index >= group.count {
                saveGroup(datas, completion: completion)
                return
            }
            let photo = group[index]
            downloadData(photo) { [weak self] data in
                guard let self = self else { return }
                guard let data = data, photo.isVideo || UIImage(data: data) != nil else {
                    completion(false, "下载失败：相机没返回 \(photo.fileName) 数据")
                    return
                }
                datas.append((photo, data))
                next(index + 1)
            }
        }
        next(0)
    }

    /// 下载 Original 并存入相册。completion(ok, 失败原因)。
    private func downloadOriginal(_ photo: CameraPhoto, completion: @escaping (Bool, String) -> Void) {
        // 手动下载按动图整组：同名配对，或相邻编号的异类型文件
        // （实测列表 JPG 与 MP4 分开出现、编号相邻，如 PC280119.MP4）
        let pair = photos.filter { other in
            guard other.id != photo.id else { return false }
            if other.stem == photo.stem { return true }
            guard other.isVideo != photo.isVideo,
                  let a = photo.numericSuffix, let b = other.numericSuffix else { return false }
            return abs(a - b) <= 1
        }
        downloadGroup(pair.isEmpty ? [photo] : [photo] + pair, completion: completion)
    }

    private func saveGroup(_ datas: [(CameraPhoto, Data)], completion: @escaping (Bool, String) -> Void) {
        let image = datas.first { !$0.0.isVideo }
        let video = datas.first { $0.0.isVideo }
        if let image = image, let video = video, datas.count >= 2 {
            saveLivePhoto(imageData: image.1, videoData: video.1,
                          videoExt: (video.0.path as NSString).pathExtension.lowercased()) { ok, message in
                if ok { completion(true, ""); return }
                // 合成失败不丢文件：照片和视频分别存入相册
                self.saveToPhotoLibrary(data: image.1, isVideo: false) { ok1, _ in
                    self.saveToPhotoLibrary(data: video.1, isVideo: true) { ok2, _ in
                        completion(ok1 && ok2,
                                   ok1 && ok2 ? "" : "动图合成失败（\(message)），且分别保存也失败")
                    }
                }
            }
        } else if let only = datas.first {
            saveToPhotoLibrary(data: only.1, isVideo: only.0.isVideo, completion: completion)
        } else {
            completion(false, "没有可保存的数据")
        }
    }

    /// 动图合成 Live Photo：照片写 MakerApple content identifier，
    /// 视频转 MOV 并写 com.apple.quicktime.content.identifier（与原包
    /// LivePhotoBuilder/MovieWriter 的 contentIdentifier 做法一致），
    /// 再用 PHAssetCreationRequest 的 photo + pairedVideo 资源存入相册。
    private func saveLivePhoto(imageData: Data, videoData: Data, videoExt: String,
                               completion: @escaping (Bool, String) -> Void) {
        let identifier = UUID().uuidString
        guard let photoData = Self.jpegWithContentIdentifier(imageData, identifier: identifier) else {
            completion(false, "照片无法写入 Live Photo 标识")
            return
        }
        let tmp = FileManager.default.temporaryDirectory
        let srcURL = tmp.appendingPathComponent("m1live-\(identifier).\(videoExt.isEmpty ? "mp4" : videoExt)")
        let dstURL = tmp.appendingPathComponent("m1live-\(identifier).mov")
        do { try videoData.write(to: srcURL) } catch {
            completion(false, "视频临时文件写入失败")
            return
        }
        let asset = AVURLAsset(url: srcURL)
        guard let export = AVAssetExportSession(asset: asset,
                                                presetName: AVAssetExportPresetHighestQuality) else {
            completion(false, "视频无法导出")
            return
        }
        let item = AVMutableMetadataItem()
        item.keySpace = .quickTimeMetadata
        item.key = AVMetadataKey.quickTimeMetadataKeyContentIdentifier as NSString
        item.value = identifier as NSString
        item.dataType = kCMMetadataBaseDataType_UTF8 as String
        export.metadata = [item]
        export.outputURL = dstURL
        export.outputFileType = .mov
        export.shouldOptimizeForNetworkUse = false
        export.exportAsynchronously { [weak self] in
            DispatchQueue.main.async {
                guard let self = self else { return }
                defer {
                    try? FileManager.default.removeItem(at: srcURL)
                    try? FileManager.default.removeItem(at: dstURL)
                }
                guard export.status == .completed,
                      let movData = try? Data(contentsOf: dstURL) else {
                    completion(false, "视频导出失败")
                    return
                }
                self.requestPhotoAuthorization { ok, message in
                    guard ok else { completion(false, message); return }
                    PHPhotoLibrary.shared().performChanges({
                        let request = PHAssetCreationRequest.forAsset()
                        request.addResource(with: .photo, data: photoData, options: nil)
                        request.addResource(with: .pairedVideo, data: movData, options: nil)
                    }) { success, error in
                        DispatchQueue.main.async {
                            completion(success, success ? ""
                                       : "Live Photo 保存失败：\(error?.localizedDescription ?? "未知错误")")
                        }
                    }
                }
            }
        }
    }

    private static func jpegWithContentIdentifier(_ data: Data, identifier: String) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type, 1, nil) else { return nil }
        var properties = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]) ?? [:]
        var makerApple = (properties[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any]) ?? [:]
        makerApple["17"] = identifier
        properties[kCGImagePropertyMakerAppleDictionary as String] = makerApple
        CGImageDestinationAddImageFromSource(dest, source, 0, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    private func requestPhotoAuthorization(completion: @escaping (Bool, String) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            DispatchQueue.main.async {
                if status == .authorized || status == .limited {
                    completion(true, "")
                } else {
                    completion(false, "相册权限被拒绝，请到系统设置里允许 M1Live 添加照片")
                }
            }
        }
    }

    private func saveToPhotoLibrary(data: Data, isVideo: Bool, completion: @escaping (Bool, String) -> Void) {
        requestPhotoAuthorization { ok, message in
            guard ok else { completion(false, message); return }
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
    //
    // 区分机制（避免全量下载，又能收到相机已选发送的文件）：
    // - GetFileList：首次连接只登记已有文件（持久化），之后新出现的文件才下载。
    // - GetMLFileList：固件的动图/已选发送列表，条目视为相机点发送的目标，
    //   只要没接收过（持久化记录）就下载，包括首次连接时已在列表里的。
    // - 已接收记录跨连接持久化，重复打开软件不会重复下载。
    // 轮询在接收模式后台进行；若用户正在取景，真正下载时才暂停取景，下完恢复。

    private func markSeen(_ list: [CameraPhoto]) {
        seenPhotoKeys.formUnion(list.map { $0.id })
        UserDefaults.standard.set(Array(seenPhotoKeys), forKey: Keys.seenFiles)
    }

    /// 手动开关接收：开 = 用户点「接收图片」触发一次传输会话；
    /// 关 = 若 WiFi 开着且不在取景/照片页，关热点回待机解锁相机。
    func setReceiveMode(_ on: Bool) {
        if on {
            guard isLive else { return }
            receiveModeOn = true
            seenPhotoKeys = Set(UserDefaults.standard.stringArray(forKey: Keys.seenFiles) ?? [])
            receiveBaselineDone = UserDefaults.standard.bool(forKey: Keys.baselineDone)
            receiveRetryCounts.removeAll()
            triggerReceive()
        } else {
            receiveModeOn = false
            receiveTimer?.invalidate()
            receiveTimer = nil
            receiveStatusText = receivedCount > 0 ? "接收已关，本次共收到 \(receivedCount) 个" : "接收已关"
            if !isRemoteOn, !photosOpen { closeWiFiToStandby() }
            resumeRemoteIfNeeded()
        }
    }

    private func pollForNewPhotos() {
        guard receiveModeOn, isLive, isWiFiOn, !pollInFlight, downloadingPhotoID == nil, !photosOpen else { return }
        if receiveTimer == nil {
            receiveTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
                self?.pollForNewPhotos()
            }
        }
        pollInFlight = true
        fetchFileList(start: 1, end: Self.receiveScanLimit) { [weak self] list in
            guard let self = self else { return }
            guard self.receiveModeOn else { self.pollInFlight = false; return }
            guard let list = list else {
                self.pollInFlight = false
                self.idlePolls += 1
                self.receiveStatusText = "传输中：读取相机文件失败，稍后自动重试（已收到 \(self.receivedCount) 个）"
                if self.idlePolls >= 3, !self.isRemoteOn, !self.photosOpen {
                    self.closeWiFiToStandby()
                }
                return
            }
            self.fetchFileList(start: 1, end: Self.receiveScanLimit,
                               command: "GetMLFileList") { [weak self] mlList in
                guard let self = self else { return }
                self.pollInFlight = false
                guard self.receiveModeOn else { return }
                self.handlePoll(fileList: list, mlList: mlList ?? [])
            }
        }
    }

    private func handlePoll(fileList: [CameraPhoto], mlList: [CameraPhoto]) {
        if !receiveBaselineDone {
            // 首次只登记普通列表已有文件，不全量下载；ML 列表仍按已选发送处理
            markSeen(fileList)
            receiveBaselineDone = true
            UserDefaults.standard.set(true, forKey: Keys.baselineDone)
        }
        // 合并两表，union-find 分组：同名 stem、ML 条目给出的 pairedPath、
        // 以及 ML 相关条目相邻编号的异类型文件（JPG/MP4 分开出现时）为一组动图。
        var byID: [String: CameraPhoto] = [:]
        for photo in fileList + mlList {
            if byID[photo.id] == nil || photo.fromMLList { byID[photo.id] = photo }
            if let paired = photo.pairedPath {
                let mate = CameraPhoto(path: paired, date: photo.date,
                                       filetype: "", protectStatus: "",
                                       fromMLList: photo.fromMLList)
                if byID[mate.id] == nil { byID[mate.id] = mate }
            }
        }
        let all = Array(byID.values)
        var parent: [String: String] = [:]
        func find(_ id: String) -> String {
            var root = id
            while let next = parent[root], next != root { root = next }
            return root
        }
        func union(_ a: String, _ b: String) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[ra] = rb }
        }
        for photo in all { parent[photo.id] = photo.id }
        for photo in all {
            for other in all where other.id > photo.id {
                if other.stem == photo.stem { union(photo.id, other.id); continue }
                if photo.pairedPath == other.path || other.pairedPath == photo.path {
                    union(photo.id, other.id); continue
                }
                // 相邻编号异类型：仅当至少一方来自 ML 列表，避免误配普通连拍
                if (photo.fromMLList || other.fromMLList),
                   photo.isVideo != other.isVideo,
                   let a = photo.numericSuffix, let b = other.numericSuffix,
                   abs(a - b) <= 1 {
                    union(photo.id, other.id)
                }
            }
        }
        var groups: [String: [CameraPhoto]] = [:]
        for photo in all { groups[find(photo.id), default: []].append(photo) }
        // 组内有未接收文件才整组下载（含已登记的配对成员，保证动图整组进相册）
        let freshGroups = groups.values.filter { group in
            group.contains {
                !seenPhotoKeys.contains($0.id) && (receiveRetryCounts[$0.id] ?? 0) < 3
            }
        }.sorted { ($0.first?.date ?? "") < ($1.first?.date ?? "") }
        if freshGroups.isEmpty {
            idlePolls += 1
            receiveStatusText = "传输中：暂无新文件（已收到 \(receivedCount) 个）"
            if idlePolls >= 2, !isRemoteOn, !photosOpen {
                // 传完/无新文件：关 WiFi 回待机，相机解锁
                receiveTimer?.invalidate()
                receiveTimer = nil
                closeWiFiToStandby()
            }
            return
        }
        idlePolls = 0
        receiveGroups(freshGroups)
    }

    /// 逐组串行下载到相册；下载期间暂停取景，全部下完自动恢复。
    private func receiveGroups(_ queue: [[CameraPhoto]]) {
        guard receiveModeOn, let group = queue.first else {
            if isRemoteOn {
                resumeRemoteIfNeeded(force: true)
            } else if isWiFiOn {
                // 下完再轮询确认无新文件，idle 计数够了自动关 WiFi 解锁
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                    self?.pollForNewPhotos()
                }
            }
            return
        }
        pauseRemote { [weak self] in
            guard let self = self, self.receiveModeOn else { return }
            let name = group.first?.fileName ?? ""
            self.downloadingPhotoID = group.first?.id
            self.downloadProgress = 0
            self.receiveStatusText = group.count > 1
                ? "正在接收动图 \(name)…（已收到 \(self.receivedCount) 个）"
                : "正在接收 \(name)…（已收到 \(self.receivedCount) 个）"
            self.downloadGroup(group) { [weak self] ok, message in
                guard let self = self else { return }
                self.downloadingPhotoID = nil
                self.downloadProgress = 0
                if ok {
                    self.markSeen(group)
                    self.receivedCount += 1
                    self.receiveStatusText = "已收到 \(name)，共 \(self.receivedCount) 个，继续接收中…"
                } else {
                    for photo in group { self.receiveRetryCounts[photo.id, default: 0] += 1 }
                    self.receiveStatusText = "接收 \(name) 失败：\(message)（已收到 \(self.receivedCount) 个）"
                }
                self.receiveGroups(Array(queue.dropFirst()))
            }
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
        isRemoteOn = false
        isWiFiOn = false
        wifiOpening = false
        pendingAfterWiFi = nil
        idlePolls = 0
        frameImage = nil
        focusPoint = nil
        focusPointIsExact = false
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
                wifiOpening = false
                pendingAfterWiFi = nil
                statusText = "相机 WiFi 信息无法解析，仍在待机（相机可正常操作）"
                return
            }
            cameraSSID = parts[0].trimmingCharacters(in: .whitespaces)
            cameraPassword = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            writeBLE("41106da5", "ON") // 打开相机 WiFi

        case "41106daf":
            // 相机事件 "ac,<n>"。协议文档：3/7/8/9 结束遥控会话。
            // 默认手动接收：af 事件不自动触发传输；仅用户已点「接收图片」
            // （receiveModeOn=true）且 WiFi 未开时才续传（防抖 10 秒）。
            if value.hasPrefix("ac,") {
                let code = value.dropFirst(3).trimmingCharacters(in: .whitespacesAndNewlines)
                if isRemoteOn, ["3", "7", "8", "9"].contains(code) {
                    disconnect()
                    statusText = "相机结束了遥控会话"
                } else if isLive, !isRemoteOn, receiveModeOn,
                          !isWiFiOn, !wifiOpening,
                          Date().timeIntervalSince(lastEventTrigger) > 10 {
                    lastEventTrigger = Date()
                    statusText = "收到相机事件 ac,\(code)，打开 WiFi 接收…"
                    triggerReceive()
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
                wifiOpening = false
                pendingAfterWiFi = nil
                statusText = "打开相机 WiFi 失败：\(error.localizedDescription)。仍在待机（相机可正常操作）"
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

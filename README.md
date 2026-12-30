# M1Live（iOS 15.5 版）

YI M1 相机遥控 App 最小版，按开源协议重写的 Swift 版，部署目标 iOS 15.5，可在 iOS 15.5 设备上用巨魔（TrollStore）安装。

功能：蓝牙扫描连接相机、首次配对（保存 key/token）、开启并自动加入相机 WiFi、UDP 实时取景、电量/剩余张数显示、快门、对焦、断开；支持 AirPlay 投送取景画面到大屏。

协议来源：[bullbin/xiaoyi_m1_re_liveview](https://github.com/bullbin/xiaoyi_m1_re_liveview)（BLE 握手与 UDP 取景，MIT）与 [phoinixgrr/m1-revive](https://github.com/phoinixgrr/m1-revive) 的 PROTOCOL.md（HTTP 命令表）。本工程不含原厂 App 代码。

## 编译出 IPA（GitHub Actions，免 Mac）

1. 在 GitHub 新建一个仓库（私有也行），把本工程所有文件上传上去（包括 `.github/workflows/build.yml`，注意隐藏目录别漏）。
2. 打开仓库的 **Actions** 页，`Build IPA` 会自动运行；没自动跑就点 **Run workflow** 手动触发。
3. 跑完后点进这次运行，在底部 **Artifacts** 下载 `M1Live-iOS15.5`，解压得到 `M1Live-iOS15.5.ipa`。

编译流程：macos runner 上用 XcodeGen 按 `project.yml` 生成工程，`xcodebuild` 未签名编译，再用 `ldid` 把 `M1Live/M1Live.entitlements`（Hotspot Configuration + Access WiFi Information）伪签名注入二进制，最后打成 IPA。bundle id 为 `local.m1film.live`，与原 M1Live 包一致，可覆盖安装。

有 Mac 的话也可以本地装 XcodeGen 后 `xcodegen generate` 再用 Xcode 打开编译。

## 巨魔安装

把 IPA 传到手机，用巨魔打开安装即可。首次打开会依次请求蓝牙、本地网络、定位权限，都点允许（定位是系统读取 WiFi 信息的要求，不记录位置）。

## 首次配对与使用

1. 相机开机，确认固件 2.2 以上（3.2 最佳），关掉其他可能占用相机的 App（相机只存一个配对、只连一台设备）。
2. 打开 M1Live，点「连接相机」。
3. 相机屏幕出现配对确认时点 **Accept**。配对的 key/token 会保存在手机里，下次连接自动解锁，不用再确认。
4. App 会自动开启相机 WiFi 并弹出加入网络的系统确认，点「加入」。
5. 进入取景画面后可点「对焦」「快门」；点「断开连接」结束遥控并退出相机 WiFi。

注意：连上相机 WiFi 后手机没有外网（相机只给第一个连入的设备分配 IP），这是正常现象；断开后自动恢复。

如果之前用别的手机/App 配对过，旧配对会失效，App 会自动重新走配对流程，在相机上再点一次 Accept 即可。

## AirPlay 投送到大屏

1. 先按上面步骤连接相机、进入取景。
2. 打开 iPhone 控制中心，点「屏幕镜像」，选择 Apple TV 或 Mac。
3. 镜像建立后，取景画面自动全屏显示到大屏，手机端保留控制界面（状态、快门、对焦按钮），界面上会显示「已投送大屏」。
4. 在控制中心停止屏幕镜像后，大屏画面自动退出，手机恢复正常显示。

有线投屏（Lightning 转 HDMI 等外接屏）同样生效。也可以先开镜像再连接相机，画面出来后会自动上大屏。

## 已知未实测风险

本工程在 Linux 环境编写，没有 Xcode、没有真机和相机实测，以下都可能需要按实际反馈调整：

- **Swift 语法/API**：已按 iOS 15.5 可用 API 自查（NavigationView、单参 onChange 等，未用 iOS 16/17 新 API），但未经编译验证，GitHub Actions 首次运行若报错，把日志发回即可修。
- **BLE session 的 CRC32 格式**：按协议文档写成十进制字符串；若相机拒绝解锁（反复要求配对），可能是格式差异，需要对照安卓版实现核对。
- **HTTP 命令参数格式**：`RCDoFocus` 的 `Mode: Auto` 按命令表以顶层字段发送，未实测；对焦失败但快门正常时优先怀疑这里。手动对焦（MF）模式下相机会拒绝自动对焦命令，这是固件行为。
- **UDP 取景分片**：按 12 字节大端头（frame id / packet count / packet index）重组，包序号从 0 还是 1 开始都能处理；丢包的帧会整帧丢弃，弱信号时画面可能跳帧。旧固件（2.2 以下）的 RTP 封装未实现。
- **自动加入 WiFi**：依赖 Hotspot Configuration entitlement，巨魔安装时请确认权限注入成功；若自动加入失败，按 App 提示手动到系统设置连接相机 WiFi（`YI_M1_xxxxxx`）后重试。相机 WiFi 密码每次会话可能变化，所以不能提前手动保存。
- **AirPlay 外接屏**：用 `UIScreen.screens` + 独立 UIWindow 实现，未实测；个别镜像方式下系统可能只做整屏镜像，此时大屏显示的是手机界面本身，功能不受影响。
- 无 App 图标（最小版未做），桌面图标为空白样式，不影响使用。

## 工程结构

```
project.yml                  XcodeGen 工程定义（部署目标 15.5）
.github/workflows/build.yml  GitHub Actions 编译打包
M1Live/
  M1LiveApp.swift            App 入口
  ContentView.swift          界面（简体中文）
  CameraController.swift     BLE 配对/解锁、WiFi 加入、HTTP 命令、UDP 取景、AirPlay 外接屏
  CRC32.swift                CRC32 实现
  Info.plist                 权限说明、ATS 本地网络例外
  M1Live.entitlements        Hotspot Configuration + Access WiFi Information
```

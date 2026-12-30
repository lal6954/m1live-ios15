import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var camera: CameraController
    @State private var showingPhotos = false

    var body: some View {
        NavigationView {
            VStack(spacing: 16) {
                // 实时取景画面
                ZStack {
                    Color.black
                    if let image = camera.frameImage {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                        // 绿点标相机当前对焦位置：状态块无坐标字段时画中心点
                        // 并注明中心对焦，不假装精确（见 CameraController.focusPoint）
                        GeometryReader { geo in
                            let point = camera.focusPoint ?? CGPoint(x: 0.5, y: 0.5)
                            ZStack {
                                Circle()
                                    .stroke(Color.green, lineWidth: 2)
                                    .frame(width: 28, height: 28)
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 6, height: 6)
                            }
                            .position(x: geo.size.width * point.x,
                                      y: geo.size.height * point.y)
                            if !camera.focusPointIsExact {
                                Text("中心对焦（相机未提供对焦坐标）")
                                    .font(.caption2)
                                    .foregroundColor(.green)
                                    .position(x: geo.size.width / 2, y: geo.size.height - 12)
                            }
                        }
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: camera.receiveModeOn ? "square.and.arrow.down" : "camera")
                                .font(.largeTitle)
                                .foregroundColor(.gray)
                            Text(camera.isRemoteOn ? (camera.isRemotePaused ? "取景已暂停" : "等待取景画面…")
                                 : camera.isWiFiOn ? "传输中：接收照片/动图进相册，传完自动解锁相机"
                                 : camera.isLive ? "待机中：相机可正常操作，点「接收图片」才接收"
                                 : "暂无画面")
                                .foregroundColor(.gray)
                        }
                    }
                }
                .aspectRatio(4.0 / 3.0, contentMode: .fit)
                .cornerRadius(12)

                // 状态行
                HStack(spacing: 24) {
                    Label(camera.batteryText, systemImage: "battery.75")
                    Label(camera.surplusText, systemImage: "photo.on.rectangle")
                    if camera.isLive {
                        Label(camera.isRemoteOn ? "取景中" : camera.isWiFiOn ? "传输中" : "待机中",
                              systemImage: camera.isRemoteOn ? "dot.radiowaves.left.and.right" : "square.and.arrow.down")
                            .foregroundColor(.green)
                    }
                    if camera.isExternalDisplayConnected {
                        Label("已投送大屏", systemImage: "airplayvideo")
                            .foregroundColor(.blue)
                    }
                }
                .font(.subheadline)

                Text(camera.statusText)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(minHeight: 36)

                if camera.isLive {
                    if camera.isRemoteOn {
                    HStack(spacing: 20) {
                        Button(action: { camera.focus() }) {
                            Label("对焦", systemImage: "scope")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.bordered)
                        .disabled(camera.isRemotePaused)

                        Button(action: { camera.shoot() }) {
                            Label("快门", systemImage: "camera.circle.fill")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(camera.isRemotePaused)
                    }
                    } else {
                        Button(action: { camera.enterLiveView() }) {
                            Label("开始取景（进遥控，相机屏幕会锁定）", systemImage: "video")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    if camera.isRemoteOn {
                        Button(action: { camera.exitLiveView() }) {
                            Label("退出取景（回到待机，相机恢复操作）", systemImage: "xmark.circle")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.bordered)
                    }

                    HStack(spacing: 20) {
                        Button(action: { showingPhotos = true }) {
                            Label("相机照片", systemImage: "photo.on.rectangle.angled")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.bordered)

                        Button(action: {
                            if camera.receiveModeOn { camera.setReceiveMode(false) }
                            else { camera.triggerReceive() }
                        }) {
                            Label(camera.receiveModeOn ? "停止接收" : "接收图片",
                                  systemImage: camera.receiveModeOn ? "stop.circle" : "square.and.arrow.down")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.bordered)
                        .tint(camera.receiveModeOn ? .green : .accentColor)
                    }

                    if camera.receiveModeOn || camera.receivedCount > 0 {
                        VStack(spacing: 6) {
                            if camera.downloadingPhotoID != nil, camera.downloadProgress > 0 {
                                ProgressView(value: camera.downloadProgress)
                            }
                            Text(camera.receiveStatusText)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                        }
                    }

                    Button(role: .destructive, action: { camera.disconnect() }) {
                        Text("断开连接")
                    }
                } else if camera.isBusy {
                    ProgressView()
                    Button(role: .destructive, action: { camera.disconnect() }) {
                        Text("取消")
                    }
                } else {
                    Button(action: { camera.startConnect() }) {
                        Label("连接相机", systemImage: "antenna.radiowaves.left.and.right")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)

                    if camera.hasSavedPairing {
                        Button(action: { camera.forgetPairing() }) {
                            Text("清除已保存的配对")
                                .font(.footnote)
                        }
                    }
                }

                Spacer()
            }
            .padding()
            .navigationTitle("M1Live")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showingPhotos) {
                PhotoListView()
                    .environmentObject(camera)
            }
        }
        .navigationViewStyle(.stack)
    }
}

/// 相机照片网格：缩略图串行加载，点一张下载原图到相册。打开期间取景暂停。
struct PhotoListView: View {
    @EnvironmentObject private var camera: CameraController
    @Environment(\.presentationMode) private var presentationMode

    private let columns = [GridItem(.adaptive(minimum: 96), spacing: 8)]

    var body: some View {
        NavigationView {
            VStack(spacing: 8) {
                if camera.downloadingPhotoID != nil {
                    if camera.downloadProgress > 0 {
                        ProgressView(value: camera.downloadProgress)
                            .padding(.horizontal)
                    } else {
                        ProgressView()
                    }
                }
                Text(camera.photoStatusText)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)

                ScrollView {
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(camera.photos) { photo in
                            Button(action: { camera.downloadPhoto(photo) }) {
                                VStack(spacing: 4) {
                                    ZStack {
                                        Color.gray.opacity(0.2)
                                        if let thumb = camera.thumbnails[photo.id] {
                                            Image(uiImage: thumb)
                                                .resizable()
                                                .scaledToFill()
                                        } else {
                                            Image(systemName: photo.isVideo ? "video" : "photo")
                                                .foregroundColor(.gray)
                                        }
                                        if camera.downloadingPhotoID == photo.id {
                                            ProgressView()
                                        }
                                    }
                                    .aspectRatio(4.0 / 3.0, contentMode: .fit)
                                    .clipped()
                                    .cornerRadius(6)

                                    Text(photo.fileName)
                                        .font(.caption2)
                                        .lineLimit(1)
                                        .foregroundColor(.primary)
                                    Text((photo.fromMLList ? "动图 · " : "")
                                         + (photo.filetype.isEmpty
                                            ? (photo.path as NSString).pathExtension.uppercased()
                                            : photo.filetype))
                                        .font(.caption2)
                                        .lineLimit(1)
                                        .foregroundColor(photo.fromMLList ? .orange : .secondary)
                                    if !photo.date.isEmpty {
                                        Text(photo.date)
                                            .font(.caption2)
                                            .lineLimit(1)
                                            .foregroundColor(.secondary)
                                    }
                                }
                            }
                            .disabled(camera.downloadingPhotoID != nil)
                        }
                    }
                    .padding(.horizontal)

                    if camera.canLoadMorePhotos {
                        Button(action: { camera.loadMorePhotos() }) {
                            Text(camera.isLoadingPhotos ? "加载中…" : "加载更多")
                                .padding(.vertical, 8)
                        }
                        .disabled(camera.isLoadingPhotos)
                    }
                }
            }
            .navigationTitle("相机照片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { presentationMode.wrappedValue.dismiss() }
                }
            }
            .onAppear { camera.openPhotos() }
            .onDisappear { camera.closePhotos() }
        }
        .navigationViewStyle(.stack)
    }
}

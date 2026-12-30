import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var camera: CameraController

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
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "camera")
                                .font(.largeTitle)
                                .foregroundColor(.gray)
                            Text("暂无画面")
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
                        Label("取景中", systemImage: "dot.radiowaves.left.and.right")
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
                    HStack(spacing: 20) {
                        Button(action: { camera.focus() }) {
                            Label("对焦", systemImage: "scope")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.bordered)

                        Button(action: { camera.shoot() }) {
                            Label("快门", systemImage: "camera.circle.fill")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                        .buttonStyle(.borderedProminent)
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
        }
        .navigationViewStyle(.stack)
    }
}

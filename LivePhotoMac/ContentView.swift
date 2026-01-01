import SwiftUI
import Photos
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var message = "请点击按钮选择包含 .livp 的文件夹"
    @State private var successCount = 0
    @State private var failureCount = 0

    var body: some View {
        VStack(spacing: 20) {
            Text(message)
                .multilineTextAlignment(.center)
                .padding()

            Button("选择文件夹并保存") {
                // 打开文件夹选择面板
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                panel.prompt = "选择文件夹"
                if #available(macOS 12.0, *) {
                    panel.allowedContentTypes = [.folder]
                }
                guard panel.runModal() == .OK, let folderURL = panel.url else { return }

                // 请求写权限
                let authHandler: (PHAuthorizationStatus) -> Void = { status in
                    DispatchQueue.main.async {
                        guard status == .authorized || status == .limited else {
                            message = "❌ 相册访问被拒绝"
                            return
                        }
                        // 枚举包
                        do {
                            let items = try FileManager.default.contentsOfDirectory(
                                at: folderURL,
                                includingPropertiesForKeys: nil,
                                options: .skipsHiddenFiles
                            )
                            let packages = items.filter {
                                let ext = $0.pathExtension.lowercased()
                                return ext == "livp" || ext == "zip"
                            }
                            guard !packages.isEmpty else {
                                message = "❌ 该文件夹中没有 .livp 或 .zip 文件"
                                return
                            }
                            // 初始化统计
                            successCount = 0
                            failureCount = 0
                            // 开始递归处理
                            process(packages, at: 0)
                        } catch {
                            message = "❌ 读取文件夹失败：\(error.localizedDescription)"
                        }
                    }
                }
                if #available(macOS 14.0, *) {
                    PHPhotoLibrary.requestAuthorization(for: .addOnly, handler: authHandler)
                } else {
                    PHPhotoLibrary.requestAuthorization(authHandler)
                }
            }
            .padding(.horizontal, 20)
        }
        .frame(width: 450, height: 200)
        .padding()
    }

    /// 递归处理每个包，同时更新 successCount / failureCount
    private func process(_ packages: [URL], at index: Int) {
        guard index < packages.count else {
            // 全部处理完毕，展示统计
            message = "🎉 全部完成：成功 \(successCount) 个，失败 \(failureCount) 个"
            return
        }
        let pkg = packages[index]
        message = "⌛️ 正在处理第 \(index+1)/\(packages.count) 个：\(pkg.lastPathComponent)"

        LivePhotoConverter.convertAndSave(livpURL: pkg) { result in
            DispatchQueue.main.async {
                switch result {
                case .success:
                    successCount += 1
                case .failure:
                    failureCount += 1
                }
                // 继续下一个
                process(packages, at: index + 1)
            }
        }
    }
}

@main
struct LivePhotoMacApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

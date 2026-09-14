import Foundation

/// 应用设置（UserDefaults 持久化）
final class AppSettings: ObservableObject {
    static let outputDirectoryKey = "outputDirectoryPath"

    /// 录制文件输出目录（默认 ~/Movies/MediaRecorder）
    @Published var outputDirectoryURL: URL {
        didSet {
            UserDefaults.standard.set(outputDirectoryURL.path, forKey: Self.outputDirectoryKey)
        }
    }

    init() {
        if let path = UserDefaults.standard.string(forKey: Self.outputDirectoryKey),
           !path.isEmpty {
            outputDirectoryURL = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            outputDirectoryURL = Self.defaultOutputDirectory
        }
    }

    /// 默认输出目录：~/Movies/MediaRecorder
    static var defaultOutputDirectory: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MediaRecorder", isDirectory: true)
    }

    func resetToDefault() {
        outputDirectoryURL = Self.defaultOutputDirectory
    }
}

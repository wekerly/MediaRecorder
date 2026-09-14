import AVFoundation
import CoreGraphics
import Foundation

enum PermissionStatus {
    case granted
    case denied
    case notDetermined
}

/// 统一管理 TCC 权限（屏幕录制 + 麦克风）
final class PermissionManager {
    static let shared = PermissionManager()

    // MARK: - 屏幕录制（ScreenCaptureKit 捕获系统音频同样需要此权限）

    var screenRecordingStatus: PermissionStatus {
        CGPreflightScreenCaptureAccess() ? .granted : .notDetermined
    }

    /// 弹出系统授权引导（用户需在系统设置中手动勾选）
    @discardableResult
    func requestScreenRecording() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    // MARK: - 麦克风

    var micStatus: PermissionStatus {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .denied, .restricted: return .denied
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }

    func requestMicAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }
}

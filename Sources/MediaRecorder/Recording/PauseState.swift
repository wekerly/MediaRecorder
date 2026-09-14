import Foundation
import QuartzCore

/// 暂停状态：线程安全（捕获回调在工作线程，UI 在主线程）
/// 时间调整：暂停期间的时长不写入文件，恢复后时间轴压缩暂停段（连续输出）
final class PauseState {
    private let lock = NSLock()
    private var _isPaused = false
    private var _pauseStart: Double?
    private var _totalPaused: Double = 0

    var isPaused: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isPaused
    }

    func pause() {
        lock.lock()
        defer { lock.unlock() }
        guard !_isPaused else { return }
        _isPaused = true
        _pauseStart = CACurrentMediaTime()
    }

    func resume() {
        lock.lock()
        defer { lock.unlock() }
        guard _isPaused, let start = _pauseStart else { return }
        _totalPaused += CACurrentMediaTime() - start
        _pauseStart = nil
        _isPaused = false
    }

    /// 调整时间戳：暂停中返回 nil（丢弃该样本）；否则返回减去累计暂停时长后的值
    func adjusted(_ seconds: Double) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        if _isPaused { return nil }
        return seconds - _totalPaused
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        _isPaused = false
        _pauseStart = nil
        _totalPaused = 0
    }
}

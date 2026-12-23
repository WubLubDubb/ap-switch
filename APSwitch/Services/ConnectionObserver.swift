import CoreWLAN
import Foundation

/// 监听系统 Wi-Fi 漫游与连接变化事件，合并防抖后通知 UI 刷新
/// 严格只读，绝不主动发起任何断开或关联操作
@MainActor
public final class ConnectionObserver: NSObject {
    private let client: CWWiFiClient
    private let onEvent: @MainActor () -> Void
    private var debounceTask: Task<Void, Never>?
    private var isObserving = false

    public init(client: CWWiFiClient = .shared(), onEvent: @escaping @MainActor () -> Void) {
        self.client = client
        self.onEvent = onEvent
        super.init()
    }

    /// 启动只读事件监听；若某些事件在当前系统受限，仍保留面板打开时主动刷新的兜底
    public func start() {
        guard !isObserving else { return }
        client.delegate = self
        let events: [CWEventType] = [
            .bssidDidChange,
            .ssidDidChange,
            .powerDidChange,
            .linkDidChange
        ]
        for event in events {
            try? client.startMonitoringEvent(with: event)
        }
        isObserving = true
    }

    /// 停止监听并清理防抖任务
    public func stop() {
        guard isObserving else { return }
        debounceTask?.cancel()
        debounceTask = nil
        try? client.stopMonitoringAllEvents()
        client.delegate = nil
        isObserving = false
    }

    /// 合并短时间内的多次底层事件，避免高频重复刷新
    private func scheduleDebouncedNotification() {
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self else { return }
            self.onEvent()
        }
    }
}

extension ConnectionObserver: CWEventDelegate {
    nonisolated public func bssidDidChangeForWiFiInterface(withName interfaceName: String) {
        Task { @MainActor [weak self] in
            self?.scheduleDebouncedNotification()
        }
    }

    nonisolated public func ssidDidChangeForWiFiInterface(withName interfaceName: String) {
        Task { @MainActor [weak self] in
            self?.scheduleDebouncedNotification()
        }
    }

    nonisolated public func powerStateDidChangeForWiFiInterface(withName interfaceName: String) {
        Task { @MainActor [weak self] in
            self?.scheduleDebouncedNotification()
        }
    }

    nonisolated public func linkDidChangeForWiFiInterface(withName interfaceName: String) {
        Task { @MainActor [weak self] in
            self?.scheduleDebouncedNotification()
        }
    }
}

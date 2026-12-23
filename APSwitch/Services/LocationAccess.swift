import AppKit
import CoreLocation
import Foundation

/// 管理 macOS 定位权限，仅用于授权读取当前及附近 Wi-Fi 接入点标识（不启动持续定位）
@MainActor
public final class LocationAccess: NSObject, ObservableObject {
    @Published public private(set) var authorizationState: LocationAuthorizationState

    private let manager: CLLocationManager
    private var onAuthorizationChange: ((LocationAuthorizationState) -> Void)?

    public override init() {
        let manager = CLLocationManager()
        self.manager = manager
        self.authorizationState = Self.mapStatus(manager.authorizationStatus)
        super.init()
        manager.delegate = self
    }

    /// 注册权限变化回调，便于驱动状态刷新
    public func setChangeHandler(_ handler: @escaping (LocationAuthorizationState) -> Void) {
        self.onAuthorizationChange = handler
    }

    /// 主动同步一次当前系统授权状态
    public func refreshStatus() {
        let latest = Self.mapStatus(manager.authorizationStatus)
        if latest != authorizationState {
            authorizationState = latest
            onAuthorizationChange?(latest)
        }
    }

    /// 仅在尚未决定时发起定位授权申请；若已被拒绝则引导至系统设置，避免反复弹窗
    public func requestAuthorizationIfNeeded() {
        let current = Self.mapStatus(manager.authorizationStatus)
        authorizationState = current
        switch current {
        case .notDetermined:
            NSApp.activate(ignoringOtherApps: true)
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            openSystemLocationSettings()
        case .authorized:
            break
        }
    }

    /// 打开系统设置 -> 隐私与安全性 -> 定位服务
    public func openSystemLocationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
            NSWorkspace.shared.open(url)
        }
    }

    private static func mapStatus(_ status: CLAuthorizationStatus) -> LocationAuthorizationState {
        switch status {
        case .notDetermined:
            return .notDetermined
        case .restricted:
            return .restricted
        case .denied:
            return .denied
        case .authorizedAlways, .authorizedWhenInUse:
            return .authorized
        @unknown default:
            return .denied
        }
    }
}

extension LocationAccess: CLLocationManagerDelegate {
    nonisolated public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self else { return }
            let mapped = Self.mapStatus(status)
            if self.authorizationState != mapped {
                self.authorizationState = mapped
                self.onAuthorizationChange?(mapped)
            }
        }
    }
}

import UIKit

/// 全屏方向锁（v1.0.8 起真转方向；v1.0.10 改用 iOS 16 的正式接口）。
///
/// 原版做法（Flutter）：进全屏调 setPreferredOrientations 限定横屏、出全屏
/// 恢复竖屏，并监听 onOrientationChanged。
///
/// v1.0.10 修两处：
/// 1. iOS 16 起 `UIDevice.setValue(_, forKey: "orientation")` 不再可靠地
///    触发界面旋转（部署目标 16.2，全部用户都在 16+）。改为：
///    先让所有 VC（含 fullScreenCover 弹出的）重新问支持方向
///   （setNeedsUpdateOfSupportedInterfaceOrientations），再用
///    `UIWindowScene.requestGeometryUpdate(.iOS(interfaceOrientations:))`
///    请求转到目标方向。方向锁定（控制中心）开着也能转。
/// 2. 设备方向与界面方向的横屏是反的：设备 landscapeLeft（顶部朝左、
///    Home 侧在右）= 界面 landscapeRight。v1.0.9 直接按同名对应，横着拿
///    进全屏或翻面时画面是倒的。
final class OrientationLock {
    static let shared = OrientationLock()

    /// 全屏中：AppDelegate 据此返回 landscape mask。
    private(set) var isFullscreen = false

    var mask: UIInterfaceOrientationMask {
        isFullscreen ? .landscape : .portrait
    }

    private init() {}

    /// 进全屏：mask 切横屏，按设备当前物理方向定横屏朝向（竖着拿/平放
    /// 默认界面 landscapeRight），请求转方向。已在全屏时不重复做。
    func enterFullscreen() {
        guard !isFullscreen else { return }
        isFullscreen = true
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        request(landscapeTarget())
    }

    /// 出全屏：mask 回竖屏，请求转回竖屏。
    func exitFullscreen() {
        guard isFullscreen else { return }
        isFullscreen = false
        request(.portrait)
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
    }

    /// 全屏中跟随设备物理方向翻转；物理方向是竖屏/平放/未知时不动。
    func followPhysicalOrientation() {
        guard isFullscreen else { return }
        switch UIDevice.current.orientation {
        case .landscapeLeft, .landscapeRight:
            request(landscapeTarget())
        default:
            break
        }
    }

    /// 设备方向 → 界面方向（横屏两向是反的）。
    private func landscapeTarget() -> UIInterfaceOrientationMask {
        switch UIDevice.current.orientation {
        case .landscapeLeft: return .landscapeRight
        case .landscapeRight: return .landscapeLeft
        default: return .landscapeRight
        }
    }

    private func request(_ target: UIInterfaceOrientationMask) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first else { return }
        // mask 已变：让整条 VC 链（根 + 层层 presented）重新问支持方向，
        // 否则 requestGeometryUpdate 会按旧 mask 拒绝。
        for window in scene.windows {
            var vc = window.rootViewController
            while let current = vc {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
                vc = current.presentedViewController
            }
        }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { error in
            #if DEBUG
            print("OrientationLock requestGeometryUpdate failed: \(error)")
            #endif
        }
    }
}

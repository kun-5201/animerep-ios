import UIKit

/// 全屏方向锁（v1.0.8：真转方向，替代 v1.0.6/v1.0.7 的软件旋转 ±90°）。
///
/// 原版做法（Flutter）：进全屏调 setPreferredOrientations 限定横屏、出全屏
/// 恢复竖屏，并监听 onOrientationChanged。iOS 等价做法：
/// AppDelegate 的 supportedInterfaceOrientationsFor 按这里的状态返回
/// portrait / landscape，再用 UIDevice.setValue(forKey: "orientation")
/// 强制转方向——方向锁定（控制中心）只锁设备驱动的界面旋转，不锁程序
/// 设置的方向与物理方向上报，所以锁定开着也能进全屏、也能按物理方向翻转。
///
/// 注意：setValue 只在 AppDelegate 的 mask 允许时才生效，所以进全屏先置
/// isFullscreen（mask 变 landscape），再 setValue；出全屏反过来。
/// mask 平时是 portrait：App 除全屏播放外一律竖屏，和原版一致。
final class OrientationLock {
    static let shared = OrientationLock()

    /// 全屏中：AppDelegate 据此返回 landscape mask。
    private(set) var isFullscreen = false

    var mask: UIInterfaceOrientationMask {
        isFullscreen ? .landscape : .portrait
    }

    private init() {}

    /// 进全屏：mask 切横屏，按设备当前物理方向定横屏朝向（横着拿就跟手里
    /// 的方向走；竖着拿/平放默认 landscapeRight），强制转方向。
    /// 已在全屏时不再重复做（begin/end 通知计数要配对）。
    func enterFullscreen() {
        guard !isFullscreen else { return }
        isFullscreen = true
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        rotateToLandscape()
    }

    /// 出全屏：mask 回竖屏，强制转回竖屏。
    func exitFullscreen() {
        guard isFullscreen else { return }
        isFullscreen = false
        UIDevice.current.setValue(
            UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
        UIViewController.attemptRotationToDeviceOrientation()
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
    }

    /// 全屏中跟随设备物理方向翻转（landscapeLeft ↔ landscapeRight）：
    /// 方向锁定只锁界面旋转，不锁物理方向上报，所以锁定开着也能翻。
    /// 物理方向是竖屏/平放/未知时不动（原版全屏也只锁横屏，不回竖屏）。
    func followPhysicalOrientation() {
        guard isFullscreen else { return }
        switch UIDevice.current.orientation {
        case .landscapeLeft, .landscapeRight:
            rotateToLandscape()
        default:
            break
        }
    }

    /// 按当前物理方向转横屏；竖屏/平放/未知时默认 landscapeRight。
    private func rotateToLandscape() {
        let target: UIInterfaceOrientation
        switch UIDevice.current.orientation {
        case .landscapeLeft: target = .landscapeLeft
        case .landscapeRight: target = .landscapeRight
        default: target = .landscapeRight
        }
        UIDevice.current.setValue(target.rawValue, forKey: "orientation")
        UIViewController.attemptRotationToDeviceOrientation()
    }
}

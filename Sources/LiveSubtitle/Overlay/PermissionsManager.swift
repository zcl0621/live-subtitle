import Foundation
import AVFoundation
import CoreGraphics

/// 权限申请:麦克风 + 屏幕录制(后者是 ScreenCaptureKit 采系统声音的前提)。
///
/// 在「开始字幕」时调用,不在 app 启动阶段调用:用到才问是 macOS 惯例,
/// 也免得用户一打开 app 就连弹两个授权框。
/// (曾怀疑启动时同时请求两项权限会让 `MenuBarExtra` 图标消失,后已证伪,见 docs/architecture.md。)
@MainActor
enum PermissionsManager {
    /// 在真正要用权限时调用(点「开始字幕」)。非阻塞:两项各自异步触发系统授权框,忽略结果。
    static func requestAll() {
        // ① 麦克风:只在「未决」时请求。已授权/已拒绝时 requestAccess 本就不弹框,
        // 显式跳过是为了让「到底是谁在弹权限框」这件事在代码上一目了然
        // —— 2026-08-15 排查「每次启动弹很多次」时,分不清请求来源是最大的障碍。
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        }

        // ② 屏幕录制(系统音频采集依赖此授权)。
        // 仅在尚未授权时触发系统授权引导。CGRequestScreenCaptureAccess 是同步阻塞的
        // C API,放到后台队列执行以免阻塞主线程弹窗时机;它只触发 TCC,无需回主线程更新 UI。
        if CGPreflightScreenCaptureAccess() == false {
            DispatchQueue.global().async {
                _ = CGRequestScreenCaptureAccess()
            }
        }
    }

    /// **只**要麦克风,不碰屏幕录制 —— 设置页录声纹用。
    /// 单独一条而不是复用 `requestAll()`:那条会连带拉起屏幕录制授权,
    /// 而录声纹跟屏幕录制毫无关系,凭空多弹一个吓人的授权框;
    /// 且上面那条注释记的「两个 TCC 流程同时拉起」的坑正是要躲开的。
    ///
    /// 返回是否已授权。已被拒绝时返回 false —— 系统不会再弹框,调用方必须给出
    /// 「去系统设置里勾」的可操作提示,而不是干等一个永远不来的授权。
    static func requestMicrophone() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .audio)
        default: false      // .denied / .restricted,以及将来新增的状态
        }
    }
}

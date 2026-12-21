import AppKit
import SwiftUI

/// 助手窗的 NSPanel。和字幕浮窗分开管:两者各自开关、各自记位置,互不重建。
@MainActor
final class AssistantPanelController {
    private var panel: NSPanel?
    private var observers: [NSObjectProtocol] = []
    private let defaults = UserDefaults.standard
    private var active = false
    /// 观察代次,作用同 OverlayController.generation:hide 之后旧回调失效。
    private var generation = 0

    var isShown: Bool { panel != nil }

    func show(store: SubtitleStore, assistant: MeetingAssistant) {
        guard panel == nil else { return }
        active = true
        generation &+= 1
        let w = defaults.object(forKey: "ls.assistW") as? Double ?? 380
        let h = defaults.object(forKey: "ls.assistH") as? Double ?? 520
        let host = NSHostingView(rootView: AssistantView(store: store, assistant: assistant))
        host.frame = NSRect(x: 0, y: 0, width: w, height: h)
        host.autoresizingMask = [.width, .height]
        // 能成 key:里面的文字要能选中复制。仍是 nonactivating,点它不把整个 app 拉到前台。
        let p = KeyablePanel(contentRect: host.frame, styleMask: [.nonactivatingPanel, .borderless, .resizable],
                             backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.minSize = NSSize(width: 280, height: 200)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = host
        p.level = store.pinned ? .screenSaver : .floating
        if let x = defaults.object(forKey: "ls.assistX") as? Double,
           let y = defaults.object(forKey: "ls.assistY") as? Double {
            p.setFrameOrigin(NSPoint(x: x, y: y))
        } else if let f = NSScreen.main?.visibleFrame {
            // 默认放右上角,避开右下角的小窗和底部的字幕条
            p.setFrameOrigin(NSPoint(x: f.maxX - w - 20, y: f.maxY - h - 20))
        }
        PanelPlacement.clampToScreen(p)
        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification, object: p, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let o = self.panel?.frame.origin else { return }
                self.defaults.set(Double(o.x), forKey: "ls.assistX")
                self.defaults.set(Double(o.y), forKey: "ls.assistY")
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification, object: p, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let s = self.panel?.frame.size else { return }
                self.defaults.set(Double(s.width), forKey: "ls.assistW")
                self.defaults.set(Double(s.height), forKey: "ls.assistH")
            }
        })
        p.orderFrontRegardless()
        panel = p
        observePin(store)
    }

    func hide() {
        active = false
        generation &+= 1
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        panel?.orderOut(nil)
        panel = nil
    }

    /// Pin 跟字幕浮窗一致:开着就用 .screenSaver 层级。
    private func observePin(_ store: SubtitleStore) {
        guard active else { return }
        let gen = generation
        withObservationTracking {
            _ = store.pinned
        } onChange: {
            Task { @MainActor in
                guard self.active, gen == self.generation else { return }
                self.panel?.level = store.pinned ? .screenSaver : .floating
                self.observePin(store)
            }
        }
    }
}

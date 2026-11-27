import SwiftUI
import AppKit

// MARK: - 原生 macOS 系统级毛玻璃 (真正对桌面背景进行物理透射和高斯模糊)
struct VisualEffectBlur: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .popover
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var state: NSVisualEffectView.State = .active

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = state
    }
}

// MARK: - 100% 绝对生效的系统级鼠标手型光标注入器 (AppKit 原生 CursorRect，杜绝丢帧与失效)
struct PointingHandCursorView: NSViewRepresentable {
    func makeNSView(context: Context) -> PointingHandNSView {
        let view = PointingHandNSView()
        return view
    }
    
    func updateNSView(_ nsView: PointingHandNSView, context: Context) {
        nsView.window?.invalidateCursorRects(for: nsView)
    }
}

class PointingHandNSView: NSView {
    override func resetCursorRects() {
        discardCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }
    
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.invalidateCursorRects(for: self)
    }
    
    // 允许事件穿透到底层 SwiftUI 按钮与手势
    override func hitTest(_ point: NSPoint) -> NSView? {
        return nil
    }
}

// MARK: - 鼠标手型修饰器 (双保险机制：原生 CursorRect + onHover 即时响应)
struct PointingHandModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .overlay(PointingHandCursorView())
            .onHover { inside in
                if inside {
                    NSCursor.pointingHand.set()
                } else {
                    NSCursor.arrow.set()
                }
            }
    }
}

extension View {
    func pointingHand() -> some View {
        self.modifier(PointingHandModifier())
    }
}

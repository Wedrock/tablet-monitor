import AppKit
import ApplicationServices
import CoreGraphics

/// Transforma os toques do tablet em eventos de mouse no Mac.
/// Precisa da permissão de Acessibilidade.
final class InputInjector {
    private let source = CGEventSource(stateID: .hidSystemState)
    private var buttonDown = false
    private var lastClickTime: TimeInterval = 0
    private var lastClickPoint = CGPoint.zero
    private var clickCount = 1
    private var scrollRemainderX: CGFloat = 0
    private var scrollRemainderY: CGFloat = 0
    private let lock = NSLock()
    private var target: CGDirectDisplayID?

    /// Monitor onde os toques caem (nil = o principal).
    var displayID: CGDirectDisplayID? {
        get { lock.lock(); defer { lock.unlock() }; return target }
        set { lock.lock(); target = newValue; lock.unlock() }
    }

    private var bounds: CGRect { CGDisplayBounds(displayID ?? CGMainDisplayID()) }

    static func isTrusted(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
    }

    func handle(type: UInt8, a: Float, b: Float) {
        switch type {
        case 0x10: // mover / arrastar
            let p = point(a, b)
            post(buttonDown ? .leftMouseDragged : .mouseMoved, at: p, button: .left)
        case 0x11: // botão esquerdo pressionado
            buttonDown = true
            post(.leftMouseDown, at: point(a, b), button: .left, clickState: 1)
        case 0x12: // botão esquerdo solto
            buttonDown = false
            post(.leftMouseUp, at: point(a, b), button: .left, clickState: 1)
        case 0x13: // clique (duplo clique se vier rápido)
            let p = point(a, b)
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastClickTime < NSEvent.doubleClickInterval && hypot(p.x - lastClickPoint.x, p.y - lastClickPoint.y) < 12 {
                clickCount += 1
            } else {
                clickCount = 1
            }
            lastClickTime = now
            lastClickPoint = p
            post(.mouseMoved, at: p, button: .left)
            post(.leftMouseDown, at: p, button: .left, clickState: Int64(clickCount))
            post(.leftMouseUp, at: p, button: .left, clickState: Int64(clickCount))
        case 0x14: // clique direito
            let p = point(a, b)
            post(.mouseMoved, at: p, button: .right)
            post(.rightMouseDown, at: p, button: .right, clickState: 1)
            post(.rightMouseUp, at: p, button: .right, clickState: 1)
        case 0x15: // rolagem com dois dedos (fração da tela)
            let bounds = self.bounds
            let dx = CGFloat(a) * bounds.width + scrollRemainderX
            let dy = CGFloat(b) * bounds.height + scrollRemainderY
            let ix = dx.rounded(.towardZero), iy = dy.rounded(.towardZero)
            scrollRemainderX = dx - ix
            scrollRemainderY = dy - iy
            guard ix != 0 || iy != 0 else { return }
            CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                    wheel1: Int32(iy), wheel2: Int32(ix), wheel3: 0)?.post(tap: .cghidEventTap)
        default:
            break
        }
    }

    private func point(_ nx: Float, _ ny: Float) -> CGPoint {
        let bounds = self.bounds
        let x = CGFloat(min(max(nx, 0), 1)), y = CGFloat(min(max(ny, 0), 1))
        return CGPoint(x: bounds.minX + x * (bounds.width - 1), y: bounds.minY + y * (bounds.height - 1))
    }

    private func post(_ type: CGEventType, at point: CGPoint, button: CGMouseButton, clickState: Int64? = nil) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        else { return }
        if let clickState { event.setIntegerValueField(.mouseEventClickState, value: clickState) }
        event.post(tap: .cghidEventTap)
    }
}

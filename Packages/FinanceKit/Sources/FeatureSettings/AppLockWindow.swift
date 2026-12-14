#if os(iOS)
import Observation
import SwiftUI
import UIKit

/// Получаем сцену именно этого TabView. Отдельное окно перекрывает и вложенные sheet,
/// не закрывая их и не пересоздавая формы с незавершённым вводом.
struct AppLockWindow: UIViewRepresentable {
    let lock: AppLock

    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Anchor, context: Context) {
        guard view.lock !== lock else { return }
        view.lock = lock
        view.observeLock()
    }

    static func dismantleUIView(_ view: Anchor, coordinator: ()) {
        view.lock = nil
        view.detach()
    }

    final class Anchor: UIView {
        weak var lock: AppLock?
        private weak var scene: UIWindowScene?
        private var cover: UIWindow?
        private weak var previousKeyWindow: UIWindow?
        private var protectedWindows: [WindowState] = []

        override func didMoveToWindow() {
            super.didMoveToWindow()
            // При полноэкранном показе UIKit может временно убрать корневое представление из окна.
            guard let scene = window?.windowScene, scene !== self.scene else { return }
            detach()
            self.scene = scene
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(deactivate), name: UIScene.willDeactivateNotification, object: scene)
            center.addObserver(self, selector: #selector(background), name: UIScene.didEnterBackgroundNotification, object: scene)
            center.addObserver(self, selector: #selector(activate), name: UIScene.didActivateNotification, object: scene)
            for name in [UIWindow.didBecomeVisibleNotification, UIWindow.didBecomeKeyNotification] {
                center.addObserver(self, selector: #selector(windowShown), name: name, object: nil)
            }

            // При холодном запуске закрываем окно сразу. Сцена могла стать активной до подписки.
            setCovered(lock?.shouldCover == true)
            Task { [weak self] in
                if self?.scene?.activationState == .foregroundActive { self?.activate() }
            }
        }

        func detach() {
            NotificationCenter.default.removeObserver(self)
            setCovered(false)
            scene = nil
        }

        @objc private func deactivate() { transition(to: .inactive) }
        @objc private func background() { transition(to: .background) }
        @objc private func activate() { transition(to: .active) }

        private func transition(to phase: ScenePhase) {
            guard let lock else { return }
            let requestUnlock = lock.sceneDidChange(to: phase)
            // До системного снимка сцены не ждём очередной перерисовки SwiftUI.
            setCovered(lock.shouldCover)
            if requestUnlock { Task { await lock.unlock() } }
        }

        // Форма может закрыть корневое представление целиком. После подтверждения
        // снимаем защиту независимо от перерисовки TabView.
        func observeLock() {
            guard let lock else { return }
            let covered = withObservationTracking {
                lock.shouldCover
            } onChange: { [weak self, weak lock] in
                Task { @MainActor in
                    guard let self, self.lock === lock else { return }
                    self.observeLock()
                }
            }
            setCovered(covered)
        }

        private func setCovered(_ covered: Bool) {
            if covered {
                guard cover == nil, let scene, let lock else { return }
                let shield = UIWindow(windowScene: scene)
                cover = shield
                previousKeyWindow = scene.keyWindow
                shield.windowLevel = .alert + 1
                shield.backgroundColor = .systemBackground
                shield.overrideUserInterfaceStyle = window?.traitCollection.userInterfaceStyle ?? .unspecified
                shield.rootViewController = UIHostingController(rootView: LockCover(lock: lock))
                shield.accessibilityViewIsModal = true
                for other in scene.windows where other !== shield && !other.isHidden { protect(other) }
                shield.makeKeyAndVisible()
            } else {
                guard let cover else { return }
                self.cover = nil
                for state in protectedWindows { state.restore() }
                protectedWindows.removeAll()
                cover.isHidden = true
                if let previousKeyWindow, previousKeyWindow.windowScene === scene, !previousKeyWindow.isHidden {
                    previousKeyWindow.makeKey()
                } else {
                    window?.makeKey()
                }
                previousKeyWindow = nil
            }
            UIAccessibility.post(notification: .screenChanged, argument: nil)
        }

        @objc private func windowShown(_ notification: Notification) {
            guard let cover, let other = notification.object as? UIWindow,
                  other.windowScene === scene, other !== cover else { return }
            protect(other)
            if other.isKeyWindow { cover.makeKey() }
        }

        private func protect(_ other: UIWindow) {
            if let cover, other.windowLevel >= cover.windowLevel {
                cover.windowLevel = other.windowLevel + 1
            }
            if !protectedWindows.contains(where: { $0.window === other }) {
                protectedWindows.append(WindowState(window: other))
            }
            other.endEditing(true)
            other.isUserInteractionEnabled = false
            other.accessibilityElementsHidden = true
        }

        @MainActor
        private struct WindowState {
            weak var window: UIWindow?
            let interactive: Bool
            let hidden: Bool

            init(window: UIWindow) {
                self.window = window
                interactive = window.isUserInteractionEnabled
                hidden = window.accessibilityElementsHidden
            }

            func restore() {
                window?.isUserInteractionEnabled = interactive
                window?.accessibilityElementsHidden = hidden
            }
        }
    }
}
#endif

// ContentView.swift
import SwiftUI
import UniformTypeIdentifiers
import AVFoundation
import CoreImage
import UIKit
import UIKit.UIGestureRecognizerSubclass

enum TopVCNavigator {
    static func topMostViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let keyWindow = scenes.flatMap { $0.windows }.first(where: { $0.isKeyWindow })
            ?? scenes.flatMap { $0.windows }.first
        var top = keyWindow?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}

// MARK: - 跨页面共享界面状态
final class MainTabUIState: ObservableObject {
    static let shared = MainTabUIState()

    @Published var selectedTab: Int = 0
    @Published var scrollToTopTick: Int = 0
    var scrollToTopTargetTab: Int = 0

    func requestScrollToTop(tab: Int) {
        scrollToTopTargetTab = tab
        scrollToTopTick &+= 1
    }

    @Published var isSwipingPeerRow: Bool = false
    @Published var swipedPeerId: String?

    @Published var ipInput: String = ""
    @Published var codeInput: String = ""
    @Published var focusCodeField: Bool = false
    @Published var showFilePicker: Bool = false
    @Published var showTargetSheet: Bool = false
    @Published var showZoomedQr: Bool = false
    @Published var hasCheckedLcOnLaunch: Bool = false
    @Published var pendingUrls: [URL] = []
    @Published var pendingClip: String?
    @Published var selectedTargetIds: Set<String> = []

    // 已连接设备时点击“填入”的临时编辑覆盖状态
    @Published var isTempFillOverride: Bool = false
    var savedLockedIp: String = ""
    var savedLockedCode: String = ""

    // 设置页：监听端口号
    @Published var portInput: String = ""
    @Published var portStatusText: String?
    @Published var portStatusIsError: Bool = false

    // 记录“连接”与“保存”按钮的全局屏幕区域，防止失焦监听抢先重置正在提交的输入
    var connectButtonGlobalFrame: CGRect = .zero
    var savePortButtonGlobalFrame: CGRect = .zero

    func dismissKeyboardAndCancelTempOverride(revertPort: Bool = true) {
        if focusCodeField {
            focusCodeField = false
        }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        if swipedPeerId != nil {
            swipedPeerId = nil
        }
        if isTempFillOverride {
            isTempFillOverride = false
            ipInput = savedLockedIp
            codeInput = savedLockedCode
        }
        if revertPort {
            let currentPortStr = String(TransferManager.shared.listenPort)
            if portInput != currentPortStr {
                portInput = currentPortStr
            }
        }
    }
}

// 标签页内容区点击空白收起键盘与还原未保存输入监听器（仅作用于标签页内部，不拦截任何弹窗/选择器）
private final class TabContentInputDismissRecognizer: UIGestureRecognizer {
    var onShouldDismiss: (() -> Void)?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        requiresExclusiveTouchType = false
    }

    private func isTouchInsideTextFieldOrSwipeCard(_ view: UIView?) -> Bool {
        var cur = view
        while let v = cur {
            if v is UITextField || v is UITextView || v is SwipeCardContainerView {
                return true
            }
            cur = v.superview
        }
        return false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard let touch = touches.first else {
            state = .failed
            return
        }
        if isTouchInsideTextFieldOrSwipeCard(touch.view) {
            state = .failed
            return
        }
        let globalPt = touch.location(in: nil)
        let uiState = MainTabUIState.shared
        if (!uiState.connectButtonGlobalFrame.isEmpty && uiState.connectButtonGlobalFrame.contains(globalPt)) ||
           (!uiState.savePortButtonGlobalFrame.isEmpty && uiState.savePortButtonGlobalFrame.contains(globalPt)) {
            state = .failed
            return
        }
        onShouldDismiss?()
        state = .failed
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
}

// MARK: - 原生 UITabBarController + 硬件级交互式左右滑动切页引擎
private final class SlideTabTransitionAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    let isMovingRight: Bool
    let isInteractive: Bool
    weak var tabBarController: UITabBarController?
    weak var fromViewController: UIViewController?
    weak var toViewController: UIViewController?
    var onTransitionFinished: ((Bool) -> Void)?

    init(isMovingRight: Bool, isInteractive: Bool) {
        self.isMovingRight = isMovingRight
        self.isInteractive = isInteractive
    }

    func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval {
        return 0.22
    }

    func animateTransition(using transitionContext: UIViewControllerContextTransitioning) {
        guard let fromView = transitionContext.view(forKey: .from),
              let toView = transitionContext.view(forKey: .to) else {
            transitionContext.completeTransition(false)
            onTransitionFinished?(false)
            return
        }

        let container = transitionContext.containerView
        let width = container.bounds.width
        let offset = isMovingRight ? width : -width

        UIView.performWithoutAnimation {
            fromView.transform = .identity
            toView.transform = .identity
            fromView.frame = container.bounds
            toView.frame = container.bounds
            if toView.superview !== container {
                container.addSubview(toView)
            }
            toView.setNeedsLayout()
            toView.layoutIfNeeded()
            toView.transform = CGAffineTransform(translationX: offset, y: 0)
        }

        let duration = transitionDuration(using: transitionContext)
        let options: UIView.AnimationOptions = isInteractive ? [.curveLinear] : [.curveEaseOut]

        UIView.animate(withDuration: duration, delay: 0, options: options, animations: {
            fromView.transform = CGAffineTransform(translationX: -offset, y: 0)
            toView.transform = .identity
        }, completion: { _ in
            let cancelled = transitionContext.transitionWasCancelled
            fromView.transform = .identity
            toView.transform = .identity

            let currentSelected = self.tabBarController?.selectedViewController
            if cancelled {
                if let toVC = self.toViewController, currentSelected !== toVC {
                    toView.removeFromSuperview()
                }
            } else {
                if let fromVC = self.fromViewController, currentSelected !== fromVC {
                    fromView.removeFromSuperview()
                }
            }

            transitionContext.completeTransition(!cancelled)

            if let activeView = self.tabBarController?.selectedViewController?.view {
                activeView.transform = .identity
                activeView.isHidden = false
                activeView.alpha = 1.0
                if activeView.window == nil,
                   let transitionView = self.tabBarController?.view.subviews.first(where: { !($0 is UITabBar) }) {
                    activeView.frame = transitionView.bounds
                    transitionView.addSubview(activeView)
                }
            }
            self.onTransitionFinished?(!cancelled)
        })
    }
}

// MARK: - 原生 UITabBarController + 可随时打断的跟手左右滑动切页引擎
private final class AboveTabBarPanGestureRecognizer: UIPanGestureRecognizer {
    weak var excludedBottomBar: UIView?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let touch = touches.first,
           let rootView = self.view,
           let bar = excludedBottomBar,
           !bar.isHidden {
            let ptInRoot = touch.location(in: rootView)
            let barTopY = bar.convert(bar.bounds, to: rootView).minY - 4.0
            // 从导航栏顶部边缘直到屏幕最底端（含底部安全区），空白翻页手势直接失效，仅由导航栏手势响应
            if ptInRoot.y >= barTopY {
                state = .failed
                return
            }
        }
        super.touchesBegan(touches, with: event)
    }
}

private final class NativeMainTabBarController: UITabBarController, UITabBarControllerDelegate, UIGestureRecognizerDelegate {
    private let pagesContainerView = UIView()
    private var pageVCs: [UIViewController] = []
    private(set) var currentTab: Int = 0
    private var currentVisualOffset: CGFloat = 0
    private var activeSlideAnimator: UIViewPropertyAnimator?

    private var isInteractivePanning = false
    private var panBaseOffset: CGFloat = 0
    private var panStartIdx = 0

    private var isTabBarPanning = false
    private var tabBarPanOutOfBounds = false
    private var tabBarPanStartIdx = 0
    private var lastSameTabTapIndex: Int = -1
    private var lastSameTabTapUptime: TimeInterval = 0
    private weak var customTabBarPanRecognizer: UIPanGestureRecognizer?
    private weak var tabBarBoundsWatcherRecognizer: UIPanGestureRecognizer?
    private var appearedTabIndex: Int = -1

    private func syncChildAppearance(to newIndex: Int) {
        guard newIndex >= 0, newIndex < pageVCs.count, appearedTabIndex != newIndex else { return }
        let oldIndex = appearedTabIndex
        appearedTabIndex = newIndex
        if oldIndex >= 0, oldIndex < pageVCs.count {
            let oldVC = pageVCs[oldIndex]
            oldVC.beginAppearanceTransition(false, animated: false)
            oldVC.endAppearanceTransition()
        }
        let newVC = pageVCs[newIndex]
        newVC.beginAppearanceTransition(true, animated: false)
        newVC.endAppearanceTransition()
        newVC.view.setNeedsLayout()
        newVC.view.layoutIfNeeded()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        syncChildAppearance(to: currentTab)
    }

    func isTabBarGestureActive() -> Bool {
        if isTabBarPanning { return true }
        for gr in tabBar.gestureRecognizers ?? [] {
            if gr.state == .began || gr.state == .changed {
                return true
            }
        }
        return false
    }

    var isTransitioningTab: Bool {
        return isInteractivePanning || (activeSlideAnimator?.isRunning == true)
    }

    private lazy var tabInputDismissRecognizer: TabContentInputDismissRecognizer = {
        let gr = TabContentInputDismissRecognizer(target: nil, action: nil)
        gr.onShouldDismiss = {
            MainTabUIState.shared.dismissKeyboardAndCancelTempOverride()
        }
        return gr
    }()

    private lazy var pagePanRecognizer: AboveTabBarPanGestureRecognizer = {
        let gr = AboveTabBarPanGestureRecognizer(target: self, action: #selector(handlePagePan(_:)))
        gr.delegate = self
        gr.cancelsTouchesInView = true
        return gr
    }()

    // 任意页面上下滚动或左右滑动开始时，立即关闭键盘并还原未保存输入框
    private lazy var scrollDismissPanRecognizer: UIPanGestureRecognizer = {
        let gr = UIPanGestureRecognizer(target: self, action: #selector(handleScrollDismissPan(_:)))
        gr.delegate = self
        gr.cancelsTouchesInView = false
        gr.delaysTouchesBegan = false
        gr.delaysTouchesEnded = false
        return gr
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        delegate = self

        pagesContainerView.backgroundColor = .systemBackground
        pagesContainerView.clipsToBounds = true
        view.addSubview(pagesContainerView)

        let homeVC = UIHostingController(rootView: HomeTabView())
        let filesVC = UIHostingController(rootView: FilesTabView())
        let historyVC = UIHostingController(rootView: HistoryTabView())
        let settingsVC = UIHostingController(rootView: SettingsTabView())
        pageVCs = [homeVC, filesVC, historyVC, settingsVC]

        for vc in pageVCs {
            addChild(vc)
            vc.view.backgroundColor = .clear
            pagesContainerView.addSubview(vc.view)
            vc.didMove(toParent: self)
        }

        let tabSpecs: [(String, String, String, Int)] = [
            ("主页", "house", "house.fill", 0),
            ("文件", "folder", "folder.fill", 1),
            ("历史", "clock.arrow.circlepath", "clock.arrow.circlepath", 2),
            ("设置", "gearshape", "gearshape.fill", 3)
        ]
        viewControllers = tabSpecs.map { title, img, selImg, tag in
            let dummy = UIViewController()
            dummy.view.backgroundColor = .clear
            dummy.view.isUserInteractionEnabled = false
            dummy.tabBarItem = UITabBarItem(
                title: title,
                image: UIImage(systemName: img),
                selectedImage: UIImage(systemName: selImg)
            )
            dummy.tabBarItem.tag = tag
            return dummy
        }

        let appearance = UITabBarAppearance()
        appearance.configureWithDefaultBackground()
        tabBar.standardAppearance = appearance
        if #available(iOS 15.0, *) {
            tabBar.scrollEdgeAppearance = appearance
        }

        let initialTab = min(max(MainTabUIState.shared.selectedTab, 0), pageVCs.count - 1)
        currentTab = initialTab
        selectedIndex = initialTab

        pagePanRecognizer.excludedBottomBar = tabBar
        view.addGestureRecognizer(pagePanRecognizer)
        view.addGestureRecognizer(scrollDismissPanRecognizer)
        view.addGestureRecognizer(tabInputDismissRecognizer)

        if #unavailable(iOS 26.0) {
            let barPan = UIPanGestureRecognizer(target: self, action: #selector(handleTabBarPan(_:)))
            barPan.cancelsTouchesInView = false
            barPan.delegate = self
            tabBar.addGestureRecognizer(barPan)
            customTabBarPanRecognizer = barPan
        } else {
            let watcher = UIPanGestureRecognizer(target: self, action: #selector(handleSystemTabBarBoundsWatch(_:)))
            watcher.cancelsTouchesInView = false
            watcher.delaysTouchesBegan = false
            watcher.delaysTouchesEnded = false
            watcher.delegate = self
            tabBar.addGestureRecognizer(watcher)
            tabBarBoundsWatcherRecognizer = watcher
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if pagesContainerView.superview === view {
            view.insertSubview(pagesContainerView, belowSubview: tabBar)
        }
        pagesContainerView.frame = view.bounds
        let size = pagesContainerView.bounds.size
        guard size.width > 0, size.height > 0 else { return }

        let bottomInset = max(0, view.bounds.height - tabBar.frame.minY - view.safeAreaInsets.bottom)
        for vc in pageVCs {
            if abs(vc.additionalSafeAreaInsets.bottom - bottomInset) > 0.5 {
                vc.additionalSafeAreaInsets.bottom = bottomInset
            }
            if vc.view.transform != .identity {
                vc.view.transform = .identity
            }
            vc.view.bounds = CGRect(origin: .zero, size: size)
        }
        applyPageTransforms(offsetPx: currentPresentationOffset())
    }

    private func currentPresentationOffset() -> CGFloat {
        let w = pagesContainerView.bounds.width
        if activeSlideAnimator?.isRunning == true,
           w > 0,
           currentTab >= 0,
           currentTab < pageVCs.count,
           let pres = pageVCs[currentTab].view.layer.presentation() {
            return pres.position.x - w * 0.5
        }
        return currentVisualOffset
    }

    private func applyPageTransforms(offsetPx: CGFloat) {
        currentVisualOffset = offsetPx
        let size = pagesContainerView.bounds.size
        let w = size.width
        guard w > 0, size.height > 0 else { return }
        for (i, vc) in pageVCs.enumerated() {
            let tx = CGFloat(i - currentTab) * w + offsetPx
            vc.view.center = CGPoint(x: w * 0.5 + tx, y: size.height * 0.5)
        }
    }

    func switchToPage(_ targetIndex: Int, animated: Bool = true) {
        let count = pageVCs.count
        guard count > 0 else { return }
        let clamped = min(max(targetIndex, 0), count - 1)
        let w = pagesContainerView.bounds.width

        // 读取当前屏幕真实渲染位置并立即打断未完成的旧动画，实现反向滑动瞬间跟手衔接
        let liveOffset = currentPresentationOffset()
        activeSlideAnimator?.stopAnimation(true)
        activeSlideAnimator = nil

        let oldTab = currentTab
        let startVisualOffset = liveOffset + CGFloat(clamped - oldTab) * w
        currentTab = clamped
        syncChildAppearance(to: clamped)

        if selectedIndex != clamped {
            selectedIndex = clamped
        }
        if MainTabUIState.shared.selectedTab != clamped {
            MainTabUIState.shared.selectedTab = clamped
        }
        MainTabUIState.shared.dismissKeyboardAndCancelTempOverride()

        if !animated || w <= 0 {
            applyPageTransforms(offsetPx: 0)
            return
        }

        applyPageTransforms(offsetPx: startVisualOffset)
        let animator = UIViewPropertyAnimator(duration: 0.22, curve: .easeOut) { [weak self] in
            self?.applyPageTransforms(offsetPx: 0)
        }
        animator.addCompletion { [weak self] pos in
            guard let self = self else { return }
            if pos == .end {
                self.currentVisualOffset = 0
                self.activeSlideAnimator = nil
            }
        }
        activeSlideAnimator = animator
        animator.startAnimation()
    }

    func tabBarController(_ tabBarController: UITabBarController, shouldSelect viewController: UIViewController) -> Bool {
        let targetIdx = viewController.tabBarItem.tag
        if tabBarPanOutOfBounds {
            return false
        }
        if targetIdx == currentTab {
            let now = ProcessInfo.processInfo.systemUptime
            if lastSameTabTapIndex == targetIdx && (now - lastSameTabTapUptime) <= 0.20 {
                lastSameTabTapIndex = -1
                lastSameTabTapUptime = 0
                MainTabUIState.shared.requestScrollToTop(tab: targetIdx)
            } else {
                lastSameTabTapIndex = targetIdx
                lastSameTabTapUptime = now
            }
            return true
        }
        if isInteractivePanning {
            return false
        }
        lastSameTabTapIndex = -1
        lastSameTabTapUptime = 0
        switchToPage(targetIdx, animated: true)
        return true
    }

    func tabBarController(_ tabBarController: UITabBarController, didSelect viewController: UIViewController) {
        let idx = tabBarController.selectedIndex
        if idx != currentTab && !tabBarPanOutOfBounds {
            switchToPage(idx, animated: true)
        }
    }

    private func isPointInsideSwipeCard(_ pointInRoot: CGPoint) -> Bool {
        var cur: UIView? = view.hitTest(pointInRoot, with: nil)
        while let v = cur {
            if v is SwipeCardContainerView {
                return true
            }
            cur = v.superview
        }
        return false
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === scrollDismissPanRecognizer {
            return true
        }
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        let v = pan.velocity(in: pan.view)
        guard abs(v.x) > abs(v.y) * 1.35 else { return false }

        if pan === pagePanRecognizer {
            guard !isTabBarGestureActive() else { return false }
            let uiState = MainTabUIState.shared
            if uiState.isSwipingPeerRow || uiState.swipedPeerId != nil {
                return false
            }
            let loc = pan.location(in: view)
            let tabBarTopY = tabBar.convert(tabBar.bounds, to: view).minY
            if loc.y >= tabBarTopY || isPointInsideSwipeCard(loc) {
                return false
            }
            let count = pageVCs.count
            if currentTab == 0 && v.x > 0 && currentPresentationOffset() >= 0 { return false }
            if currentTab == count - 1 && v.x < 0 && currentPresentationOffset() <= 0 { return false }
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === scrollDismissPanRecognizer || otherGestureRecognizer === scrollDismissPanRecognizer {
            return true
        }
        if gestureRecognizer === tabBarBoundsWatcherRecognizer || otherGestureRecognizer === tabBarBoundsWatcherRecognizer {
            return true
        }
        return false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === pagePanRecognizer {
            if otherGestureRecognizer.view is SwipeCardContainerView {
                return true
            }
            if let otherView = otherGestureRecognizer.view,
               otherView === tabBar || otherView.isDescendant(of: tabBar) {
                return true
            }
        }
        return false
    }

    @objc private func handleSystemTabBarBoundsWatch(_ gr: UIPanGestureRecognizer) {
        switch gr.state {
        case .began:
            isTabBarPanning = true
            tabBarPanOutOfBounds = false
            MainTabUIState.shared.dismissKeyboardAndCancelTempOverride()
        case .changed:
            let pt = gr.location(in: tabBar)
            if !tabBarPanOutOfBounds && (pt.y < 0 || pt.y > tabBar.bounds.height) {
                tabBarPanOutOfBounds = true
                isTabBarPanning = false
                for sysGr in tabBar.gestureRecognizers ?? [] where sysGr !== gr {
                    if sysGr.state == .began || sysGr.state == .changed {
                        sysGr.isEnabled = false
                        sysGr.isEnabled = true
                    }
                }
            }
        case .ended, .cancelled, .failed:
            isTabBarPanning = false
            tabBarPanOutOfBounds = false
        default:
            break
        }
    }

    @objc private func handleTabBarPan(_ gr: UIPanGestureRecognizer) {
        let count = pageVCs.count
        guard count > 0, tabBar.bounds.width > 0 else { return }
        switch gr.state {
        case .began:
            isTabBarPanning = true
            tabBarPanOutOfBounds = false
            MainTabUIState.shared.dismissKeyboardAndCancelTempOverride()
            tabBarPanStartIdx = currentTab
        case .changed:
            guard isTabBarPanning, !tabBarPanOutOfBounds else { return }
            let pt = gr.location(in: tabBar)
            // 手指滑出导航栏区域（进入上方空白区域或下方越界）后，立即停止响应导航栏滑动手势
            if pt.y < 0 || pt.y > tabBar.bounds.height {
                isTabBarPanning = false
                tabBarPanOutOfBounds = true
                return
            }
            let slotW = tabBar.bounds.width / CGFloat(count)
            let rawIdx = min(max(Int(pt.x / slotW), 0), count - 1)
            // 仅在分割线极窄边界处保留 6% 防抖死区，手指滑入相邻按钮立即打断旧动画并切向新方向
            let targetIdx: Int
            if rawIdx != currentTab {
                let slotCenter = (CGFloat(rawIdx) + 0.5) * slotW
                targetIdx = (abs(pt.x - slotCenter) <= slotW * 0.44) ? rawIdx : currentTab
            } else {
                targetIdx = currentTab
            }
            if targetIdx != currentTab {
                switchToPage(targetIdx, animated: true)
            }
        case .ended, .cancelled, .failed:
            let wasOutOfBounds = tabBarPanOutOfBounds
            isTabBarPanning = false
            tabBarPanOutOfBounds = false
            if !wasOutOfBounds && gr.state == .ended && currentTab == tabBarPanStartIdx {
                let dx = gr.translation(in: tabBar).x
                if abs(dx) > 24 {
                    let next = dx < 0 ? min(currentTab + 1, count - 1) : max(currentTab - 1, 0)
                    if next != currentTab {
                        switchToPage(next, animated: true)
                    }
                }
            }
        default:
            break
        }
    }

    @objc private func handleScrollDismissPan(_ gr: UIPanGestureRecognizer) {
        if gr.state == .began {
            MainTabUIState.shared.dismissKeyboardAndCancelTempOverride()
        }
    }

    @objc private func handlePagePan(_ gr: UIPanGestureRecognizer) {
        let width = max(pagesContainerView.bounds.width, 1)
        let tx = gr.translation(in: view).x
        let vx = gr.velocity(in: view).x
        let count = pageVCs.count

        switch gr.state {
        case .began:
            let liveOffset = currentPresentationOffset()
            activeSlideAnimator?.stopAnimation(true)
            activeSlideAnimator = nil
            panBaseOffset = liveOffset
            panStartIdx = currentTab
            isInteractivePanning = true
            MainTabUIState.shared.dismissKeyboardAndCancelTempOverride()

        case .changed:
            guard isInteractivePanning else { return }
            let raw = panBaseOffset + tx
            let atLeftEdge = (currentTab == 0 && raw > 0)
            let atRightEdge = (currentTab == count - 1 && raw < 0)
            let adjusted = (atLeftEdge || atRightEdge) ? raw * 0.28 : raw
            applyPageTransforms(offsetPx: adjusted)

        case .ended, .cancelled:
            guard isInteractivePanning else { return }
            isInteractivePanning = false
            let offset = currentVisualOffset
            let distanceRatio = abs(offset) / width
            let velocityRatio = abs(vx) / width
            let targetIdx: Int
            if gr.state == .cancelled {
                targetIdx = currentTab
            } else if offset < 0 && (distanceRatio >= 0.25 || (distanceRatio >= 0.12 && velocityRatio >= 1.6)) {
                targetIdx = min(currentTab + 1, count - 1)
            } else if offset > 0 && (distanceRatio >= 0.25 || (distanceRatio >= 0.12 && velocityRatio >= 1.6)) {
                targetIdx = max(currentTab - 1, 0)
            } else {
                targetIdx = panStartIdx
            }
            switchToPage(targetIdx, animated: true)

        default:
            break
        }
    }
}

private struct NativeMainTabContainer: UIViewControllerRepresentable {
    @Binding var selectedTab: Int

    func makeUIViewController(context: Context) -> NativeMainTabBarController {
        return NativeMainTabBarController()
    }

    func updateUIViewController(_ uiViewController: NativeMainTabBarController, context: Context) {
        guard !uiViewController.isTransitioningTab, !uiViewController.isTabBarGestureActive() else { return }
        if uiViewController.currentTab != selectedTab {
            uiViewController.switchToPage(selectedTab, animated: true)
        }
    }
}

private final class HomePullRefreshController: NSObject, ObservableObject {
    weak var scrollView: UIScrollView?
    weak var headerContainerView: HomePullRefreshHeaderView.HeaderContainerView?
    weak var innerHeaderView: UIView?
    weak var statusLabel: UILabel?

    let headerHeight: CGFloat = 36.0
    let triggerThreshold: CGFloat = 52.0
    let holdHeight: CGFloat = 40.0

    var isHoldingRefresh = false
    var lastScanningState = false
    var holdFallbackWorkItem: DispatchWorkItem?

    private(set) var currentOffset: CGFloat = 0
    private var displayLink: CADisplayLink?
    private var animStartOffset: CGFloat = 0
    private var animTargetOffset: CGFloat = 0
    private var animStartTime: CFTimeInterval = 0
    private var animDuration: TimeInterval = 0
    private var animCompletion: (() -> Void)?

    deinit {
        stopDisplayLink()
    }

    func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        animCompletion = nil
    }

    private func setStatusTextCrossDissolve(_ newText: String) {
        guard let lbl = statusLabel, lbl.text != newText else { return }
        UIView.transition(
            with: lbl,
            duration: 0.16,
            options: [.transitionCrossDissolve, .allowUserInteraction, .beginFromCurrentState],
            animations: {
                lbl.text = newText
            },
            completion: nil
        )
    }

    /// 实时同步刷新提示栏的 Y 轴位置与透明度：
    /// 1. 提示栏 Y = (offsetPx - headerHeight) * 0.5，使其始终严格处于当前下拉空白区域的上下正居中位置
    /// 2. 透明度随当前高度动态计算（下拉淡入、上滑淡出、松手回弹收起时随回弹速度同步上移并淡出）
    func applyOffset(_ offsetPx: CGFloat, applyScrollTransform: Bool = true) {
        let clamped = max(0, offsetPx)
        currentOffset = clamped

        if applyScrollTransform, let sv = scrollView {
            sv.transform = (clamped > 0.5) ? CGAffineTransform(translationX: 0, y: clamped) : .identity
        }

        guard let hv = innerHeaderView else { return }
        let containerWidth = headerContainerView?.bounds.width ?? hv.superview?.bounds.width ?? scrollView?.bounds.width ?? UIScreen.main.bounds.width

        if clamped <= 0.5 && !isHoldingRefresh {
            hv.isHidden = true
            hv.alpha = 0
            hv.frame = CGRect(x: 0, y: -headerHeight * 0.5, width: containerWidth, height: headerHeight)
            return
        }

        hv.isHidden = false
        hv.alpha = min(max((clamped - 4.0) / 22.0, 0.0), 1.0)
        hv.frame = CGRect(x: 0, y: (clamped - headerHeight) * 0.5, width: containerWidth, height: headerHeight)
    }

    func updateFollowOffset(_ offset: CGFloat, text: String?) {
        if let t = text {
            setStatusTextCrossDissolve(t)
        }
        // 手指拖动期间 UIScrollView 自身已产生 contentOffset 负偏移，无需叠加 sv.transform，仅实时同步提示栏 Y 轴与透明度
        applyOffset(offset, applyScrollTransform: false)
    }

    private func animateOffset(to target: CGFloat, duration: TimeInterval, completion: (() -> Void)? = nil) {
        stopDisplayLink()
        let start = currentOffset
        if abs(start - target) < 0.5 {
            applyOffset(target, applyScrollTransform: true)
            completion?()
            return
        }
        animStartOffset = start
        animTargetOffset = target
        animStartTime = CACurrentMediaTime()
        animDuration = max(duration, 0.01)
        animCompletion = completion

        let link = CADisplayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        let elapsed = CACurrentMediaTime() - animStartTime
        let rawT = min(max(elapsed / animDuration, 0.0), 1.0)
        // 三次缓出曲线（与 Android DecelerateInterpolator 一致）
        let easedT = 1.0 - pow(1.0 - rawT, 3.0)
        let nextOffset = animStartOffset + (animTargetOffset - animStartOffset) * CGFloat(easedT)
        applyOffset(nextOffset, applyScrollTransform: true)
        if rawT >= 1.0 {
            let done = animCompletion
            stopDisplayLink()
            done?()
        }
    }

    func beginHoldOnRelease(releaseOffset: CGFloat, baseTop: CGFloat) {
        isHoldingRefresh = true
        holdFallbackWorkItem?.cancel()
        holdFallbackWorkItem = nil

        if let sv = scrollView {
            sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: baseTop), animated: false)
        }
        applyOffset(releaseOffset, applyScrollTransform: true)
        setStatusTextCrossDissolve("正在扫描局域网设备...")

        // 松手后回弹至 40pt 驻留高度，期间“正在扫描局域网设备...”始终保持在当前高度上下居中位置
        animateOffset(to: holdHeight, duration: 0.20)

        let fallback = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if self.isHoldingRefresh && !self.lastScanningState {
                self.collapseHold()
            }
        }
        holdFallbackWorkItem = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.20, execute: fallback)
    }

    func collapseHold() {
        holdFallbackWorkItem?.cancel()
        holdFallbackWorkItem = nil
        // 扫描完成后，回弹剩余 40pt 高度，“正在扫描局域网设备...”随页面回弹速度同步上移并淡出
        animateOffset(to: 0.0, duration: 0.24) { [weak self] in
            guard let self = self else { return }
            self.isHoldingRefresh = false
            self.innerHeaderView?.isHidden = true
            self.statusLabel?.text = "继续下拉扫描局域网设备"
        }
    }

    func syncScanningState(_ scanning: Bool) {
        let prev = lastScanningState
        lastScanningState = scanning
        if scanning {
            holdFallbackWorkItem?.cancel()
            holdFallbackWorkItem = nil
            setStatusTextCrossDissolve("正在扫描局域网设备...")
            if !isHoldingRefresh {
                isHoldingRefresh = true
                animateOffset(to: holdHeight, duration: 0.20)
            }
        } else if prev && !scanning {
            collapseHold()
        }
    }
}

private struct HomePullRefreshHeaderView: UIViewRepresentable {
    var controller: HomePullRefreshController

    func makeUIView(context: Context) -> HeaderContainerView {
        let v = HeaderContainerView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.controller = controller
        controller.headerContainerView = v
        controller.innerHeaderView = v.innerHeaderView
        controller.statusLabel = v.statusLabel
        return v
    }

    func updateUIView(_ uiView: HeaderContainerView, context: Context) {
        uiView.controller = controller
        controller.headerContainerView = uiView
        controller.innerHeaderView = uiView.innerHeaderView
        controller.statusLabel = uiView.statusLabel
    }

    final class HeaderContainerView: UIView {
        weak var controller: HomePullRefreshController?
        let innerHeaderView = UIView()
        let statusLabel = UILabel()

        override init(frame: CGRect) {
            super.init(frame: frame)
            clipsToBounds = true
            innerHeaderView.isUserInteractionEnabled = false
            innerHeaderView.backgroundColor = .clear
            innerHeaderView.isHidden = true
            innerHeaderView.alpha = 0
            addSubview(innerHeaderView)

            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.color = .secondaryLabel
            spinner.hidesWhenStopped = false
            spinner.startAnimating()

            statusLabel.font = UIFont.preferredFont(forTextStyle: .caption1)
            statusLabel.textColor = .secondaryLabel
            statusLabel.text = "继续下拉扫描局域网设备"

            let stack = UIStackView(arrangedSubviews: [spinner, statusLabel])
            stack.axis = .horizontal
            stack.alignment = .center
            stack.spacing = 8
            stack.translatesAutoresizingMaskIntoConstraints = false
            innerHeaderView.addSubview(stack)

            NSLayoutConstraint.activate([
                stack.centerXAnchor.constraint(equalTo: innerHeaderView.centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: innerHeaderView.centerYAnchor)
            ])
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let h: CGFloat = controller?.headerHeight ?? 36.0
            let offset: CGFloat = controller?.currentOffset ?? 0.0
            innerHeaderView.frame = CGRect(x: 0, y: (offset - h) * 0.5, width: bounds.width, height: h)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
    }
}

private struct HomeScrollViewHelperBridge: UIViewRepresentable {
    var controller: HomePullRefreshController
    var scrollToTopTick: Int
    var isScanning: Bool
    var canPullRefresh: Bool
    var onPullReleaseTrigger: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPullReleaseTrigger: onPullReleaseTrigger)
    }

    func makeUIView(context: Context) -> HelperHostView {
        let v = HelperHostView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.coordinator = context.coordinator
        v.controller = controller
        return v
    }

    func updateUIView(_ uiView: HelperHostView, context: Context) {
        context.coordinator.onPullReleaseTrigger = onPullReleaseTrigger
        uiView.controller = controller
        uiView.canPullRefresh = canPullRefresh
        uiView.attachIfNeeded()
        controller.syncScanningState(isScanning)
        if context.coordinator.lastScrollTick != scrollToTopTick {
            context.coordinator.lastScrollTick = scrollToTopTick
            uiView.scrollToTopAnimated()
        }
    }

    final class Coordinator: NSObject {
        var onPullReleaseTrigger: () -> Void
        var lastScrollTick: Int = 0

        init(onPullReleaseTrigger: @escaping () -> Void) {
            self.onPullReleaseTrigger = onPullReleaseTrigger
        }
    }

    final class HelperHostView: UIView {
        weak var coordinator: Coordinator?
        weak var controller: HomePullRefreshController?
        var canPullRefresh: Bool = true

        private weak var attachedScrollView: UIScrollView?
        private var offsetObs: NSKeyValueObservation?
        private var armedForRelease = false
        private var wasDragging = false

        deinit {
            detach()
        }

        private func detach() {
            offsetObs?.invalidate()
            offsetObs = nil
            if let sv = attachedScrollView {
                sv.panGestureRecognizer.removeTarget(self, action: #selector(handleScrollPanGesture(_:)))
                sv.transform = .identity
            }
            attachedScrollView = nil
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                detach()
                controller?.stopDisplayLink()
                controller?.isHoldingRefresh = false
            } else {
                attachIfNeeded()
                DispatchQueue.main.async { [weak self] in
                    self?.attachIfNeeded()
                }
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            attachIfNeeded()
        }

        private static func findScrollView(from view: UIView) -> UIScrollView? {
            var cur: UIView? = view
            while let v = cur {
                if let sv = v as? UIScrollView { return sv }
                if let found = findDescendantScrollView(in: v) {
                    return found
                }
                cur = v.superview
            }
            return nil
        }

        private static func findDescendantScrollView(in root: UIView) -> UIScrollView? {
            var queue: [UIView] = root.subviews
            var idx = 0
            while idx < queue.count {
                let node = queue[idx]
                idx += 1
                if let sv = node as? UIScrollView {
                    return sv
                }
                queue.append(contentsOf: node.subviews)
            }
            return nil
        }

        func attachIfNeeded() {
            guard window != nil else { return }
            if attachedScrollView == nil {
                attachedScrollView = Self.findScrollView(from: self)
            }
            guard let sv = attachedScrollView else { return }
            controller?.scrollView = sv

            if !sv.alwaysBounceVertical {
                sv.alwaysBounceVertical = true
            }
            if !sv.bounces {
                sv.bounces = true
            }
            if sv.keyboardDismissMode != .onDrag {
                sv.keyboardDismissMode = .onDrag
            }
            if offsetObs == nil {
                sv.panGestureRecognizer.addTarget(self, action: #selector(handleScrollPanGesture(_:)))
                offsetObs = sv.observe(\.contentOffset, options: [.new]) { [weak self] scrollView, _ in
                    self?.evaluateScrollState(scrollView)
                }
            }
        }

        @objc private func handleScrollPanGesture(_ gr: UIPanGestureRecognizer) {
            guard let sv = attachedScrollView else { return }
            if gr.state == .ended || gr.state == .cancelled || gr.state == .failed {
                evaluateScrollState(sv, forceReleased: true)
            }
        }

        private func evaluateScrollState(_ scrollView: UIScrollView, forceReleased: Bool = false) {
            guard let ctrl = controller else { return }
            let dragging = !forceReleased && scrollView.isDragging
            let baseTop = -scrollView.adjustedContentInset.top
            let pullDist = max(0, baseTop - scrollView.contentOffset.y)

            if ctrl.isHoldingRefresh {
                if dragging {
                    ctrl.applyOffset(ctrl.holdHeight + pullDist, applyScrollTransform: true)
                } else if wasDragging {
                    ctrl.applyOffset(ctrl.holdHeight, applyScrollTransform: true)
                }
                wasDragging = dragging
                return
            }

            guard canPullRefresh && !MainTabUIState.shared.isSwipingPeerRow else {
                armedForRelease = false
                wasDragging = dragging
                ctrl.updateFollowOffset(0, text: nil)
                return
            }

            if dragging {
                ctrl.stopDisplayLink()
                if pullDist >= ctrl.triggerThreshold {
                    armedForRelease = true
                    ctrl.updateFollowOffset(pullDist, text: "释放立即扫描局域网设备")
                } else if pullDist >= (ctrl.triggerThreshold - 6.0) && armedForRelease {
                    ctrl.updateFollowOffset(pullDist, text: "释放立即扫描局域网设备")
                } else {
                    armedForRelease = false
                    ctrl.updateFollowOffset(pullDist, text: "继续下拉扫描局域网设备")
                }
            } else {
                if (wasDragging || forceReleased) && armedForRelease {
                    armedForRelease = false
                    wasDragging = false
                    let releaseOffset = max(pullDist, ctrl.holdHeight)
                    ctrl.beginHoldOnRelease(releaseOffset: releaseOffset, baseTop: baseTop)
                    DispatchQueue.main.async {
                        self.coordinator?.onPullReleaseTrigger()
                    }
                    return
                } else {
                    armedForRelease = false
                    ctrl.updateFollowOffset(pullDist, text: pullDist > 4.0 ? "继续下拉扫描局域网设备" : nil)
                }
            }
            wasDragging = dragging
        }

        func scrollToTopAnimated() {
            attachIfNeeded()
            guard let sv = attachedScrollView else { return }
            let topY = -sv.adjustedContentInset.top
            if sv.contentOffset.y > topY + 1.0 {
                sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: topY), animated: true)
            }
        }
    }
}

private struct SimpleScrollToTopBridge: UIViewRepresentable {
    var scrollToTopTick: Int

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> HostView {
        let v = HostView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        return v
    }

    func updateUIView(_ uiView: HostView, context: Context) {
        uiView.attachIfNeeded()
        if context.coordinator.lastTick != scrollToTopTick {
            context.coordinator.lastTick = scrollToTopTick
            uiView.scrollToTopAnimated()
        }
    }

    final class Coordinator {
        var lastTick: Int = 0
    }

    final class HostView: UIView {
        private weak var attachedScrollView: UIScrollView?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { attachIfNeeded() }
        }

        func attachIfNeeded() {
            guard window != nil, attachedScrollView == nil else { return }
            var cur: UIView? = superview
            while let v = cur {
                if let sv = v as? UIScrollView {
                    attachedScrollView = sv
                    break
                }
                cur = v.superview
            }
        }

        func scrollToTopAnimated() {
            attachIfNeeded()
            guard let sv = attachedScrollView else { return }
            let topY = -sv.adjustedContentInset.top
            if sv.contentOffset.y > topY + 1.0 {
                sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: topY), animated: true)
            }
        }
    }
}

// MARK: - 第 1 页：主页
private struct HomeTabView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var mgr = TransferManager.shared
    @ObservedObject private var storage = StorageManager.shared
    @ObservedObject private var uiState = MainTabUIState.shared
    @StateObject private var pullRefreshController = HomePullRefreshController()

    private var activeConnectedPeers: [PeerInfo] {
        mgr.savedPeers.filter { $0.connected }
    }

    private var isInputsLocked: Bool {
        !activeConnectedPeers.isEmpty && !uiState.isTempFillOverride
    }

    private var connectedPeerHighlightColor: Color {
        colorScheme == .dark
            ? Color(red: 0.28, green: 0.76, blue: 1.0)
            : Color(red: 0.0, green: 0.44, blue: 0.85)
    }

    private func confirmDeletePeerNative(_ target: PeerInfo) {
        uiState.dismissKeyboardAndCancelTempOverride()
        guard let presenter = TopVCNavigator.topMostViewController() else {
            mgr.forgetPeer(target.deviceId)
            return
        }
        let alert = UIAlertController(
            title: "确认删除配对",
            message: "确定要删除已配对设备“\(target.name)”吗？删除后下次连接需要重新输入6位配对码。",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "取消", style: .cancel, handler: nil))
        alert.addAction(UIAlertAction(title: "删除", style: .destructive) { _ in
            mgr.forgetPeer(target.deviceId)
        })
        presenter.present(alert, animated: true, completion: nil)
    }

    private func presentAboutNative() {
        uiState.dismissKeyboardAndCancelTempOverride()
        guard let presenter = TopVCNavigator.topMostViewController() else { return }
        var hostVC: UIHostingController<AboutSheetView>?
        let aboutView = AboutSheetView(onClose: {
            hostVC?.dismiss(animated: true, completion: nil)
        })
        let vc = UIHostingController(rootView: aboutView)
        vc.modalPresentationStyle = .formSheet
        hostVC = vc
        presenter.present(vc, animated: true, completion: nil)
    }

    private func presentNativeFolderPicker() {
        uiState.dismissKeyboardAndCancelTempOverride()
        NativeFolderPicker.shared.present(
            onPicked: { url in
                if storage.saveAuthorizedRootFolder(url) {
                    mgr.log("已绑定「文件」保存目录：\(storage.displayFolderPath)")
                } else {
                    mgr.log("绑定目录失败，请重新选择「下载」或「我的iPhone」下的目录")
                }
            },
            onCancel: {
                mgr.log("已取消目录选择")
            }
        )
    }

    private func exportPendingFallbackFiles() {
        let files = storage.getPendingFallbackFiles()
        guard !files.isEmpty else {
            mgr.log("当前没有待导出的暂存文件")
            return
        }
        NativeFileExporter.shared.export(urls: files) { _ in
            for f in files {
                try? FileManager.default.removeItem(at: f)
            }
            mgr.log("已将 \(files.count) 个暂存文件导出至「文件」App")
        }
    }

    private func presentQrScannerNative() {
        uiState.dismissKeyboardAndCancelTempOverride()
        guard let presenter = TopVCNavigator.topMostViewController() else { return }
        var hostVC: UIHostingController<QrScannerSheet>?
        let scannerView = QrScannerSheet(
            onScanned: { rawCode in
                hostVC?.dismiss(animated: true) {
                    if let info = mgr.decodeEncryptedQrPayload(rawCode) {
                        uiState.isTempFillOverride = false
                        uiState.ipInput = info.ip
                        uiState.codeInput = info.pairCode
                        mgr.log("扫码识别成功：\(info.name.isEmpty ? info.ip : info.name) (\(info.ip):\(String(info.port)))")
                        mgr.connectToPeer(ip: info.ip, port: info.port, pairCode: info.pairCode, isFreshPair: true)
                    } else {
                        mgr.log("无法识别该二维码：非本程序加密二维码")
                    }
                }
            },
            onClose: {
                hostVC?.dismiss(animated: true, completion: nil)
            }
        )
        let vc = UIHostingController(rootView: scannerView)
        vc.modalPresentationStyle = .fullScreen
        hostVC = vc
        presenter.present(vc, animated: true, completion: nil)
    }

    private func dispatchSend(urls: [URL], clip: String?) {
        let active = mgr.connectedPeers()
        if active.isEmpty {
            mgr.log("当前无已连接设备，请先配对连接")
            StorageManager.shared.cleanupTempFileUrls(urls)
            return
        }
        if active.count == 1 {
            if !urls.isEmpty { mgr.sendFiles(urls: urls, targetIds: [active[0].deviceId]) }
            if let c = clip { mgr.sendClipboard(text: c, targetIds: [active[0].deviceId]) }
            return
        }
        uiState.pendingUrls = urls
        uiState.pendingClip = clip
        uiState.selectedTargetIds = []
        uiState.showTargetSheet = true
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                if let qr = mgr.cachedQrImage {
                    Image(uiImage: qr)
                        .resizable()
                        .interpolation(.none)
                        .frame(width: 88, height: 88)
                        .cornerRadius(6)
                        .onTapGesture {
                            uiState.dismissKeyboardAndCancelTempOverride()
                            uiState.showZoomedQr = true
                        }
                }

                VStack(alignment: .leading, spacing: 4) {
                    SeamlessDeviceNameField(
                        placeholder: "设备名称",
                        text: Binding(
                            get: { mgr.deviceName },
                            set: { mgr.previewDeviceName($0) }
                        ),
                        onCommit: {
                            mgr.commitDeviceName()
                        }
                    )
                    .frame(height: 22)
                    .clipped()

                    Text(mgr.localIpDisplay)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)

                    Text("配对码：\(mgr.identity.pairCode)")
                        .font(.headline)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, minHeight: 88, alignment: .leading)

                VStack(alignment: .trailing, spacing: 8) {
                    Button {
                        presentQrScannerNative()
                    } label: {
                        Image("btn_scan")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 44, height: 44)
                            .foregroundColor(.primary)
                    }

                    Spacer(minLength: 0)

                    Button {
                        presentAboutNative()
                    } label: {
                        Text("关于")
                            .font(.caption.weight(.medium))
                            .foregroundColor(.accentColor)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background(Color(.tertiarySystemFill))
                            .cornerRadius(12)
                    }
                }
                .frame(height: 88)
            }
            .padding(10)
            .background(Color(.secondarySystemBackground))
            .cornerRadius(8)

            // 连接输入栏（左半边 IP 输入框与“传送文件”等宽，右半边配对码左边缘与“传送剪贴板”左边缘对齐）
            HStack(spacing: 10) {
                TextField("目标 IP 地址", text: $uiState.ipInput)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .keyboardType(.numbersAndPunctuation)
                    .disabled(isInputsLocked)
                    .frame(minWidth: 0, maxWidth: .infinity)

                HStack(spacing: 8) {
                    FocusableNumberField(
                        placeholder: "6位配对码",
                        text: $uiState.codeInput,
                        isFocused: $uiState.focusCodeField,
                        isEnabled: !isInputsLocked
                    )
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 34, maxHeight: 34)
                    .clipped()

                    Button("连接") {
                        let targetIp = uiState.ipInput.trimmingCharacters(in: .whitespaces)
                        let targetCode = uiState.codeInput.trimmingCharacters(in: .whitespaces)
                        uiState.focusCodeField = false
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        mgr.connectToPeer(
                            ip: targetIp,
                            port: mgr.listenPort,
                            pairCode: targetCode,
                            isFreshPair: true
                        )
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 7)
                    .frame(width: 62)
                    .background(isInputsLocked ? Color.gray.opacity(0.35) : Color.accentColor)
                    .foregroundColor(.white)
                    .cornerRadius(8)
                    .disabled(isInputsLocked)
                    .background(
                        GeometryReader { geo in
                            let rect = geo.frame(in: .global)
                            Color.clear
                                .onAppear {
                                    uiState.connectButtonGlobalFrame = rect
                                }
                                .onChange(of: rect) { newRect in
                                    uiState.connectButtonGlobalFrame = newRect
                                }
                        }
                    )
                }
                .frame(minWidth: 0, maxWidth: .infinity)
            }

            // 操作按钮栏（左右各占屏幕一半宽度）
            HStack(spacing: 10) {
                Button {
                    uiState.dismissKeyboardAndCancelTempOverride()
                    uiState.showFilePicker = true
                } label: {
                    Text("传送文件")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(Color.accentColor)
                        .foregroundColor(.white)
                        .cornerRadius(8)
                }
                .sheet(isPresented: $uiState.showFilePicker) {
                    MultiFilePicker { urls in
                        dispatchSend(urls: urls, clip: nil)
                    }
                }

                Button {
                    uiState.dismissKeyboardAndCancelTempOverride()
                    let txt = UIPasteboard.general.string ?? ""
                    if txt.isEmpty {
                        mgr.log("当前剪贴板无文本内容")
                    } else {
                        dispatchSend(urls: [], clip: txt)
                    }
                } label: {
                    Text("传送剪贴板")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(Color(.secondarySystemBackground))
                        .foregroundColor(.accentColor)
                        .cornerRadius(8)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(Color.accentColor.opacity(0.45), lineWidth: 1)
                        )
                }
            }

            // LiveContainer 专属目录状态与一次性提示栏（原生环境不显示）
            if storage.isLiveContainer {
                if !storage.hasValidAuthorizedFolder {
                    let fallbackCount = storage.getPendingFallbackFiles().count
                    HStack(spacing: 8) {
                        Text("LC 容器：未绑定「文件」保存目录")
                            .font(.caption)
                            .foregroundColor(.orange)
                            .lineLimit(1)
                        Spacer()
                        if fallbackCount > 0 {
                            Button("导出(\(String(fallbackCount)))") {
                                exportPendingFallbackFiles()
                            }
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.accentColor.opacity(0.16))
                            .foregroundColor(.accentColor)
                            .cornerRadius(6)
                        }
                        Button("选择目录") {
                            presentNativeFolderPicker()
                        }
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.orange.opacity(0.18))
                        .foregroundColor(.orange)
                        .cornerRadius(6)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(8)
                } else if storage.showOneTimeBoundBanner {
                    HStack(spacing: 8) {
                        Text("已绑定「文件」目录：\(storage.displayFolderPath)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("更改") {
                            presentNativeFolderPicker()
                        }
                        .font(.caption)
                        .foregroundColor(.accentColor)

                        Button("知道了") {
                            storage.dismissOneTimeBanner()
                        }
                        .font(.caption.weight(.medium))
                        .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(8)
                }
            }

            // 中下部整体滚动区域：同层局域网设备 + 已配对/在线设备 + 日志框
            ZStack(alignment: .top) {
                HomePullRefreshHeaderView(controller: pullRefreshController)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("同层局域网设备（点击填入）：")
                                .font(.caption)
                                .foregroundColor(.secondary)

                            VStack(spacing: 6) {
                                if mgr.discoveredDevices.isEmpty {
                                    Text("暂无未配对设备（跨路由请直接在上方输入 IP 或扫码）")
                                        .font(.footnote)
                                        .foregroundColor(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(10)
                                        .background(Color(.secondarySystemBackground))
                                        .cornerRadius(8)
                                } else {
                                    ForEach(mgr.discoveredDevices) { d in
                                        Button {
                                            if !activeConnectedPeers.isEmpty {
                                                if !uiState.isTempFillOverride {
                                                    uiState.savedLockedIp = uiState.ipInput
                                                    uiState.savedLockedCode = uiState.codeInput
                                                }
                                                uiState.isTempFillOverride = true
                                            }
                                            uiState.ipInput = (d.port > 0 && d.port != Constants.DEFAULT_PORT)
                                                ? "\(d.ip):\(String(d.port))"
                                                : d.ip
                                            uiState.codeInput = ""
                                            uiState.focusCodeField = true
                                        } label: {
                                            HStack {
                                                Text("\(d.name) (\(d.ip))")
                                                    .font(.footnote)
                                                Spacer()
                                                Text("填入")
                                                    .font(.caption)
                                                    .foregroundColor(.accentColor)
                                            }
                                            .padding(10)
                                            .background(Color(.secondarySystemBackground))
                                            .cornerRadius(8)
                                        }
                                        .buttonStyle(PlainButtonStyle())
                                    }
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("已配对 / 在线设备（最近连接排在首位）：")
                                .font(.caption)
                                .foregroundColor(.secondary)

                            VStack(spacing: 6) {
                                if mgr.savedPeers.isEmpty {
                                    Text("暂无已配对设备")
                                        .font(.footnote)
                                        .foregroundColor(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(10)
                                        .background(Color(.secondarySystemBackground))
                                        .cornerRadius(8)
                                } else {
                                    ForEach(mgr.savedPeers) { p in
                                        SwipeToDeletePeerRow(
                                            peer: p,
                                            connectedHighlightColor: connectedPeerHighlightColor,
                                            openedPeerId: $uiState.swipedPeerId,
                                            isDraggingRow: $uiState.isSwipingPeerRow,
                                            onDismissKeyboard: {
                                                uiState.dismissKeyboardAndCancelTempOverride()
                                            },
                                            onToggleConnect: {
                                                if p.connected {
                                                    mgr.disconnectPeer(p.deviceId)
                                                } else {
                                                    let port = p.port > 0 ? p.port : Constants.DEFAULT_PORT
                                                    mgr.connectToPeer(ip: p.ip, port: port, pairCode: p.pairCode)
                                                }
                                            },
                                            onMoveUp: {
                                                mgr.movePeerUp(p.deviceId)
                                            },
                                            onMoveDown: {
                                                mgr.movePeerDown(p.deviceId)
                                            },
                                            onDelete: {
                                                confirmDeletePeerNative(p)
                                            }
                                        )
                                    }
                                }
                            }
                        }

                        // 常驻日志框（与上方卡片等宽）
                        VStack(alignment: .leading, spacing: 6) {
                            Text("运行与接收日志（最新在首行）：")
                                .font(.caption)
                                .foregroundColor(.secondary)

                            LazyVStack(alignment: .leading, spacing: 3) {
                                if mgr.logs.isEmpty {
                                    Text("暂无日志")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.secondary)
                                } else {
                                    ForEach(Array(mgr.logs.enumerated()), id: \.offset) { _, line in
                                        Text(line)
                                            .font(.system(size: 11, design: .monospaced))
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                            }
                            .padding(10)
                            .background(Color(.systemGray6))
                            .cornerRadius(8)
                        }
                    }
                    .padding(.bottom, mgr.isTransferring ? 116 : 12)
                    .background(
                        HomeScrollViewHelperBridge(
                            controller: pullRefreshController,
                            scrollToTopTick: uiState.scrollToTopTargetTab == 0 ? uiState.scrollToTopTick : 0,
                            isScanning: mgr.isManualScanning,
                            canPullRefresh: !mgr.isManualScanning && mgr.hasActiveLanInterface(),
                            onPullReleaseTrigger: {
                                guard !mgr.isManualScanning, mgr.hasActiveLanInterface() else { return }
                                mgr.triggerManualLanScan()
                            }
                        )
                        .frame(width: 0, height: 0)
                    )
                }
            }
            .padding(.top, -2)
            .clipped()
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
    }
}

// MARK: - 第 2 页：文件管理
private struct FilesTabView: View {
    @ObservedObject private var mgr = TransferManager.shared

    var body: some View {
        FileManagerTabView(
            pairedDevicesProvider: {
                mgr.savedPeers.map { p in
                    FileSendTargetDevice(
                        deviceId: p.deviceId,
                        name: p.name,
                        ip: p.ip,
                        connected: p.connected
                    )
                }
            },
            onSendFilesToDevice: { urls, target in
                if let peer = mgr.savedPeers.first(where: { $0.deviceId == target.deviceId }), !peer.connected {
                    let port = peer.port > 0 ? peer.port : Constants.DEFAULT_PORT
                    mgr.connectToPeer(ip: peer.ip, port: port, pairCode: peer.pairCode)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        mgr.sendFiles(urls: urls, targetIds: [target.deviceId])
                    }
                } else {
                    mgr.sendFiles(urls: urls, targetIds: [target.deviceId])
                }
            }
        )
    }
}

// MARK: - 第 3 页：传输历史
private struct HistoryRowLongPressBridge: UIViewRepresentable {
    var onLongPress: () -> Void

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .clear
        let lp = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        lp.minimumPressDuration = 0.45
        lp.allowableMovement = 10
        lp.cancelsTouchesInView = false
        v.addGestureRecognizer(lp)
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onLongPress = onLongPress
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onLongPress: onLongPress)
    }

    final class Coordinator: NSObject {
        var onLongPress: () -> Void
        init(onLongPress: @escaping () -> Void) {
            self.onLongPress = onLongPress
        }
        @objc func handleLongPress(_ gr: UILongPressGestureRecognizer) {
            if gr.state == .began {
                onLongPress()
            }
        }
    }
}

private struct HistoryTabView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var uiState = MainTabUIState.shared

    private static let lastCategoryKey = "mfiles_history_selected_category"

    @State private var selectedCategory: Int = {
        let saved = UserDefaults.standard.integer(forKey: "mfiles_history_selected_category")
        return (saved == 2) ? 2 : 1
    }()
    @State private var records: [TransferHistoryRecord] = []
    @State private var searchText: String = ""
    @State private var debouncedQuery: String = ""
    @State private var searchWorkItem: DispatchWorkItem?
    @State private var toastMessage: String?
    @State private var toastWorkItem: DispatchWorkItem?

    private var filteredRecords: [TransferHistoryRecord] {
        let kw = debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !kw.isEmpty else { return records }
        return records.filter { r in
            let dirLabel = (r.direction == 1) ? "接收" : "发送"
            return r.createdAt.lowercased().contains(kw) ||
                r.content.lowercased().contains(kw) ||
                r.peerName.lowercased().contains(kw) ||
                r.peerIp.lowercased().contains(kw) ||
                r.filePath.lowercased().contains(kw) ||
                dirLabel.contains(kw)
        }
    }

    private func rowBackgroundColor(for index: Int) -> Color {
        if colorScheme == .dark {
            return (index % 2 == 0)
                ? Color.black
                : Color(red: 0.063, green: 0.165, blue: 0.102)
        } else {
            return (index % 2 == 0)
                ? Color.white
                : Color(red: 0.918, green: 0.969, blue: 0.933)
        }
    }

    private func reloadRecords() {
        let targetCat = selectedCategory
        let dbCat: HistoryDatabase.Category = (targetCat == 2) ? .clipboard : .file
        HistoryDatabase.shared.fetchRecords(category: dbCat) { fetched in
            if self.selectedCategory == targetCat {
                self.records = fetched
            }
        }
    }

    private func showToast(_ text: String) {
        toastWorkItem?.cancel()
        toastMessage = text
        let item = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.2)) {
                self.toastMessage = nil
            }
        }
        toastWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: item)
    }

    private func confirmClearHistoryNative() {
        uiState.dismissKeyboardAndCancelTempOverride()
        let catLabel = (selectedCategory == 2) ? "剪贴板历史" : "文件历史"
        let dbCat: HistoryDatabase.Category = (selectedCategory == 2) ? .clipboard : .file
        guard let presenter = TopVCNavigator.topMostViewController() else {
            HistoryDatabase.shared.clearRecords(category: dbCat) {
                self.showToast("已清空\(catLabel)")
            }
            return
        }
        let alert = UIAlertController(
            title: "确认清空",
            message: "确定要清空所有“\(catLabel)”记录吗？此操作不可恢复。",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "取消", style: .cancel, handler: nil))
        alert.addAction(UIAlertAction(title: "清空", style: .destructive) { _ in
            HistoryDatabase.shared.clearRecords(category: dbCat) {
                self.showToast("已清空\(catLabel)")
            }
        })
        presenter.present(alert, animated: true, completion: nil)
    }

    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 10) {
                // 标题栏：传输历史 + 清空历史
                HStack {
                    Text("传输历史")
                        .font(.title2.weight(.bold))
                    Spacer()
                    Button {
                        confirmClearHistoryNative()
                    } label: {
                        Text("清空历史")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.red)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.red.opacity(0.14))
                            .cornerRadius(8)
                    }
                    .buttonStyle(PlainButtonStyle())
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)

                // 并排选择框（文件历史 / 剪贴板历史）
                Picker("", selection: $selectedCategory) {
                    Text("文件历史").tag(1)
                    Text("剪贴板历史").tag(2)
                }
                .pickerStyle(SegmentedPickerStyle())
                .padding(.horizontal, 16)

                // 模糊搜索框（250ms 延迟触发）
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14))
                        .foregroundColor(.secondary)

                    TextField("搜索历史记录...", text: $searchText)
                        .font(.subheadline)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)

                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(PlainButtonStyle())
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color(.secondarySystemBackground))
                .cornerRadius(8)
                .padding(.horizontal, 16)

                // 历史列表（隔行黑白/浅深绿交替，支持流畅上下滚动与长按复制纯内容）
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 6) {
                        SimpleScrollToTopBridge(
                            scrollToTopTick: uiState.scrollToTopTargetTab == 2 ? uiState.scrollToTopTick : 0
                        )
                        .frame(height: 0)

                        let list = filteredRecords
                        if list.isEmpty {
                            Text(debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "暂无传输历史记录" : "未找到匹配的传输历史记录")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 32)
                        } else {
                            ForEach(Array(list.enumerated()), id: \.element.id) { index, rec in
                                let isReceive = (rec.direction == 1)
                                let peerDisplay = (!rec.peerName.isEmpty && rec.peerName != rec.peerIp)
                                    ? "\(rec.peerName) (\(rec.peerIp))"
                                    : rec.peerIp

                                VStack(alignment: .leading, spacing: 5) {
                                    HStack(spacing: 6) {
                                        Text(isReceive ? "接收" : "发送")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundColor(isReceive ? .green : .accentColor)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background((isReceive ? Color.green : Color.accentColor).opacity(0.16))
                                            .cornerRadius(4)

                                        if !peerDisplay.isEmpty {
                                            Text(peerDisplay)
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                                .lineLimit(1)
                                        }

                                        Spacer()

                                        Text(rec.createdAt)
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    }

                                    Text(rec.content)
                                        .font(.footnote)
                                        .foregroundColor(.primary)
                                        .lineLimit(rec.category == 2 ? 10 : nil)
                                        .truncationMode(.tail)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(10)
                                .background(rowBackgroundColor(for: index))
                                .cornerRadius(8)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(Color.secondary.opacity(0.22), lineWidth: 0.8)
                                )
                                .overlay(
                                    HistoryRowLongPressBridge {
                                        UIPasteboard.general.string = rec.content
                                        let gen = UIImpactFeedbackGenerator(style: .medium)
                                        gen.impactOccurred()
                                        showToast("已复制到剪贴板")
                                    }
                                )
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 84)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemBackground))

            if let toast = toastMessage {
                let isDark = (colorScheme == .dark)
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(isDark ? Color(red: 0.08, green: 0.09, blue: 0.11) : Color.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(
                            isDark
                                ? Color(red: 0.92, green: 0.93, blue: 0.95).opacity(0.95)
                                : Color(red: 0.14, green: 0.15, blue: 0.17).opacity(0.92)
                        )
                        .cornerRadius(18)
                        .overlay(
                            RoundedRectangle(cornerRadius: 18)
                                .stroke(isDark ? Color.white.opacity(0.35) : Color.black.opacity(0.15), lineWidth: 0.8)
                        )
                        .shadow(color: Color.black.opacity(isDark ? 0.45 : 0.2), radius: 8, x: 0, y: 3)
                        .padding(.bottom, 74)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .onAppear {
            reloadRecords()
        }
        .onChange(of: selectedCategory) { newCat in
            UserDefaults.standard.set(newCat, forKey: Self.lastCategoryKey)
            reloadRecords()
        }
        .onChange(of: searchText) { newValue in
            searchWorkItem?.cancel()
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                debouncedQuery = ""
            } else {
                let item = DispatchWorkItem {
                    self.debouncedQuery = newValue
                }
                searchWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: HistoryDatabase.didChangeNotification)) { _ in
            reloadRecords()
        }
    }
}

// MARK: - 第 4 页：设置（后台保活 + 屏幕常亮 + 监听端口号）
private struct SettingsTabView: View {
    @ObservedObject var mgr = TransferManager.shared
    @ObservedObject private var uiState = MainTabUIState.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("设置")
                .font(.title2.weight(.bold))
                .padding(.horizontal, 16)
                .padding(.top, 14)

            ScrollView {
                VStack(spacing: 12) {
                    SimpleScrollToTopBridge(
                        scrollToTopTick: uiState.scrollToTopTargetTab == 3 ? uiState.scrollToTopTick : 0
                    )
                    .frame(height: 0)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("监听端口号")
                                    .font(.subheadline.weight(.semibold))
                                Text("默认 \(String(Constants.DEFAULT_PORT))（范围 1024-65535）")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            TextField(String(Constants.DEFAULT_PORT), text: $uiState.portInput)
                                .textFieldStyle(RoundedBorderTextFieldStyle())
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.center)
                                .frame(width: 78)

                            Button("保存") {
                                let trimmed = uiState.portInput.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard let p = UInt16(trimmed), p >= 1024, p <= 65535 else {
                                    uiState.portStatusIsError = true
                                    uiState.portStatusText = "端口号无效，请输入 1024 ~ 65535 之间的数字"
                                    uiState.dismissKeyboardAndCancelTempOverride(revertPort: false)
                                    return
                                }
                                if mgr.updateListenPort(p) {
                                    uiState.portStatusIsError = false
                                    uiState.portStatusText = "已保存并监听端口 \(String(p))"
                                }
                                uiState.dismissKeyboardAndCancelTempOverride(revertPort: true)
                            }
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Color.accentColor)
                            .foregroundColor(.white)
                            .cornerRadius(8)
                            .background(
                                GeometryReader { geo in
                                    let rect = geo.frame(in: .global)
                                    Color.clear
                                        .onAppear {
                                            uiState.savePortButtonGlobalFrame = rect
                                        }
                                        .onChange(of: rect) { newRect in
                                            uiState.savePortButtonGlobalFrame = newRect
                                        }
                                }
                            )
                        }

                        if let status = uiState.portStatusText {
                            Text(status)
                                .font(.caption)
                                .foregroundColor(uiState.portStatusIsError ? .red : .green)
                        }
                    }
                    .padding(14)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(12)

                    VStack(spacing: 0) {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("后台保活")
                                    .font(.subheadline.weight(.semibold))
                                Text("切到后台或锁屏后维持局域网设备连接")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Toggle("", isOn: $mgr.keepAliveInBackground)
                                .labelsHidden()
                        }
                        .padding(.vertical, 10)

                        Divider()

                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("屏幕常亮")
                                    .font(.subheadline.weight(.semibold))
                                Text("保持屏幕唤醒，防止大文件传输中途休眠")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Toggle("", isOn: $mgr.keepScreenOn)
                                .labelsHidden()
                        }
                        .padding(.vertical, 10)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 4)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(12)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        .onDisappear {
            uiState.savePortButtonGlobalFrame = .zero
        }
    }
}

// MARK: - 主容器视图
struct ContentView: View {
    @ObservedObject var mgr = TransferManager.shared
    @ObservedObject private var storage = StorageManager.shared
    @ObservedObject private var uiState = MainTabUIState.shared

    private var activeConnectedPeers: [PeerInfo] {
        mgr.savedPeers.filter { $0.connected }
    }

    private func syncInputsWithConnectionState() {
        guard !uiState.isTempFillOverride else { return }
        if let active = activeConnectedPeers.first {
            uiState.ipInput = (active.port > 0 && active.port != Constants.DEFAULT_PORT)
                ? "\(active.ip):\(String(active.port))"
                : active.ip
            if !active.pairCode.isEmpty {
                uiState.codeInput = active.pairCode
            }
        }
    }

    private func presentNativeFolderPicker() {
        uiState.dismissKeyboardAndCancelTempOverride()
        NativeFolderPicker.shared.present(
            onPicked: { url in
                if storage.saveAuthorizedRootFolder(url) {
                    mgr.log("已绑定「文件」保存目录：\(storage.displayFolderPath)")
                } else {
                    mgr.log("绑定目录失败，请重新选择「下载」或「我的iPhone」下的目录")
                }
            },
            onCancel: {
                mgr.log("已取消目录选择")
            }
        )
    }

    private func presentLcSetupAlertNative() {
        guard let presenter = TopVCNavigator.topMostViewController() else { return }
        let alert = UIAlertController(
            title: "检测到运行于 LiveContainer",
            message: "为使接收的文件可直接显示在系统「文件」App 中，请先选择一个目标目录（推荐在下一步直接点击「下载」或「我的iPhone」后点右上角「打开」）。\n\n程序将自动在该目录下创建「MFiles」目录用于后续读写。\n\n提示：若点击「打开」无反应，请先在 LiveContainer 中长按本应用图标 →「设置」→ 开启「修复文件导入」。",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "暂不设置", style: .cancel, handler: nil))
        alert.addAction(UIAlertAction(title: "去选择目录", style: .default) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                self.presentNativeFolderPicker()
            }
        })
        presenter.present(alert, animated: true, completion: nil)
    }

    private func updateIdleTimerState() {
        UIApplication.shared.isIdleTimerDisabled = mgr.keepScreenOn || mgr.isTransferring
    }

    var body: some View {
        ZStack {
            NativeMainTabContainer(selectedTab: $uiState.selectedTab)
                .ignoresSafeArea()

            // 浮动传输进度条（悬浮于原生 TabBar 上方）
            if mgr.isTransferring {
                VStack {
                    Spacer()
                    VStack(spacing: 8) {
                        Text(mgr.progressLabel)
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        ProgressView(value: mgr.progressValue)
                            .frame(maxWidth: .infinity)

                        Button {
                            mgr.abortTransfer()
                        } label: {
                            Text("中止传送")
                                .font(.subheadline.weight(.medium))
                                .frame(width: 170, height: 38)
                                .background(Color.red.opacity(mgr.isProgressFinishing ? 0.06 : 0.14))
                                .foregroundColor(Color.red.opacity(mgr.isProgressFinishing ? 0.4 : 1.0))
                                .cornerRadius(8)
                        }
                        .disabled(mgr.isProgressFinishing)
                        .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .padding(12)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(12)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.secondary.opacity(0.3), lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(0.22), radius: 8, x: 0, y: 3)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 58)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if uiState.showZoomedQr, let qr = mgr.cachedQrImage {
                ZStack {
                    Color.black.opacity(0.85)
                        .ignoresSafeArea()
                    VStack(spacing: 16) {
                        Text("\(Constants.APP_NAME) \(Constants.APP_VERSION)\n作者 \(Constants.APP_AUTHOR)")
                            .font(.headline)
                            .multilineTextAlignment(.center)
                            .foregroundColor(.white)
                        Image(uiImage: qr)
                            .resizable()
                            .interpolation(.none)
                            .scaledToFit()
                            .frame(width: 280, height: 280)
                            .padding(14)
                            .background(Color.white)
                            .cornerRadius(14)
                        Text("本机固定配对码：\(mgr.identity.pairCode)\n点击任意位置关闭")
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                            .foregroundColor(.white)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    uiState.showZoomedQr = false
                }
            }
        }
        .onAppear {
            uiState.portInput = String(mgr.listenPort)
            updateIdleTimerState()
            mgr.refreshLocalNetworkInfoIfNeeded()
            syncInputsWithConnectionState()
            if !uiState.hasCheckedLcOnLaunch {
                uiState.hasCheckedLcOnLaunch = true
                storage.refreshAuthorizationState()
                if storage.isLiveContainer && !storage.hasValidAuthorizedFolder {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                        presentLcSetupAlertNative()
                    }
                }
            }
        }
        .onChange(of: mgr.keepScreenOn) { _ in
            updateIdleTimerState()
        }
        .onChange(of: mgr.isTransferring) { _ in
            updateIdleTimerState()
        }
        .onChange(of: mgr.savedPeers) { _ in
            if activeConnectedPeers.isEmpty {
                uiState.isTempFillOverride = false
            }
            syncInputsWithConnectionState()
        }
        .onChange(of: mgr.peerConnectedTick) { _ in
            uiState.isTempFillOverride = false
            syncInputsWithConnectionState()
            if uiState.showZoomedQr {
                uiState.showZoomedQr = false
            }
        }
        .onChange(of: mgr.peerConnectFailedTick) { _ in
            if uiState.isTempFillOverride {
                uiState.isTempFillOverride = false
                uiState.ipInput = uiState.savedLockedIp
                uiState.codeInput = uiState.savedLockedCode
            }
        }
        .sheet(isPresented: $uiState.showTargetSheet) {
            let connectedList = mgr.connectedPeers()
            NavigationView {
                List(connectedList) { peer in
                    Button {
                        if uiState.selectedTargetIds.contains(peer.deviceId) {
                            uiState.selectedTargetIds.remove(peer.deviceId)
                        } else {
                            uiState.selectedTargetIds.insert(peer.deviceId)
                        }
                    } label: {
                        HStack {
                            Text("\(peer.name) (\(peer.ip))")
                            Spacer()
                            if uiState.selectedTargetIds.contains(peer.deviceId) {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                .navigationTitle("选择接收设备（当前连接 \(connectedList.count) 台）")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") {
                            let leftover = uiState.pendingUrls
                            uiState.pendingUrls = []
                            uiState.pendingClip = nil
                            uiState.selectedTargetIds = []
                            uiState.showTargetSheet = false
                            StorageManager.shared.cleanupTempFileUrls(leftover)
                        }
                    }
                    ToolbarItem(placement: .principal) {
                        Text("选择接收设备（当前连接 \(connectedList.count) 台）")
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.72)
                    }
                    ToolbarItemGroup(placement: .confirmationAction) {
                        Button("反选") {
                            let allIds = Set(connectedList.map { $0.deviceId })
                            uiState.selectedTargetIds = allIds.subtracting(uiState.selectedTargetIds)
                        }
                        Button("确认发送") {
                            let ids = Array(uiState.selectedTargetIds)
                            let urlsToSend = uiState.pendingUrls
                            let clipToSend = uiState.pendingClip
                            uiState.pendingUrls = []
                            uiState.pendingClip = nil
                            uiState.selectedTargetIds = []
                            uiState.showTargetSheet = false
                            guard !ids.isEmpty else {
                                StorageManager.shared.cleanupTempFileUrls(urlsToSend)
                                return
                            }
                            if !urlsToSend.isEmpty { mgr.sendFiles(urls: urlsToSend, targetIds: ids) }
                            if let c = clipToSend { mgr.sendClipboard(text: c, targetIds: ids) }
                        }
                        .disabled(uiState.selectedTargetIds.isEmpty)
                    }
                }
            }
            .onDisappear {
                uiState.selectedTargetIds = []
                if !uiState.pendingUrls.isEmpty {
                    let leftover = uiState.pendingUrls
                    uiState.pendingUrls = []
                    uiState.pendingClip = nil
                    StorageManager.shared.cleanupTempFileUrls(leftover)
                }
            }
        }
    }
}

// MARK: - 关于界面与 GitHub Release 检查更新
private struct AboutSheetView: View {
    @Environment(\.presentationMode) private var presentationMode
    var onClose: (() -> Void)? = nil
    @State private var isChecking = false
    @State private var statusMessage: String?
    @State private var newVersionTag: String?
    @State private var releaseUrl: URL?
    @State private var showNewVersionAlert = false

    private let projectUrlString = "https://github.com/softmgr/MFiles-Public"

    private func closeSelf() {
        if let onClose = onClose {
            onClose()
        } else {
            presentationMode.wrappedValue.dismiss()
        }
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 12) {
                Spacer().frame(height: 12)

                if let logo = UIImage(named: "QrLogo") {
                    Image(uiImage: logo)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 80, height: 80)
                        .cornerRadius(18)
                        .shadow(color: Color.black.opacity(0.12), radius: 6, x: 0, y: 3)
                }

                Text(Constants.APP_NAME)
                    .font(.title2.weight(.bold))

                VStack(spacing: 5) {
                    Text("版本：\(Constants.APP_VERSION)")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    Text("作者：\(Constants.APP_AUTHOR)")
                        .font(.subheadline)
                        .foregroundColor(.secondary)

                    Button {
                        if let url = URL(string: projectUrlString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        Text(projectUrlString)
                            .font(.footnote)
                            .foregroundColor(.accentColor)
                            .underline()
                    }
                    .padding(.top, 2)

                    Text("Copyright © 2026 softmgr. All rights reserved.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .padding(.top, 2)
                }

                VStack(spacing: 10) {
                    Button {
                        checkGithubUpdate()
                    } label: {
                        HStack(spacing: 8) {
                            if isChecking {
                                ProgressView()
                            }
                            Text(isChecking ? "正在检查更新..." : "检查更新")
                                .font(.subheadline.weight(.semibold))
                        }
                        .frame(width: 200, height: 42)
                        .background(Color.accentColor)
                        .foregroundColor(.white)
                        .cornerRadius(10)
                    }
                    .disabled(isChecking)

                    Button {
                        closeSelf()
                    } label: {
                        Text("关闭")
                            .font(.subheadline.weight(.medium))
                            .frame(width: 200, height: 40)
                            .background(Color(.secondarySystemBackground))
                            .foregroundColor(.primary)
                            .cornerRadius(10)
                    }
                }
                .padding(.top, 10)

                if let msg = statusMessage {
                    Text(msg)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                Spacer()
            }
            .padding()
            .navigationTitle("关于")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        closeSelf()
                    }
                }
            }
            .alert(isPresented: $showNewVersionAlert) {
                Alert(
                    title: Text("发现新版本 \(newVersionTag ?? "")"),
                    message: Text("当前版本：\(Constants.APP_VERSION)\n是否立即前往更新页面下载？"),
                    primaryButton: .default(Text("立即前往")) {
                        if let url = releaseUrl {
                            UIApplication.shared.open(url)
                        }
                    },
                    secondaryButton: .cancel(Text("稍后再说"))
                )
            }
        }
    }

    private func checkGithubUpdate() {
        guard !isChecking,
              let url = URL(string: "https://api.github.com/repos/\(Constants.GITHUB_REPO)/releases/latest") else {
            return
        }
        isChecking = true
        statusMessage = nil

        var req = URLRequest(url: url)
        req.timeoutInterval = 8.0
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

        URLSession.shared.dataTask(with: req) { data, response, error in
            DispatchQueue.main.async {
                isChecking = false
                if let error = error {
                    statusMessage = "检查更新失败：\(error.localizedDescription)"
                    return
                }
                guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                      let data = data,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tagName = json["tag_name"] as? String else {
                    statusMessage = "未能获取最新版本信息"
                    return
                }

                let htmlUrlStr = (json["html_url"] as? String) ?? "https://github.com/\(Constants.GITHUB_REPO)/releases"
                if Self.isRemoteVersionNewer(remote: tagName, local: Constants.APP_VERSION) {
                    newVersionTag = tagName
                    releaseUrl = URL(string: htmlUrlStr)
                    statusMessage = "发现新版本：\(tagName)"
                    showNewVersionAlert = true
                } else {
                    statusMessage = "已是最新版"
                }
            }
        }.resume()
    }

    private static func isRemoteVersionNewer(remote: String, local: String) -> Bool {
        func parse(_ v: String) -> [Int] {
            var s = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
            if let dash = s.firstIndex(of: "-") { s = String(s[..<dash]) }
            return s.split(separator: ".").compactMap { Int($0) }
        }
        var r = parse(remote)
        var l = parse(local)
        let n = max(r.count, l.count)
        while r.count < n { r.append(0) }
        while l.count < n { l.append(0) }
        for i in 0..<n {
            if r[i] > l[i] { return true }
            if r[i] < l[i] { return false }
        }
        return false
    }
}

private struct PeerCardForegroundView: View {
    let peer: PeerInfo
    let connectedHighlightColor: Color
    let onToggleConnect: () -> Void

    var body: some View {
        let isOnlineOrConnected = peer.connected || peer.onlineInLan
        HStack(spacing: 10) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 16))
                .foregroundColor(isOnlineOrConnected ? .green : .secondary)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(peer.name)
                    .font(peer.connected ? .footnote.weight(.semibold) : .footnote)
                    .foregroundColor(peer.connected ? connectedHighlightColor : .primary)
                    .lineLimit(1)
                Text("(\(peer.ip))")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()

            Button {
                onToggleConnect()
            } label: {
                Text(peer.connected ? "断开" : "连接")
                    .font(.footnote.weight(.medium))
                    .frame(width: 78, height: 32)
                    .background(Color(.tertiarySystemFill))
                    .foregroundColor(.accentColor)
                    .cornerRadius(6)
            }
            .buttonStyle(PlainButtonStyle())
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.secondarySystemBackground))
        .edgesIgnoringSafeArea(.all)
    }
}

private struct SwipeToDeletePeerRow: View {
    let peer: PeerInfo
    let connectedHighlightColor: Color
    @Binding var openedPeerId: String?
    @Binding var isDraggingRow: Bool
    let onDismissKeyboard: () -> Void
    let onToggleConnect: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onDelete: () -> Void

    var body: some View {
        SwipeablePeerCardRepresentable(
            peer: peer,
            connectedHighlightColor: connectedHighlightColor,
            openedPeerId: $openedPeerId,
            isDraggingRow: $isDraggingRow,
            onDismissKeyboard: onDismissKeyboard,
            onToggleConnect: onToggleConnect,
            onMoveUp: onMoveUp,
            onMoveDown: onMoveDown,
            onDelete: onDelete
        )
        .frame(height: 52)
    }
}

private struct SwipeablePeerCardRepresentable: UIViewRepresentable {
    let peer: PeerInfo
    let connectedHighlightColor: Color
    @Binding var openedPeerId: String?
    @Binding var isDraggingRow: Bool
    let onDismissKeyboard: () -> Void
    let onToggleConnect: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onDelete: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> SwipeCardContainerView {
        let view = SwipeCardContainerView()
        let coord = context.coordinator
        view.onDragStateChanged = { dragging in
            DispatchQueue.main.async {
                coord.parent.isDraggingRow = dragging
            }
        }
        view.onOpenStateChanged = { isOpen in
            DispatchQueue.main.async {
                if isOpen {
                    if coord.parent.openedPeerId != coord.parent.peer.deviceId {
                        coord.parent.openedPeerId = coord.parent.peer.deviceId
                    }
                } else if coord.parent.openedPeerId == coord.parent.peer.deviceId {
                    coord.parent.openedPeerId = nil
                }
            }
        }
        view.onMoveUpTapped = {
            coord.parent.onMoveUp()
        }
        view.onMoveDownTapped = {
            coord.parent.onMoveDown()
        }
        view.onDeleteTapped = {
            if coord.parent.openedPeerId == coord.parent.peer.deviceId {
                coord.parent.openedPeerId = nil
            }
            DispatchQueue.main.async {
                coord.parent.onDelete()
            }
        }
        view.configure(rootView: makeForegroundView(container: view))
        return view
    }

    func updateUIView(_ uiView: SwipeCardContainerView, context: Context) {
        context.coordinator.parent = self
        uiView.update(rootView: makeForegroundView(container: uiView))
        let shouldBeOpen = (openedPeerId == peer.deviceId)
        if !shouldBeOpen && uiView.isOpenOrOpening {
            uiView.settle(side: .closed, velocityX: 0)
        }
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: SwipeCardContainerView, context: Context) -> CGSize? {
        return CGSize(width: proposal.width ?? 300, height: 52)
    }

    private func makeForegroundView(container: SwipeCardContainerView) -> PeerCardForegroundView {
        PeerCardForegroundView(
            peer: peer,
            connectedHighlightColor: connectedHighlightColor,
            onToggleConnect: {
                onDismissKeyboard()
                if container.isOpenOrOpening {
                    container.settle(side: .closed, velocityX: 0)
                    return
                }
                onToggleConnect()
            }
        )
    }

    final class Coordinator {
        var parent: SwipeablePeerCardRepresentable
        init(parent: SwipeablePeerCardRepresentable) {
            self.parent = parent
        }
    }
}

private final class OutsideTouchDismissRecognizer: UIGestureRecognizer {
    weak var targetView: UIView?
    var onOutsideTouch: (() -> Void)?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        requiresExclusiveTouchType = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard let touch = touches.first, let view = targetView, view.window != nil else {
            state = .failed
            return
        }
        let pt = touch.location(in: view)
        if !view.bounds.contains(pt) {
            onOutsideTouch?()
        }
        state = .failed
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
}

private final class SwipeCardContainerView: UIView, UIGestureRecognizerDelegate {
    enum SwipeOpenSide {
        case closed
        case leftDelete
        case rightReorder
    }

    private let deleteWidth: CGFloat = 74
    private let moveSingleWidth: CGFloat = 62
    private var reorderTotalWidth: CGFloat { moveSingleWidth * 2 }

    private let moveUpButton = UIButton(type: .system)
    private let moveDownButton = UIButton(type: .system)
    private let moveDivider = UIView()
    private let deleteButton = UIButton(type: .system)

    private var hostingController: UIHostingController<PeerCardForegroundView>?
    private lazy var panRecognizer = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
    private lazy var tapRecognizer = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
    private var outsideTouchRecognizer: OutsideTouchDismissRecognizer?

    private var currentOffset: CGFloat = 0
    private var panStartOffset: CGFloat = 0
    private var panStartSide: SwipeOpenSide = .closed
    private var activeSide: SwipeOpenSide = .closed
    private var lastClosedRecord: (side: SwipeOpenSide, time: TimeInterval) = (.closed, 0)
    private var scrollOffsetObs: NSKeyValueObservation?
    private var lastObservedScrollOffset: CGPoint = .zero
    private var lastDeleteTriggerTime: TimeInterval = 0

    var onDragStateChanged: ((Bool) -> Void)?
    var onOpenStateChanged: ((Bool) -> Void)?
    var onMoveUpTapped: (() -> Void)?
    var onMoveDownTapped: (() -> Void)?
    var onDeleteTapped: (() -> Void)?

    var isOpenOrOpening: Bool {
        abs(currentOffset) > 1
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        layer.cornerRadius = 8
        if #available(iOS 13.0, *) {
            layer.cornerCurve = .continuous
        }
        backgroundColor = .secondarySystemBackground

        moveUpButton.backgroundColor = .systemBlue
        moveUpButton.setTitle("上移", for: .normal)
        moveUpButton.setTitleColor(.white, for: .normal)
        moveUpButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        moveUpButton.isHidden = true
        moveUpButton.addTarget(self, action: #selector(didTapMoveUp), for: .touchUpInside)
        addSubview(moveUpButton)

        moveDownButton.backgroundColor = .systemIndigo
        moveDownButton.setTitle("下移", for: .normal)
        moveDownButton.setTitleColor(.white, for: .normal)
        moveDownButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        moveDownButton.isHidden = true
        moveDownButton.addTarget(self, action: #selector(didTapMoveDown), for: .touchUpInside)
        addSubview(moveDownButton)

        moveDivider.backgroundColor = UIColor.white.withAlphaComponent(0.28)
        moveDivider.isHidden = true
        moveDivider.isUserInteractionEnabled = false
        addSubview(moveDivider)

        deleteButton.backgroundColor = .systemRed
        deleteButton.setTitle("删除", for: .normal)
        deleteButton.setTitleColor(.white, for: .normal)
        deleteButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        deleteButton.isHidden = true
        deleteButton.addTarget(self, action: #selector(didTapDelete), for: .touchUpInside)
        addSubview(deleteButton)

        panRecognizer.delegate = self
        panRecognizer.cancelsTouchesInView = true
        addGestureRecognizer(panRecognizer)

        // 优先捕获展开态下的所有点击（含红色删除按钮），防止外层 SwiftUI onTapGesture 吞掉事件
        tapRecognizer.delegate = self
        tapRecognizer.cancelsTouchesInView = true
        addGestureRecognizer(tapRecognizer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        scrollOffsetObs?.invalidate()
        removeOutsideTouchMonitor()
    }

    private func installOutsideTouchMonitor() {
        guard let win = window else { return }
        if let existing = outsideTouchRecognizer {
            if existing.view !== win {
                existing.view?.removeGestureRecognizer(existing)
                win.addGestureRecognizer(existing)
            }
            return
        }
        let gr = OutsideTouchDismissRecognizer(target: nil, action: nil)
        gr.targetView = self
        gr.onOutsideTouch = { [weak self] in
            self?.settle(side: .closed, velocityX: 0)
        }
        win.addGestureRecognizer(gr)
        outsideTouchRecognizer = gr
    }

    private func removeOutsideTouchMonitor() {
        if let gr = outsideTouchRecognizer {
            gr.view?.removeGestureRecognizer(gr)
            outsideTouchRecognizer = nil
        }
    }

    func configure(rootView: PeerCardForegroundView) {
        let hc = UIHostingController(rootView: rootView)
        hc.view.backgroundColor = .secondarySystemBackground
        hc.view.insetsLayoutMarginsFromSafeArea = false
        hc.view.frame = bounds
        addSubview(hc.view)
        hostingController = hc
    }

    func update(rootView: PeerCardForegroundView) {
        hostingController?.rootView = rootView
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        moveUpButton.frame = CGRect(x: 0, y: 0, width: moveSingleWidth, height: bounds.height)
        moveDownButton.frame = CGRect(x: moveSingleWidth, y: 0, width: moveSingleWidth, height: bounds.height)
        moveDivider.frame = CGRect(x: moveSingleWidth - 0.5, y: 10, width: 1.0, height: max(0, bounds.height - 20))
        deleteButton.frame = CGRect(x: bounds.width - deleteWidth, y: 0, width: deleteWidth, height: bounds.height)
        if let fg = hostingController?.view {
            fg.bounds = CGRect(origin: .zero, size: bounds.size)
            fg.center = CGPoint(x: bounds.midX + currentOffset, y: bounds.midY)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        scrollOffsetObs?.invalidate()
        scrollOffsetObs = nil
        guard window != nil else {
            removeOutsideTouchMonitor()
            return
        }
        if isOpenOrOpening {
            installOutsideTouchMonitor()
        }

        var parentView = superview
        while let v = parentView {
            if let scrollView = v as? UIScrollView {
                lastObservedScrollOffset = scrollView.contentOffset
                scrollOffsetObs = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] sv, _ in
                    guard let self = self else { return }
                    let dy = abs(sv.contentOffset.y - self.lastObservedScrollOffset.y)
                    self.lastObservedScrollOffset = sv.contentOffset
                    if dy > 1.5 && self.isOpenOrOpening && self.panRecognizer.state != .began && self.panRecognizer.state != .changed {
                        self.settle(side: .closed, velocityX: 0)
                    }
                }
                break
            }
            parentView = v.superview
        }
    }

    private func updateActionButtonsVisibility(for offset: CGFloat) {
        let showDelete = (offset < -0.5)
        let showReorder = (offset > 0.5)
        deleteButton.isHidden = !showDelete
        moveUpButton.isHidden = !showReorder
        moveDownButton.isHidden = !showReorder
        moveDivider.isHidden = !showReorder
    }

    private func applyOffset(_ offset: CGFloat) {
        currentOffset = offset
        updateActionButtonsVisibility(for: offset)
        if let fg = hostingController?.view {
            fg.center = CGPoint(x: bounds.midX + offset, y: bounds.midY)
        }
    }

    func settle(side: SwipeOpenSide, velocityX: CGFloat) {
        let target: CGFloat
        switch side {
        case .closed:
            target = 0
        case .leftDelete:
            target = -deleteWidth
        case .rightReorder:
            target = reorderTotalWidth
        }

        if side == .closed && activeSide != .closed {
            lastClosedRecord = (activeSide, ProcessInfo.processInfo.systemUptime)
        }
        activeSide = side

        let distance = abs(target - currentOffset)
        let springVelocity: CGFloat = distance > 1 ? min(abs(velocityX) / distance, 12.0) : 0

        if side != .closed {
            updateActionButtonsVisibility(for: target)
            installOutsideTouchMonitor()
        } else {
            removeOutsideTouchMonitor()
        }
        onOpenStateChanged?(side != .closed)

        UIView.animate(
            withDuration: 0.28,
            delay: 0,
            usingSpringWithDamping: 0.86,
            initialSpringVelocity: springVelocity,
            options: [.allowUserInteraction, .beginFromCurrentState],
            animations: {
                self.currentOffset = target
                if let fg = self.hostingController?.view {
                    fg.center = CGPoint(x: self.bounds.midX + target, y: self.bounds.midY)
                }
            },
            completion: { _ in
                if side == .closed && abs(self.currentOffset) <= 0.5 {
                    self.updateActionButtonsVisibility(for: 0)
                }
            }
        )
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if currentOffset < -1 && !deleteButton.isHidden && deleteButton.frame.contains(point) {
            return deleteButton
        }
        if currentOffset > 1 && !moveUpButton.isHidden {
            if moveUpButton.frame.contains(point) {
                return moveUpButton
            }
            if moveDownButton.frame.contains(point) {
                return moveDownButton
            }
        }
        return super.hitTest(point, with: event)
    }

    @objc private func didTapMoveUp() {
        settle(side: .closed, velocityX: 0)
        onMoveUpTapped?()
    }

    @objc private func didTapMoveDown() {
        settle(side: .closed, velocityX: 0)
        onMoveDownTapped?()
    }

    @objc private func didTapDelete() {
        let now = Date().timeIntervalSince1970
        guard now - lastDeleteTriggerTime > 0.35 else { return }
        lastDeleteTriggerTime = now
        settle(side: .closed, velocityX: 0)
        onDeleteTapped?()
    }

    @objc private func handleTap(_ gr: UITapGestureRecognizer) {
        if gr.state == .ended && isOpenOrOpening {
            settle(side: .closed, velocityX: 0)
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === tapRecognizer {
            let pt = touch.location(in: self)
            if touch.view is UIControl ||
               deleteButton.frame.contains(pt) ||
               moveUpButton.frame.contains(pt) ||
               moveDownButton.frame.contains(pt) {
                return false
            }
        }
        return true
    }

    @objc private func handlePan(_ gr: UIPanGestureRecognizer) {
        switch gr.state {
        case .began:
            onDragStateChanged?(true)
            removeOutsideTouchMonitor()
            layer.removeAllAnimations()
            hostingController?.view.layer.removeAllAnimations()
            panStartOffset = currentOffset
            if currentOffset < -1 {
                panStartSide = .leftDelete
            } else if currentOffset > 1 {
                panStartSide = .rightReorder
            } else if activeSide != .closed {
                panStartSide = activeSide
            } else if (ProcessInfo.processInfo.systemUptime - lastClosedRecord.time) < 0.22 {
                panStartSide = lastClosedRecord.side
            } else {
                panStartSide = .closed
            }
            onOpenStateChanged?(true)
        case .changed:
            let dx = gr.translation(in: self).x
            let raw = panStartOffset + dx
            let clamped: CGFloat
            switch panStartSide {
            case .leftDelete:
                // 已展开右侧「删除」时，仅允许向右滑回 0（关闭状态），禁止继续左滑或越过 0 展开左侧按钮
                clamped = min(max(raw, -deleteWidth), 0)
            case .rightReorder:
                // 已展开左侧「上移/下移」时，仅允许向左滑回 0（关闭状态），禁止继续右滑或越过 0 展开右侧删除按钮
                clamped = min(max(raw, 0), reorderTotalWidth)
            case .closed:
                if raw > reorderTotalWidth {
                    let excess = raw - reorderTotalWidth
                    clamped = reorderTotalWidth + pow(excess, 0.72)
                } else if raw < -deleteWidth {
                    let excess = -deleteWidth - raw
                    clamped = -deleteWidth - pow(excess, 0.72)
                } else {
                    clamped = raw
                }
            }
            applyOffset(clamped)
        case .ended:
            onDragStateChanged?(false)
            let vx = gr.velocity(in: self).x
            let targetSide: SwipeOpenSide
            switch panStartSide {
            case .leftDelete:
                if vx > 240 {
                    targetSide = .closed
                } else if vx < -260 {
                    targetSide = .leftDelete
                } else {
                    targetSide = (currentOffset < -deleteWidth * 0.55) ? .leftDelete : .closed
                }
            case .rightReorder:
                if vx < -240 {
                    targetSide = .closed
                } else if vx > 260 {
                    targetSide = .rightReorder
                } else {
                    targetSide = (currentOffset > reorderTotalWidth * 0.55) ? .rightReorder : .closed
                }
            case .closed:
                if currentOffset < 0 {
                    if vx < -260 {
                        targetSide = .leftDelete
                    } else if vx > 260 {
                        targetSide = .closed
                    } else {
                        targetSide = (currentOffset < -deleteWidth * 0.42) ? .leftDelete : .closed
                    }
                } else if currentOffset > 0 {
                    if vx > 260 {
                        targetSide = .rightReorder
                    } else if vx < -260 {
                        targetSide = .closed
                    } else {
                        targetSide = (currentOffset > reorderTotalWidth * 0.42) ? .rightReorder : .closed
                    }
                } else {
                    targetSide = .closed
                }
            }
            settle(side: targetSide, velocityX: vx)
        case .cancelled, .failed:
            onDragStateChanged?(false)
            switch panStartSide {
            case .leftDelete:
                settle(side: currentOffset < -deleteWidth * 0.55 ? .leftDelete : .closed, velocityX: 0)
            case .rightReorder:
                settle(side: currentOffset > reorderTotalWidth * 0.55 ? .rightReorder : .closed, velocityX: 0)
            case .closed:
                if currentOffset < -deleteWidth * 0.5 {
                    settle(side: .leftDelete, velocityX: 0)
                } else if currentOffset > reorderTotalWidth * 0.5 {
                    settle(side: .rightReorder, velocityX: 0)
                } else {
                    settle(side: .closed, velocityX: 0)
                }
            }
        default:
            break
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === tapRecognizer {
            guard isOpenOrOpening else { return false }
            let pt = tapRecognizer.location(in: self)
            return !deleteButton.frame.contains(pt) && !moveUpButton.frame.contains(pt) && !moveDownButton.frame.contains(pt)
        }
        if gestureRecognizer === panRecognizer {
            let v = panRecognizer.velocity(in: self)
            // 45° 斜滑或纵向滚动直接放弃，交由外层 ScrollView 流畅滚动
            if abs(v.x) <= abs(v.y) * 1.35 {
                return false
            }
            // 已展开左侧「上移/下移」（卡片右移状态）时，继续向右滑不再响应，防止抽搐回弹
            if (activeSide == .rightReorder || currentOffset > 1) && v.x > 0 {
                return false
            }
            // 已展开右侧「删除」（卡片左移状态）时，继续向左滑不再响应，防止抽搐回弹
            if (activeSide == .leftDelete || currentOffset < -1) && v.x < 0 {
                return false
            }
            return true
        }
        return true
    }
}

struct SeamlessDeviceNameField: UIViewRepresentable {
    let placeholder: String
    @Binding var text: String
    var onCommit: () -> Void

    func makeUIView(context: Context) -> UITextField {
        let tf = UITextField()
        tf.borderStyle = .none
        tf.backgroundColor = .clear
        tf.font = UIFont.systemFont(ofSize: 13.5, weight: .semibold)
        tf.textColor = .label
        tf.placeholder = placeholder
        tf.returnKeyType = .done
        tf.autocorrectionType = .no
        tf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tf.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tf.delegate = context.coordinator
        tf.addTarget(context.coordinator, action: #selector(Coordinator.textChanged(_:)), for: .editingChanged)
        return tf
    }

    func updateUIView(_ uiView: UITextField, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextField, context: Context) -> CGSize? {
        return CGSize(width: proposal.width ?? 140, height: proposal.height ?? 22)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onCommit: onCommit)
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        @Binding var text: String
        var onCommit: () -> Void

        init(text: Binding<String>, onCommit: @escaping () -> Void) {
            _text = text
            self.onCommit = onCommit
        }

        @objc func textChanged(_ sender: UITextField) {
            let raw = sender.text ?? ""
            let cleaned = TransferManager.sanitizeDeviceName(raw)
            if sender.text != cleaned {
                sender.text = cleaned
            }
            text = cleaned
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            textField.resignFirstResponder()
            return true
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            onCommit()
        }
    }
}

struct FocusableNumberField: UIViewRepresentable {
    let placeholder: String
    @Binding var text: String
    @Binding var isFocused: Bool
    var isEnabled: Bool

    func makeUIView(context: Context) -> UITextField {
        let tf = UITextField()
        tf.borderStyle = .roundedRect
        tf.keyboardType = .numberPad
        tf.placeholder = placeholder
        tf.font = UIFont.preferredFont(forTextStyle: .body)
        tf.adjustsFontForContentSizeCategory = true
        tf.adjustsFontSizeToFitWidth = true
        tf.minimumFontSize = 12
        tf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tf.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tf.delegate = context.coordinator
        tf.addTarget(context.coordinator, action: #selector(Coordinator.textChanged(_:)), for: .editingChanged)
        return tf
    }

    func updateUIView(_ uiView: UITextField, context: Context) {
        if uiView.text != text {
            uiView.text = text
        }
        uiView.isEnabled = isEnabled
        if isFocused && isEnabled {
            DispatchQueue.main.async {
                if !uiView.isFirstResponder {
                    uiView.becomeFirstResponder()
                }
                let end = uiView.endOfDocument
                uiView.selectedTextRange = uiView.textRange(from: end, to: end)
                self.isFocused = false
            }
        }
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextField, context: Context) -> CGSize? {
        return CGSize(width: proposal.width ?? 112, height: proposal.height ?? 34)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        @Binding var text: String
        init(text: Binding<String>) { _text = text }
        @objc func textChanged(_ sender: UITextField) {
            text = sender.text ?? ""
        }
    }
}

struct MultiFilePicker: UIViewControllerRepresentable {
    var onPicked: ([URL]) -> Void
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onPicked: onPicked) }
    class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPicked: ([URL]) -> Void
        init(onPicked: @escaping ([URL]) -> Void) { self.onPicked = onPicked }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPicked(urls)
        }
    }
}

final class NativeFolderPicker: NSObject, UIDocumentPickerDelegate {
    static let shared = NativeFolderPicker()
    private var onPicked: ((URL) -> Void)?
    private var onCancel: (() -> Void)?

    func present(onPicked: @escaping (URL) -> Void, onCancel: (() -> Void)? = nil) {
        guard let presenter = TopVCNavigator.topMostViewController() else {
            TransferManager.shared.log("无法获取顶层视图控制器，打开目录选择器失败")
            return
        }
        self.onPicked = onPicked
        self.onCancel = onCancel

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.modalPresentationStyle = .formSheet
        picker.delegate = self
        presenter.present(picker, animated: true) {
            TransferManager.shared.log("已弹出系统目录选择器，请选择目标目录后点击右上角「打开」")
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let picked = urls.first
        let callback = onPicked
        onPicked = nil
        onCancel = nil
        controller.dismiss(animated: true) {
            if let url = picked {
                callback?(url)
            } else {
                TransferManager.shared.log("系统目录选择器返回空路径")
            }
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        let callback = onCancel
        onPicked = nil
        onCancel = nil
        controller.dismiss(animated: true) {
            callback?()
        }
    }
}

final class NativeFileExporter: NSObject, UIDocumentPickerDelegate {
    static let shared = NativeFileExporter()
    private var onCompleted: (([URL]) -> Void)?

    func export(urls: [URL], onCompleted: (([URL]) -> Void)? = nil) {
        guard !urls.isEmpty, let presenter = TopVCNavigator.topMostViewController() else { return }
        self.onCompleted = onCompleted
        let picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
        picker.modalPresentationStyle = .formSheet
        picker.delegate = self
        presenter.present(picker, animated: true, completion: nil)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let cb = onCompleted
        onCompleted = nil
        controller.dismiss(animated: true) {
            cb?(urls)
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        onCompleted = nil
        controller.dismiss(animated: true, completion: nil)
    }
}

final class NativePhotoPickerDelegate: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    static let shared = NativePhotoPickerDelegate()
    var onPicked: ((UIImage) -> Void)?

    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        picker.dismiss(animated: true) {
            if let img = info[.originalImage] as? UIImage {
                self.onPicked?(img)
            }
        }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true, completion: nil)
    }
}

struct QrScannerSheet: View {
    @State private var torchOn = false
    @State private var statusHint = "将取景框对准 传送门 二维码（支持双指缩放 / 点击对焦）"
    var onScanned: (String) -> Void
    var onClose: () -> Void

    private func openNativePhotoLibrary() {
        guard let topVC = TopVCNavigator.topMostViewController() else { return }
        let picker = UIImagePickerController()
        picker.sourceType = .photoLibrary
        NativePhotoPickerDelegate.shared.onPicked = { image in
            if let text = detectQrInImage(image) {
                onScanned(text)
            } else {
                statusHint = "所选图片中未检测到有效二维码"
            }
        }
        picker.delegate = NativePhotoPickerDelegate.shared
        topVC.present(picker, animated: true, completion: nil)
    }

    var body: some View {
        ZStack {
            CameraQrPreviewView(torchOn: $torchOn) { code in
                onScanned(code)
            }
            .ignoresSafeArea()

            // 原生样式取景框遮罩
            GeometryReader { geo in
                let box = min(geo.size.width, geo.size.height) * 0.66
                ZStack {
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                    RoundedRectangle(cornerRadius: 16)
                        .frame(width: box, height: box)
                        .blendMode(.destinationOut)
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(Color.green, lineWidth: 2.5)
                        .frame(width: box, height: box)
                }
                .compositingGroup()
                .allowsHitTesting(false)
            }

            VStack {
                Text(statusHint)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .foregroundColor(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.65))
                    .cornerRadius(8)
                    .padding(.horizontal, 16)
                    .padding(.top, 20)

                Spacer()

                HStack(spacing: 10) {
                    Button {
                        onClose()
                    } label: {
                        Text("取消")
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .foregroundColor(.white)
                            .background(Color.black.opacity(0.68))
                            .cornerRadius(10)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(Color.white.opacity(0.24), lineWidth: 0.8)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainButtonStyle())

                    Button {
                        torchOn.toggle()
                    } label: {
                        Text(torchOn ? "关灯" : "手电筒")
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .foregroundColor(.white)
                            .background(Color.black.opacity(0.68))
                            .cornerRadius(10)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(Color.white.opacity(0.24), lineWidth: 0.8)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainButtonStyle())

                    Button {
                        openNativePhotoLibrary()
                    } label: {
                        Text("从照片选择")
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .foregroundColor(.white)
                            .background(Color.black.opacity(0.68))
                            .cornerRadius(10)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(Color.white.opacity(0.24), lineWidth: 0.8)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainButtonStyle())
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 34)
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = TransferManager.shared.keepScreenOn || TransferManager.shared.isTransferring
        }
    }

    private func detectQrInImage(_ image: UIImage) -> String? {
        guard let ciImg = CIImage(image: image) else { return nil }
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        let features = detector?.features(in: ciImg) as? [CIQRCodeFeature]
        return features?.first?.messageString
    }
}

struct CameraQrPreviewView: UIViewControllerRepresentable {
    @Binding var torchOn: Bool
    var onFound: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerVC {
        let vc = ScannerVC()
        vc.onFound = onFound
        return vc
    }

    func updateUIViewController(_ uiViewController: ScannerVC, context: Context) {
        uiViewController.setTorch(enabled: torchOn)
    }

    final class ScannerVC: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onFound: ((String) -> Void)?
        private let session = AVCaptureSession()
        private var videoDevice: AVCaptureDevice?
        private var previewLayer: AVCaptureVideoPreviewLayer?
        private var didEmit = false
        private var isConfigured = false
        private var baseZoom: CGFloat = 1.0

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black

            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.addSublayer(layer)
            previewLayer = layer

            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            view.addGestureRecognizer(pinch)

            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            view.addGestureRecognizer(tap)

            checkCameraAndSetup()
        }

        private func checkCameraAndSetup() {
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            if status == .authorized {
                setupAndStartSession()
            } else if status == .notDetermined {
                AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                    if granted {
                        DispatchQueue.main.async {
                            self?.setupAndStartSession()
                        }
                    }
                }
            }
        }

        private func setupAndStartSession() {
            guard !isConfigured else {
                if !didEmit && !session.isRunning {
                    DispatchQueue.global(qos: .userInitiated).async {
                        self.session.startRunning()
                    }
                }
                return
            }
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else { return }
            videoDevice = device
            session.addInput(input)

            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            isConfigured = true

            if !didEmit && !session.isRunning {
                DispatchQueue.global(qos: .userInitiated).async {
                    self.session.startRunning()
                }
            }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            if isConfigured && !didEmit && !session.isRunning {
                DispatchQueue.global(qos: .userInitiated).async {
                    self.session.startRunning()
                }
            }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            if session.isRunning {
                DispatchQueue.global(qos: .userInitiated).async {
                    self.session.stopRunning()
                }
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            previewLayer?.frame = view.bounds
        }

        func setTorch(enabled: Bool) {
            guard let dev = videoDevice, dev.hasTorch else { return }
            try? dev.lockForConfiguration()
            dev.torchMode = enabled ? .on : .off
            dev.unlockForConfiguration()
        }

        @objc private func handlePinch(_ gr: UIPinchGestureRecognizer) {
            guard let dev = videoDevice else { return }
            if gr.state == .began {
                baseZoom = dev.videoZoomFactor
            }
            let maxZoom = min(dev.activeFormat.videoMaxZoomFactor, 6.0)
            let desired = max(1.0, min(baseZoom * gr.scale, maxZoom))
            try? dev.lockForConfiguration()
            dev.videoZoomFactor = desired
            dev.unlockForConfiguration()
        }

        @objc private func handleTap(_ gr: UITapGestureRecognizer) {
            guard let dev = videoDevice, let layer = previewLayer else { return }
            let pt = gr.location(in: view)
            let devicePt = layer.captureDevicePointConverted(fromLayerPoint: pt)
            try? dev.lockForConfiguration()
            if dev.isFocusPointOfInterestSupported {
                dev.focusPointOfInterest = devicePt
                dev.focusMode = .autoFocus
            }
            if dev.isExposurePointOfInterestSupported {
                dev.exposurePointOfInterest = devicePt
                dev.exposureMode = .autoExpose
            }
            dev.unlockForConfiguration()
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !didEmit,
                  let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  let str = obj.stringValue, !str.isEmpty else { return }
            didEmit = true
            session.stopRunning()
            onFound?(str)
        }
    }
}

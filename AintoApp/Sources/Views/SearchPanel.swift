import AppKit
import SwiftUI

/// Non-activating floating panel for the search interface.
/// Uses NSPanel + .nonactivatingPanel so the previously focused app keeps focus.
/// This allows "paste to frontmost app" to work after selecting a clipboard item.
@MainActor
final class SearchPanel: NSPanel, NSWindowDelegate {
    private lazy var launcherView = LauncherView(model: viewModel)
    let viewModel = SearchViewModel()
    private let openSettings: () -> Void

    /// The app that was frontmost before we showed the panel.
    private var previousApp: NSRunningApplication?

    /// Floating action panel window.
    private var actionWindow: NSWindow?
    private var actionHosting: NSHostingView<ActionPanelView>?
    private var actionSelectedIndex = 0

    init(openSettings: @escaping () -> Void) {
        self.openSettings = openSettings
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 458),
            styleMask: [.nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )

        self.contentView = launcherView
        contentMinSize = NSSize(width: 480, height: 200)
        delegate = self
        self.level = .floating
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.isMovableByWindowBackground = true
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        // The system open animation draws the shadow rim for the unmasked
        // rectangle, leaving a straight line across the rounded top corners
        // for about half a second.
        self.animationBehavior = .none

        if let cv = self.contentView {
            Theme.shapePanelWindow(cv, radius: Theme.panelRadius)
        }

        // Accept keyboard input even without activating the app
        self.becomesKeyOnlyIfNeeded = false

        viewModel.onPageChanged = { [weak self] in self?.displayPage() }
        viewModel.onSelectQuery = { [weak self] in self?.launcherView.selectQuery() }

        // Wire up the paste action
        viewModel.onPasteAndHide = { [weak self] in
            self?.pasteToFrontmostApp()
        }

        restoreOrPlacePanel()
    }

    private func displayPage() {
        if viewModel.page == .main {
            contentView = launcherView
            launcherView.update()
            launcherView.selectQuery()
        } else if contentView === launcherView {
            let hosted = NSHostingView(rootView: MainView(viewModel: viewModel))
            hosted.sizingOptions = []
            contentView = hosted
            Theme.shapePanelWindow(hosted, radius: Theme.panelRadius)
        }
    }

    private func restoreOrPlacePanel() {
        let autosaveName = "AintoLauncher"
        if !setFrameUsingName(autosaveName),
           let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            let visible = screen.visibleFrame
            var rect = frame
            rect.size.width = min(rect.width, visible.width)
            rect.size.height = min(rect.height, visible.height)
            rect.origin.x = visible.midX - rect.width / 2
            rect.origin.y = visible.maxY - rect.height - (visible.height - rect.height) / 4
            setFrame(rect, display: false)
        }
        setFrameAutosaveName(autosaveName)
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        if actionWindow != nil { hideActionPanel() }
    }

    func showPanel() {
        previousApp = NSWorkspace.shared.frontmostApplication
        if viewModel.page == .main {
            if !viewModel.query.isEmpty { viewModel.clearQuery() }
            launcherView.update()
        }

        // Do NOT call NSApp.activate — keep the previous app focused
        makeKeyAndOrderFront(nil)
        // Pick up apps installed/removed since the last time the panel opened.
        viewModel.refreshApps()
        viewModel.selectAll()
    }

    func hidePanel() {
        hideActionPanel()
        orderOut(nil)
    }

    /// Hide panel, re-activate the previous app, and simulate Cmd+V to paste.
    func pasteToFrontmostApp() {
        hidePanel()

        // Re-activate the previous app
        if let app = previousApp {
            app.activate()
        }

        // Small delay to let the app activate, then simulate Cmd+V
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            self.simulatePaste()
        }
    }

    /// Simulate Cmd+V keystroke.
    private func simulatePaste() {
        let source = CGEventSource(stateID: .combinedSessionState)

        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true) // V key
        keyDown?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)

        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false)
        keyUp?.flags = .maskCommand
        keyUp?.post(tap: .cghidEventTap)
    }

    // MARK: - Action Panel

    func showActionPanel() {
        let actions = viewModel.currentActions
        guard !actions.isEmpty else { return }
        actionSelectedIndex = 0

        let title = viewModel.results.indices.contains(viewModel.selectedIndex)
            ? viewModel.results[viewModel.selectedIndex].title : ""

        let panelView = ActionPanelView(
            title: title,
            actions: actions,
            onDismiss: { [weak self] in self?.hideActionPanel() },
            selectedIndex: actionSelectedIndex
        )
        let hosting = NSHostingView(rootView: panelView)
        hosting.frame = NSRect(origin: .zero, size: hosting.fittingSize)

        let window = NSPanel(
            contentRect: hosting.frame,
            styleMask: [.nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        Theme.shapePanelWindow(hosting, radius: Theme.popoverRadius)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.animationBehavior = .none
        window.level = .floating

        var origin = NSPoint(x: frame.maxX + 8, y: frame.maxY - hosting.frame.height - 40)
        if let visible = screen?.visibleFrame {
            if origin.x + hosting.frame.width > visible.maxX {
                origin.x = max(visible.minX, frame.minX - hosting.frame.width - 8)
            }
            origin.y = max(visible.minY, min(origin.y, visible.maxY - hosting.frame.height))
        }
        window.setFrameOrigin(origin)

        window.orderFront(nil)
        actionWindow = window
        actionHosting = hosting
        viewModel.showActionPanel = true
    }

    func hideActionPanel() {
        actionWindow?.orderOut(nil)
        actionWindow = nil
        actionHosting = nil
        viewModel.showActionPanel = false
        actionSelectedIndex = 0
    }

    func updateActionPanelSelection() {
        guard let hosting = actionHosting else { return }
        let actions = viewModel.currentActions
        let title = viewModel.results.indices.contains(viewModel.selectedIndex)
            ? viewModel.results[viewModel.selectedIndex].title : ""

        let panelView = ActionPanelView(
            title: title,
            actions: actions,
            onDismiss: { [weak self] in self?.hideActionPanel() },
            selectedIndex: actionSelectedIndex
        )
        // Swap the root view rather than the hosting view, which carries the
        // window's rounded mask and edge.
        hosting.rootView = panelView
    }

    var isPanelVisible: Bool {
        isVisible && isKeyWindow
    }

    // Auto-hide when losing focus
    override func resignKey() {
        super.resignKey()
        hidePanel()
    }

    // NSPanel override: allow key events even when app is not active
    override var canBecomeKey: Bool { true }

    private var localEventMonitor: Any?

    private func installKeyMonitor() {
        guard localEventMonitor == nil else { return }
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isKeyWindow else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let keyCode = Int(event.keyCode)
            let hasCmd = flags.contains(.command)

            if flags.intersection([.command, .shift, .option, .control]) == .command,
               event.charactersIgnoringModifiers == "," {
                self.openSettings()
                return nil
            }

            if self.viewModel.page == .main,
               [36, 53, 125, 126].contains(keyCode) || (hasCmd && keyCode == 40) {
                self.launcherView.finishSearch()
            }

            // Forward standard text editing shortcuts to first responder.
            // NonActivatingPanel doesn't receive Edit menu actions automatically.
            if hasCmd, self.firstResponder is NSTextView {
                let action: Selector? = switch keyCode {
                case 6: flags.contains(.shift) ? Selector(("redo:")) : Selector(("undo:")) // Z
                case 0: #selector(NSText.selectAll(_:))  // A
                case 7: #selector(NSText.cut(_:))        // X
                case 8: #selector(NSText.copy(_:))       // C
                case 9: #selector(NSText.paste(_:))      // V
                default: nil
                }
                if let action {
                    NSApp.sendAction(action, to: nil, from: nil)
                    return nil
                }
            }

            // Cmd+K — toggle action panel
            if hasCmd && keyCode == 40 { // K key
                if self.viewModel.showActionPanel {
                    self.hideActionPanel()
                } else {
                    self.showActionPanel()
                }
                return nil
            }

            // When action panel is shown, handle its navigation
            if self.viewModel.showActionPanel {
                let actions = self.viewModel.currentActions
                switch keyCode {
                case 125: // Down
                    if self.actionSelectedIndex < actions.count - 1 {
                        self.actionSelectedIndex += 1
                        self.updateActionPanelSelection()
                    }
                    return nil
                case 126: // Up
                    if self.actionSelectedIndex > 0 {
                        self.actionSelectedIndex -= 1
                        self.updateActionPanelSelection()
                    }
                    return nil
                case 36: // Enter — run selected action
                    if self.actionSelectedIndex < actions.count {
                        let action = actions[self.actionSelectedIndex]
                        action.action()
                        self.hideActionPanel()
                        if !action.keepPanel {
                            self.hidePanel()
                        }
                    }
                    return nil
                case 53: // Escape — close action panel
                    self.hideActionPanel()
                    return nil
                default:
                    return event
                }
            }

            // Cmd+Enter: save snippet form
            if hasCmd && keyCode == 36 {
                if self.viewModel.isEditingSnippet {
                    self.viewModel.saveEditingSnippet()
                    return nil
                }
            }

            // Cmd+N: new snippet
            if hasCmd && keyCode == 45 { // N key
                if self.viewModel.page == .snippets && !self.viewModel.isEditingSnippet {
                    self.viewModel.addSnippet()
                    return nil
                }
            }

            // Cmd+D or Cmd+Backspace — delete selected item
            if hasCmd && (keyCode == 2 || keyCode == 51) { // D key or Backspace
                if self.viewModel.page == .snippets && !self.viewModel.isEditingSnippet {
                    let items = self.viewModel.filteredSnippets
                    if self.viewModel.snippetSelectedIndex < items.count {
                        self.viewModel.deleteSnippet(id: items[self.viewModel.snippetSelectedIndex].id)
                    }
                    return nil
                }
                if self.viewModel.page == .clipboard {
                    let items = self.viewModel.filteredClipboardItems
                    if self.viewModel.clipboardSelectedIndex < items.count {
                        self.viewModel.deleteClipboardItem(id: items[self.viewModel.clipboardSelectedIndex].id)
                    }
                    return nil
                }
            }

            // Cmd+E: edit selected snippet
            if hasCmd && keyCode == 14 { // E key
                if self.viewModel.page == .snippets && !self.viewModel.isEditingSnippet {
                    self.viewModel.editSelectedSnippet()
                    return nil
                }
            }

            // Let the IME handle Enter/Escape/arrows while composing
            // (marked text means the input method is mid-composition).
            if let textView = self.firstResponder as? NSTextView,
               textView.hasMarkedText(),
               [36, 53, 125, 126].contains(keyCode) {
                return event
            }

            switch keyCode {
            case 53 where self.viewModel.isEditingSnippet: // Escape in snippet edit — cancel
                self.viewModel.cancelEditingSnippet()
                return nil
            case 125: // Down arrow
                self.viewModel.moveSelection(by: 1)
                return nil
            case 126: // Up arrow
                self.viewModel.moveSelection(by: -1)
                return nil
            case 36: // Enter/Return
                self.viewModel.openSelected()
                if self.viewModel.page == .main {
                    self.hidePanel()
                }
                return nil
            case 53: // Escape
                if self.viewModel.page != .main {
                    self.viewModel.goBack()
                } else if self.viewModel.query.isEmpty {
                    self.hidePanel()
                } else {
                    self.viewModel.clearQuery()
                }
                return nil
            default:
                return event
            }
        }
    }

    private func removeKeyMonitor() {
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
            localEventMonitor = nil
        }
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        super.makeKeyAndOrderFront(sender)
        installKeyMonitor()
    }

    override func orderOut(_ sender: Any?) {
        removeKeyMonitor()
        super.orderOut(sender)
    }
}

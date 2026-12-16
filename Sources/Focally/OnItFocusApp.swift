import Observation
import SwiftUI
import os.log

@main
struct FocallyApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

enum MenuBarPopoverRouting {
    enum Action: Equatable {
        case show
        case close
        case reanchor
    }

    static func action(
        isShown: Bool,
        currentScreenFrame: CGRect?,
        targetScreenFrame: CGRect
    ) -> Action {
        guard isShown else { return .show }
        guard currentScreenFrame == targetScreenFrame else { return .reanchor }
        return .close
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    private let logger = Logger.app
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var eventMonitor: Any?
    private var mainWindow: NSWindow?
    private var setupWindow: NSWindow?
    private var themeObserver: NSObjectProtocol?
    let dndService = DNDService.shared
    let presenceCoordinator = DefaultPresenceCoordinator.shared
    let focusIntegrationService = FocusIntegrationService.shared
    let shortcutsService = ManagedFocusShortcutsService.shared
    let slackService = SlackService.shared
    private lazy var calendarService = CalendarSlackIntegrationService(
        presenceCoordinator: presenceCoordinator
    )
    let notificationService = NotificationService()
    let focusModeStore = FocusModeStore()
    let usageTracker = EmojiUsageTracker.shared
    let emojiCacheService = EmojiCacheService.shared
    let updateChecker = UpdateCheckerService.shared
    let permissionService = PermissionService.shared
    private lazy var settingsStore = SettingsStore()
    let appLanguage = AppLanguage.shared
    private lazy var dndReliabilityService = DNDReliabilityService(
        core: dndService,
        verifier: ControlCenterFocusVerifier(),
        escalator: shortcutsService
    )
    private lazy var callDetector = MediaDeviceCallDetector(
        deviceListener: SystemMediaDeviceListener(),
        attributor: SystemCallProcessAttributor(),
        clientFilter: CallProcessAttributor(
            ownBundleIdentifier: Bundle.main.bundleIdentifier ?? "app.focally.mac"
        )
    )
    private lazy var timerService = FocusTimerService(
        settingsStore: settingsStore,
        soundPlayer: .shared,
        notificationService: notificationService,
        dndService: dndService,
        focusIntegrationService: focusIntegrationService
    )
    private lazy var workspaceLifecycleCoordinator = WorkspaceLifecycleCoordinator(
        notificationCenter: NSWorkspace.shared.notificationCenter,
        willSleepName: NSWorkspace.willSleepNotification,
        didWakeName: NSWorkspace.didWakeNotification,
        willSleep: { [weak self] in
            self?.timerService.prepareForSleep()
            self?.calendarService.prepareForSystemSleep()
        },
        didWake: { [weak self] in
            self?.timerService.reconcileAfterWake()
            self?.calendarService.reconcileAfterWake()
        }
    )
    private var timerUpdate = SecondAnchoredTimer()
    private var statusTitleAssigner = StatusTitleAssigner()

    func applicationDidFinishLaunching(_ notification: Notification) {
        SoundPlayerService.shared.syncFromSettingsStore(settingsStore)
        // fix-dnd-ownership-lifecycle: wire the DND services BEFORE restoring
        // the session — a restored session whose mode needs DND would
        // otherwise take DNDService's "no reliability service" legacy
        // CFPreferences branch instead of the shortcut-first route.
        // TASK-057: media-device call detection wiring.
        dndService.reliabilityService = dndReliabilityService
        // 4.2: the coordinator's DND ownership ledger is the reliability service.
        presenceCoordinator.dndOwnershipLedger = dndReliabilityService
        timerService.restoreSessionIfNeeded()
        workspaceLifecycleCoordinator.start()

        // slack-presence-sync 6.4: a crash during a call can leave Focally-owned
        // DND on; the persisted marker distinguishes it from the user's manual
        // Focus. A restored focus session may own the DND, so it is skipped.
        dndReliabilityService.reconcileOwnedSystemDNDAtLaunch(hasActiveRestoredSession: timerService.hasActiveSession)
        // Task 2.1: the coordinator singleton is built before timerService
        // exists — attach it now so calls pause/resume the focus session.
        presenceCoordinator.attachSessionController(timerService)
        callDetector.onCallStarted = { [weak self] client in
            self?.presenceCoordinator.callStarted(client)
        }
        callDetector.onCallEnded = { [weak self] in
            self?.presenceCoordinator.callEnded()
        }
        callDetector.start()

        // Validate Slack on every launch when a configured integration exists.
        slackService.reconnectOnLaunchIfConfigured { [weak self] succeeded in
            guard succeeded else { return }
            self?.presenceCoordinator.reapplyActivePresence()
        }

        // Check permissions post-update (detect if lost). Calendar is excluded
        // unless the user actually uses Calendar → Slack sync: an unsigned-app
        // TCC reset must not nag about a feature that is off (TASK-057).
        permissionService.checkAllPermissions()
        if calendarService.calendarSlackSyncEnabled,
           permissionService.detectPermissionLoss() {
            logger.info("Permissions lost post-update detected. Showing permission alert.")
            showPermissionLossAlert()
        } else if permissionService.detectPermissionLoss(excludingCalendar: true) {
            logger.info("Non-calendar permissions lost post-update detected. Showing permission alert.")
            showPermissionLossAlert()
        } else {
            permissionService.markPermissionsVerified()
        }

        showSetupIfNeeded()
        applySavedTheme()
        notificationService.requestAuthorization()

        setupStatusBar()

        NotificationCenter.default.addObserver(
            self, selector: #selector(screenDidChange(_:)),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )

        // Notice presence flips the menu-bar mic indication — event-driven,
        // no polling.
        NotificationCenter.default.addObserver(
            self, selector: #selector(noticePresenceDidChange(_:)),
            name: .noticePresenceDidChange, object: nil
        )

        let popover = NSPopover()
        popover.contentSize = NSSize(width: 320, height: 520)
        popover.behavior = .transient
        let contentView = MenuBarDropdownView(onAddMode: { [weak self] in
            self?.openAddMode()
        })
            .environment(settingsStore)
            .environment(SoundPlayerService.shared)
            .environment(timerService)
            .environment(dndService)
            .environment(focusIntegrationService)
            .environment(shortcutsService)
            .environment(slackService)
            .environment(calendarService)
            .environment(focusModeStore)
            .environment(usageTracker)
            .environment(updateChecker)
            .environment(appLanguage)
            .environment(TaskService.shared)
            .environment(FocusMetricsService.shared)
            .environment(\.locale, appLanguage.locale)
        popover.contentViewController = NSHostingController(rootView: contentView)
        self.popover = popover
        observeTimerService()
        observeSlackEmojiCatalog()
        warmEmojiCacheIfNeeded()
        calendarService.startIfEnabled()

        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            if let popover = self?.popover, popover.isShown {
                popover.performClose(nil)
            }
        }

        themeObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.settingsStore.loadFromDefaults()
                if let settingsStore = self?.settingsStore {
                    SoundPlayerService.shared.syncFromSettingsStore(settingsStore)
                }
                self?.applySavedTheme()
            }
        }

        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.modifierFlags.contains([.command, .shift]) && event.characters == "f" {
                self?.openMainWindow()
                return nil
            }
            return event
        }
    }

    @objc func togglePopover() {
        guard let button = statusItem?.button, let popover = popover else { return }

        if let event = NSApp.currentEvent, event.type == .rightMouseUp {
            showContextMenu(button: button)
            return
        }

        let mouseLocation = NSEvent.mouseLocation
        guard let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) })
            ?? button.window?.screen
            ?? NSScreen.main else {
            logger.warning("Could not detect target screen for menu-bar popover")
            return
        }

        let action = MenuBarPopoverRouting.action(
            isShown: popover.isShown,
            currentScreenFrame: popover.contentViewController?.view.window?.screen?.frame,
            targetScreenFrame: targetScreen.frame
        )

        switch action {
        case .close:
            popover.performClose(button)
        case .reanchor:
            popover.close()
            showPopover(popover, relativeTo: button)
        case .show:
            showPopover(popover, relativeTo: button)
        }
    }

    private func showPopover(_ popover: NSPopover, relativeTo button: NSStatusBarButton) {
        // Keep AppKit's native anchor relationship. Moving the popover window after
        // `show` can strand it on another display or detach its arrow from the item.
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        applySavedTheme()
    }

    private func showContextMenu(button: NSButton) {
        let menu = NSMenu()

        // Local notice indication: disabled status item while a notice-mode
        // capture (microphone in use, no full presence) is active.
        if presenceCoordinator.isNoticePresenceActive {
            let noticeTitle = "Microphone in use — notice"
            let noticeItem = NSMenuItem(title: noticeTitle, action: nil, keyEquivalent: "")
            noticeItem.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: noticeTitle)
            noticeItem.isEnabled = false
            menu.addItem(noticeItem)
            menu.addItem(NSMenuItem.separator())
        }

        if timerService.hasSession {
            let pauseTitle = timerService.isPaused ? "Resume Session" : "Pause Session"
            let pauseImage = timerService.isPaused ? "play.fill" : "pause.fill"
            let pauseItem = NSMenuItem(title: pauseTitle, action: #selector(togglePauseSession), keyEquivalent: "")
            pauseItem.image = NSImage(systemSymbolName: pauseImage, accessibilityDescription: pauseTitle)
            pauseItem.target = self
            menu.addItem(pauseItem)

            let endItem = NSMenuItem(title: "End Session", action: #selector(endSession), keyEquivalent: "")
            endItem.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "End")
            endItem.target = self
            menu.addItem(endItem)
            menu.addItem(NSMenuItem.separator())
        }

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Settings")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let setupItem = NSMenuItem(title: "Setup…", action: #selector(openSetupWindow), keyEquivalent: "")
        setupItem.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "Setup")
        setupItem.target = self
        menu.addItem(setupItem)

        let aboutItem = NSMenuItem(title: aboutMenuTitle, action: nil, keyEquivalent: "")
        aboutItem.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: "About Focally")
        aboutItem.isEnabled = false
        menu.addItem(aboutItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit Focally", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        let buttonOrigin = button.window?.convertToScreen(NSRect(origin: button.frame.origin, size: button.frame.size)).origin ?? .zero
        menu.popUp(positioning: nil, at: NSPoint(x: buttonOrigin.x, y: buttonOrigin.y - 2), in: nil)
    }

    @objc func togglePauseSession() {
        timerService.togglePause()
    }

    @objc func endSession() {
        timerService.endSession()
    }

    @objc func openSettings() {
        if popover?.isShown == true {
            popover?.performClose(nil)
        }
        openMainWindow()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            NotificationCenter.default.post(name: .focusNavigateToSettings, object: nil)
        }
    }

    @objc func openAddMode() {
        if popover?.isShown == true {
            popover?.performClose(nil)
        }
        openMainWindow()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            NotificationCenter.default.post(name: .focusAddMode, object: nil)
        }
    }

    @objc func openMainWindow() {
        if popover?.isShown == true {
            popover?.performClose(nil)
        }

        if let mainWindow {
            // Move to active screen on existing window
            moveWindowToActiveScreen(mainWindow)
            mainWindow.makeKeyAndOrderFront(nil)
            mainWindow.orderFrontRegardless()
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hostingView = MainWindow()
            .environment(settingsStore)
            .environment(SoundPlayerService.shared)
            .environment(timerService)
            .environment(dndService)
            .environment(focusIntegrationService)
            .environment(shortcutsService)
            .environment(slackService)
            .environment(calendarService)
            .environment(focusModeStore)
            .environment(usageTracker)
            .environment(updateChecker)
            .environment(appLanguage)
            .environment(TaskService.shared)
            .environment(FocusMetricsService.shared)
            .environment(\.locale, appLanguage.locale)
        let window = NSWindow(contentViewController: NSHostingController(rootView: hostingView))
        window.title = "Focally Settings"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 1200, height: 800))
        window.minSize = NSSize(width: 900, height: 600)

        // Move to active screen instead of center()
        moveWindowToActiveScreen(window)

        mainWindow = window
        applySavedTheme()
        window.makeKeyAndOrderFront(nil as Any?)
        window.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Moves window to the screen where the mouse is currently located
    private func moveWindowToActiveScreen(_ window: NSWindow) {
        let mouseLocation = NSEvent.mouseLocation
        guard let activeScreen = NSScreen.screens.first(where: { screen in
            screen.frame.contains(mouseLocation)
        }) ?? NSScreen.main else {
            logger.warning("Could not detect active screen for main window, using center")
            window.center()
            return
        }

        let screenFrame = activeScreen.visibleFrame
        let windowFrame = window.frame

        // Center window in the detected screen
        let x = screenFrame.midX - windowFrame.width / 2
        let y = screenFrame.midY - windowFrame.height / 2

        window.setFrame(
            NSRect(
                x: x,
                y: y,
                width: windowFrame.width,
                height: windowFrame.height
            ),
            display: true
        )
    }

    @objc func openSetupWindow() {
        if popover?.isShown == true {
            popover?.performClose(nil)
        }
        showSetupWindow()
    }

    @objc func quitApp() {
        NSApp.terminate(nil)
    }

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "timer", accessibilityDescription: "Focally")
            button.action = #selector(togglePopover)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusTitleAssigner.reset()
        updateStatusBar()
    }

    @objc private func screenDidChange(_ notification: Notification) {
        if statusItem == nil || statusItem?.button == nil {
            logger.info("Status item lost after screen change, recreating")
            setupStatusBar()
        }
    }

    @objc private func noticePresenceDidChange(_ notification: Notification) {
        updateStatusBar()
    }

    private func updateStatusBar() {
        guard let button = statusItem?.button else { return }

        if timerService.hasSession {
            let currentEmoji = timerService.currentEmoji
            let emojiString = EmojiValidator.convertShortcodeToUnicode(
                currentEmoji,
                workspaceEmojis: slackService.workspaceEmojiCodes
            ) ?? currentEmoji

            // Try to load custom emoji from cache as NSImage
            var emojiImage: NSImage? = nil
            if EmojiValidator.isCustomWorkspaceEmoji(currentEmoji, workspaceEmojiCodes: slackService.workspaceEmojiCodes),
               let urlString = slackService.workspaceEmojiImageURLs[currentEmoji],
               let url = URL(string: urlString) {
                // Synchronous load from cache (already downloaded by EmojiCacheService)
                if let cached = emojiCacheService.cachedEmojiURL(for: currentEmoji),
                   let nsImg = NSImage(contentsOf: cached) {
                    emojiImage = nsImg
                }
            }

            // Build composite image: emoji + time text
            let timeText = timerService.remainingMinutesString
            let composite = Self.renderMenuBarImage(
                emoji: emojiString,
                emojiImage: emojiImage,
                timeText: timeText,
                isPaused: timerService.isPaused
            )
            button.image = composite
            if let title = statusTitleAssigner.title(for: "  \(timerService.currentActivity)") {
                button.title = title
            }
        } else if presenceCoordinator.isNoticePresenceActive {
            // Local notice indication: microphone in use, no full presence.
            // Reverts via the noticePresenceDidChange observer below.
            let noticeDescription = "Microphone in use — notice"
            let micIcon = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: noticeDescription)
            micIcon?.isTemplate = true
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            button.image = micIcon?.withSymbolConfiguration(config)
            if let title = statusTitleAssigner.title(for: "") {
                button.title = title
            }
        } else {
            let timerIcon = NSImage(systemSymbolName: "timer", accessibilityDescription: "Focally")
            timerIcon?.isTemplate = true
            // Set appropriate size for status bar (menu bar icons are typically 16-20px)
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            button.image = timerIcon?.withSymbolConfiguration(config)
            if let title = statusTitleAssigner.title(for: "") {
                button.title = title
            }
        }

        statusItem?.length = NSStatusItem.variableLength
    }

    /// Renders a composite NSImage for the menu bar: emoji + time text.
    private static func renderMenuBarImage(emoji: String, emojiImage: NSImage?, timeText: String, isPaused: Bool) -> NSImage {
        let emojiSize: CGFloat = 11
        let fontSize: CGFloat = 12
        let padding: CGFloat = 2
        let gap: CGFloat = 4

        // Measure text
        let textFont = NSFont.systemFont(ofSize: fontSize)
        let textAttrs: [NSAttributedString.Key: Any] = [
            .font: textFont,
            .foregroundColor: NSColor.labelColor
        ]
        let textString = NSAttributedString(string: " \(timeText)", attributes: textAttrs)
        let textSize = textString.size()

        // Emoji dimension — fix to menu bar height
        let emojiFont = NSFont.systemFont(ofSize: emojiSize)
        let emojiAttrs: [NSAttributedString.Key: Any] = [.font: emojiFont]
        let emojiAttrStr = NSAttributedString(string: emoji, attributes: emojiAttrs)
        let emojiMeasureSize = emojiAttrStr.size()
        let emojiDim = emojiSize  // Fixed size, don't let it grow

        // Pause/play icon
        let iconDim: CGFloat = 10
        let iconFont = NSFont.systemFont(ofSize: iconDim)
        let iconStr = isPaused ? "▶" : "⏸"
        let iconAttrs: [NSAttributedString.Key: Any] = [.font: iconFont, .foregroundColor: NSColor.secondaryLabelColor]
        let iconAttrStr = NSAttributedString(string: iconStr, attributes: iconAttrs)
        let iconSize = iconAttrStr.size()

        let totalWidth = padding + emojiDim + gap + iconSize.width + gap + textSize.width + padding
        let totalHeight: CGFloat = max(22, emojiDim + 4)

        let img = NSImage(size: NSSize(width: totalWidth, height: totalHeight))
        img.lockFocus()

        // Draw emoji
        let emojiPoint = NSPoint(x: padding, y: (totalHeight - emojiMeasureSize.height) / 2)
        if let emojiImage {
            let resized = emojiImage.resized(to: NSSize(width: emojiDim, height: emojiDim))
            resized.draw(in: NSRect(origin: emojiPoint, size: NSSize(width: emojiDim, height: emojiDim)))
        } else {
            emojiAttrStr.draw(at: emojiPoint)
        }

        // Draw pause/play icon
        let iconY = (totalHeight - iconSize.height) / 2
        iconAttrStr.draw(at: NSPoint(x: padding + emojiDim + gap, y: iconY))

        // Draw time text
        let textY = (totalHeight - textSize.height) / 2
        textString.draw(at: NSPoint(x: padding + emojiDim + gap + iconSize.width + gap, y: textY))

        img.unlockFocus()
        return img
    }

    private func observeTimerService() {
        withObservationTracking {
            _ = timerService.pomodoroState
            _ = timerService.hasSession
            _ = timerService.isPaused
            _ = timerService.currentEmoji
            _ = timerService.currentActivity
            _ = timerService.remainingMinutesString
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleTimerServiceChange()
                self.observeTimerService()
            }
        }

        handleTimerServiceChange()
    }

    private func handleTimerServiceChange() {
        updateStatusBar()

        if timerService.pomodoroState == .idle {
            stopStatusBarUpdates()
            updateStatusBar()
        } else if !timerUpdate.isRunning {
            startStatusBarUpdates()
        }
    }

    private func observeSlackEmojiCatalog() {
        withObservationTracking {
            _ = slackService.workspaceEmojiImageURLs
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.warmEmojiCacheIfNeeded()
                self.observeSlackEmojiCatalog()
            }
        }
    }

    private func warmEmojiCacheIfNeeded() {
        let emojiURLs = slackService.workspaceEmojiImageURLs
        guard !emojiURLs.isEmpty else { return }

        Task(priority: .utility) {
            await self.emojiCacheService.warmCache(with: emojiURLs)
        }
    }

    private func startStatusBarUpdates() {
        guard !timerUpdate.isRunning else { return }
        timerUpdate.start { [weak self] in
            Task { @MainActor [weak self] in
                self?.updateStatusBar()
            }
        }
    }

    private func stopStatusBarUpdates() {
        timerUpdate.stop()
    }

    private func applySavedTheme() {
        let appearance = appearance(for: settingsStore.appTheme)
        NSApp.appearance = appearance
        statusItem?.button?.appearance = appearance
        popover?.appearance = appearance
        popover?.contentViewController?.view.appearance = appearance
        popover?.contentViewController?.view.window?.appearance = appearance
        mainWindow?.appearance = appearance
        mainWindow?.contentViewController?.view.appearance = appearance
        setupWindow?.appearance = appearance
    }

    private func appearance(for theme: ThemeChoice) -> NSAppearance? {
        switch theme {
        case .light:
            return NSAppearance(named: .aqua)
        case .dark:
            return NSAppearance(named: .darkAqua)
        case .system:
            return nil
        }
    }

    private var aboutMenuTitle: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "About Focally (v\(version), build \(build))"
    }

    private func showSetupIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: "FocallySimpleSetupCompleted") else {
            logger.info("Simple setup already completed")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.showSetupWindow()
        }
    }

    private func showSetupWindow() {
        if let setupWindow {
            setupWindow.makeKeyAndOrderFront(nil)
            setupWindow.orderFrontRegardless()
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 340),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Focally Setup"
        window.isReleasedWhenClosed = false
        window.center()
        window.contentViewController = NSHostingController(rootView: FocusSetupView()
            .environment(appLanguage)
            .environment(\.locale, appLanguage.locale))
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        NSApp.activate(ignoringOtherApps: true)
        setupWindow = window
        applySavedTheme()
    }

    private func showPermissionLossAlert() {
        let alert = NSAlert()
        alert.messageText = AppLanguage.shared.localizedString("permission_loss_title")
        alert.informativeText = AppLanguage.shared.localizedString("permission_loss_message")
        alert.alertStyle = .warning
        alert.addButton(withTitle: AppLanguage.shared.localizedString("permission_loss_open_settings"))
        alert.addButton(withTitle: AppLanguage.shared.localizedString("permission_loss_dismiss"))

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            openMainWindow()
            // Esperar un momento y luego abrir settings
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                NotificationCenter.default.post(name: .focusNavigateToSettings, object: nil)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        logger.info("Application terminating - forcing cleanup of active sessions and focus integration")

        callDetector.stop()
        presenceCoordinator.callDetectionCleanupOnTerminate()
        calendarService.prepareForTermination()
        workspaceLifecycleCoordinator.stop()
        if timerService.hasSession {
            timerService.prepareForTermination()
        } else {
            // Preserve explicit cleanup for integration state outside timer sessions.
            focusIntegrationService.deactivateFocus()
        }
    }
}

extension AppDelegate: NSMenuDelegate {}

extension Notification.Name {
    static let focusNavigateToSettings = Notification.Name("focusNavigateToSettings")
    static let focusAddMode = Notification.Name("focusAddMode")
}

private extension NSImage {
    func resized(to size: NSSize) -> NSImage {
        let newImage = NSImage(size: size)
        newImage.lockFocus()
        self.draw(in: NSRect(origin: .zero, size: size),
                  from: NSRect(origin: .zero, size: self.size),
                  operation: .copy,
                  fraction: 1.0)
        newImage.unlockFocus()
        return newImage
    }
}

//
//  WindowManager.swift
//  Amethyst
//
//  Created by Ian Ynda-Hummel on 5/14/16.
//  Copyright © 2016 Ian Ynda-Hummel. All rights reserved.
//

import AppKit
import Carbon
import Foundation
import RxSwift
import Silica
import SwiftyJSON

enum TrackingError: Error {
    case unreliableFloating
    case unknownScreen
    case unknownSpace
    case alreadyTracked
}

/**
 The tolerant interval between the click and the application of a mouse move from focus.
 
 - Note:
 
 At the time of the check we confirm that the mouse is not _currently_ clicked. However, it is possible that the click happened faster than the focus notification could be processed so that when we process the focus the mouse is no longer clicked. In this case we could incorrectly move the mouse to the center of the focused window.
 
 This value is an approximation of the time between a fast click and the focus event being processed. For values larger than this we would expect the mouse to still be clicked.
 */
private let mouseMoveClickSpeedTolerance: TimeInterval = 0.3

/// The waits before each repeated attempt to decide a window's float state or to track it, in seconds. The quick ones cover a window that is still appearing; the application adoption waits follow for an application that is not answering Accessibility.
let windowTrackingDelays: [TimeInterval] = [0, 0.1, 0.4, 0.9, 1.6, 2.5] + ApplicationAdoption.delays

/// The wait before the attempt after `count` failures, or `nil` once the attempts are used up.
func windowTrackingDelay(afterFailures count: Int) -> DispatchTimeInterval? {
    guard count < windowTrackingDelays.count else {
        return nil
    }

    return .milliseconds(Int(windowTrackingDelays[count] * 1000))
}

final class WindowManager<Application: ApplicationType>: NSObject, Codable {
    typealias Window = Application.Window
    typealias Screen = Window.Screen

    struct PendingEvent {
        let screen: Screen
        let event: Change<Window>
    }

    private struct UndeterminedApplication {
        let application: NSRunningApplication
        let activationPolicyObservation: NSKeyValueObservation?
        let isFinishedLaunchingObservation: NSKeyValueObservation?

        func invalidate() {
            activationPolicyObservation?.invalidate()
            isFinishedLaunchingObservation?.invalidate()
        }
    }

    enum CodingKeys: String, CodingKey {
        case screens
    }

    let windowTransitionCoordinator: WindowTransitionCoordinator<WindowManager<Application>>
    let focusTransitionCoordinator: FocusTransitionCoordinator<WindowManager<Application>>

    private var applications: [pid_t: AnyApplication<Application>] = [:]
    private var applicationObservations: [pid_t: UndeterminedApplication] = [:]
    private var adoptionsInProgress: Set<pid_t> = []
    private var screens: Screens
    private let windows = Windows()
    private var lastReflowTime = Date()
    private var lastFocusDate: Date?
    private var pendingTabDetection: [Window.WindowID: Window] = [:]
    private var earlyFocusedWindows: Set<Window.WindowID> = []
    private var eventQueue: [PendingEvent] = []
    private var pendingHandOvers: Set<Window.WindowID> = []
    private var handOversHeldForDisplays: Set<Window.WindowID> = []
    private var heldReflows = HeldReflows()
    private var displaySettling = DisplaySettlingPolicy(attachedScreenIDs: [])
    private var displaySettlingEvaluation: DispatchWorkItem?
    private var displayHoldWindowScreenIDs: [Window.WindowID: String] = [:]
    private var displayHomes = DisplayHomes<Window.WindowID>()
    private var heldReflowCount = 0
    private lazy var displayReconfigurationObserver = DisplayReconfigurationObserver { [weak self] _, flags in
        self?.displayWasReconfigured(flags: flags)
    }

    private lazy var mouseStateKeeper = MouseStateKeeper(delegate: self)
    private lazy var applicationEventHandler = ApplicationEventHandler(delegate: self)
    private let userConfiguration: UserConfiguration
    private let disposeBag = DisposeBag()

    init(userConfiguration: UserConfiguration) {
        self.userConfiguration = userConfiguration
        self.screens = Screens()
        self.windowTransitionCoordinator = WindowTransitionCoordinator<WindowManager<Application>>()
        self.focusTransitionCoordinator = FocusTransitionCoordinator<WindowManager<Application>>(userConfiguration: userConfiguration)
        super.init()
        initialize()
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.screens = try values.decode(Screens.self, forKey: .screens)
        self.userConfiguration = UserConfiguration.shared
        self.windowTransitionCoordinator = WindowTransitionCoordinator<WindowManager<Application>>()
        self.focusTransitionCoordinator = FocusTransitionCoordinator<WindowManager<Application>>(userConfiguration: userConfiguration)
        super.init()
        initialize()
    }

    private func initialize() {
        windowTransitionCoordinator.target = self
        focusTransitionCoordinator.target = self

        addWorkspaceNotificationObserver(NSWorkspace.didHideApplicationNotification, selector: #selector(applicationDidHide(_:)))
        addWorkspaceNotificationObserver(NSWorkspace.didUnhideApplicationNotification, selector: #selector(applicationDidUnhide(_:)))
        addWorkspaceNotificationObserver(NSWorkspace.didActivateApplicationNotification, selector: #selector(workspaceApplicationDidActivate(_:)))
        addWorkspaceNotificationObserver(NSWorkspace.activeSpaceDidChangeNotification, selector: #selector(activeSpaceDidChange(_:)))
        addWorkspaceNotificationObserver(NSWorkspace.screensDidSleepNotification, selector: #selector(screensDidSleep(_:)))
        addWorkspaceNotificationObserver(NSWorkspace.willSleepNotification, selector: #selector(screensDidSleep(_:)))
        addWorkspaceNotificationObserver(NSWorkspace.screensDidWakeNotification, selector: #selector(screensDidWake(_:)))
        addWorkspaceNotificationObserver(NSWorkspace.didWakeNotification, selector: #selector(screensDidWake(_:)))
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(screenDidUnlock(_:)),
            name: ScreenLock.didUnlockNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersDidChange(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        installApplicationMonitor()

        displaySettling = DisplaySettlingPolicy(attachedScreenIDs: attachedScreenIDs())
        displayReconfigurationObserver.start()

        reevaluateWindows()
        screens.updateScreens(windowManager: self)
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    func reset() {
        screens = Screens()
        reevaluateWindows()
        screens.updateScreens(windowManager: self)
    }

    private func addWorkspaceNotificationObserver(_ name: NSNotification.Name, selector: Selector) {
        let workspaceNotificationCenter = NSWorkspace.shared.notificationCenter
        workspaceNotificationCenter.addObserver(self, selector: selector, name: name, object: nil)
    }

    @objc func applicationActivated(_ sender: AnyObject) {
        guard let focusedWindow = Window.currentlyFocused(), let screen = focusedWindow.screen() else {
            return
        }
        markScreenForReflowOnceMouseIsUp(screen)
//        doMouseFollowsFocus(focusedWindow: focusedWindow)
    }

    @objc func applicationDidLaunch(_ notification: Notification) {
        guard let launchedApplication = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            return
        }
        add(runningApplication: launchedApplication)
    }

    @objc func applicationDidTerminate(_ notification: Notification) {
        guard let terminatedApplication = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            return
        }

        guard let application = applicationWithPID(terminatedApplication.processIdentifier) else {
            return
        }

        remove(application: application)
    }

    @objc func workspaceApplicationDidActivate(_ notification: Notification) {
        guard let activatedApplication = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            return
        }

        let pid = activatedApplication.processIdentifier
        guard applications[pid] == nil, !adoptionsInProgress.contains(pid), applicationObservations[pid] == nil else {
            return
        }

        let name = activatedApplication.localizedName ?? "<unknown>"

        switch activatedApplication.isManageable {
        case .manageable:
            log.info("Adopting \(name) (pid \(pid)) on activation")
            add(runningApplication: activatedApplication)
        case .undetermined where !activatedApplication.isFinishedLaunching:
            // The application came to the front before it finished launching; it is adopted once it has.
            log.info("Watching \(name) (pid \(pid)), activated before it finished launching")
            monitorUndeterminedApplication(activatedApplication)
        case .undetermined, .unmanageable:
            break
        }
    }

    @objc func applicationDidHide(_ notification: Notification) {
        guard let hiddenApplication = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            return
        }

        guard let application = applicationWithPID(hiddenApplication.processIdentifier) else {
            return
        }

        deactivate(application: application)
    }

    @objc func applicationDidUnhide(_ notification: Notification) {
        guard let unhiddenApplication = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            return
        }

        guard let application = applicationWithPID(unhiddenApplication.processIdentifier) else {
            return
        }

        application.dropWindowsCache()
        for window in application.windows() {
            add(window: window)
        }
        activate(application: application)
    }

    @objc func activeSpaceDidChange(_ notification: Notification) {
        // Update spaces across screens so that events get distributed to the correct layouts
        screens.updateSpaces()

        for pendingEvent in eventQueue {
            distributeEventToScreen(pendingEvent.screen, change: pendingEvent.event)
        }
        eventQueue.removeAll()

        pendingTabDetection.removeAll()
        earlyFocusedWindows.removeAll()

        for runningApplication in NSWorkspace.shared.runningApplications {
            let pid = runningApplication.processIdentifier
            guard let application = applicationWithPID(pid) else {
                continue
            }

            application.dropWindowsCache()

            for window in application.windows() {
                add(window: window)
            }
        }

        windows.regenerateActiveIDCache()
        markAllScreensForReflow()
        scheduleSpaceWaitCheck()
    }

    @objc func screenParametersDidChange(_ notification: Notification) {
        noteAttachedDisplays()
        screens.updateScreens(windowManager: self)
        showDisplayHoldHUD()
    }

    @objc func screensDidSleep(_ notification: Notification) {
        guard !displaySettling.screensAreAsleep else {
            return
        }
        log.debug("Screens went to sleep")
        if !displaySettling.isHolding {
            rememberDisplayHomes()
        }
        displaySettling.screensSlept(at: Date())
        recordWakeHoldTestSleep()
        scheduleDisplaySettlingEvaluation()
    }

    @objc func screensDidWake(_ notification: Notification) {
        let wasAsleep = displaySettling.screensAreAsleep
        displaySettling.screensWoke(at: Date())
        guard wasAsleep else {
            return
        }
        log.debug("Screens woke")
        recordWakeHoldTestWake()
        scheduleDisplaySettlingEvaluation()
    }

    @objc func screenDidUnlock(_ notification: Notification) {
        recordWakeHoldTestUnlocked()
        guard !displayHomes.waitingForUnlock.isEmpty else {
            return
        }
        log.debug("Screen unlocked with \(displayHomes.waitingForUnlock.count) stranded windows waiting to be put back")
        DispatchQueue.main.asyncAfter(deadline: .now() + ScreenLock.settleAfterUnlock) { [weak self] in
            self?.putWaitingWindowsBack()
        }
    }
}

// MARK: Display settling
extension WindowManager {
    private func attachedScreenIDs() -> Set<String> {
        return Set(Screen.availableScreens.compactMap { $0.screenID() })
    }

    /// Begins a hold on reflows when a display that was attached is missing, or records the change during a hold.
    private func noteAttachedDisplays() {
        let attached = attachedScreenIDs()
        if displaySettling.displaysChanged(to: attached, at: Date()) {
            beginDisplayHold(because: "displays are missing: \(displaySettling.hold?.missingScreenIDs.sorted() ?? [])")
        } else if let hold = displaySettling.hold {
            log.debug("Displays changed while reflows are held: \(attached.count) attached, missing \(hold.missingScreenIDs.sorted())")
            recordWakeHoldTestDisplayChange(attached: attached, missing: hold.missingScreenIDs)
        }
        scheduleDisplaySettlingEvaluation()
    }

    /// Takes macOS's display notices, which arrive before the screen list changes: a removal begins a hold at once, and an addition during a hold counts as a change.
    private func displayWasReconfigured(flags: CGDisplayChangeSummaryFlags) {
        guard !flags.contains(.beginConfigurationFlag) else {
            return
        }

        if flags.contains(.removeFlag) || flags.contains(.disabledFlag) {
            if displaySettling.displayRemoved(at: Date()) {
                beginDisplayHold(because: "a display was removed")
                showDisplayHoldHUD()
            }
        } else if flags.contains(.addFlag) || flags.contains(.enabledFlag) {
            displaySettling.displayReconfigured(at: Date())
        } else {
            return
        }
        scheduleDisplaySettlingEvaluation()
    }

    private func beginDisplayHold(because reason: String) {
        heldReflowCount = 0
        displayHoldWindowScreenIDs.removeAll()
        // A hold that begins during sleep or soon after waking keeps the homes taken at sleep, from before macOS moved anything. Any other hold takes them from the layouts, since macOS may already be moving windows.
        if displaySettling.hold?.isNearWake != true || displayHomes.taken == nil {
            rememberDisplayHomes(holdIsBeginning: true)
        }
        let expected = displaySettling.hold?.expectedScreenIDs.sorted() ?? []
        log.debug("Holding reflows while displays settle, because \(reason); waiting for \(expected)")
        recordWakeHoldTestHoldBegan(because: reason)
    }

    /// Counts a tracked window arriving on another display during a hold as a sign that macOS is still putting windows back.
    private func noteWindowMoveWhileDisplaysSettle(_ window: Window) {
        guard displaySettling.isHolding, windows.isWindowTracked(window) else {
            return
        }

        let screenID = window.screen()?.screenID() ?? "none"
        let previousScreenID = displayHoldWindowScreenIDs.updateValue(screenID, forKey: window.id())
        guard previousScreenID != screenID else {
            return
        }

        log.debug("\(window) moved to screen \(screenID) while reflows are held")
        displaySettling.windowMoved(at: Date())
        scheduleDisplaySettlingEvaluation()
    }

    private func scheduleDisplaySettlingEvaluation() {
        displaySettlingEvaluation?.cancel()
        displaySettlingEvaluation = nil

        guard let deadline = displaySettling.nextEvaluation() else {
            return
        }

        let evaluation = DispatchWorkItem { [weak self] in
            self?.evaluateDisplaySettling()
        }
        displaySettlingEvaluation = evaluation
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, deadline.timeIntervalSinceNow), execute: evaluation)
    }

    private func evaluateDisplaySettling() {
        guard let settled = displaySettling.evaluate(at: Date(), attachedScreenIDs: attachedScreenIDs()) else {
            scheduleDisplaySettlingEvaluation()
            return
        }
        finishDisplayHold(settled)
    }

    /// Ends a hold on reflows at once, as re-evaluating windows does.
    func skipDisplaySettlingWait() {
        guard let settled = displaySettling.skip(at: Date(), attachedScreenIDs: attachedScreenIDs()) else {
            return
        }
        finishDisplayHold(settled)
    }

    /// Puts back the windows macOS left on another display, lets reflows run again and reflows every screen once.
    private func finishDisplayHold(_ settled: DisplaySettlingPolicy.Settled) {
        displaySettlingEvaluation?.cancel()
        displaySettlingEvaluation = nil

        let duration = String(format: "%.1f", settled.duration)
        log.debug("Releasing reflows after \(duration) s, because \(settled.reason); \(heldReflowCount) reflow requests were held")
        recordWakeHoldTestHoldEnded(settled, heldReflows: heldReflowCount)
        heldReflowCount = 0
        displayHoldWindowScreenIDs.removeAll()

        let putBack = putStrandedWindowsBack()

        // Windows that moved during the hold, and windows just put back, are handed over once to the screen they now lie on. A window waiting for the screen to unlock keeps its place in its home screen's layout until it is put back.
        let heldHandOvers = handOversHeldForDisplays.union(putBack.moved.map { $0.id() }).subtracting(putBack.waiting)
        handOversHeldForDisplays.removeAll()
        for windowID in heldHandOvers {
            if let window = windows.window(withID: windowID) {
                handOverIfMoved(window)
            }
        }

        screens.updateScreens(windowManager: self)
        hideDisplayHoldHUD()
    }

    /**
     Takes the display each tracked window is on as its home, unless stranded windows wait for the screen to unlock. A window waiting for its Space to show keeps its home.

     - Parameter holdIsBeginning: Whether a display is dropping out now. Each window's home is then the display whose layout last placed it, as `DisplayHomes.homeWhenHoldBegins` explains, and the displays counted as attached are the ones the hold waits for, rather than whichever displays macOS lists at this moment.
     */
    private func rememberDisplayHomes(holdIsBeginning: Bool = false) {
        var homes: [Window.WindowID: String] = [:]
        for window in windows.windows {
            let home: String?
            if holdIsBeginning {
                home = DisplayHomes<Window.WindowID>.homeWhenHoldBegins(
                    layoutScreenID: windows.screenID(for: window),
                    isFloating: windows.isWindowFloating(window),
                    currentScreenID: { window.screen()?.screenID() }
                )
            } else {
                home = window.screen()?.screenID()
            }
            if let home {
                homes[window.id()] = home
            }
        }
        let attached = holdIsBeginning ? displaySettling.hold?.expectedScreenIDs ?? attachedScreenIDs() : attachedScreenIDs()
        if !displayHomes.remember(homes, attached: attached, at: Date()) {
            log.debug("Keeping the homes: \(displayHomes.waitingForUnlock.count) stranded windows wait for the screen to unlock")
            recordWakeHoldTestHomesKept()
        } else if !displayHomes.waitingForSpace.isEmpty {
            log.debug("Took the homes, keeping the old ones of \(displayHomes.waitingForSpace.count) stranded windows that wait for their Space to show")
            recordWakeHoldTestHomesKeptForSpace()
        }
    }

    /// Looks again, a moment after the active Space changes, at the stranded windows waiting for their Space to show.
    private func scheduleSpaceWaitCheck() {
        guard !displayHomes.waitingForSpace.isEmpty else {
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + DisplayHomes<Window.WindowID>.settleAfterSpaceChange) { [weak self] in
            self?.putWindowsWaitingForSpaceBack()
        }
    }

    /**
     Puts back the stranded windows that waited for their Space to show, now that the active Space has changed. Only those windows are looked at: any other window away from its home since the homes were taken may have been moved there by the user.

     Nothing is done while the screens are asleep, while a hold lasts, or while the screen is locked or windows wait for it to unlock: the put-backs at the end of the hold and after the unlock look at these windows too.
     */
    private func putWindowsWaitingForSpaceBack() {
        let waiting = displayHomes.waitingForSpace
        guard !waiting.isEmpty,
            displayHomes.waitingForUnlock.isEmpty,
            !displaySettling.isHolding,
            !displaySettling.screensAreAsleep,
            !ScreenLock.isLocked() else {
            return
        }

        let putBack = putStrandedWindowsBack(among: waiting)
        guard !putBack.moved.isEmpty else {
            return
        }
        for window in putBack.moved {
            handOverIfMoved(window)
        }
        markAllScreensForReflow()
    }

    /// Puts back the stranded windows that waited for the screen to unlock, unless a hold has begun since: its end puts them back.
    private func putWaitingWindowsBack() {
        let waiting = displayHomes.waitingForUnlock
        guard !waiting.isEmpty, !displaySettling.isHolding else {
            return
        }

        let putBack = putStrandedWindowsBack()
        for windowID in waiting.union(putBack.moved.map { $0.id() }).subtracting(putBack.waiting) {
            if let window = windows.window(withID: windowID) {
                handOverIfMoved(window)
            }
        }
        markAllScreensForReflow()
    }

    /**
     Moves each window that macOS left on another display back onto its home display, now that the home display is attached again.

     A window is moved only while it is showing: one that is minimized, whose application is hidden, or that is on a Space no display is showing stays where it is, and so does one whose frame cannot be read. A window on a Space no display is showing waits for its Space to show, keeping its home. A moved window lands on the Space its home display is showing, which need not be the Space it came from. Any animation moving a window is made to let go of it before the window is moved, as a throw does. While the lock screen is up, nothing is moved: the stranded windows wait for the screen to unlock, and the homes are kept until then.

     - Parameter windowIDs: The only windows to look at, or nil to look at every stranded window. Windows not looked at keep waiting as they were.
     - Returns: The windows moved, and the stranded windows left to wait for the screen to unlock.
     */
    private func putStrandedWindowsBack(among windowIDs: Set<Window.WindowID>? = nil) -> (moved: [Window], waiting: Set<Window.WindowID>) {
        var currentScreenIDs: [Window.WindowID: String] = [:]
        for window in windows.windows {
            if let screenID = window.screen()?.screenID() {
                currentScreenIDs[window.id()] = screenID
            }
        }

        var moved: [Window] = []
        var waiting: Set<Window.WindowID> = []
        var waitingForSpace: Set<Window.WindowID> = []
        let attached = attachedScreenIDs()
        let strays = displayHomes.strays(currentScreenIDs: currentScreenIDs, attached: attached).filter { windowIDs?.contains($0.windowID) ?? true }
        let screenIsLocked = ScreenLock.isLocked()
        recordWakeHoldTestHomes(currentScreenIDs: currentScreenIDs, attached: attached, strays: strays, screenIsLocked: screenIsLocked, among: windowIDs)
        for stray in strays {
            guard let window = windows.window(withID: stray.windowID) else {
                continue
            }
            guard let home = screen(withID: stray.home) else {
                log.debug("Leaving \(window) on screen \(stray.current), away from screen \(stray.home): no screen has that display's identifier")
                recordWakeHoldTestLeftStranded(window, on: stray.current, awayFrom: stray.home, because: "no screen has that display's identifier")
                continue
            }
            guard !screenIsLocked else {
                log.debug("Leaving \(window) on screen \(stray.current), away from screen \(stray.home), until the screen is unlocked")
                recordWakeHoldTestLeftStranded(window, on: stray.current, awayFrom: stray.home, because: "the screen is locked, so it waits for the screen to unlock")
                waiting.insert(window.id())
                continue
            }
            guard window.isActive() else {
                log.debug("Leaving \(window) on screen \(stray.current), away from screen \(stray.home): it is minimized or its application is hidden")
                recordWakeHoldTestLeftStranded(window, on: stray.current, awayFrom: stray.home, because: "it is minimized or its application is hidden")
                continue
            }
            guard window.isOnScreen() else {
                log.debug("Leaving \(window) on screen \(stray.current), away from screen \(stray.home), until its Space shows")
                recordWakeHoldTestLeftStranded(window, on: stray.current, awayFrom: stray.home, because: "its Space is not showing, so it waits for its Space to show")
                waitingForSpace.insert(window.id())
                continue
            }
            let frameBefore = window.frame()
            guard !frameBefore.isNull else {
                log.debug("Leaving \(window) on screen \(stray.current), away from screen \(stray.home): its frame cannot be read")
                recordWakeHoldTestLeftStranded(window, on: stray.current, awayFrom: stray.home, because: "its position cannot be read")
                continue
            }
            let animatingScreenID = AnimatingWindows.shared.screenID(for: window.cgID())
            // An animation still sliding the window into a tile on the display it was left on must let go, or it carries the window back there.
            unpark(window, handedOff: AnimatingWindows.shared.handOff([window.cgID()]))
            window.moveScaled(to: home)
            log.debug("Put \(window) back from screen \(stray.current) on screen \(stray.home); it was at \(frameLogDescription(frameBefore))")
            recordWakeHoldTestPutBack(window, from: stray.current, to: home, frameBefore: frameBefore, animatedBy: animatingScreenID)
            moved.append(window)
        }
        if let windowIDs {
            displayHomes.wait(forUnlock: displayHomes.waitingForUnlock.union(waiting))
            displayHomes.wait(forSpace: displayHomes.waitingForSpace.subtracting(windowIDs).union(waitingForSpace))
        } else {
            displayHomes.wait(forUnlock: waiting)
            displayHomes.wait(forSpace: waitingForSpace)
        }
        return (moved, waiting)
    }

    /// Shows on every screen that Amethyst is waiting for displays, while the layout HUD is enabled.
    private func showDisplayHoldHUD() {
        guard userConfiguration.enablesLayoutHUD(), let hold = displaySettling.hold else {
            return
        }

        let missingCount = hold.missingScreenIDs.count
        let description: String
        switch missingCount {
        case 0:
            description = "Letting windows settle"
        case 1:
            description = "1 display is missing"
        default:
            description = "\(missingCount) displays are missing"
        }

        for screenManager in screens.screenManagers {
            screenManager.displayCustomHUD(title: "Waiting for Displays", description: description, duration: displaySettling.timing.longestHold)
        }
    }

    private func hideDisplayHoldHUD() {
        guard userConfiguration.enablesLayoutHUD() else {
            return
        }
        for screenManager in screens.screenManagers {
            screenManager.hideLayoutHUD(self)
        }
    }
}

// MARK: Wake-hold test
extension WindowManager {
    /// Where every tracked window sits, for the wake-hold test.
    private func wakeHoldTestPlaces(spaces: [WakeHoldTest.DisplaySpaces]? = nil) -> [WakeHoldTest.Place] {
        let positions = WakeHoldTest.spacePositions(spaces ?? wakeHoldTestSpaces())
        return windows.windows.map { wakeHoldTestPlace(for: $0, positions: positions) }
    }

    private func wakeHoldTestPlace(for window: Window, positions: [Int: WakeHoldTest.SpacePosition] = [:]) -> WakeHoldTest.Place {
        let spaceID = CGWindowsInfo<Window>.windowSpace(window)
        let position = spaceID.flatMap { positions[$0] }
        return WakeHoldTest.Place(
            windowID: window.cgID(),
            application: NSRunningApplication(processIdentifier: window.pid())?.localizedName ?? "pid \(window.pid())",
            screenID: window.screen()?.screenID(),
            spaceID: spaceID,
            isFloating: windows.isWindowFloating(window),
            spaceIndex: position?.index,
            spaceUUID: position?.uuid
        )
    }

    /// Each display's Spaces in order, with the one it is showing, for the wake-hold test.
    private func wakeHoldTestSpaces() -> [WakeHoldTest.DisplaySpaces] {
        guard let descriptions = Screen.screenDescriptions() else {
            return []
        }
        return descriptions.compactMap { description in
            guard let screenID = description["Display Identifier"].string else {
                return nil
            }
            let spaces = (CGSpacesInfo<Window>.allSpaces(fromScreenDescription: description) ?? []).map {
                WakeHoldTest.SpaceEntry(id: $0.id, uuid: $0.uuid)
            }
            let showing = CGSpacesInfo<Window>.space(fromScreenDescription: description).id
            return WakeHoldTest.DisplaySpaces(screenID: screenID, spaces: spaces, showing: showing)
        }
    }

    /// The Space each attached display is showing, for the wake-hold test.
    private func wakeHoldTestCurrentSpaces() -> [String: Int] {
        var spaces: [String: Int] = [:]
        for screen in Screen.availableScreens {
            guard let screenID = screen.screenID(), let space = CGSpacesInfo<Window>.currentSpaceForScreen(screen) else {
                continue
            }
            spaces[screenID] = space.id
        }
        return spaces
    }

    private func recordWakeHoldTestSleep() {
        guard WakeHoldTest.shared.isRecording else {
            return
        }
        let spaces = wakeHoldTestSpaces()
        WakeHoldTest.shared.screensSlept(places: wakeHoldTestPlaces(spaces: spaces), spaces: spaces)
    }

    private func recordWakeHoldTestWake() {
        guard WakeHoldTest.shared.isRecording else {
            return
        }
        WakeHoldTest.shared.screensWoke(screenIsLocked: ScreenLock.isLocked())
        let number = WakeHoldTest.shared.wakeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + WakeHoldTest.followUpDelay) { [weak self] in
            guard let self, WakeHoldTest.shared.isRecording, WakeHoldTest.shared.wantsWakeFollowUp else {
                return
            }
            WakeHoldTest.shared.followUpAfterWake(number: number, places: self.wakeHoldTestPlaces(), currentSpaces: self.wakeHoldTestCurrentSpaces())
        }
    }

    private func recordWakeHoldTestHoldBegan(because reason: String) {
        guard WakeHoldTest.shared.isRecording, let hold = displaySettling.hold else {
            return
        }
        WakeHoldTest.shared.holdBegan(
            because: reason,
            waitingFor: hold.expectedScreenIDs,
            screensAreAsleep: displaySettling.screensAreAsleep,
            placesNow: { self.wakeHoldTestPlaces() },
            displayFrames: wakeHoldTestDisplayFrames()
        )
        if let taken = displayHomes.taken, taken >= hold.began {
            var differing: [(place: WakeHoldTest.Place, placedOn: String, seemsOn: String?)] = []
            for window in windows.windows {
                guard let home = displayHomes.homes[window.id()] else {
                    continue
                }
                let seemsOn = window.screen()?.screenID()
                if seemsOn != home {
                    differing.append((wakeHoldTestPlace(for: window), home, seemsOn))
                }
            }
            WakeHoldTest.shared.homesTakenFromLayouts(count: displayHomes.homes.count, differing: differing)
        }
    }

    private func recordWakeHoldTestDisplayChange(attached: Set<String>, missing: Set<String>) {
        guard WakeHoldTest.shared.isRecording else {
            return
        }
        WakeHoldTest.shared.displaysChanged(attached: attached, missing: missing)
    }

    private func recordWakeHoldTestHoldEnded(_ settled: DisplaySettlingPolicy.Settled, heldReflows: Int) {
        guard WakeHoldTest.shared.isRecording else {
            return
        }
        let spaces = wakeHoldTestSpaces()
        WakeHoldTest.shared.holdEnded(
            after: settled.duration,
            because: "\(settled.reason)",
            heldReflows: heldReflows,
            places: wakeHoldTestPlaces(spaces: spaces),
            currentSpaces: wakeHoldTestCurrentSpaces(),
            spaces: spaces,
            displayFrames: wakeHoldTestDisplayFrames()
        )
        let number = WakeHoldTest.shared.holdCount
        DispatchQueue.main.asyncAfter(deadline: .now() + WakeHoldTest.followUpDelay) { [weak self] in
            guard let self, WakeHoldTest.shared.isRecording else {
                return
            }
            WakeHoldTest.shared.followUpAfterHold(number: number, places: self.wakeHoldTestPlaces(), currentSpaces: self.wakeHoldTestCurrentSpaces())
        }
    }

    /// Each display's frame, by the identifier Amethyst finds for it, for the wake-hold test.
    private func wakeHoldTestDisplayFrames() -> [String: CGRect] {
        var frames: [String: CGRect] = [:]
        for screen in Screen.availableScreens {
            if let screenID = screen.screenID() {
                frames[screenID] = screen.frameIncludingDockAndMenu()
            }
        }
        return frames
    }

    /// Records the homes the put-back compares windows with and every window not on its home display, or only those among `windowIDs` when the put-back looks only at them.
    private func recordWakeHoldTestHomes(
        currentScreenIDs: [Window.WindowID: String],
        attached: Set<String>,
        strays: [DisplayHomes<Window.WindowID>.Stray],
        screenIsLocked: Bool,
        among windowIDs: Set<Window.WindowID>?
    ) {
        guard WakeHoldTest.shared.isRecording, let taken = displayHomes.taken else {
            return
        }
        let strayIDs = Set(strays.map { $0.windowID })
        var away: [WakeHoldTest.AwayFromHome] = []
        for (windowID, home) in displayHomes.homes where windowIDs?.contains(windowID) ?? true {
            let current = currentScreenIDs[windowID]
            guard current != home, let window = windows.window(withID: windowID) else {
                continue
            }
            let reason: String?
            if strayIDs.contains(windowID) {
                reason = nil
            } else if let current {
                reason = attached.contains(home)
                    ? "\(WakeHoldTest.shared.describeDisplay(current)) was not attached when the homes were taken"
                    : "its home display is not attached"
            } else {
                reason = "it lies on no display"
            }
            away.append(WakeHoldTest.AwayFromHome(place: wakeHoldTestPlace(for: window), home: home, reasonLeft: reason))
        }
        WakeHoldTest.shared.homesCompared(taken: taken, attachedThen: displayHomes.screenIDs, away: away, screenIsLocked: screenIsLocked, afterSpaceChange: windowIDs != nil)
    }

    private func recordWakeHoldTestHomesKept() {
        guard WakeHoldTest.shared.isRecording else {
            return
        }
        WakeHoldTest.shared.homesKept(taken: displayHomes.taken, waiting: wakeHoldTestPlacesWaitingForUnlock())
    }

    private func recordWakeHoldTestHomesKeptForSpace() {
        guard WakeHoldTest.shared.isRecording else {
            return
        }
        let waiting = displayHomes.waitingForSpace.compactMap { windows.window(withID: $0) }.map { wakeHoldTestPlace(for: $0) }
        WakeHoldTest.shared.homesKeptForSpace(waiting: waiting)
    }

    private func recordWakeHoldTestUnlocked() {
        guard WakeHoldTest.shared.isRecording else {
            return
        }
        WakeHoldTest.shared.screenUnlocked(waiting: wakeHoldTestPlacesWaitingForUnlock(), after: ScreenLock.settleAfterUnlock)
    }

    private func wakeHoldTestPlacesWaitingForUnlock() -> [WakeHoldTest.Place] {
        return displayHomes.waitingForUnlock.compactMap { windows.window(withID: $0) }.map { wakeHoldTestPlace(for: $0) }
    }

    private func recordWakeHoldTestPutBack(_ window: Window, from screenID: String, to home: Screen, frameBefore: CGRect, animatedBy animatingScreenID: String?) {
        guard WakeHoldTest.shared.isRecording, let homeID = home.screenID() else {
            return
        }
        let homeFrame = home.frameWithoutDockOrMenu()
        let aimed = CGRect(
            origin: homeFrame.origin,
            size: CGSize(width: min(frameBefore.width, homeFrame.width), height: min(frameBefore.height, homeFrame.height))
        )
        let frames = WakeHoldTest.PutBackFrames(
            before: frameBefore,
            aimed: aimed,
            after: window.frame(),
            homeFrame: homeFrame,
            currentHomeFrame: Screen.availableScreens.first { $0.screenID() == homeID }?.frameWithoutDockOrMenu()
        )
        WakeHoldTest.shared.putBack(wakeHoldTestPlace(for: window), from: screenID, to: homeID, landedOn: window.screen()?.screenID(), frames: frames, animatedBy: animatingScreenID)
        DispatchQueue.main.asyncAfter(deadline: .now() + WakeHoldTest.putBackCheckDelay) { [weak self] in
            guard let self, WakeHoldTest.shared.isRecording else {
                return
            }
            WakeHoldTest.shared.checkedPutBack(self.wakeHoldTestPlace(for: window), frame: window.frame(), after: WakeHoldTest.putBackCheckDelay)
        }
    }

    private func recordWakeHoldTestLeftStranded(_ window: Window, on screenID: String, awayFrom home: String, because reason: String) {
        guard WakeHoldTest.shared.isRecording else {
            return
        }
        WakeHoldTest.shared.leftStranded(wakeHoldTestPlace(for: window), on: screenID, awayFrom: home, because: reason)
    }
}

extension WindowManager: ApplicationEventHandlerDelegate {
    private func installApplicationMonitor() {
        let target = GetApplicationEventTarget()
        let launchedEventSpec = EventTypeSpec(eventClass: OSType(kEventClassApplication), eventKind: OSType(kEventAppLaunched))
        let terminatedEventSpec = EventTypeSpec(eventClass: OSType(kEventClassApplication), eventKind: OSType(kEventAppTerminated))
        var eventSpecs = [launchedEventSpec, terminatedEventSpec]
        let eventHandler = UnsafeMutableRawPointer(Unmanaged.passUnretained(applicationEventHandler).toOpaque())
        let error = InstallEventHandler(target, applicationEventHandlerUPP, 2, &eventSpecs, eventHandler, nil)

        if error != noErr {
            log.error("error installing app launch monitor: \(error)")
        }
    }

    func add(applicationWithPID pid: pid_t) {
        LaunchedApplicationLookup(pid: pid) { [weak self] outcome in
            switch outcome {
            case .found(let runningApplication, let emptyLookups):
                if emptyLookups > 0 {
                    log.info("process \(pid) was listed as an application after \(emptyLookups) empty lookup\(emptyLookups == 1 ? "" : "s")")
                }
                self?.add(runningApplication: runningApplication)
            case .processExited:
                log.debug("process \(pid) exited before it was listed as an application")
            case .notListed:
                log.warning("process launched with no application: \(pid)")
            }
        }.start()
    }

    func remove(applicationWithPID pid: pid_t) {
        guard let application = applicationWithPID(pid) else {
            log.warning("process terminated with no application: \(pid)")
            return
        }

        remove(application: application)
    }

    func removeTerminatedApplications() {
        for (pid, application) in applications where !WindowManager.isProcessRunning(pid) {
            log.debug("Removing application \(pid), whose process has exited")
            remove(application: application)
        }
    }

    /// Whether the system still lists a running application with this pid.
    private static func isProcessRunning(_ pid: pid_t) -> Bool {
        guard let runningApplication = NSRunningApplication(processIdentifier: pid) else {
            return false
        }

        return !runningApplication.isTerminated
    }
}

extension WindowManager {
    func preferencesDidClose() {
        DispatchQueue.main.async {
            self.focusTransitionCoordinator.focusScreen(at: 0)
        }
    }

    func focusedScreenManager() -> ScreenManager<WindowManager<Application>>? {
        return screens.focusedScreenManager()
    }

    fileprivate func applicationWithPID(_ pid: pid_t) -> AnyApplication<Application>? {
        return applications[pid]
    }

    fileprivate func add(application: AnyApplication<Application>) {
        let pid = application.pid()

        guard applications[pid] == nil else {
            for window in application.windows() {
                add(window: window)
            }
            return
        }

        guard !adoptionsInProgress.contains(pid) else {
            return
        }

        adoptionsInProgress.insert(pid)

        ApplicationAdoption(
            name: "\(application.title() ?? "<unknown>") (pid \(pid))",
            attempt: { [weak self] completion in
                guard let self = self else {
                    return
                }

                ApplicationObservation(application: application, delegate: self)
                    .addObservers()
                    .subscribe(
                        onError: { error in
                            completion(error)
                        },
                        onCompleted: { [weak self] in
                            guard let self = self else {
                                return
                            }

                            self.applications[pid] = application

                            for window in application.windows() {
                                self.add(window: window)
                            }

                            completion(nil)
                        }
                    )
                    .disposed(by: self.disposeBag)
            },
            isRunning: {
                guard let runningApplication = NSRunningApplication(processIdentifier: pid) else {
                    return false
                }

                return !runningApplication.isTerminated
            },
            finished: { [weak self] in
                self?.adoptionsInProgress.remove(pid)
            }
        ).start()
    }

    fileprivate func remove(application: AnyApplication<Application>) {
        let pid = application.pid()

        // The tracked windows are found by pid: once the process has exited, its own window list can no longer identify them.
        for window in windows.windows(forApplicationWithPID: pid) {
            remove(window: window)
        }
        applications.removeValue(forKey: pid)
    }

    fileprivate func activate(application: AnyApplication<Application>) {
        windows.activateApplication(withPID: application.pid())
        windows.regenerateActiveIDCache()
        markAllScreensForReflow()
    }

    fileprivate func deactivate(application: AnyApplication<Application>) {
        windows.deactivateApplication(withPID: application.pid())
        markAllScreensForReflow()
    }

    fileprivate func remove(window: Window) {
        log.debug("Removing window: \(window)", context: PrivateWindowTitle(of: window))
        pendingTabDetection.removeValue(forKey: window.id())
        earlyFocusedWindows.remove(window.id())
        distributeEventToAllScreens(.remove(window: window))
        markAllScreensForReflow()
        windows.regenerateActiveIDCache()
        windows.remove(window: window)
    }

    func toggleFloatForFocusedWindow() {
        guard let focusedWindow = Window.currentlyFocused(), let screen = focusedWindow.screen() else {
            return
        }

        guard windows.windows(onScreen: screen).contains(focusedWindow) else {
            let windowChange: Change<Window> = .add(window: focusedWindow)
            add(window: focusedWindow)
            guard windows.window(withID: focusedWindow.id()) != nil else {
                return
            }
            windows.setFloating(false, forWindow: focusedWindow)
            distributeEventToScreen(screen, change: windowChange)
            markScreenForReflow(screen)
            return
        }

        let windowChange: Change = windows.isWindowFloating(focusedWindow) ? .add(window: focusedWindow) : .remove(window: focusedWindow)
        windows.setFloating(!windows.isWindowFloating(focusedWindow), forWindow: focusedWindow)
        distributeEventToScreen(screen, change: windowChange)
        markScreenForReflow(screen)
    }

    func distributeEventToScreen(_ screen: Screen, change: Change<Window>) {
        screens.distributeEventToScreen(screen, change: change)
    }

    func distributeEventToAllScreens(_ change: Change<Window>) {
        screens.distributeEventToAllScreens(change: change)
    }

    func markScreenForReflow(_ screen: Screen) {
        screens.markScreenForReflow(screen)
    }

    /// Reflows the screen now, or once the left mouse button comes up while it is down, so that a window being dragged keeps following the mouse.
    private func markScreenForReflowOnceMouseIsUp(_ screen: Screen) {
        guard NSEvent.pressedMouseButtons & 1 == 1, let screenID = screen.screenID() else {
            markScreenForReflow(screen)
            return
        }
        log.debug("Holding the reflow of screen \(screenID) until the mouse button is up")
        heldReflows.hold(screenID)
    }

    func markAllScreensForReflow() {
        screens.markAllScreensForReflow()
    }

    func displayCurrentLayout() {
        for screenManager in screens.screenManagers {
            screenManager.displayLayoutHUD()
        }
    }

    func displayTilingState() {
        for screenManager in screens.screenManagers {
            screenManager.displayTilingStateHUD()
        }
    }

    func displayNewWindowsToMainHUD() {
        guard userConfiguration.enablesNewWindowsToMainHUD() else {
            return
        }

        for screenManager in screens.screenManagers {
            let isEnabled = userConfiguration.sendNewWindowsToMainPane()
            let statusText = isEnabled ? "On" : "Off"
            let title = "New Windows to Main Pane: \(statusText)"
            screenManager.displayCustomHUD(title: title)
        }
    }

    func displayWindowCountHUD() {
        guard userConfiguration.enablesWindowCountHUD() else {
            return
        }

        for screenManager in screens.screenManagers {
            let currentCount = userConfiguration.windowMaxCount() ?? 0
            let countText = currentCount == 0 ? "Unlimited" : "\(currentCount)"
            let title = "Window Max Count: \(countText)"
            screenManager.displayCustomHUD(title: title)
        }
    }

    func displayAnimateWindowsHUD() {
        let state = userConfiguration.animatesWindowMovement() ? "On" : "Off"

        for screenManager in screens.screenManagers {
            screenManager.displayCustomHUD(title: "Window Animation: \(state)")
        }
    }

    func add(runningApplication: NSRunningApplication) {
        switch runningApplication.isManageable {
        case .manageable:
            let application = AnyApplication(Application(runningApplication: runningApplication))
            add(application: application)
        case .undetermined:
            monitorUndeterminedApplication(runningApplication)
        case .unmanageable:
            break
        }
    }

    func monitorUndeterminedApplication(_ runningApplication: NSRunningApplication) {
        let pid = runningApplication.processIdentifier

        if let previousApplication = applicationObservations[pid] {
            previousApplication.invalidate()
            applicationObservations.removeValue(forKey: pid)
        }

        let activationPolicyObservation = runningApplication.observe(\.activationPolicy) { [weak self] runningApplication, change in
            guard case .setting = change.kind else {
                return
            }

            if runningApplication.activationPolicy == .regular {
                self?.applicationObservations[runningApplication.processIdentifier]?.invalidate()
                self?.applicationObservations.removeValue(forKey: runningApplication.processIdentifier)
                self?.add(runningApplication: runningApplication)
            }
        }

        let isFinishedLaunchingObservation = runningApplication.observe(\.isFinishedLaunching) { [weak self] runningApplication, change in
            guard case .setting = change.kind else {
                return
            }

            if runningApplication.isFinishedLaunching {
                self?.applicationObservations[runningApplication.processIdentifier]?.invalidate()
                self?.applicationObservations.removeValue(forKey: runningApplication.processIdentifier)
                self?.add(runningApplication: runningApplication)
            }
        }

        applicationObservations[pid] = UndeterminedApplication(
            application: runningApplication,
            activationPolicyObservation: activationPolicyObservation,
            isFinishedLaunchingObservation: isFinishedLaunchingObservation
        )

        // The application may have become manageable while the observations were being set up, in which case no change will be observed.
        if runningApplication.isManageable == .manageable {
            applicationObservations[pid]?.invalidate()
            applicationObservations.removeValue(forKey: pid)
            add(runningApplication: runningApplication)
        }
    }

    func reevaluateWindows() {
        for runningApplication in NSWorkspace.shared.runningApplications {
            add(runningApplication: runningApplication)
        }
        markAllScreensForReflow()
    }

    private func add(window: Window, afterWindow otherWindow: Window? = nil) {
        log.debug("Adding window: \(window)", context: PrivateWindowTitle(of: window))
        guard window.shouldBeManaged() else {
            log.debug("Window should not be managed: \(window)", context: PrivateWindowTitle(of: window))
            return
        }

        guard let application = applicationWithPID(window.pid()) else {
            log.error("Tried to add a window without an application: \(window)", context: PrivateWindowTitle(of: window))
            return
        }

        defer {
            windows.regenerateActiveIDCache()
        }

        guard !windows.isWindowTracked(window) else {
            log.debug("Window was already tracked: \(window)", context: PrivateWindowTitle(of: window))
            refreshTrackedWindow(window, application: application)
            return
        }

        ApplicationObservation(application: application, delegate: self)
            .addObserversForWindow(window)
            .map { try self.determineFloatForWindow(window, application: application, force: false) }
            .retry { error in
                error.enumerated().flatMap { count, error -> Observable<Int> in
                    guard error is TrackingError, let delay = windowTrackingDelay(afterFailures: count) else {
                        return .error(error)
                    }

                    log.debug("error in determining float for window: \(window) - \(error)", context: PrivateWindowTitle(of: window))
                    return .timer(.milliseconds((count * count * 100)), scheduler: MainScheduler.instance)
                }
            }
            .catch { error in
                guard error is TrackingError else {
                    throw error
                }
                log.debug("forcing float for window: \(window)", context: PrivateWindowTitle(of: window))
                try self.determineFloatForWindow(window, application: application, force: true)
                return .just(())
            }
            .map { try self.track(window: window, application: application, afterWindow: otherWindow) }
            .retry { error in
                error.enumerated().flatMap { count, error -> Observable<Int> in
                    guard error is TrackingError, let delay = windowTrackingDelay(afterFailures: count) else {
                        return .error(error)
                    }

                    log.debug("encountered an error trying to track window: \(error)")
                    return .timer(delay, scheduler: MainScheduler.instance)
                }
            }
            .subscribe(
                onError: { error in
                    log.error("Failed to track window: \(window) - \(error)", context: PrivateWindowTitle(of: window))
                }
            )
            .disposed(by: disposeBag)
    }

    /**
     Re-points an already-tracked window at a live AX element.

     Apps that hide their windows on close (e.g., Telegram, Slack) can invalidate the
     tracked element while the window — identified by (pid, CGWindowID) — lives on and
     is revived later. The stale element still answers identity checks (the pid is baked
     into the element ref and Silica caches the CGWindowID) but fails every attribute
     read, so it can neither be laid out nor be replaced by normal tracking. When an
     event hands us a live element for a window we already track, swap it in, move the
     destroyed observation over to it, and re-tile.
     */
    private func refreshTrackedWindow(_ window: Window, application: AnyApplication<Application>) {
        guard let staleWindow = windows.refreshWindow(window) else {
            return
        }

        log.debug("Refreshed stale element for tracked window: \(window)", context: PrivateWindowTitle(of: window))

        // The destroyed observation belongs to the element, not the window identity.
        // Drop the stale element's observation so a late notification from it cannot
        // remove the live window, and observe the new element instead.
        let observation = ApplicationObservation(application: application, delegate: self)
        observation.removeObserversForWindow(staleWindow)
        observation
            .addObserversForWindow(window)
            .subscribe()
            .disposed(by: disposeBag)

        windows.regenerateActiveIDCache()
        if let screen = window.screen() {
            markScreenForReflow(screen)
        }
    }

    private func determineFloatForWindow(_ window: Window, application: AnyApplication<Application>, force: Bool) throws {
        switch application.defaultFloatForWindow(window) {
        case .unreliable where !force:
            throw TrackingError.unreliableFloating
        case .reliable(.floating), .unreliable(.floating):
            let frame = window.frame()
            let size = frame.isNull ? "unknown" : "\(Int(frame.width))x\(Int(frame.height))"
            log.info("Floating a window of \(application.title() ?? "<unknown>") (pid \(window.pid())) by default, size \(size)")
            windows.setFloating(true, forWindow: window)
        case .reliable(.notFloating), .unreliable(.notFloating):
            windows.setFloating(false, forWindow: window)
        }
    }

    private func track(window: Window, application: AnyApplication<Application>, afterWindow otherWindow: Window? = nil) throws {
        guard !windows.isWindowTracked(window) else {
            log.warning("Trying to track a window that is already tracked: \(window)", context: PrivateWindowTitle(of: window))
            throw TrackingError.alreadyTracked
        }

        guard let screen = window.screen() else {
            throw TrackingError.unknownScreen
        }

        guard CGWindowsInfo.windowSpace(window) != nil else {
            throw TrackingError.unknownSpace
        }

        if let otherWindow = otherWindow {
            _ = windows.replace(window: otherWindow, withWindow: window)
            distributeEventToScreen(screen, change: .tabChange(window: window, previousWindow: otherWindow))
        } else {
            windows.add(window: window, atFront: userConfiguration.sendNewWindowsToMainPane())

            // Only send .add to layouts if the window is on the currently active space.
            // Windows tracked during a space change for a different space should not
            // generate .add events — doing so gives layouts stale data for windows
            // that aren't visible on the current space.
            // Nor do they reflow the screen: that would only rearrange the windows of the space that is showing,
            // which have not changed, and the window's own space is reflowed when it is shown.
            let windowSpace = CGWindowsInfo.windowSpace(window)
            let currentSpaceID = CGSpacesInfo<Window>.currentSpaceForScreen(screen)?.id
            let isOnCurrentSpace: Bool
            if let currentSpaceID, let windowSpace {
                isOnCurrentSpace = currentSpaceID == windowSpace
            } else {
                isOnCurrentSpace = true
            }

            guard isOnCurrentSpace else {
                log.debug("Tracking a window on a space that is not showing, without a reflow: \(window)", context: PrivateWindowTitle(of: window))
                return
            }

            let windowChange: Change = windows.isWindowFloating(window) ? .unknown : .add(window: window)
            distributeEventToScreen(screen, change: windowChange)
        }

        markScreenForReflow(screen)
    }

    /**
     This function is a best effort to detect changes between native macOS tabs.
     
     - Description:
        Each "tab" is an independent window, but the underlying system relates them in some way that we do not have access to. The heuristic is to find a window from the same application that has recently left the screen, and swap them.
     
        This performs pretty well in steady state, but can be a bit wonky when finding the existing tabs depending on how quick the transitions are.

     - Parameters:
        - window: the window that might be a tab change.
     */
    func swapInTab(window: Window) {
        guard let screen = window.screen() else {
            return
        }

        // We do this to avoid triggering tab swapping when just switching focus between apps.
        // If the window's app is not running by this point then it's not a tab switch.
        guard let runningApp = NSRunningApplication(processIdentifier: window.pid()), runningApp.isActive else {
            return
        }

        // We take the windows that are being tracked so we can properly detect when a tab switch is a new tab.
        // It is important here to compute isActive and isOnScreen as soon as possible for improved accuracy.
        let applicationWindows = windows.windows(forApplicationWithPID: window.pid())
            .map { ($0, windows.isWindowActive($0), $0.isOnScreen()) }

        var string = "\n\tNew Window: \(window)"
        applicationWindows.forEach { string += "\n\tExisting window: \($0)" }
        log.debug(string)

        for (existingWindow, isActive, isOnScreen) in applicationWindows {
            guard existingWindow != window else {
                log.debug("Windows are the same:\n\tNew: \(window)\n\t\(existingWindow)", context: PrivateWindowTitle(of: window, existingWindow))
                continue
            }

            // The window needs to have been active _at some point_, but must not be currently on screen.
            let didLeaveScreen = (isActive || windows.isWindowActive(existingWindow)) && !existingWindow.isOnScreen()
            let isInvalid = existingWindow.cgID() == kCGNullWindowID

            log.debug("""
            Considering window: \(existingWindow)
            isActive: \(isActive), isOnScreen: \(isOnScreen), isInvalid: \(isInvalid), managed: \(existingWindow.shouldBeManaged())
            Recomputed isActive: \(windows.isWindowActive(existingWindow)), isOnScreen: \(existingWindow.isOnScreen())
            """)

            // The window needs to have either left the screen and therefore is being replaced
            // or be invalid and therefore being removed and can be replaced.
            guard didLeaveScreen || isInvalid else {
                log.debug("Window candidate discarded: \(existingWindow)", context: PrivateWindowTitle(of: existingWindow))
                continue
            }

            // We have to make sure that we haven't had a focus change too recently as that could mean
            // the window is already active, but just became focused by swapping window focus.
            // The time is in seconds, and too long a time ends up with quick switches triggering tabs to incorrectly
            // swap.
            let changeInterval = lastFocusDate.flatMap { abs($0.timeIntervalSinceNow) }
            if let changeInterval = changeInterval, abs(changeInterval) < 0.1 && !isInvalid {
                log.debug("""
                Window candidate discarded: \(existingWindow)
                lastFocusChange: \(lastFocusDate?.description ?? "nil") now: \(changeInterval) isInvalid: \(isInvalid)
                """)
                continue
            }

            log.debug("Selected existing window: \(existingWindow)", context: PrivateWindowTitle(of: existingWindow))

            guard windows.isWindowTracked(window) else {
                // If the window isn't tracked we add it in relation to the existing one.
                pendingTabDetection.removeValue(forKey: window.id())
                earlyFocusedWindows.remove(window.id())
                add(window: window, afterWindow: existingWindow)
                return
            }

            // If we get here, we are working with a window that has been previously added.
            // Instead of going through the whole add process, we can just swap the windows in order.
            pendingTabDetection.removeValue(forKey: window.id())
            earlyFocusedWindows.remove(window.id())
            windows.replace(window: existingWindow, withWindow: window)
            windows.regenerateActiveIDCache()

            // Note that the existing window moving out of screen will be tracked as a remove,
            // but the "adding" happens above, so we need to distribute the relevant change.
            distributeEventToScreen(screen, change: .tabChange(window: window, previousWindow: existingWindow))
            markScreenForReflow(screen)

            return
        }

        windows.regenerateActiveIDCache()
        if earlyFocusedWindows.remove(window.id()) != nil {
            // Focus notification already fired before we got here — the visual
            // transition is settled so call completeTabDetection directly.
            completeTabDetection(for: window, on: screen)
        } else {
            pendingTabDetection[window.id()] = window
        }
    }

    private func completeTabDetection(for window: Window, on screen: Screen) {
        windows.regenerateActiveIDCache()

        let applicationWindows = windows.windows(forApplicationWithPID: window.pid())

        for existingWindow in applicationWindows {
            guard existingWindow != window else { continue }

            let didLeaveScreen = windows.isWindowActive(existingWindow) && !existingWindow.isOnScreen()
            let isInvalid = existingWindow.cgID() == kCGNullWindowID

            guard didLeaveScreen || isInvalid else { continue }

            log.debug("completeTabDetection: selected candidate \(existingWindow) for \(window)", context: PrivateWindowTitle(of: window, existingWindow))

            guard windows.isWindowTracked(window) else {
                pendingTabDetection.removeValue(forKey: window.id())
                earlyFocusedWindows.remove(window.id())
                add(window: window, afterWindow: existingWindow)
                return
            }

            pendingTabDetection.removeValue(forKey: window.id())
            earlyFocusedWindows.remove(window.id())
            windows.replace(window: existingWindow, withWindow: window)
            windows.regenerateActiveIDCache()
            distributeEventToScreen(screen, change: .tabChange(window: window, previousWindow: existingWindow))
            markScreenForReflow(screen)
            return
        }

        log.debug("completeTabDetection: no candidate found")
        add(window: window)
    }

    func onReflowInitiation() {
        mouseStateKeeper.handleReflowEvent()
    }

    func onReflowCompletion() {
//        if let focusedWindow = Window.currentlyFocused() {
//            doMouseFollowsFocus(focusedWindow: focusedWindow)
//        }

        // This handler will be executed by the Operation, in a queue.  Although async
        // (and although the docs say that it executes in a separate thread), I consider
        // this to be thread safe, at least safe enough, because we always want the
        // latest time that a reflow took place.
        mouseStateKeeper.handleReflowEvent()
        lastReflowTime = Date()
    }

    func doMouseFollowsFocus(focusedWindow: Window) {
        guard UserConfiguration.shared.mouseFollowsFocus() else {
            return
        }

        guard NSEvent.pressedMouseButtons == 0 else {
            // If a mouse button is pressed, then the user is probably dragging something between windows. Do not move the mouse.
            return
        }

        // See the description of mouseMoveClickSpeedTolerance for details.
        if let interval = mouseStateKeeper.lastClick?.timeIntervalSinceNow, abs(interval) < mouseMoveClickSpeedTolerance {
            return
        }

        if focusTransitionCoordinator.recentlyTriggeredFocusFollowsMouse() {
            // If we have recently triggered focus-follows-mouse, then disable mouse-follows-focus. Otherwise, the moment
            // focus-follows-mouse is triggered, the mouse will jump to the center of the focused window.
            return
        }

        let windowFrame = focusedWindow.frame()
        let mouseCursorPoint = NSPoint(x: windowFrame.midX, y: windowFrame.midY)
        if let mouseMoveEvent = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: mouseCursorPoint, mouseButton: .left) {
            mouseMoveEvent.flags = CGEventFlags(rawValue: 0)
            mouseMoveEvent.post(tap: CGEventTapLocation.cghidEventTap)
        }
    }
}

extension WindowManager: MouseStateKeeperDelegate {
    func recommendMainPaneRatio(_ ratio: CGFloat) {
        guard let screenManager: ScreenManager<WindowManager<Application>> = focusedScreenManager() else { return }

        screenManager.updateCurrentLayout { layout in
            if let panedLayout = layout as? PanedLayout {
                panedLayout.recommendMainPaneRatio(ratio)
            }
        }
    }

    func didReleaseLeftMouseButton() {
        let screenIDs = heldReflows.release()
        if !screenIDs.isEmpty {
            log.debug("Mouse button up: reflowing the held screens \(screenIDs)")
        }
        for screenID in screenIDs {
            if let screen = screen(withID: screenID) {
                markScreenForReflow(screen)
            }
        }
    }

    func swapDraggedWindowWithDropzone(_ draggedWindow: Window) {
        handOverIfMoved(draggedWindow)

        guard let screen = draggedWindow.screen() else { return }

        // need to flip mouse coordinate system to fit Amethyst https://stackoverflow.com/a/45289010/2063546
        let pointerLocation = Screen.convertFromCocoa(NSPointToCGPoint(NSEvent.mouseLocation))

        // A window dragged against the menu bar stops while the pointer carries on, so when nothing lies under the pointer the drop point is the point of the window nearest to it, inside the area the layout tiles.
        let target = DropTarget(dropping: draggedWindow, frame: draggedWindow.frame(), at: pointerLocation, tiledArea: screen.adjustedFrame()) { point in
            window(under: point, on: screen, besides: draggedWindow)
        }

        switch target {
        case let .window(targetWindow):
            log.debug("Dropped \(draggedWindow) on \(targetWindow): swapping them", context: PrivateWindowTitle(of: draggedWindow))
            executeTransition(.switchWindows(draggedWindow, targetWindow))
        case .ownTile:
            // Dropped back on its own tile: the reflow puts it in place.
            log.debug("Dropped \(draggedWindow) on its own tile: putting it back", context: PrivateWindowTitle(of: draggedWindow))
            markScreenForReflow(screen)
        case .nothing:
            // Dropped on no other window: the reflow puts it back where the layout has it.
            log.debug("Dropped \(draggedWindow) on no window: putting it back", context: PrivateWindowTitle(of: draggedWindow))
            markScreenForReflow(screen)
        }
    }

    /// The window whose tile holds `point` according to the current layout of `screen`, or failing that the window on `screen` whose frame holds it, other than `draggedWindow`.
    private func window(under point: CGPoint, on screen: Screen, besides draggedWindow: Window) -> Window? {
        if let screenManager = screenManager(for: screen), let layout = screenManager.currentLayout {
            let windowSet = windows.windowSet(forActiveWindowsOnScreen: screen)
            if let layoutWindow = layout.windowAtPoint(point, of: windowSet, on: screen), let framedWindow = windows.window(withID: layoutWindow.id) {
                return framedWindow
            }
        }

        return WindowsInformation.alternateWindowForScreenAtPoint(point, withWindows: activeWindows(on: screen), butNot: draggedWindow)
    }
}

// MARK: ApplicationObservationDelegate
extension WindowManager: ApplicationObservationDelegate {
    func application(_ application: AnyApplication<Application>, didAddWindow window: Window) {
        add(window: window)
    }

    func application(_ application: AnyApplication<Application>, didRemoveWindow window: Window) {
        remove(window: window)
    }

    func application(_ application: AnyApplication<Application>, didFocusWindow window: Window) {
        guard let screen = window.screen() else {
            return
        }

        lastFocusDate = Date()

        if pendingTabDetection.removeValue(forKey: window.id()) != nil {
            completeTabDetection(for: window, on: screen)
        } else if windows.isWindowTracked(window) {
            refreshTrackedWindow(window, application: application)
            distributeEventToScreen(screen, change: .focusChanged(window: window))
            markScreenForReflowOnceMouseIsUp(screen)
        } else {
            // Focus notification arrived before the creation notification.
            // Record this so swapInTab can call completeTabDetection immediately
            // rather than deferring to a focus event that has already passed.
            log.debug("Focused untracked window before creation notification - recording early focus: \(window)", context: PrivateWindowTitle(of: window))
            earlyFocusedWindows.insert(window.id())
        }

//        doMouseFollowsFocus(focusedWindow: window)
    }

    func application(_ application: AnyApplication<Application>, didFindPotentiallyNewWindow window: Window) {
        guard !windows.isWindowTracked(window) else {
            refreshTrackedWindow(window, application: application)
            return
        }

        swapInTab(window: window)
    }

    func application(_ application: AnyApplication<Application>, didCreateWindow window: Window) {
        guard !windows.isWindowTracked(window) else {
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + CreatedWindowCheck.delay) { [weak self] in
            self?.addWindowCreatedOutOfSight(window)
        }
    }

    /// Adds a window that was created a moment ago and has not come to the front since, if it is on screen.
    private func addWindowCreatedOutOfSight(_ window: Window) {
        let check = CreatedWindowCheck(
            isTracked: windows.isWindowTracked(window),
            isAwaitingTabDetection: pendingTabDetection[window.id()] != nil,
            isOnScreen: window.isOnScreen()
        )

        switch check {
        case .alreadyTracked, .awaitingTabDetection:
            return
        case .notOnScreen:
            log.debug("Not adding a created window that is not on screen: \(window)", context: PrivateWindowTitle(of: window))
        case .add:
            log.debug("Adding a window created without coming to the front: \(window)", context: PrivateWindowTitle(of: window))
            earlyFocusedWindows.remove(window.id())
            add(window: window)
        }
    }

    func application(_ application: AnyApplication<Application>, didMoveWindow window: Window) {
        noteWindowMoveWhileDisplaysSettle(window)
        handOverIfMoved(window)

        guard userConfiguration.mouseSwapsWindows() else {
            return
        }

        // An animation's own writes generate move notifications for the windows it is moving; those are not user drags.
        // Notifications about any other window are gestures and go through.
        guard !AnimatingWindows.shared.isAnimating(window.cgID()) else {
            return
        }

        guard let screen = window.screen(), activeWindows(on: screen).contains(window) else {
            return
        }

        switch mouseStateKeeper.state {
        case .dragging:
            // be aware of last reflow time, again to prevent race condition
            let reflowEndInterval = Date().timeIntervalSince(lastReflowTime)
            guard reflowEndInterval > mouseStateKeeper.dragRaceThresholdSeconds else { break }

            // record window and wait for mouse up
            mouseStateKeeper.state = .moving(window: window)
        case let .doneDragging(lmbUpMoment):
            mouseStateKeeper.state = .pointing // flip state first to prevent race condition

            // if mouse button recently came up, assume window move is related
            let dragEndInterval = Date().timeIntervalSince(lmbUpMoment)
            guard dragEndInterval < mouseStateKeeper.dragRaceThresholdSeconds else { break }

            mouseStateKeeper.swapDraggedWindowWithDropzone(window)
        default:
            break
        }
    }

    func application(_ application: AnyApplication<Application>, didResizeWindow window: Window) {
        // Some applications report a drag to another display only as a resize, so a resize is checked for a change of screen as well.
        handOverIfMoved(window)

        guard userConfiguration.mouseResizesWindows() else {
            return
        }

        // Intermediate animation frames of a window being animated are not user-driven main pane ratios.
        guard !AnimatingWindows.shared.isAnimating(window.cgID()) else {
            return
        }

        guard let screen = window.screen(), activeWindows(on: screen).contains(window) else {
            return
        }

        guard
            let screenManager: ScreenManager<WindowManager<Application>> = focusedScreenManager(),
            let layout = screenManager.currentLayout,
            layout is PanedLayout
        else {
            return
        }

        guard let oldFrame = layout.assignedFrame(window, of: windows.windowSet(forActiveWindowsOnScreen: screen), on: screen) else {
            return
        }

        let ratio = oldFrame.impliedMainPaneRatio(windowFrame: window.frame())

        switch mouseStateKeeper.state {
        case .dragging, .resizing:
            // record window and wait for mouse up
            mouseStateKeeper.state = .resizing(screen: screen, ratio: ratio)
        case let .doneDragging(lmbUpMoment):
            // if mouse button recently came up, assume window resize is related
            let dragEndInterval = Date().timeIntervalSince(lmbUpMoment)
            if dragEndInterval < mouseStateKeeper.dragRaceThresholdSeconds {
                mouseStateKeeper.state = .pointing // flip state first to prevent race condition

                if let screenManager: ScreenManager<WindowManager<Application>> = focusedScreenManager() {
                    screenManager.updateCurrentLayout { layout in
                        if let panedLayout = layout as? PanedLayout {
                            panedLayout.recommendMainPaneRatio(ratio)
                        }
                    }
                }
            }
        default:
            break
        }
    }

    func applicationDidActivate(_ application: AnyApplication<Application>) {
        NSObject.cancelPreviousPerformRequests(
            withTarget: self,
            selector: #selector(applicationActivated(_:)),
            object: nil
        )
        perform(#selector(applicationActivated(_:)), with: nil, afterDelay: 0.2)
    }
}

// MARK: Transition Coordination
extension WindowManager {
    func screen(at index: Int) -> Screen? {
        return screenManager(at: index)?.screen
    }

    func screenManager(at screenIndex: Int) -> ScreenManager<WindowManager<Application>>? {
        guard screenIndex > -1 && screenIndex < screens.screenManagers.count else {
            return nil
        }

        return screens.screenManagers[screenIndex]
    }

    func screenManager(for screen: Screen) -> ScreenManager<WindowManager<Application>>? {
        return screens.screenManagers.first { $0.screen?.screenID() == screen.screenID() }
    }

    func screenManagerIndex(for screen: Screen) -> Int? {
        return screens.screenManagers.firstIndex { $0.screen?.screenID() == screen.screenID() }
    }
}

// MARK: Mouse drags

/// The screens whose reflow waits for the left mouse button to come up, each at most once.
struct HeldReflows {
    private var screenIDs: [String] = []

    var isEmpty: Bool {
        return screenIDs.isEmpty
    }

    /// Adds the screen unless it is already waiting.
    mutating func hold(_ screenID: String) {
        if !screenIDs.contains(screenID) {
            screenIDs.append(screenID)
        }
    }

    /// Empties the hold and returns the screens in the order they were first held.
    mutating func release() -> [String] {
        defer { screenIDs.removeAll() }
        return screenIDs
    }
}

/// What a move notification for a tracked, tiled window calls for.
enum HandOverOutcome: Equatable {
    /// The window is still in the user's hand or in an animation's; it is checked again once it is free.
    case checkAgain
    /// The window lies on the screen whose layout holds it, or on no screen that can be named.
    case stay
    /// The window lies on another screen than the one whose layout holds it.
    case move(fromScreen: String, toScreen: String)

    /// Decides what a move notification calls for. The screen lookups run only for a window that is free, so a window being dragged or animated costs no frame read.
    static func decide(
        mouseButtonsArePressed: Bool,
        isAnimating: Bool,
        currentScreenID: () -> String?,
        previousScreenID: () -> String?
    ) -> HandOverOutcome {
        guard !mouseButtonsArePressed, !isAnimating else {
            return .checkAgain
        }
        guard let current = currentScreenID(), let previous = previousScreenID(), previous != current else {
            return .stay
        }
        return .move(fromScreen: previous, toScreen: current)
    }
}

// MARK: Window Transition
extension WindowManager: WindowTransitionTarget {
    /**
     Puts a window an animation had parked beyond every display back where that animation was taking it.

     A move to another screen or Space must start from a window that is actually on screen: Silica moves a window between Spaces by dragging it, which cannot take hold of one parked out of sight, and a window left there would belong to no screen and never be tiled again.
     */
    private func unpark(_ window: Window, handedOff targets: [CGWindowID: CGRect]) {
        guard let target = targets[window.cgID()] else {
            return
        }

        let frame = window.frame()
        guard !ActiveDisplays.bounds().contains(where: { $0.intersects(frame) }) else {
            return
        }

        window.setAnimationFrame(CGRect(origin: target.origin, size: frame.size), includingSize: false)
    }

    func executeTransition(_ transition: WindowTransition<Window>) {
        switch transition {
        case let .switchWindows(window, otherWindow):
            guard windows.swap(window: window, withWindow: otherWindow) else {
                return
            }

            distributeEventToAllScreens(.windowSwap(window: window, otherWindow: otherWindow))
            markAllScreensForReflow()
        case let .moveWindowToScreen(window, screen):
            let currentScreen = window.screen()
            // A deliberate move: any animation still moving this window must let go, and the new screen adopts it at once.
            unpark(window, handedOff: AnimatingWindows.shared.handOff([window.cgID()]))
            window.moveScaled(to: screen)
            windows.setScreenID(screen.screenID(), for: window)
            if let currentScreen = currentScreen {
                distributeEventToScreen(currentScreen, change: .remove(window: window))
                markScreenForReflow(currentScreen)
            }
            distributeEventToScreen(screen, change: .add(window: window))
            markScreenForReflow(screen)
            window.focus()
        case let .moveWindowToSpaceAtIndex(window, spaceIndex, sourceSpaceIndex):
            guard
                let screen = window.screen(),
                let spaces = CGSpacesInfo<Window>.spacesForAllScreens(includeOnlyUserSpaces: true),
                spaceIndex < spaces.count
            else {
                return
            }

            let targetSpace = spaces[spaceIndex]
            guard let targetScreen = CGSpacesInfo<Window>.screenForSpace(space: targetSpace) else {
                return
            }
            distributeEventToScreen(screen, change: .remove(window: window))
            eventQueue.append(PendingEvent(screen: targetScreen, event: .add(window: window)))
            unpark(window, handedOff: AnimatingWindows.shared.handOff([window.cgID()]))
            window.move(toSpaceAtIndex: UInt(spaceIndex + 1))
            if targetScreen.screenID() != screen.screenID() {
                // necessary to set frame here as window is expected to be at origin relative to targe screen when moved, can be improved.
                window.moveScaled(to: targetScreen)
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                if !UserConfiguration.shared.followWindowsThrownBetweenSpaces() {
                    SISystemWideElement.switch(toSpace: UInt(sourceSpaceIndex + 1))
                }
            }
        case .resetFocus:
            if let screen = screens.screenManagers.first?.screen {
                executeTransition(.focusScreen(screen))
            }
        }
    }

    func isWindowFloating(_ window: Window) -> Bool {
        return windows.isWindowFloating(window)
    }

    func currentLayout() -> Layout<Application.Window>? {
        return focusedScreenManager()?.currentLayout
    }

    func activeWindows(on screen: Screen) -> [Window] {
        return windows.activeWindows(onScreen: screen).filter { window in
            return window.shouldBeManaged() && !self.windows.isWindowFloating(window)
        }
    }

    /**
     Hands a window over to the screen it now lies on when that is not the screen whose layout holds it, the way a throw does: the old screen drops it, the new screen takes it, and both reflow.

     A window still in the user's hand, or one an animation is moving, is left where it is; the check runs again a quarter of a second later, and keeps doing so until the window is free. While reflows are held for displays to settle, macOS is still moving windows between displays, so the check waits until the hold ends.
     */
    private func handOverIfMoved(_ window: Window) {
        guard windows.isWindowTracked(window), !windows.isWindowFloating(window) else {
            return
        }

        guard !displaySettling.isHolding else {
            handOversHeldForDisplays.insert(window.id())
            return
        }

        let mouseButtonsArePressed = NSEvent.pressedMouseButtons != 0
        let isAnimating = AnimatingWindows.shared.isAnimating(window.cgID())
        var screenIDNow: String?
        var screenIDBefore: String?
        let outcome = HandOverOutcome.decide(
            mouseButtonsArePressed: mouseButtonsArePressed,
            isAnimating: isAnimating,
            currentScreenID: {
                screenIDNow = window.screen()?.screenID()
                return screenIDNow
            },
            previousScreenID: {
                screenIDBefore = self.windows.screenID(for: window)
                return screenIDBefore
            }
        )

        switch outcome {
        case .stay:
            if screenIDNow == nil {
                log.debug("Not handing \(window) over: it lies on no screen")
            } else if screenIDBefore == nil {
                log.debug("Not handing \(window) over: no screen's layout has placed it")
            }
        case .checkAgain:
            checkHandOverAgain(for: window, because: mouseButtonsArePressed ? "the mouse button is down" : "an animation is moving it")
        case let .move(previousScreenID, screenID):
            log.debug("Handing \(window) over from screen \(previousScreenID) to screen \(screenID)")
            windows.setScreenID(screenID, for: window)

            if let previousScreen = self.screen(withID: previousScreenID) {
                distributeEventToScreen(previousScreen, change: .remove(window: window))
                markScreenForReflow(previousScreen)
            }

            if let screen = self.screen(withID: screenID) {
                distributeEventToScreen(screen, change: .add(window: window))
                markScreenForReflow(screen)
            }
        }
    }

    /// Runs the hand-over check for the window again after a quarter of a second, with one check waiting per window at a time.
    private func checkHandOverAgain(for window: Window, because reason: String) {
        let id = window.id()
        guard !pendingHandOvers.contains(id) else {
            return
        }
        log.debug("Checking the hand-over of \(window) again in a quarter second: \(reason)")
        pendingHandOvers.insert(id)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.pendingHandOvers.remove(id)
            self?.handOverIfMoved(window)
        }
    }

    private func screen(withID screenID: String) -> Screen? {
        return screens.screenManagers.first { $0.screen?.screenID() == screenID }?.screen
    }

    func nextScreenIndexClockwise(from screen: Screen) -> Int {
        guard let screenManagerIndex = self.screenManagerIndex(for: screen) else {
            return -1
        }

        return (screenManagerIndex + 1) % (screens.screenManagers.count)
    }

    func nextScreenIndexCounterClockwise(from screen: Screen) -> Int {
        guard let screenManagerIndex = self.screenManagerIndex(for: screen) else {
            return -1
        }

        return (screenManagerIndex == 0 ? screens.screenManagers.count - 1 : screenManagerIndex - 1)
    }

    func lastMainWindowForCurrentSpace() -> Window? {
        guard let currentFocusedSpace = CGSpacesInfo<Window>.currentFocusedSpace(),
              let lastMainWindow = windows.lastMainWindows[currentFocusedSpace.id]
        else {
            return nil
        }
        return lastMainWindow
    }
}

// MARK: Focus Transition
extension WindowManager: FocusTransitionTarget {
    func windows(onScreen screen: Screen) -> [Window] {
        return windows.activeWindows(onScreen: screen)
    }

    func executeTransition(_ transition: FocusTransition<Window>) {
        switch transition {
        case let .focusWindow(window):
            window.focus()
        case let .focusScreen(screen):
            screen.focusScreen()
        }
    }

    func lastFocusedWindow(on screen: Screen) -> Window? {
        return screens.screenManagers.first { $0.screen?.screenID() == screen.screenID() }?.lastFocusedWindow
    }

    func nextWindowIDClockwise(on screen: Screen) -> Window.WindowID? {
        return screenManager(for: screen)?.nextWindowIDClockwise()
    }

    func nextWindowIDCounterClockwise(on screen: Screen) -> Window.WindowID? {
        return screenManager(for: screen)?.nextWindowIDCounterClockwise()
    }
}

extension WindowManager: ScreenManagerDelegate {
    func applyWindowLimit(forScreenManager screenManager: ScreenManager<WindowManager<Application>>, minimizingIn range: (Int) -> Range<Int>) {
        guard let screen = screenManager.screen else {
            return
        }

        let windows = screenManager.currentLayout is FloatingLayout
            ? self.windows(onScreen: screen).filter { $0.shouldBeManaged() }
            : activeWindows(on: screen)
        windows[range(windows.count)].forEach {
            $0.minimize()
        }
    }

    func activeWindowSet(forScreenManager screenManager: ScreenManager<WindowManager<Application>>, on screen: Screen) -> WindowSet<Window> {
        let activeWindows = windows.activeWindows(onScreen: screen)
        if let screenID = screen.screenID() {
            windows.setScreenID(screenID, forAll: activeWindows)
        }
        log.debug("Reflowing screen \(screen.screenID() ?? "unknown") with \(activeWindows.count) windows: \(activeWindows)")
        return windows.windowSet(forWindows: activeWindows)
    }

    func shouldHoldReflow(forScreenManager screenManager: ScreenManager<WindowManager<Application>>) -> Bool {
        guard displaySettling.isHolding else {
            return false
        }
        heldReflowCount += 1
        return true
    }
}

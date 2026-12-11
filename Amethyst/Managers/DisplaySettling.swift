//
//  DisplaySettling.swift
//  Amethyst
//
//  Created by Don Patterson on 11/25/26.
//  Copyright © 2026 Ian Ynda-Hummel. All rights reserved.
//

import CoreGraphics
import Foundation

/**
 Decides when Amethyst may tile again after a display drops out.

 Some monitors disconnect for a moment as the Mac wakes, and some come back several seconds late. While a display is missing, macOS moves its windows onto the displays that remain, and it moves them back when the display returns. Tiling in the middle of that rearranges windows that macOS is about to move again. So while a display that was attached is missing, reflows wait. They resume once every missing display is back and neither the displays nor the windows have changed for a quiet period, once a missing display has stayed away long enough to be taken as gone, or once the hold reaches its time limit.

 The clock stops while the screens are asleep: nothing is decided until they wake.
 */
struct DisplaySettlingPolicy {
    struct Timing: Equatable {
        /// How long the displays and windows must stay still once every missing display is back.
        var quietPeriod: TimeInterval = 2
        /// How long a missing display may stay away, counted from the last display change, before it is taken to be gone.
        var missingDisplayWait: TimeInterval = 3
        /// The same wait for a hold that begins while the screens sleep or soon after they wake, when displays are often slow to return.
        var missingDisplayWaitAfterWake: TimeInterval = 20
        /// How soon after the screens wake a display drop counts as part of waking.
        var wakePeriod: TimeInterval = 60
        /// The longest a hold lasts while the screens are awake, however much keeps changing.
        var longestHold: TimeInterval = 60
    }

    /// A display drop that reflows are waiting out.
    struct Hold: Equatable {
        /// When the hold began.
        let began: Date
        /// The displays that were attached before any went missing.
        let expectedScreenIDs: Set<String>
        /// The displays attached at the last report.
        fileprivate(set) var attachedScreenIDs: Set<String>
        /// When a display last went or came.
        fileprivate(set) var lastDisplayChange: Date
        /// When a display or a window last changed.
        fileprivate(set) var lastActivity: Date
        /// When the screens were last awake from the start of the hold or from their latest wake, whichever is later; nil while they have not woken since the hold began during sleep.
        fileprivate(set) var awakeSince: Date?
        /// Whether the hold began while the screens slept or soon after they woke.
        fileprivate(set) var isNearWake: Bool

        /// The displays still missing.
        var missingScreenIDs: Set<String> {
            return expectedScreenIDs.subtracting(attachedScreenIDs)
        }
    }

    /// Why a hold ended.
    enum Reason: Equatable {
        /// Every missing display returned and nothing changed for the quiet period.
        case displaysReturned
        /// These displays stayed away long enough to be taken as gone.
        case displaysGone(Set<String>)
        /// The hold reached its time limit.
        case timedOut
        /// The user asked to stop waiting.
        case skipped
    }

    /// A hold that has ended, and why.
    struct Settled: Equatable {
        let hold: Hold
        let reason: Reason
        let ended: Date

        /// How long the hold lasted.
        var duration: TimeInterval {
            return ended.timeIntervalSince(hold.began)
        }
    }

    let timing: Timing

    /// The displays attached the last time none was missing.
    private(set) var knownScreenIDs: Set<String>
    private(set) var hold: Hold?
    private(set) var screensAreAsleep = false
    private(set) var lastWake: Date?

    init(attachedScreenIDs: Set<String>, timing: Timing = Timing()) {
        self.knownScreenIDs = attachedScreenIDs
        self.timing = timing
    }

    var isHolding: Bool {
        return hold != nil
    }

    /**
     Takes in the displays now attached. A hold begins when a display that was attached is missing.

     - Returns: true when this report began a hold.
     */
    @discardableResult mutating func displaysChanged(to attachedScreenIDs: Set<String>, at now: Date) -> Bool {
        guard var hold else {
            guard knownScreenIDs.isSubset(of: attachedScreenIDs) else {
                beginHold(attachedScreenIDs: attachedScreenIDs, at: now)
                return true
            }
            knownScreenIDs = attachedScreenIDs
            return false
        }

        hold.attachedScreenIDs = attachedScreenIDs
        hold.lastDisplayChange = now
        hold.lastActivity = now
        self.hold = hold
        return false
    }

    /**
     Takes in macOS's early notice that a display was removed, which comes before the list of attached displays is updated. A hold begins at once, waiting for every display known so far.

     - Returns: true when this notice began a hold.
     */
    @discardableResult mutating func displayRemoved(at now: Date) -> Bool {
        guard var hold else {
            beginHold(attachedScreenIDs: knownScreenIDs, at: now)
            return true
        }
        hold.lastDisplayChange = now
        hold.lastActivity = now
        self.hold = hold
        return false
    }

    /// Takes in macOS's early notice that a display was added or reconfigured. It counts as a display change during a hold.
    mutating func displayReconfigured(at now: Date) {
        guard var hold else {
            return
        }
        hold.lastDisplayChange = now
        hold.lastActivity = now
        self.hold = hold
    }

    /// Takes in a window moving to another display during a hold, as macOS does while it puts windows back.
    mutating func windowMoved(at now: Date) {
        guard var hold else {
            return
        }
        hold.lastActivity = now
        self.hold = hold
    }

    mutating func screensSlept(at now: Date) {
        screensAreAsleep = true
    }

    mutating func screensWoke(at now: Date) {
        lastWake = now
        guard screensAreAsleep else {
            return
        }
        screensAreAsleep = false
        guard var hold else {
            return
        }
        hold.awakeSince = now
        hold.isNearWake = true
        self.hold = hold
    }

    /**
     Decides whether the hold is over, given the displays now attached.

     - Returns: the ended hold when reflows may resume, or nil while they must keep waiting.
     */
    mutating func evaluate(at now: Date, attachedScreenIDs: Set<String>) -> Settled? {
        guard var hold, !screensAreAsleep, let awakeSince = hold.awakeSince else {
            return nil
        }

        if attachedScreenIDs != hold.attachedScreenIDs {
            hold.attachedScreenIDs = attachedScreenIDs
            hold.lastDisplayChange = now
            hold.lastActivity = now
            self.hold = hold
        }

        let reason: Reason
        if now.timeIntervalSince(awakeSince) >= timing.longestHold {
            reason = .timedOut
        } else if hold.missingScreenIDs.isEmpty {
            guard now.timeIntervalSince(max(hold.lastActivity, awakeSince)) >= timing.quietPeriod else {
                return nil
            }
            reason = .displaysReturned
        } else {
            guard now.timeIntervalSince(max(hold.lastDisplayChange, awakeSince)) >= missingDisplayWait(for: hold) else {
                return nil
            }
            reason = .displaysGone(hold.missingScreenIDs)
        }

        return end(hold, reason: reason, at: now)
    }

    /// Ends the hold now because the user asked to stop waiting.
    mutating func skip(at now: Date, attachedScreenIDs: Set<String>) -> Settled? {
        guard var hold else {
            return nil
        }
        hold.attachedScreenIDs = attachedScreenIDs
        return end(hold, reason: .skipped, at: now)
    }

    /// When the hold should next be evaluated, or nil when there is no hold or the screens are asleep.
    func nextEvaluation() -> Date? {
        guard let hold, !screensAreAsleep, let awakeSince = hold.awakeSince else {
            return nil
        }

        let limit = awakeSince.addingTimeInterval(timing.longestHold)
        let settles: Date
        if hold.missingScreenIDs.isEmpty {
            settles = max(hold.lastActivity, awakeSince).addingTimeInterval(timing.quietPeriod)
        } else {
            settles = max(hold.lastDisplayChange, awakeSince).addingTimeInterval(missingDisplayWait(for: hold))
        }
        return min(settles, limit)
    }

    private func missingDisplayWait(for hold: Hold) -> TimeInterval {
        return hold.isNearWake ? timing.missingDisplayWaitAfterWake : timing.missingDisplayWait
    }

    private mutating func beginHold(attachedScreenIDs: Set<String>, at now: Date) {
        let isNearWake = screensAreAsleep || lastWake.map { now.timeIntervalSince($0) < timing.wakePeriod } ?? false
        hold = Hold(
            began: now,
            expectedScreenIDs: knownScreenIDs,
            attachedScreenIDs: attachedScreenIDs,
            lastDisplayChange: now,
            lastActivity: now,
            awakeSince: screensAreAsleep ? nil : now,
            isNearWake: isNearWake
        )
    }

    private mutating func end(_ hold: Hold, reason: Reason, at now: Date) -> Settled {
        self.hold = nil
        knownScreenIDs = hold.attachedScreenIDs
        return Settled(hold: hold, reason: reason, ended: now)
    }
}

extension DisplaySettlingPolicy.Reason: CustomStringConvertible {
    var description: String {
        switch self {
        case .displaysReturned:
            return "every display returned and settled"
        case let .displaysGone(screenIDs):
            return "these displays did not return: \(screenIDs.sorted())"
        case .timedOut:
            return "the hold reached its time limit"
        case .skipped:
            return "re-evaluating windows ended the wait"
        }
    }
}

/// The lock screen. While it is up, macOS neither reports where other applications' windows are nor moves them.
enum ScreenLock {
    /// Posted to the distributed notification center when the user unlocks the screen.
    static let didUnlockNotification = Notification.Name("com.apple.screenIsUnlocked")

    /// How long after the screen unlocks windows are moved, so that applications answer again first.
    static let settleAfterUnlock: TimeInterval = 1

    /// Whether the lock screen is up now.
    static func isLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        return session["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
}

/// Passes on macOS's display reconfiguration notices, which arrive before the list of screens is updated.
final class DisplayReconfigurationObserver {
    private let handler: (CGDirectDisplayID, CGDisplayChangeSummaryFlags) -> Void
    private var isRegistered = false

    init(handler: @escaping (CGDirectDisplayID, CGDisplayChangeSummaryFlags) -> Void) {
        self.handler = handler
    }

    deinit {
        stop()
    }

    func start() {
        guard !isRegistered else {
            return
        }
        let error = CGDisplayRegisterReconfigurationCallback(displayReconfigurationCallback, Unmanaged.passUnretained(self).toOpaque())
        isRegistered = error == .success
        if !isRegistered {
            log.error("Could not observe display reconfigurations: \(error)")
        }
    }

    func stop() {
        guard isRegistered else {
            return
        }
        CGDisplayRemoveReconfigurationCallback(displayReconfigurationCallback, Unmanaged.passUnretained(self).toOpaque())
        isRegistered = false
    }

    fileprivate func receive(_ display: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        handler(display, flags)
    }
}

private func displayReconfigurationCallback(display: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags, userInfo: UnsafeMutableRawPointer?) {
    guard let userInfo else {
        return
    }
    let observer = Unmanaged<DisplayReconfigurationObserver>.fromOpaque(userInfo).takeUnretainedValue()
    if Thread.isMainThread {
        observer.receive(display, flags: flags)
    } else {
        DispatchQueue.main.async {
            observer.receive(display, flags: flags)
        }
    }
}

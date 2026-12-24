//
//  DisplayHomes.swift
//  Amethyst
//
//  Created by Don Patterson on 12/4/26.
//  Copyright © 2026 Ian Ynda-Hummel. All rights reserved.
//

import Foundation

/**
 Remembers which display each window was on before a display dropped out, so that a window macOS leaves on another display can be put back once the displays settle.

 While a display is missing, macOS moves its windows onto the displays that remain, and when the display returns it does not always move every one of them back. A window counts as stranded when its display is attached again and the window lies on another display that was also attached when the homes were taken. A window now on a display that was not attached then is left alone, because macOS moves windows onto a newly connected display on purpose, as when a laptop that slept on its own wakes at a desk.

 While the lock screen is up, macOS neither reports where other applications' windows are nor moves them, so stranded windows found then wait for the screen to unlock. Until they have been put back, the homes are kept: taking new ones at the next sleep would make the displays the windows were stranded on their homes.

 A stranded window on a Space no display is showing cannot be moved either, and that Space may not show for hours, while the user goes on arranging windows. Such a window waits for its Space to show, and only its own home is kept when the homes are taken again: every other window's home follows the user.
 */
struct DisplayHomes<WindowID: Hashable> {
    /// A window on another display than the one it was on when the homes were taken.
    struct Stray: Equatable {
        let windowID: WindowID
        /// The display the window was on.
        let home: String
        /// The display the window is on now.
        let current: String
    }

    /// The display each window was on when the homes were taken.
    private(set) var homes: [WindowID: String] = [:]
    /// The displays attached when the homes were taken.
    private(set) var screenIDs: Set<String> = []
    /// When the homes were taken, or nil before they first are.
    private(set) var taken: Date?
    /// The stranded windows left where they are until the screen is unlocked.
    private(set) var waitingForUnlock: Set<WindowID> = []
    /// The stranded windows left where they are until a display shows their Space.
    private(set) var waitingForSpace: Set<WindowID> = []

    /// How long after the active Space changes the windows waiting for their Space are looked at again, so that the window server lists the newly shown Space's windows as on screen first.
    static var settleAfterSpaceChange: TimeInterval {
        return 0.5
    }

    /**
     Takes each window's display as its home, along with the displays attached now, unless stranded windows wait for the screen to unlock: then the homes they are to go back to are kept.

     A window waiting for its Space to show keeps the home it is to go back to. One missing from `homes`, because it has closed or lies on no display, stops waiting.

     - Returns: Whether the homes were taken.
     */
    @discardableResult
    mutating func remember(_ homes: [WindowID: String], attached screenIDs: Set<String>, at now: Date) -> Bool {
        guard waitingForUnlock.isEmpty else {
            return false
        }
        var homes = homes
        waitingForSpace = waitingForSpace.filter { homes[$0] != nil && self.homes[$0] != nil }
        for windowID in waitingForSpace {
            homes[windowID] = self.homes[windowID]
        }
        self.homes = homes
        self.screenIDs = screenIDs
        taken = now
        return true
    }

    /**
     The home to take for a window when a hold begins without the homes taken at sleep: the display whose layout last placed the window, or the display the window lies on if it floats or no layout has placed it.

     By the time a hold begins, macOS may already be moving windows off the display that is dropping out, and which display a window seems to lie on can be wrong. Reflows are held from the moment the display begins to drop, so the layouts still say where the windows were. A floating window is placed by no layout, so the display it lies on is the better guess.
     */
    static func homeWhenHoldBegins(layoutScreenID: String?, isFloating: Bool, currentScreenID: () -> String?) -> String? {
        if !isFloating, let layoutScreenID {
            return layoutScreenID
        }
        return currentScreenID()
    }

    /// Sets the stranded windows that wait for the screen to unlock, in place of any that waited before.
    mutating func wait(forUnlock windowIDs: Set<WindowID>) {
        waitingForUnlock = windowIDs
    }

    /// Sets the stranded windows that wait for a display to show their Space, in place of any that waited before.
    mutating func wait(forSpace windowIDs: Set<WindowID>) {
        waitingForSpace = windowIDs
    }

    /**
     Finds the windows to put back.

     - Parameters:
        - currentScreenIDs: The display each window is on now.
        - attached: The displays attached now.
     - Returns: Each window whose home is attached and which lies on another display that was attached when the homes were taken.
     */
    func strays(currentScreenIDs: [WindowID: String], attached: Set<String>) -> [Stray] {
        return homes.compactMap { windowID, home in
            guard let current = currentScreenIDs[windowID], current != home, attached.contains(home), screenIDs.contains(current) else {
                return nil
            }
            return Stray(windowID: windowID, home: home, current: current)
        }
    }
}

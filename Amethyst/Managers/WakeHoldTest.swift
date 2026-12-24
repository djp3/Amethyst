//
//  WakeHoldTest.swift
//  Amethyst
//
//  Created by Don Patterson on 11/25/26.
//  Copyright © 2026 Ian Ynda-Hummel. All rights reserved.
//

import AppKit
import Foundation

/**
 The wake-hold test: a file that records where windows sit when the screens go to sleep and after each hold on reflows ends, so that what the hold does for windows can be judged after the event.

 It writes to `~/Library/Logs/Amethyst/wake-hold-test.log` only while the Debug tab's "All diagnostic details" is on. Windows are named by number and application, never by title.
 */
final class WakeHoldTest {
    /// Where a window sits.
    struct Place: Equatable {
        let windowID: CGWindowID
        let application: String
        let screenID: String?
        let spaceID: Int?
        let isFloating: Bool
        /// Where the window's Space stands among its display's Spaces, counting from 1.
        var spaceIndex: Int?
        /// The identifier of the window's Space that does not change when macOS renumbers it, if macOS keeps it.
        var spaceUUID: String?
    }

    /// A Space, by its number and its identifier.
    struct SpaceEntry: Equatable {
        let id: Int
        let uuid: String
    }

    /// A display's Spaces in order, and the one it is showing.
    struct DisplaySpaces: Equatable {
        let screenID: String
        let spaces: [SpaceEntry]
        let showing: Int?
    }

    /// Where a Space stands on its display.
    struct SpacePosition: Equatable {
        /// Counting from 1.
        let index: Int
        let uuid: String
    }

    /// The places windows were in at a moment, to compare later places against.
    struct Baseline {
        let label: String
        let date: Date
        let places: [CGWindowID: Place]
    }

    /// How windows' places compare with a baseline.
    struct Comparison: Equatable {
        /// Windows on another display or Space than in the baseline, with their place then and now.
        let moved: [(before: Place, after: Place)]
        /// Windows whose Space has another number but stands in the same place on the same display, which is macOS renumbering the Space rather than the window moving.
        let renumbered: [(before: Place, after: Place)]
        /// Windows in the baseline that are gone.
        let closed: [Place]
        /// Windows not in the baseline.
        let added: [Place]

        static func == (lhs: Comparison, rhs: Comparison) -> Bool {
            return lhs.moved.map { $0.before } == rhs.moved.map { $0.before }
                && lhs.moved.map { $0.after } == rhs.moved.map { $0.after }
                && lhs.renumbered.map { $0.before } == rhs.renumbered.map { $0.before }
                && lhs.renumbered.map { $0.after } == rhs.renumbered.map { $0.after }
                && lhs.closed == rhs.closed
                && lhs.added == rhs.added
        }
    }

    /// A window not on its home display when the put-back looks, and why it is left there, if it is.
    struct AwayFromHome: Equatable {
        let place: Place
        let home: String
        /// Why the put-back leaves the window where it is, or nil when it is to be put back.
        let reasonLeft: String?
    }

    /// A window's frames around a put-back, with the frame of the display it was sent to.
    struct PutBackFrames: Equatable {
        let before: CGRect
        /// The frame the move asks for: the home display's top-left corner, the window no larger than that display.
        let aimed: CGRect
        let after: CGRect
        /// The home display's frame without Dock or menu bar, as the screen the window was sent to has it.
        let homeFrame: CGRect
        /// The same frame as macOS reports it now for the display with the home's identifier, or nil when there is none.
        let currentHomeFrame: CGRect?
    }

    static let shared = WakeHoldTest()

    static let defaultFileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Amethyst/wake-hold-test.log")

    /// The size at which the file is set aside as `wake-hold-test.old.log` and a new one begun.
    static let maximumFileSize: UInt64 = 2_000_000

    /// How long after a wake, or after a hold ends, the places are compared again.
    static let followUpDelay: TimeInterval = 30

    /// How soon after a wake a hold is compared with the places at sleep rather than with the places when it began.
    static let wakePeriod: TimeInterval = 60

    /// How long after a put-back the window's place is checked again.
    static let putBackCheckDelay: TimeInterval = 1

    let fileURL: URL
    private let recording: () -> Bool

    /// Whether the test is recording: by default, only while the Debug tab's "All diagnostic details" is on.
    var isRecording: Bool {
        return recording()
    }

    /// Whether a comparison after the latest wake is still to be made: no hold has begun since the screens woke.
    var wantsWakeFollowUp: Bool {
        return !heldSinceWake && sleepBaseline != nil
    }

    /// How many holds have begun, so that a comparison scheduled after one hold can tell whether another has begun since.
    private(set) var holdCount = 0
    /// How many times the screens have woken, so that a comparison scheduled after one wake can tell whether they have slept and woken since.
    private(set) var wakeCount = 0
    private(set) var screensAreAsleep = false
    private(set) var sleepBaseline: Baseline?
    private(set) var holdBaseline: Baseline?
    private var sleptAt: Date?
    private var wokeAt: Date?
    private var heldSinceWake = false
    private var movedWhenHoldEnded: Set<CGWindowID> = []
    private var displayNames: [String: String] = [:]
    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    init(fileURL: URL = WakeHoldTest.defaultFileURL, isRecording: @escaping () -> Bool = { UserConfiguration.shared.logsDiagnosticDetails() }) {
        self.fileURL = fileURL
        self.recording = isRecording
    }

    // MARK: Events

    func screensSlept(places: [Place], spaces: [DisplaySpaces] = [], at now: Date = Date()) {
        rememberDisplayNames()
        sleptAt = now
        screensAreAsleep = true
        sleepBaseline = Baseline(label: "at sleep", date: now, places: Self.index(places))
        write([
            "",
            "\(timestamp(now)) Screens went to sleep. Displays: \(describeAttachedDisplays()). Windows:"
        ] + places.sorted { $0.windowID < $1.windowID }.map { "    \(describe($0))" } + describe(spaces))
    }

    func screensWoke(screenIsLocked: Bool? = nil, at now: Date = Date()) {
        rememberDisplayNames()
        wokeAt = now
        wakeCount += 1
        screensAreAsleep = false
        heldSinceWake = false
        let asleep = sleptAt.map { " after \(describeDuration(now.timeIntervalSince($0)))" } ?? ""
        write(["\(timestamp(now)) Screens woke\(asleep). Displays: \(describeAttachedDisplays()).\(Self.describeLock(screenIsLocked))"])
    }

    /// Records a hold beginning. The hold is compared with the places at sleep when it begins during sleep or soon after a wake, and otherwise with the places now.
    func holdBegan(because reason: String, waitingFor expectedScreenIDs: Set<String>, screensAreAsleep: Bool, placesNow: () -> [Place], displayFrames: [String: CGRect] = [:], at now: Date = Date()) {
        heldSinceWake = true
        holdCount += 1
        let isNearWake = screensAreAsleep || wokeAt.map { now.timeIntervalSince($0) < Self.wakePeriod } ?? false
        if isNearWake, let sleepBaseline {
            holdBaseline = sleepBaseline
        } else {
            holdBaseline = Baseline(label: "when the hold began, after macOS may already have moved windows", date: now, places: Self.index(placesNow()))
        }
        write(["\(timestamp(now)) Hold began because \(reason). Waiting for \(describeDisplays(expectedScreenIDs)). Comparing with the places \(holdBaseline?.label ?? "unknown")."]
            + describe(displayFrames))
    }

    /// Records the homes being taken from the layouts as a hold begins, with each window whose layout placed it on another display than the one it seems to lie on, where the homes taken would have gone wrong had they followed the windows.
    func homesTakenFromLayouts(count: Int, differing: [(place: Place, placedOn: String, seemsOn: String?)], at now: Date = Date()) {
        rememberDisplayNames()
        guard !differing.isEmpty else {
            write(["\(timestamp(now)) Homes taken from the layouts for \(count) \(count == 1 ? "window" : "windows"); each lies on the display its layout placed it on."])
            return
        }
        var lines = ["\(timestamp(now)) Homes taken from the layouts for \(count) \(count == 1 ? "window" : "windows"); \(differing.count) \(differing.count == 1 ? "seems" : "seem") to lie on another display:"]
        for entry in differing.sorted(by: { $0.place.windowID < $1.place.windowID }) {
            let seems = entry.seemsOn.map { describeDisplay($0) } ?? "no display"
            lines.append("    \(describeWindow(entry.place)): placed on \(describeDisplay(entry.placedOn)), seems to lie on \(seems).")
        }
        write(lines)
    }

    func displaysChanged(attached: Set<String>, missing: Set<String>, at now: Date = Date()) {
        rememberDisplayNames()
        let missingText = missing.isEmpty ? "none missing" : "missing \(describeDisplays(missing))"
        write(["\(timestamp(now)) Displays changed during the hold: \(attached.count) attached, \(missingText)."])
    }

    func holdEnded(
        after duration: TimeInterval,
        because reason: String,
        heldReflows: Int,
        places: [Place],
        currentSpaces: [String: Int],
        spaces: [DisplaySpaces] = [],
        displayFrames: [String: CGRect] = [:],
        at now: Date = Date()
    ) {
        rememberDisplayNames()
        var lines = ["\(timestamp(now)) Hold ended after \(describeDuration(duration)) because \(reason); \(heldReflows) reflow requests were held. Displays: \(describeAttachedDisplays())."]
        if let holdBaseline {
            let comparison = Self.compare(holdBaseline.places, with: places)
            movedWhenHoldEnded = Set(comparison.moved.map { $0.before.windowID })
            lines += describe(comparison, against: holdBaseline, currentSpaces: currentSpaces)
        }
        write(lines + describe(spaces) + describe(displayFrames))
    }

    /**
     Records the homes the put-back compares windows with, and each window that is not on its home display, saying whether it is to be put back.

     - Parameters:
        - taken: When the homes were taken.
        - attachedThen: The displays attached when the homes were taken.
        - away: Each window not on its home display.
        - afterSpaceChange: Whether the put-back looks only at the windows waiting for their Space to show, after the active Space changed.
     */
    func homesCompared(taken: Date, attachedThen: Set<String>, away: [AwayFromHome], screenIsLocked: Bool? = nil, afterSpaceChange: Bool = false, at now: Date = Date()) {
        rememberDisplayNames()
        let heading = afterSpaceChange ? "Put-back after the active Space changed, of the windows waiting for their Space" : "Put-back"
        var lines = ["\(timestamp(now)) \(heading): the homes were taken at \(timestamp(taken)), with \(describeDisplays(attachedThen)) attached.\(Self.describeLock(screenIsLocked))"]
        if away.isEmpty {
            lines.append("    Every window is on its home display.")
        }
        for entry in away.sorted(by: { $0.place.windowID < $1.place.windowID }) {
            let spot = "\(describeWindow(entry.place)), now on \(describeSpot(entry.place)); home \(describeDisplay(entry.home))"
            if let reason = entry.reasonLeft {
                lines.append("    Not to put back: \(spot): \(reason).")
            } else {
                lines.append("    To put back: \(spot).")
            }
        }
        write(lines)
    }

    /// Records a window that was left on another display being moved back onto the display it was on before, with its frames when they are known, and the display whose animation was moving it and let go of it first, if any.
    func putBack(_ place: Place, from screenID: String, to home: String, landedOn landed: String?, frames: PutBackFrames? = nil, animatedBy animatingScreenID: String? = nil, at now: Date = Date()) {
        rememberDisplayNames()
        let landing = landed.map { describeDisplay($0) } ?? "no display"
        var lines = ["\(timestamp(now)) Put \(describeWindow(place)) back from \(describeDisplay(screenID)) on \(describeDisplay(home)); it now lies on \(landing)."]
        if let animatingScreenID {
            lines.append("    An animation on \(describeDisplay(animatingScreenID)) was moving it and let go of it first.")
        }
        if let frames {
            let current = frames.currentHomeFrame.map { $0 == frames.homeFrame ? "the same as macOS reports it now" : "\(Self.describeFrame($0)) as macOS reports it now" }
                ?? "and macOS reports no display with that identifier now"
            lines.append("    Frame before \(Self.describeFrame(frames.before)), aimed at \(Self.describeFrame(frames.aimed)), right after \(Self.describeFrame(frames.after)).")
            lines.append("    \(describeDisplay(home)) without Dock or menu bar: \(Self.describeFrame(frames.homeFrame)) as Amethyst's screen has it, \(current).")
        }
        write(lines)
    }

    /// Records where a window put back lies a moment after the move.
    func checkedPutBack(_ place: Place, frame: CGRect, after delay: TimeInterval, at now: Date = Date()) {
        rememberDisplayNames()
        write(["\(timestamp(now)) \(describeDuration(delay)) after the put-back, \(describeWindow(place)) is on \(describeSpot(place)), frame \(Self.describeFrame(frame))."])
    }

    /// Records the homes being kept, rather than taken again, because stranded windows wait for the screen to unlock.
    func homesKept(taken: Date?, waiting: [Place], at now: Date = Date()) {
        rememberDisplayNames()
        let since = taken.map { " from \(timestamp($0))" } ?? ""
        let windows = waiting.sorted { $0.windowID < $1.windowID }.map { describeWindow($0) }.joined(separator: ", ")
        write(["\(timestamp(now)) Homes kept\(since): \(waiting.count) \(waiting.count == 1 ? "window waits" : "windows wait") for the screen to unlock: \(windows)."])
    }

    /// Records the homes being taken again while stranded windows wait for their Space to show, each of which keeps the home it had.
    func homesKeptForSpace(waiting: [Place], at now: Date = Date()) {
        rememberDisplayNames()
        let windows = waiting.sorted { $0.windowID < $1.windowID }.map { describeWindow($0) }.joined(separator: ", ")
        let waits = waiting.count == 1 ? "window waiting for its Space to show keeps its home" : "windows waiting for their Space to show keep their homes"
        write(["\(timestamp(now)) Homes taken; \(waiting.count) \(waits) from before: \(windows)."])
    }

    /// Records the screen being unlocked, and the stranded windows that waited for it, which are put back after a moment.
    func screenUnlocked(waiting: [Place], after delay: TimeInterval, at now: Date = Date()) {
        rememberDisplayNames()
        guard !waiting.isEmpty else {
            write(["\(timestamp(now)) Screen unlocked. No window waits to be put back."])
            return
        }
        let windows = waiting.sorted { $0.windowID < $1.windowID }.map { describeWindow($0) }.joined(separator: ", ")
        write(["\(timestamp(now)) Screen unlocked. Putting back in \(describeDuration(delay)) the windows that waited: \(windows)."])
    }

    /// Records a window that was left on another display staying there, and why.
    func leftStranded(_ place: Place, on screenID: String, awayFrom home: String, because reason: String, at now: Date = Date()) {
        rememberDisplayNames()
        write(["\(timestamp(now)) Left \(describeWindow(place)) on \(describeDisplay(screenID)), away from \(describeDisplay(home)): \(reason)."])
    }

    /// Compares the places again some time after a hold ended, noting which windows have since gone back. Nothing is written when another hold has begun since, and only a note when the screens are asleep again.
    func followUpAfterHold(number: Int, places: [Place], currentSpaces: [String: Int], at now: Date = Date()) {
        guard number == holdCount, let holdBaseline else {
            return
        }
        guard !screensAreAsleep else {
            write(["\(timestamp(now)) \(describeDuration(Self.followUpDelay)) after the hold ended, the screens were asleep again, so nothing was compared."])
            movedWhenHoldEnded = []
            return
        }
        let comparison = Self.compare(holdBaseline.places, with: places)
        let stillMoved = Set(comparison.moved.map { $0.before.windowID })
        let returned = movedWhenHoldEnded.subtracting(stillMoved).sorted()
        var lines = ["\(timestamp(now)) \(describeDuration(Self.followUpDelay)) after the hold ended:"]
        if !returned.isEmpty {
            lines.append("    Back where they were since the hold ended: \(returned.map { describeWindow(holdBaseline.places[$0]) }.joined(separator: ", ")).")
        }
        lines += describe(comparison, against: holdBaseline, currentSpaces: currentSpaces)
        write(lines)
        movedWhenHoldEnded = []
    }

    /// Compares the places with those at sleep some time after a wake in which no display dropped. Nothing is written when the screens have slept again since that wake.
    func followUpAfterWake(number: Int, places: [Place], currentSpaces: [String: Int], at now: Date = Date()) {
        guard number == wakeCount, !screensAreAsleep, !heldSinceWake, let sleepBaseline else {
            return
        }
        let comparison = Self.compare(sleepBaseline.places, with: places)
        write(["\(timestamp(now)) \(describeDuration(Self.followUpDelay)) after waking, with no display drop:"]
            + describe(comparison, against: sleepBaseline, currentSpaces: currentSpaces))
    }

    // MARK: Comparing

    static func index(_ places: [Place]) -> [CGWindowID: Place] {
        return Dictionary(places.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Where each Space stands on its display, by Space number.
    static func spacePositions(_ displays: [DisplaySpaces]) -> [Int: SpacePosition] {
        var positions: [Int: SpacePosition] = [:]
        for display in displays {
            for (offset, space) in display.spaces.enumerated() {
                positions[space.id] = SpacePosition(index: offset + 1, uuid: space.uuid)
            }
        }
        return positions
    }

    /// Compares places with a baseline: windows on another display or Space, windows whose Space was only renumbered, windows gone, and windows new, each in window order.
    static func compare(_ baseline: [CGWindowID: Place], with places: [Place]) -> Comparison {
        let now = index(places)
        var moved: [(before: Place, after: Place)] = []
        var renumbered: [(before: Place, after: Place)] = []
        for before in baseline.values {
            guard let after = now[before.windowID], after.screenID != before.screenID || after.spaceID != before.spaceID else {
                continue
            }
            if after.screenID == before.screenID, let index = before.spaceIndex, after.spaceIndex == index {
                renumbered.append((before, after))
            } else {
                moved.append((before, after))
            }
        }
        let closed = baseline.values.filter { now[$0.windowID] == nil }.sorted { $0.windowID < $1.windowID }
        let added = places.filter { baseline[$0.windowID] == nil }.sorted { $0.windowID < $1.windowID }
        return Comparison(
            moved: moved.sorted { $0.before.windowID < $1.before.windowID },
            renumbered: renumbered.sorted { $0.before.windowID < $1.before.windowID },
            closed: closed,
            added: added
        )
    }

    // MARK: Describing

    func describe(_ comparison: Comparison, against baseline: Baseline, currentSpaces: [String: Int]) -> [String] {
        var lines: [String] = []
        if comparison.moved.isEmpty {
            lines.append("    Every window is on the display and Space it was on \(baseline.label).")
        } else {
            let count = comparison.moved.count == 1 ? "1 window is not where it was" : "\(comparison.moved.count) windows are not where they were"
            lines.append("    \(count) \(baseline.label):")
            for (before, after) in comparison.moved {
                lines.append("        \(describeWindow(before)): was on \(describeSpot(before)), now on \(describeSpot(after)). \(describeHome(before, currentSpaces: currentSpaces))")
            }
        }
        lines += describeRenumbered(comparison.renumbered)
        if !comparison.closed.isEmpty {
            lines.append("    Closed since then: \(comparison.closed.map { describeWindow($0) }.joined(separator: ", ")).")
        }
        if !comparison.added.isEmpty {
            lines.append("    New since then: \(comparison.added.map { "\(describeWindow($0)) on \(describeSpot($0))" }.joined(separator: ", ")).")
        }
        return lines
    }

    /// Groups windows whose Space was renumbered by the Space, saying whether its identifier changed too.
    func describeRenumbered(_ renumbered: [(before: Place, after: Place)]) -> [String] {
        var groups: [String: [(before: Place, after: Place)]] = [:]
        var order: [String] = []
        for pair in renumbered {
            let key = "\(pair.before.screenID ?? "")|\(pair.before.spaceID ?? 0)|\(pair.after.spaceID ?? 0)"
            if groups[key] == nil {
                order.append(key)
            }
            groups[key, default: []].append(pair)
        }
        return order.compactMap { key -> String? in
            guard let pairs = groups[key], let (before, after) = pairs.first else {
                return nil
            }
            let display = before.screenID.map { describeDisplay($0) } ?? "no display"
            let identifier: String
            switch (before.spaceUUID, after.spaceUUID) {
            case let (old?, new?) where old == new:
                identifier = "its identifier \(Self.shortUUID(old)) is unchanged"
            case let (old?, new?):
                identifier = "its identifier changed from \(Self.shortUUID(old)) to \(Self.shortUUID(new))"
            default:
                identifier = "its identifier is unknown"
            }
            let windows = pairs.map { describeWindow($0.before) }.joined(separator: ", ")
            return "    Space \(before.spaceID ?? 0), number \(before.spaceIndex ?? 0) on \(display), is now Space \(after.spaceID ?? 0) and \(identifier); its windows did not move: \(windows)."
        }
    }

    /// Lists each display's Spaces in order, marking the one it is showing.
    func describe(_ displays: [DisplaySpaces]) -> [String] {
        return displays.sorted { $0.screenID < $1.screenID }.map { display in
            let spaces = display.spaces.map { space in
                "\(space.id) (\(Self.shortUUID(space.uuid))\(space.id == display.showing ? ", showing" : ""))"
            }
            return "    Spaces on \(describeDisplay(display.screenID)): \(spaces.joined(separator: ", "))."
        }
    }

    /// Lists each display's frame as Amethyst finds the display: by its frame, in the coordinates window frames use.
    func describe(_ displayFrames: [String: CGRect]) -> [String] {
        guard !displayFrames.isEmpty else {
            return []
        }
        let frames = displayFrames.keys.sorted().map { "\(describeDisplay($0)) \(Self.describeFrame(displayFrames[$0]))" }
        return ["    Display frames: \(frames.joined(separator: ", "))."]
    }

    /// Describes whether the screen is locked, as a sentence to follow another, or nothing when that is not known.
    static func describeLock(_ screenIsLocked: Bool?) -> String {
        guard let screenIsLocked else {
            return ""
        }
        return screenIsLocked ? " The screen is locked." : " The screen is unlocked."
    }

    /// Describes a frame as "x,y wxh" in whole points.
    static func describeFrame(_ frame: CGRect?) -> String {
        guard let frame, !frame.isNull else {
            return "unknown"
        }
        func number(_ value: CGFloat) -> String {
            return value.isFinite ? String(Int(value.rounded())) : "?"
        }
        return "\(number(frame.origin.x)),\(number(frame.origin.y)) \(number(frame.width))x\(number(frame.height))"
    }

    static func shortUUID(_ uuid: String) -> String {
        return uuid.isEmpty ? "none" : String(uuid.prefix(8))
    }

    /// Whether the window's display from before is attached and is showing the window's Space from before, which decides whether moving it back by display would put it home.
    func describeHome(_ before: Place, currentSpaces: [String: Int]) -> String {
        guard let screenID = before.screenID else {
            return "It was on no display."
        }
        guard let showing = currentSpaces[screenID] else {
            return "Its display is not attached."
        }
        guard let spaceID = before.spaceID else {
            return "Its display is attached; its Space was unknown."
        }
        return showing == spaceID
            ? "Its display is attached and showing its Space."
            : "Its display is attached but showing Space \(showing), not its Space."
    }

    func describe(_ place: Place) -> String {
        return "\(describeWindow(place)) on \(describeSpot(place))"
    }

    func describeWindow(_ place: Place?) -> String {
        guard let place else {
            return "an unknown window"
        }
        return "window \(place.windowID) (\(place.application)\(place.isFloating ? ", floating" : ""))"
    }

    func describeSpot(_ place: Place) -> String {
        let display = place.screenID.map { describeDisplay($0) } ?? "no display"
        let space = place.spaceID.map { "Space \($0)" } ?? "an unknown Space"
        return "\(display), \(space)"
    }

    func describeDisplay(_ screenID: String) -> String {
        let shortID = String(screenID.prefix(8))
        guard let name = displayNames[screenID] else {
            return "display \(shortID)"
        }
        return "display \(shortID) (\(name))"
    }

    func describeDisplays(_ screenIDs: Set<String>) -> String {
        guard !screenIDs.isEmpty else {
            return "no displays"
        }
        return screenIDs.sorted().map { describeDisplay($0) }.joined(separator: ", ")
    }

    private func describeAttachedDisplays() -> String {
        return describeDisplays(Set(Self.attachedDisplayNames().keys))
    }

    func describeDuration(_ duration: TimeInterval) -> String {
        if duration < 120 {
            return String(format: "%.1f s", duration)
        }
        return String(format: "%.0f min", duration / 60)
    }

    // MARK: Displays

    /// Names the attached displays by their identifiers, the same identifiers the screens use.
    static func attachedDisplayNames() -> [String: String] {
        var names: [String: String] = [:]
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue(),
                  let identifier = CFUUIDCreateString(nil, uuid).map({ $0 as String }) else {
                continue
            }
            names[identifier] = screen.localizedName
        }
        return names
    }

    private func rememberDisplayNames() {
        displayNames.merge(Self.attachedDisplayNames()) { _, new in new }
    }

    // MARK: Writing

    private func timestamp(_ date: Date) -> String {
        return dateFormatter.string(from: date)
    }

    private func write(_ lines: [String]) {
        guard isRecording else {
            return
        }

        let url = fileURL
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = (try? fileManager.attributesOfItem(atPath: url.path))?[.size] as? UInt64, size > Self.maximumFileSize {
                let old = url.deletingPathExtension().appendingPathExtension("old.log")
                try? fileManager.removeItem(at: old)
                try fileManager.moveItem(at: url, to: old)
            }
            if !fileManager.fileExists(atPath: url.path) {
                fileManager.createFile(atPath: url.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
        } catch {
            log.warning("Could not write the wake-hold test file: \(error)")
        }
    }
}

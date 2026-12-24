//
//  WakeHoldTestTests.swift
//  AmethystTests
//
//  Created by Don Patterson on 11/25/26.
//  Copyright © 2026 Ian Ynda-Hummel. All rights reserved.
//

@testable import Amethyst
import CoreGraphics
import Foundation
import Nimble
import Quick

class WakeHoldTestTests: QuickSpec {
    override func spec() {
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func at(_ seconds: TimeInterval) -> Date {
            return start.addingTimeInterval(seconds)
        }

        func place(_ windowID: CGWindowID, on screenID: String?, space spaceID: Int?, floating: Bool = false) -> WakeHoldTest.Place {
            return WakeHoldTest.Place(windowID: windowID, application: "Notes", screenID: screenID, spaceID: spaceID, isFloating: floating)
        }

        func place(_ windowID: CGWindowID, on screenID: String, space spaceID: Int, number index: Int, uuid: String) -> WakeHoldTest.Place {
            return WakeHoldTest.Place(windowID: windowID, application: "Notes", screenID: screenID, spaceID: spaceID, isFloating: false, spaceIndex: index, spaceUUID: uuid)
        }

        var directory: URL!
        var fileURL: URL!

        beforeEach {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("WakeHoldTestTests-\(UUID().uuidString)")
            fileURL = directory.appendingPathComponent("wake-hold-test.log")
        }

        afterEach {
            try? FileManager.default.removeItem(at: directory)
        }

        func contents() -> String {
            return (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
        }

        describe("comparing places") {
            it("lists windows on another display or Space, closed windows and new windows, and leaves out the rest") {
                let baseline = WakeHoldTest.index([
                    place(1, on: "WIDE", space: 908),
                    place(2, on: "WIDE", space: 908),
                    place(3, on: "BUILT-IN", space: 7),
                    place(4, on: "BUILT-IN", space: 7)
                ])
                let comparison = WakeHoldTest.compare(baseline, with: [
                    place(1, on: "BUILT-IN", space: 7),
                    place(2, on: "WIDE", space: 909),
                    place(3, on: "BUILT-IN", space: 7),
                    place(5, on: "BUILT-IN", space: 7)
                ])

                expect(comparison.moved.map { $0.before.windowID }).to(equal([1, 2]))
                expect(comparison.moved.map { $0.after.screenID }).to(equal(["BUILT-IN", "WIDE"]))
                expect(comparison.closed.map { $0.windowID }).to(equal([4]))
                expect(comparison.added.map { $0.windowID }).to(equal([5]))
            }

            it("counts a window whose Space has a new number in the same place on the same display as renumbered, not moved") {
                let baseline = WakeHoldTest.index([
                    place(1, on: "WIDE", space: 1996, number: 1, uuid: "AAAA1111-OLD"),
                    place(2, on: "WIDE", space: 1996, number: 1, uuid: "AAAA1111-OLD"),
                    place(3, on: "WIDE", space: 405, number: 5, uuid: "CCCC3333")
                ])
                let comparison = WakeHoldTest.compare(baseline, with: [
                    place(1, on: "WIDE", space: 2402, number: 1, uuid: "BBBB2222-NEW"),
                    place(2, on: "WIDE", space: 2402, number: 1, uuid: "BBBB2222-NEW"),
                    place(3, on: "WIDE", space: 2402, number: 1, uuid: "BBBB2222-NEW")
                ])

                expect(comparison.renumbered.map { $0.before.windowID }).to(equal([1, 2]))
                expect(comparison.moved.map { $0.before.windowID }).to(equal([3]))
            }

            it("counts a window on another display as moved even when its Space stands at the same number there") {
                let baseline = WakeHoldTest.index([place(1, on: "WIDE", space: 374, number: 3, uuid: "AAAA1111")])
                let comparison = WakeHoldTest.compare(baseline, with: [place(1, on: "TALL", space: 770, number: 3, uuid: "DDDD4444")])

                expect(comparison.moved.map { $0.before.windowID }).to(equal([1]))
                expect(comparison.renumbered).to(beEmpty())
            }

            it("numbers each display's Spaces from 1") {
                let positions = WakeHoldTest.spacePositions([
                    WakeHoldTest.DisplaySpaces(screenID: "WIDE", spaces: [.init(id: 2626, uuid: "U1"), .init(id: 924, uuid: "U2")], showing: 924),
                    WakeHoldTest.DisplaySpaces(screenID: "TALL", spaces: [.init(id: 770, uuid: "U3")], showing: 770)
                ])

                expect(positions[2626]).to(equal(WakeHoldTest.SpacePosition(index: 1, uuid: "U1")))
                expect(positions[924]).to(equal(WakeHoldTest.SpacePosition(index: 2, uuid: "U2")))
                expect(positions[770]).to(equal(WakeHoldTest.SpacePosition(index: 1, uuid: "U3")))
            }
        }

        describe("whether a moved window could go home by display") {
            let recorder = WakeHoldTest(fileURL: URL(fileURLWithPath: "/dev/null"), isRecording: { false })

            it("says when its display is attached and showing its Space") {
                expect(recorder.describeHome(place(1, on: "WIDE", space: 908), currentSpaces: ["WIDE": 908]))
                    .to(equal("Its display is attached and showing its Space."))
            }

            it("says when its display is attached but showing another Space") {
                expect(recorder.describeHome(place(1, on: "WIDE", space: 908), currentSpaces: ["WIDE": 910]))
                    .to(equal("Its display is attached but showing Space 910, not its Space."))
            }

            it("says when its display is not attached") {
                expect(recorder.describeHome(place(1, on: "WIDE", space: 908), currentSpaces: ["BUILT-IN": 7]))
                    .to(equal("Its display is not attached."))
            }
        }

        describe("recording a wake") {
            it("compares a hold that begins soon after waking with the places at sleep") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                recorder.screensSlept(places: [place(1, on: "BUILT-IN", space: 7), place(2, on: "WIDE", space: 908)], at: at(0))
                recorder.screensWoke(at: at(600))

                var placesNowWasRead = false
                recorder.holdBegan(because: "a display was removed", waitingFor: ["BUILT-IN", "WIDE"], screensAreAsleep: false, placesNow: {
                    placesNowWasRead = true
                    return []
                }, at: at(601.5))

                expect(placesNowWasRead).to(beFalse())
                expect(recorder.holdBaseline?.label).to(equal("at sleep"))

                recorder.holdEnded(
                    after: 5,
                    because: "every display returned and settled",
                    heldReflows: 9,
                    places: [place(1, on: "BUILT-IN", space: 7), place(2, on: "BUILT-IN", space: 7)],
                    currentSpaces: ["BUILT-IN": 7, "WIDE": 910],
                    at: at(606.5)
                )

                let text = contents()
                expect(text).to(contain("Screens went to sleep."))
                expect(text).to(contain("window 2 (Notes) on display WIDE, Space 908"))
                expect(text).to(contain("Screens woke after 10 min."))
                expect(text).to(contain("Hold began because a display was removed."))
                expect(text).to(contain("Hold ended after 5.0 s because every display returned and settled; 9 reflow requests were held."))
                expect(text).to(contain("1 window is not where it was at sleep:"))
                expect(text).to(contain("window 2 (Notes): was on display WIDE, Space 908, now on display BUILT-IN, Space 7. Its display is attached but showing Space 910, not its Space."))
                expect(text).toNot(contain("window 1 (Notes): was on"))
            }

            it("compares a hold that begins long after waking with the places when it began") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                recorder.screensSlept(places: [place(1, on: "WIDE", space: 908)], at: at(0))
                recorder.screensWoke(at: at(600))
                recorder.holdBegan(because: "displays are missing", waitingFor: ["WIDE"], screensAreAsleep: false, placesNow: {
                    [place(1, on: "BUILT-IN", space: 7)]
                }, at: at(900))

                expect(recorder.holdBaseline?.label).to(beginWith("when the hold began"))
                expect(recorder.holdBaseline?.places[1]?.screenID).to(equal("BUILT-IN"))
            }

            it("notes the windows macOS puts back after the hold ended") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                recorder.screensSlept(places: [place(2, on: "WIDE", space: 908)], at: at(0))
                recorder.screensWoke(at: at(600))
                recorder.holdBegan(because: "a display was removed", waitingFor: ["WIDE"], screensAreAsleep: false, placesNow: { [] }, at: at(601))
                recorder.holdEnded(after: 4, because: "every display returned and settled", heldReflows: 3,
                                   places: [place(2, on: "BUILT-IN", space: 7)], currentSpaces: ["BUILT-IN": 7, "WIDE": 908], at: at(605))

                recorder.followUpAfterHold(number: recorder.holdCount, places: [place(2, on: "WIDE", space: 908)],
                                           currentSpaces: ["BUILT-IN": 7, "WIDE": 908], at: at(635))

                let text = contents()
                expect(text).to(contain("30.0 s after the hold ended:"))
                expect(text).to(contain("Back where they were since the hold ended: window 2 (Notes)."))
                expect(text).to(contain("Every window is on the display and Space it was on at sleep."))
            }

            it("skips the comparison after a hold once another hold has begun") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                recorder.screensSlept(places: [place(2, on: "WIDE", space: 908)], at: at(0))
                recorder.screensWoke(at: at(600))
                recorder.holdBegan(because: "a display was removed", waitingFor: ["WIDE"], screensAreAsleep: false, placesNow: { [] }, at: at(601))
                let first = recorder.holdCount
                recorder.holdEnded(after: 4, because: "every display returned and settled", heldReflows: 3,
                                   places: [place(2, on: "WIDE", space: 908)], currentSpaces: ["WIDE": 908], at: at(605))
                recorder.holdBegan(because: "a display was removed", waitingFor: ["WIDE"], screensAreAsleep: false, placesNow: { [] }, at: at(610))

                recorder.followUpAfterHold(number: first, places: [], currentSpaces: [:], at: at(635))

                expect(contents()).toNot(contain("after the hold ended:"))
            }

            it("compares the places with those at sleep after a wake with no display drop") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                recorder.screensSlept(places: [place(1, on: "WIDE", space: 908)], at: at(0))
                recorder.screensWoke(at: at(600))
                expect(recorder.wantsWakeFollowUp).to(beTrue())

                recorder.followUpAfterWake(number: recorder.wakeCount, places: [place(1, on: "WIDE", space: 908)], currentSpaces: ["WIDE": 908], at: at(630))

                expect(contents()).to(contain("30.0 s after waking, with no display drop:"))
                expect(contents()).to(contain("Every window is on the display and Space it was on at sleep."))
            }

            it("does not compare after a wake once the screens have slept again") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                recorder.screensSlept(places: [place(1, on: "WIDE", space: 908)], at: at(0))
                recorder.screensWoke(at: at(600))
                let first = recorder.wakeCount
                recorder.screensSlept(places: [place(1, on: "WIDE", space: 908)], at: at(610))
                recorder.followUpAfterWake(number: first, places: [], currentSpaces: [:], at: at(630))
                recorder.screensWoke(at: at(620))
                recorder.followUpAfterWake(number: first, places: [], currentSpaces: [:], at: at(630))

                expect(contents()).toNot(contain("after waking, with no display drop"))
            }

            it("notes that the screens were asleep instead of comparing after a hold") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                recorder.screensSlept(places: [place(2, on: "WIDE", space: 908)], at: at(0))
                recorder.screensWoke(at: at(600))
                recorder.holdBegan(because: "a display was removed", waitingFor: ["WIDE"], screensAreAsleep: false, placesNow: { [] }, at: at(601))
                recorder.holdEnded(after: 4, because: "every display returned and settled", heldReflows: 3,
                                   places: [place(2, on: "TALL", space: 770)], currentSpaces: ["WIDE": 908], at: at(605))
                recorder.screensSlept(places: [place(2, on: "TALL", space: 770)], at: at(610))

                recorder.followUpAfterHold(number: recorder.holdCount, places: [], currentSpaces: [:], at: at(635))

                expect(contents()).to(contain("30.0 s after the hold ended, the screens were asleep again, so nothing was compared."))
                expect(contents()).toNot(contain("30.0 s after the hold ended:"))
            }

            it("lists each display's Spaces at sleep and reports a renumbered Space with its identifier") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                recorder.screensSlept(
                    places: [place(229, on: "WIDE", space: 1996, number: 1, uuid: "BA123E59-OLD")],
                    spaces: [WakeHoldTest.DisplaySpaces(screenID: "WIDE", spaces: [.init(id: 1996, uuid: "BA123E59-OLD"), .init(id: 405, uuid: "D4B0D311")], showing: 405)],
                    at: at(0)
                )
                recorder.screensWoke(at: at(600))
                recorder.holdBegan(because: "displays are missing", waitingFor: ["WIDE"], screensAreAsleep: false, placesNow: { [] }, at: at(602))
                recorder.holdEnded(after: 5, because: "every display returned and settled", heldReflows: 7,
                                   places: [place(229, on: "WIDE", space: 2402, number: 1, uuid: "4F2A0001-NEW")], currentSpaces: ["WIDE": 405], at: at(607))

                let text = contents()
                expect(text).to(contain("    Spaces on display WIDE: 1996 (BA123E59), 405 (D4B0D311, showing)."))
                expect(text).to(contain("Every window is on the display and Space it was on at sleep."))
                expect(text).to(contain("Space 1996, number 1 on display WIDE, is now Space 2402 and its identifier changed from BA123E59 to 4F2A0001; its windows did not move: window 229 (Notes)."))
            }
        }

        describe("recording homes taken from the layouts") {
            it("lists each window whose layout placed it on another display than it seems to lie on") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                recorder.homesTakenFromLayouts(
                    count: 12,
                    differing: [
                        (place: place(913, on: "WIDE", space: 770), placedOn: "TALL", seemsOn: "WIDE"),
                        (place: place(229, on: nil, space: nil), placedOn: "TALL", seemsOn: nil)
                    ],
                    at: at(0)
                )

                let text = contents()
                expect(text).to(contain("Homes taken from the layouts for 12 windows; 2 seem to lie on another display:\n"))
                expect(text).to(contain("    window 229 (Notes): placed on display TALL, seems to lie on no display.\n    window 913 (Notes): placed on display TALL, seems to lie on display WIDE.\n"))
            }

            it("says so when every window lies on the display its layout placed it on") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                recorder.homesTakenFromLayouts(count: 1, differing: [], at: at(0))

                expect(contents()).to(contain("Homes taken from the layouts for 1 window; each lies on the display its layout placed it on.\n"))
            }
        }

        describe("recording put-backs") {
            it("records a window put back and one left where it was") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                recorder.putBack(place(85878, on: "WIDE", space: 405), from: "TALL", to: "WIDE", landedOn: "WIDE", at: at(0))
                recorder.leftStranded(place(81101, on: "TALL", space: 770), on: "TALL", awayFrom: "WIDE", because: "its Space is not showing", at: at(1))

                expect(contents()).to(contain("Put window 85878 (Notes) back from display TALL on display WIDE; it now lies on display WIDE."))
                expect(contents()).to(contain("Left window 81101 (Notes) on display TALL, away from display WIDE: its Space is not showing."))
            }

            it("records the display whose animation let go of a window put back, and nothing when no animation was moving it") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                recorder.putBack(place(102754, on: "TALL", space: 1660), from: "WIDE", to: "TALL", landedOn: "TALL", animatedBy: "WIDE", at: at(0))
                recorder.putBack(place(104424, on: "TALL", space: 1660), from: "WIDE", to: "TALL", landedOn: "TALL", at: at(1))

                let text = contents()
                expect(text).to(contain("Put window 102754 (Notes) back from display WIDE on display TALL; it now lies on display TALL.\n    An animation on display WIDE was moving it and let go of it first.\n"))
                expect(text).to(contain("Put window 104424 (Notes) back from display WIDE on display TALL; it now lies on display TALL.\n"))
                expect(text.components(separatedBy: "An animation on").count) == 2
            }

            it("records a put-back's frames and whether macOS reports the home display where Amethyst's screen has it") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                let home = CGRect(x: -962, y: -1570, width: 3840, height: 1570)
                recorder.putBack(
                    place(79116, on: "TALL", space: 913),
                    from: "TALL",
                    to: "WIDE",
                    landedOn: "TALL",
                    frames: WakeHoldTest.PutBackFrames(
                        before: CGRect(x: -2040, y: -1583, width: 1080, height: 837),
                        aimed: CGRect(x: -962, y: -1570, width: 1080, height: 837),
                        after: CGRect(x: -2040, y: -1583, width: 1080, height: 837),
                        homeFrame: home,
                        currentHomeFrame: home
                    ),
                    at: at(0)
                )
                recorder.putBack(
                    place(81101, on: "WIDE", space: 998),
                    from: "WIDE",
                    to: "TALL",
                    landedOn: "WIDE",
                    frames: WakeHoldTest.PutBackFrames(
                        before: CGRect(x: -960, y: -1568, width: 3836, height: 1566),
                        aimed: CGRect(x: -2042, y: -2428, width: 1080, height: 1566),
                        after: CGRect(x: -960, y: -1568, width: 1080, height: 1566),
                        homeFrame: CGRect(x: -2042, y: -2428, width: 1080, height: 2530),
                        currentHomeFrame: nil
                    ),
                    at: at(1)
                )

                expect(contents()).to(contain("    Frame before -2040,-1583 1080x837, aimed at -962,-1570 1080x837, right after -2040,-1583 1080x837."))
                expect(contents()).to(contain("    display WIDE without Dock or menu bar: -962,-1570 3840x1570 as Amethyst's screen has it, the same as macOS reports it now."))
                expect(contents()).to(contain("    display TALL without Dock or menu bar: -2042,-2428 1080x2530 as Amethyst's screen has it, and macOS reports no display with that identifier now."))
            }

            it("records where a window lies a moment after it was put back") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                recorder.checkedPutBack(place(79116, on: "WIDE", space: 998), frame: CGRect(x: -962, y: -1570, width: 1080, height: 837), after: 1, at: at(1))

                expect(contents()).to(contain("1.0 s after the put-back, window 79116 (Notes) is on display WIDE, Space 998, frame -962,-1570 1080x837."))
            }

            it("records the homes and each window away from its home, saying which are to be put back") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                recorder.homesCompared(
                    taken: at(0),
                    attachedThen: ["BUILT-IN", "TALL", "WIDE"],
                    away: [
                        WakeHoldTest.AwayFromHome(place: place(81101, on: "TALL", space: 913), home: "WIDE", reasonLeft: "display TALL was not attached when the homes were taken"),
                        WakeHoldTest.AwayFromHome(place: place(79116, on: "TALL", space: 913), home: "WIDE", reasonLeft: nil)
                    ],
                    at: at(600)
                )
                recorder.homesCompared(taken: at(700), attachedThen: ["BUILT-IN"], away: [], at: at(800))

                let lines = contents().components(separatedBy: "\n")
                guard let first = lines.firstIndex(where: { $0.contains("Put-back: the homes were taken at") }) else {
                    fail("no homes line")
                    return
                }
                expect(lines[first]).to(endWith("with display BUILT-IN, display TALL, display WIDE attached."))
                expect(lines[first + 1]).to(equal("    To put back: window 79116 (Notes), now on display TALL, Space 913; home display WIDE."))
                expect(lines[first + 2]).to(equal(
                    "    Not to put back: window 81101 (Notes), now on display TALL, Space 913; home display WIDE: display TALL was not attached when the homes were taken."
                ))
                expect(lines[first + 3]).to(contain("with display BUILT-IN attached."))
                expect(lines[first + 4]).to(equal("    Every window is on its home display."))
            }

            it("lists each display's frame when a hold begins and ends") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                let frames = [
                    "WIDE": CGRect(x: -962, y: -1600, width: 3840, height: 1600),
                    "BUILT-IN": CGRect(x: 0, y: 0, width: 1728, height: 1117)
                ]
                recorder.holdBegan(because: "displays are missing", waitingFor: ["WIDE"], screensAreAsleep: false, placesNow: { [] }, displayFrames: frames, at: at(0))
                recorder.holdEnded(after: 6, because: "every display returned and settled", heldReflows: 7, places: [], currentSpaces: [:], displayFrames: frames, at: at(6))

                let line = "    Display frames: display BUILT-IN 0,0 1728x1117, display WIDE -962,-1600 3840x1600."
                expect(contents().components(separatedBy: "\n").filter { $0 == line }.count).to(equal(2))
            }

            it("says whether the screen was locked when the screens woke and when the put-back looked") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                recorder.screensWoke(screenIsLocked: true, at: at(0))
                recorder.homesCompared(taken: at(-60), attachedThen: ["WIDE"], away: [], screenIsLocked: false, at: at(5))

                let lines = contents().components(separatedBy: "\n")
                expect(lines.first { $0.contains("Screens woke") }).to(endWith("The screen is locked."))
                expect(lines.first { $0.contains("Put-back: the homes were taken") }).to(endWith("with display WIDE attached. The screen is unlocked."))
            }

            it("records homes kept for windows waiting for the screen to unlock, and the unlock") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                let waiting = [place(8798, on: "WIDE", space: 248), place(308, on: "WIDE", space: 248)]
                recorder.homesKept(taken: at(0), waiting: waiting, at: at(60))
                recorder.screenUnlocked(waiting: waiting, after: 1, at: at(120))
                recorder.screenUnlocked(waiting: [], after: 1, at: at(180))

                expect(contents()).to(contain("Homes kept from "))
                expect(contents()).to(contain(": 2 windows wait for the screen to unlock: window 308 (Notes), window 8798 (Notes)."))
                expect(contents()).to(contain("Screen unlocked. Putting back in 1.0 s the windows that waited: window 308 (Notes), window 8798 (Notes)."))
                expect(contents()).to(contain("Screen unlocked. No window waits to be put back."))
            }

            it("records homes kept for windows waiting for their Space, and a put-back after the active Space changed") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                recorder.homesKeptForSpace(waiting: [place(130, on: "WIDE", space: 692), place(120, on: "WIDE", space: 692)], at: at(60))
                recorder.homesKeptForSpace(waiting: [place(254, on: "WIDE", space: 692)], at: at(120))
                recorder.homesCompared(
                    taken: at(60),
                    attachedThen: ["TALL", "WIDE"],
                    away: [WakeHoldTest.AwayFromHome(place: place(120, on: "WIDE", space: 692), home: "TALL", reasonLeft: nil)],
                    screenIsLocked: false,
                    afterSpaceChange: true,
                    at: at(180)
                )

                let lines = contents().components(separatedBy: "\n")
                expect(contents()).to(contain("Homes taken; 2 windows waiting for their Space to show keep their homes from before: window 120 (Notes), window 130 (Notes)."))
                expect(contents()).to(contain("Homes taken; 1 window waiting for its Space to show keeps its home from before: window 254 (Notes)."))
                expect(contents()).notTo(contain("Homes kept"))
                guard let heading = lines.firstIndex(where: { $0.contains("Put-back after the active Space changed, of the windows waiting for their Space: the homes were taken at") }) else {
                    fail("no put-back line")
                    return
                }
                expect(lines[heading]).to(endWith("with display TALL, display WIDE attached. The screen is unlocked."))
                expect(lines[heading + 1]).to(equal("    To put back: window 120 (Notes), now on display WIDE, Space 692; home display TALL."))
            }

            it("describes an unknown frame") {
                expect(WakeHoldTest.describeFrame(nil)).to(equal("unknown"))
                expect(WakeHoldTest.describeFrame(.null)).to(equal("unknown"))
                expect(WakeHoldTest.describeFrame(CGRect(x: 0.4, y: -0.6, width: 10.5, height: 3))).to(equal("0,-1 11x3"))
            }

            it("does not compare after a wake once a hold has begun") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { true })
                recorder.screensSlept(places: [place(1, on: "WIDE", space: 908)], at: at(0))
                recorder.screensWoke(at: at(600))
                recorder.holdBegan(because: "a display was removed", waitingFor: ["WIDE"], screensAreAsleep: false, placesNow: { [] }, at: at(601))

                expect(recorder.wantsWakeFollowUp).to(beFalse())
            }
        }

        describe("the Debug tab's switch") {
            it("writes nothing while diagnostic details are off") {
                let recorder = WakeHoldTest(fileURL: fileURL, isRecording: { false })
                recorder.screensSlept(places: [place(1, on: "WIDE", space: 908)], at: at(0))
                recorder.screensWoke(at: at(600))

                expect(FileManager.default.fileExists(atPath: fileURL.path)).to(beFalse())
            }
        }
    }
}

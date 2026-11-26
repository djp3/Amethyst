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

                recorder.followUpAfterWake(places: [place(1, on: "WIDE", space: 908)], currentSpaces: ["WIDE": 908], at: at(630))

                expect(contents()).to(contain("30.0 s after waking, with no display drop:"))
                expect(contents()).to(contain("Every window is on the display and Space it was on at sleep."))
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

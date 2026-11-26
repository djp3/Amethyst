//
//  DisplaySettlingPolicyTests.swift
//  AmethystTests
//
//  Created by Don Patterson on 11/25/26.
//  Copyright © 2026 Ian Ynda-Hummel. All rights reserved.
//

@testable import Amethyst
import Foundation
import Nimble
import Quick

class DisplaySettlingPolicyTests: QuickSpec {
    override func spec() {
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func at(_ seconds: TimeInterval) -> Date {
            return start.addingTimeInterval(seconds)
        }

        let builtIn = "BUILT-IN"
        let wide = "WIDE"
        let portrait = "PORTRAIT"
        let all: Set<String> = [builtIn, wide, portrait]

        /// Evaluates the policy every tenth of a second from `from` to `until` and returns the first release, if any.
        func firstRelease(_ policy: inout DisplaySettlingPolicy, from: TimeInterval, to until: TimeInterval, attached: Set<String>) -> (time: TimeInterval, settled: DisplaySettlingPolicy.Settled)? {
            var time = from
            while time <= until + 0.000_1 {
                if let settled = policy.evaluate(at: at(time), attachedScreenIDs: attached) {
                    return (time, settled)
                }
                time += 0.1
            }
            return nil
        }

        describe("while every display stays attached") {
            it("does not hold reflows") {
                var policy = DisplaySettlingPolicy(attachedScreenIDs: all)

                expect(policy.displaysChanged(to: all, at: at(0))).to(beFalse())
                expect(policy.isHolding).to(beFalse())
                expect(policy.nextEvaluation()).to(beNil())
            }

            it("takes a newly attached display as known without holding") {
                var policy = DisplaySettlingPolicy(attachedScreenIDs: [builtIn])

                expect(policy.displaysChanged(to: [builtIn, wide], at: at(0))).to(beFalse())
                expect(policy.isHolding).to(beFalse())
                expect(policy.knownScreenIDs).to(equal([builtIn, wide]))
            }
        }

        describe("the ordinary wake") {
            // The wide display drops 1.45 s after the wake and returns half a second later; macOS lists it again 2.5 s after that.
            it("waits for the display to be listed again and then for two quiet seconds") {
                var policy = DisplaySettlingPolicy(attachedScreenIDs: all)
                policy.screensSlept(at: at(-600))
                policy.screensWoke(at: at(0))

                expect(policy.displayRemoved(at: at(1.45))).to(beTrue())
                policy.displaysChanged(to: [builtIn, portrait], at: at(1.6))
                policy.displayReconfigured(at: at(2.0))

                expect(firstRelease(&policy, from: 1.6, to: 4.5, attached: [builtIn, portrait])).to(beNil())

                policy.displaysChanged(to: all, at: at(4.6))
                expect(policy.isHolding).to(beTrue())
                expect(policy.nextEvaluation()?.timeIntervalSince(start)).to(beCloseTo(6.6, within: 0.001))

                let release = firstRelease(&policy, from: 4.6, to: 10, attached: all)
                expect(release?.time).to(beCloseTo(6.6, within: 0.11))
                expect(release?.settled.reason).to(equal(.displaysReturned))
                expect(policy.isHolding).to(beFalse())
            }

            it("keeps waiting while macOS moves windows back") {
                var policy = DisplaySettlingPolicy(attachedScreenIDs: all)
                policy.displaysChanged(to: [builtIn, portrait], at: at(0))
                policy.displaysChanged(to: all, at: at(1))
                policy.windowMoved(at: at(2.5))

                let release = firstRelease(&policy, from: 1, to: 10, attached: all)
                expect(release?.time).to(beCloseTo(4.5, within: 0.11))
            }
        }

        describe("a drop before the screens report waking") {
            // Both externals drop and return while the screens are still asleep, and the wide one drops again just before the wake.
            it("holds from the drop and starts the clock only at the wake") {
                var policy = DisplaySettlingPolicy(attachedScreenIDs: all)
                policy.screensSlept(at: at(-100))

                expect(policy.displaysChanged(to: [builtIn], at: at(-1.9))).to(beTrue())
                policy.displaysChanged(to: all, at: at(-1.26))
                policy.displaysChanged(to: [builtIn, portrait], at: at(-0.04))

                expect(policy.nextEvaluation()).to(beNil())
                expect(policy.evaluate(at: at(-0.01), attachedScreenIDs: [builtIn, portrait])).to(beNil())

                policy.screensWoke(at: at(0))
                policy.displaysChanged(to: all, at: at(0.38))

                let release = firstRelease(&policy, from: 0, to: 10, attached: all)
                expect(release?.time).to(beCloseTo(2.38, within: 0.11))
                expect(release?.settled.reason).to(equal(.displaysReturned))
            }
        }

        describe("a slow return after a long sleep") {
            // The externals are missing at the wake, return 8.5 and 10.3 s later, and the wide one flaps twice more.
            it("waits past the late returns and the flapping") {
                var policy = DisplaySettlingPolicy(attachedScreenIDs: all)
                policy.screensSlept(at: at(-12_000))
                policy.displaysChanged(to: [builtIn], at: at(-11_000))
                policy.screensWoke(at: at(0))

                expect(firstRelease(&policy, from: 0, to: 8.4, attached: [builtIn])).to(beNil())

                policy.displaysChanged(to: [builtIn, portrait], at: at(8.5))
                policy.displaysChanged(to: all, at: at(10.3))
                policy.displaysChanged(to: [builtIn, portrait], at: at(11.2))
                policy.displaysChanged(to: all, at: at(11.6))
                policy.displaysChanged(to: [builtIn, portrait], at: at(12.5))
                policy.displaysChanged(to: all, at: at(12.9))
                policy.windowMoved(at: at(14.5))
                policy.windowMoved(at: at(14.9))

                let release = firstRelease(&policy, from: 12.9, to: 30, attached: all)
                expect(release?.time).to(beCloseTo(16.9, within: 0.11))
                expect(release?.settled.reason).to(equal(.displaysReturned))
            }

            it("waits twenty seconds after the wake for a display that never returns") {
                var policy = DisplaySettlingPolicy(attachedScreenIDs: all)
                policy.screensSlept(at: at(-600))
                policy.displaysChanged(to: [builtIn, portrait], at: at(-300))
                policy.screensWoke(at: at(0))

                let release = firstRelease(&policy, from: 0, to: 30, attached: [builtIn, portrait])
                expect(release?.time).to(beCloseTo(20, within: 0.11))
                expect(release?.settled.reason).to(equal(.displaysGone([wide])))
                expect(policy.knownScreenIDs).to(equal([builtIn, portrait]))
            }
        }

        describe("a second drop after the displays have settled") {
            it("holds again, still allowing for the wake") {
                var policy = DisplaySettlingPolicy(attachedScreenIDs: all)
                policy.screensSlept(at: at(-1_300))
                policy.displaysChanged(to: [builtIn], at: at(-1_000))
                policy.screensWoke(at: at(0))
                policy.displaysChanged(to: [builtIn, portrait], at: at(8.81))
                policy.displaysChanged(to: all, at: at(11.32))

                let first = firstRelease(&policy, from: 11.32, to: 18, attached: all)
                expect(first?.time).to(beCloseTo(13.32, within: 0.11))

                expect(policy.displaysChanged(to: [builtIn, wide], at: at(18.55))).to(beTrue())
                expect(policy.hold?.isNearWake).to(beTrue())

                policy.displaysChanged(to: all, at: at(19.1))
                let second = firstRelease(&policy, from: 19.1, to: 30, attached: all)
                expect(second?.time).to(beCloseTo(21.1, within: 0.11))
            }
        }

        describe("a drop while the screens are awake") {
            it("settles a brief flap after the quiet period") {
                var policy = DisplaySettlingPolicy(attachedScreenIDs: all)

                expect(policy.displaysChanged(to: [builtIn, portrait], at: at(0))).to(beTrue())
                expect(policy.hold?.isNearWake).to(beFalse())
                policy.displaysChanged(to: all, at: at(0.54))

                let release = firstRelease(&policy, from: 0, to: 10, attached: all)
                expect(release?.time).to(beCloseTo(2.54, within: 0.11))
            }

            it("takes an unplugged display as gone after three seconds and does not hold for it again") {
                var policy = DisplaySettlingPolicy(attachedScreenIDs: all)
                policy.displaysChanged(to: [builtIn, portrait], at: at(0))

                let release = firstRelease(&policy, from: 0, to: 10, attached: [builtIn, portrait])
                expect(release?.time).to(beCloseTo(3, within: 0.11))
                expect(release?.settled.reason).to(equal(.displaysGone([wide])))

                expect(policy.displaysChanged(to: [builtIn, portrait], at: at(5))).to(beFalse())
                expect(policy.isHolding).to(beFalse())
            }

            it("settles on macOS's early removal notice alone when the screen list never shows the drop") {
                var policy = DisplaySettlingPolicy(attachedScreenIDs: all)

                expect(policy.displayRemoved(at: at(0))).to(beTrue())
                expect(policy.hold?.expectedScreenIDs).to(equal(all))

                let release = firstRelease(&policy, from: 0, to: 10, attached: all)
                expect(release?.time).to(beCloseTo(2, within: 0.11))
                expect(release?.settled.reason).to(equal(.displaysReturned))
            }

            it("lets a window move extend the quiet period but not the wait for a missing display") {
                var policy = DisplaySettlingPolicy(attachedScreenIDs: all)
                policy.displaysChanged(to: [builtIn, portrait], at: at(0))
                policy.windowMoved(at: at(2.5))

                let release = firstRelease(&policy, from: 0, to: 10, attached: [builtIn, portrait])
                expect(release?.time).to(beCloseTo(3, within: 0.11))
            }
        }

        describe("the time limit") {
            it("ends a hold that keeps changing after sixty seconds") {
                var policy = DisplaySettlingPolicy(attachedScreenIDs: all)
                policy.displaysChanged(to: [builtIn, portrait], at: at(0))

                var released: DisplaySettlingPolicy.Settled?
                var time: TimeInterval = 0
                while released == nil, time < 90 {
                    time += 1
                    let attached: Set<String> = Int(time) % 2 == 0 ? [builtIn, portrait] : all
                    policy.displaysChanged(to: attached, at: at(time))
                    released = policy.evaluate(at: at(time), attachedScreenIDs: attached)
                }

                expect(time).to(equal(60))
                expect(released?.reason).to(equal(.timedOut))
            }

            it("does not count time asleep") {
                var policy = DisplaySettlingPolicy(attachedScreenIDs: all)
                policy.displaysChanged(to: [builtIn, portrait], at: at(0))
                policy.screensSlept(at: at(1))

                expect(policy.evaluate(at: at(500), attachedScreenIDs: [builtIn, portrait])).to(beNil())
                expect(policy.nextEvaluation()).to(beNil())

                policy.screensWoke(at: at(1_000))
                expect(policy.hold?.isNearWake).to(beTrue())
                expect(policy.evaluate(at: at(1_010), attachedScreenIDs: [builtIn, portrait])).to(beNil())

                let release = firstRelease(&policy, from: 1_010, to: 1_030, attached: [builtIn, portrait])
                expect(release?.time).to(beCloseTo(1_020, within: 0.11))
                expect(release?.settled.reason).to(equal(.displaysGone([wide])))
            }
        }

        describe("skipping the wait") {
            it("ends the hold at once") {
                var policy = DisplaySettlingPolicy(attachedScreenIDs: all)
                policy.displaysChanged(to: [builtIn, portrait], at: at(0))

                let settled = policy.skip(at: at(0.5), attachedScreenIDs: [builtIn, portrait])
                expect(settled?.reason).to(equal(.skipped))
                expect(settled?.duration).to(beCloseTo(0.5))
                expect(policy.isHolding).to(beFalse())
                expect(policy.knownScreenIDs).to(equal([builtIn, portrait]))
            }

            it("does nothing without a hold") {
                var policy = DisplaySettlingPolicy(attachedScreenIDs: all)
                expect(policy.skip(at: at(0), attachedScreenIDs: all)).to(beNil())
            }
        }

        describe("the next evaluation") {
            it("falls when the hold can end") {
                var policy = DisplaySettlingPolicy(attachedScreenIDs: all)
                policy.displaysChanged(to: [builtIn, portrait], at: at(0))
                expect(policy.nextEvaluation()).to(equal(at(3)))
                expect(policy.evaluate(at: at(3), attachedScreenIDs: [builtIn, portrait])?.reason).to(equal(.displaysGone([wide])))

                policy.displaysChanged(to: [builtIn], at: at(10))
                policy.displaysChanged(to: [builtIn, portrait], at: at(10.5))
                expect(policy.nextEvaluation()).to(equal(at(12.5)))
                expect(policy.evaluate(at: at(12.5), attachedScreenIDs: [builtIn, portrait])?.reason).to(equal(.displaysReturned))
            }
        }
    }
}

//
//  DisplayHomesTests.swift
//  AmethystTests
//
//  Created by Don Patterson on 12/4/26.
//  Copyright © 2026 Ian Ynda-Hummel. All rights reserved.
//

@testable import Amethyst
import Foundation
import Nimble
import Quick

class DisplayHomesTests: QuickSpec {
    override func spec() {
        let builtIn = "BUILT-IN"
        let wide = "WIDE"
        let tall = "TALL"
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

        func strays(_ homes: DisplayHomes<Int>, now: [Int: String], attached: Set<String>) -> [DisplayHomes<Int>.Stray] {
            return homes.strays(currentScreenIDs: now, attached: attached).sorted { $0.windowID < $1.windowID }
        }

        describe("finding windows to put back") {
            it("finds nothing before the homes are taken") {
                let homes = DisplayHomes<Int>()
                expect(homes.taken).to(beNil())
                expect(strays(homes, now: [1: tall], attached: [builtIn, wide, tall])).to(beEmpty())
            }

            it("finds windows macOS left on another display that was attached before") {
                var homes = DisplayHomes<Int>()
                homes.remember([1: wide, 2: wide, 3: tall, 4: builtIn], attached: [builtIn, wide, tall], at: start)

                let found = strays(homes, now: [1: tall, 2: wide, 3: tall, 4: builtIn], attached: [builtIn, wide, tall])

                expect(found).to(equal([DisplayHomes<Int>.Stray(windowID: 1, home: wide, current: tall)]))
            }

            it("finds every stranded window, whichever display it landed on") {
                var homes = DisplayHomes<Int>()
                homes.remember([1: wide, 2: wide, 3: wide], attached: [builtIn, wide, tall], at: start)

                let found = strays(homes, now: [1: tall, 2: builtIn, 3: wide], attached: [builtIn, wide, tall])

                expect(found.map { $0.windowID }).to(equal([1, 2]))
                expect(found.map { $0.current }).to(equal([tall, builtIn]))
            }

            it("leaves a window whose display is still missing") {
                var homes = DisplayHomes<Int>()
                homes.remember([1: wide], attached: [builtIn, wide], at: start)

                expect(strays(homes, now: [1: builtIn], attached: [builtIn])).to(beEmpty())
            }

            it("leaves a window macOS moved onto a display that was not attached when the homes were taken") {
                var homes = DisplayHomes<Int>()
                homes.remember([1: builtIn, 2: builtIn], attached: [builtIn], at: start)

                expect(strays(homes, now: [1: wide, 2: builtIn], attached: [builtIn, wide, tall])).to(beEmpty())
            }

            it("leaves windows that are on no display or that it has no home for") {
                var homes = DisplayHomes<Int>()
                homes.remember([1: wide], attached: [builtIn, wide], at: start)

                expect(strays(homes, now: [2: builtIn], attached: [builtIn, wide])).to(beEmpty())
            }

            it("forgets the earlier homes when it takes new ones") {
                var homes = DisplayHomes<Int>()
                homes.remember([1: wide], attached: [builtIn, wide], at: start)
                homes.remember([1: builtIn], attached: [builtIn, wide], at: start.addingTimeInterval(60))

                expect(homes.taken).to(equal(start.addingTimeInterval(60)))
                expect(strays(homes, now: [1: builtIn], attached: [builtIn, wide])).to(beEmpty())
                expect(strays(homes, now: [1: wide], attached: [builtIn, wide]).map { $0.windowID }).to(equal([1]))
            }
        }

        describe("waiting for the screen to unlock") {
            it("keeps the homes while stranded windows wait") {
                var homes = DisplayHomes<Int>()
                homes.remember([1: wide, 2: tall], attached: [builtIn, wide, tall], at: start)
                homes.wait(forUnlock: [1])

                let taken = homes.remember([1: tall, 2: tall], attached: [builtIn, wide, tall], at: start.addingTimeInterval(60))

                expect(taken).to(beFalse())
                expect(homes.taken).to(equal(start))
                expect(homes.homes).to(equal([1: wide, 2: tall]))
            }

            it("still finds the waiting windows against the homes it kept") {
                var homes = DisplayHomes<Int>()
                homes.remember([1: wide, 2: tall], attached: [builtIn, wide, tall], at: start)
                homes.wait(forUnlock: [1])
                homes.remember([1: tall, 2: tall], attached: [builtIn, wide, tall], at: start.addingTimeInterval(60))

                let found = strays(homes, now: [1: tall, 2: tall], attached: [builtIn, wide, tall])

                expect(found).to(equal([DisplayHomes<Int>.Stray(windowID: 1, home: wide, current: tall)]))
            }

            it("takes new homes once no window waits") {
                var homes = DisplayHomes<Int>()
                homes.remember([1: wide], attached: [builtIn, wide, tall], at: start)
                homes.wait(forUnlock: [1])
                homes.wait(forUnlock: [])

                let taken = homes.remember([1: tall], attached: [builtIn, wide, tall], at: start.addingTimeInterval(60))

                expect(taken).to(beTrue())
                expect(homes.taken).to(equal(start.addingTimeInterval(60)))
                expect(homes.homes).to(equal([1: tall]))
            }
        }

        describe("waiting for a Space to show") {
            it("keeps only the waiting window's home when it takes new ones") {
                var homes = DisplayHomes<Int>()
                homes.remember([1: wide, 2: tall], attached: [builtIn, wide, tall], at: start)
                homes.wait(forSpace: [1])

                let taken = homes.remember([1: tall, 2: wide], attached: [builtIn, wide, tall], at: start.addingTimeInterval(60))

                expect(taken).to(beTrue())
                expect(homes.taken).to(equal(start.addingTimeInterval(60)))
                expect(homes.homes).to(equal([1: wide, 2: wide]))
                expect(homes.waitingForSpace).to(equal([1]))
            }

            it("still finds the waiting window against the home it kept") {
                var homes = DisplayHomes<Int>()
                homes.remember([1: wide, 2: tall], attached: [builtIn, wide, tall], at: start)
                homes.wait(forSpace: [1])
                homes.remember([1: tall, 2: wide], attached: [builtIn, wide, tall], at: start.addingTimeInterval(60))

                let found = strays(homes, now: [1: tall, 2: wide], attached: [builtIn, wide, tall])

                expect(found).to(equal([DisplayHomes<Int>.Stray(windowID: 1, home: wide, current: tall)]))
            }

            it("stops waiting for a window that has closed or lies on no display") {
                var homes = DisplayHomes<Int>()
                homes.remember([1: wide, 2: tall], attached: [builtIn, wide, tall], at: start)
                homes.wait(forSpace: [1])
                homes.remember([2: tall], attached: [builtIn, wide, tall], at: start.addingTimeInterval(60))

                expect(homes.waitingForSpace).to(beEmpty())
                expect(homes.homes).to(equal([2: tall]))

                homes.remember([1: tall, 2: tall], attached: [builtIn, wide, tall], at: start.addingTimeInterval(120))

                expect(homes.homes).to(equal([1: tall, 2: tall]))
            }

            it("takes the window's new home once it no longer waits") {
                var homes = DisplayHomes<Int>()
                homes.remember([1: wide], attached: [builtIn, wide, tall], at: start)
                homes.wait(forSpace: [1])
                homes.wait(forSpace: [])

                homes.remember([1: tall], attached: [builtIn, wide, tall], at: start.addingTimeInterval(60))

                expect(homes.homes).to(equal([1: tall]))
            }

            it("keeps every home while other windows wait for the screen to unlock") {
                var homes = DisplayHomes<Int>()
                homes.remember([1: wide, 2: tall, 3: builtIn], attached: [builtIn, wide, tall], at: start)
                homes.wait(forSpace: [1])
                homes.wait(forUnlock: [2])

                let taken = homes.remember([1: tall, 2: wide, 3: wide], attached: [builtIn, wide, tall], at: start.addingTimeInterval(60))

                expect(taken).to(beFalse())
                expect(homes.taken).to(equal(start))
                expect(homes.homes).to(equal([1: wide, 2: tall, 3: builtIn]))
            }
        }

        describe("taking a home when a hold begins") {
            it("takes the display whose layout placed a tiled window, without asking where the window seems to lie") {
                var asked = false
                let home = DisplayHomes<Int>.homeWhenHoldBegins(layoutScreenID: tall, isFloating: false) {
                    asked = true
                    return wide
                }

                expect(home).to(equal(tall))
                expect(asked).to(beFalse())
            }

            it("takes the display a floating window lies on, whatever layout placed it before it floated") {
                expect(DisplayHomes<Int>.homeWhenHoldBegins(layoutScreenID: tall, isFloating: true) { wide }).to(equal(wide))
            }

            it("takes the display a window lies on when no layout has placed it") {
                expect(DisplayHomes<Int>.homeWhenHoldBegins(layoutScreenID: nil, isFloating: false) { builtIn }).to(equal(builtIn))
                expect(DisplayHomes<Int>.homeWhenHoldBegins(layoutScreenID: nil, isFloating: false) { nil }).to(beNil())
            }
        }
    }
}

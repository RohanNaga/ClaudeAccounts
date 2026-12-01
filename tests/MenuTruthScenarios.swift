import Foundation

// What Rohan saw in the menu on 2026-12-01. Four rows read 80 to 154 hours old with their last
// percents: each seat's Claude Code sign-in, the login its meters are read with, had passed its
// refresh deadline or been emptied, and every read since kept the old reading. The seat in use was
// one of them, so no current reading ever showed it out, and its stopped chats waited four hours.
// Meter lines showed a percent with no reset where the usage service opens no window until the
// seat's first message. And a switch he clicked bounced back to the seat he left when Claude
// refused the target's saved login, then spun on "Switching" for a minute after he was already
// on the seat. A switch the person starts is theirs once Claude opens; only an automatic one, with
// nobody there, checks the seat holds and goes back.

/// The model's values these pairs measure against.
private enum Spec {
    /// Every seat is read at least this often while the app runs.
    static let meterEvery: TimeInterval = 5 * 60
}

/// Refresh, as the title bar's button or the sign-in window's Done asks for it: the clock first
/// moves past the spacing a re-read keeps after the last one, as a person's click comes later than that.
@MainActor private func readNow(_ h: Harness, row: String? = nil) async {
    await h.pass(Store.manualReadSpacing)
    if let row { h.store.refresh(forcing: row) } else { h.store.refresh(manual: true) }
    await h.tick(); await h.settle()
}

let menuTruthScenarios: [Scenario] = [
    Scenario(pair: "(Beta's usage sign-in expires, two hours pass, Alpha runs out, then Beta is signed in again)",
             model: "every seat the app can read reads at most a few minutes old; a seat it can't read shows no percent, says to sign in, is never a target, and reads at once when signed in again") { h in
        await h.standard()
        h.usage.set(B, fiveHour: 37, resetsAt: h.now.addingTimeInterval(3 * 3600))
        await readNow(h)
        h.check(h.percents("Beta") == [37, 10], "setup: Beta reads 37: \(h.percents("Beta"))")
        h.usage.signOut(B)
        let from = h.now
        var stale: [String] = []
        for _ in 0..<120 {
            await h.pass(60)
            for row in ["Alpha", "Gamma"] where h.meterText(row) != nil { stale.append("\(row) \(h.meterText(row)!) at +\(Int(h.now.timeIntervalSince(from))) s") }
        }
        h.check(stale.isEmpty, "Alpha and Gamma never read stale over two hours: \(stale.prefix(3))")
        for (row, seat) in [("Alpha", A), ("Gamma", C)] {
            let reads = h.usage.readsOf(seat).filter { $0 >= from }
            let gaps = zip(reads, reads.dropFirst()).map { $1.timeIntervalSince($0) }
            h.check(!gaps.isEmpty && gaps.allSatisfy { $0 <= Spec.meterEvery + h.tickEvery },
                    "\(row) is read at least every \(Int(Spec.meterEvery / 60)) min: longest gap \(gaps.max().map { Int($0) } ?? -1) s")
        }
        h.check(Limits.meterEvery == Spec.meterEvery, "meterEvery is 5 min: \(Limits.meterEvery) s")
        h.check(h.percents("Beta").isEmpty && h.meterText("Beta") == "signed out",
                "Beta keeps no old percent once its sign-in is gone: \(h.percents("Beta")), \(String(describing: h.meterText("Beta")))")
        await h.openMenu()
        h.check(h.drawnTexts.contains("Sign in for Beta's usage"), "Beta's row offers the sign-in where its meter was: \(h.drawnTexts)")
        h.check(!h.drawnTexts.contains { $0.contains("37 percent") || $0.hasPrefix("Read ") },
                "and the menu shows no old percent and no read age for it: \(h.drawnTexts)")
        h.closeMenu()

        // Alpha runs out: Beta, first in the order, can't be read, so the switch goes to Gamma.
        h.claude.logLimitStop("local_one", seatReadsFull: true)
        await h.run(until: { h.claude.held != nil && h.claude.held != A && !h.switchInFlight }, limit: 20 * 60)
        h.check(h.claude.held == C, "the automatic switch passes Beta, which can't be read, for Gamma: \(h.seen)")

        // The person signs Beta in again; the sign-in window's Done asks for its meters at once.
        h.usage.set(B, fiveHour: 12, resetsAt: h.now.addingTimeInterval(3 * 3600))
        await readNow(h, row: "row1")
        h.check(h.percents("Beta") == [12, 10] && h.meterText("Beta") == nil, "Beta reads again at once: \(h.percents("Beta")), \(String(describing: h.meterText("Beta")))")
    },

    Scenario(pair: "(The seat in use's usage sign-in expires, then Claude stops a chat for its limit)",
             model: "the morning of 2026-12-01: the seat in use can't be read, so nothing can show it out; one line says so, and signing in again lets the waiting chat switch") { h in
        await h.standard()
        h.usage.signOut(A)
        await h.pass(Spec.meterEvery + h.tickEvery)
        let line = "Auto-Switch can't read Alpha. Sign in for usage."
        h.check(h.notice.first == line, "the notice says the seat in use can't be read and what to do: \(h.notice)")
        await h.openMenu()
        h.check(h.drawnTexts.contains("Sign in for Alpha's usage") && !h.drawnTexts.contains("5-hour") && !h.drawnTexts.contains("Weekly"),
                "the row in use offers the sign-in and draws no meter lines: \(h.drawnTexts)")
        h.closeMenu()
        h.claude.logLimitStop("local_one", seatReadsFull: false)
        await h.pass(5 * 60)
        h.check(h.notice.first == line, "while the chat waits, the line stays: \(h.notice)")
        let signedOutLines = ((try? String(contentsOf: Diagnostics.url, encoding: .utf8)) ?? "")
            .split(separator: "\n").filter { $0.contains("\"kind\":\"meters\"") && $0.contains("\"signedOut\":true") }
        h.check(signedOutLines.count == 1, "the diagnostics file says once that the seat in use is signed out, not at every read: \(signedOutLines)")

        // Signed in again, Alpha reads full and the chat Claude stopped moves on.
        h.usage.set(A, fiveHour: 100, resetsAt: h.now.addingTimeInterval(2 * 3600))
        await readNow(h, row: "row0")
        await h.run(until: { h.claude.held == B && !h.switchInFlight }, limit: 10 * 60)
        h.check(h.claude.held == B && h.resumed("local_one"), "the waiting chat switches to Beta and resumes: \(h.seen)")
        h.check(!h.notice.contains(line), "the line is gone: \(h.notice)")
    },

    Scenario(pair: "(A 5-hour window not started, a weekly window, and a plan with no 5-hour window, each opened)",
             model: "every meter line that shows a percent shows its reset; the usage service gives none for a 5-hour window until the seat's first message, and that line says \"not started\"") { h in
        await h.standard()
        let weekly = h.now.addingTimeInterval(2 * 86_400 + 3600)
        h.usage.set(A, fiveHour: (0, nil), weekly: (23, weekly))
        h.usage.set(B, fiveHour: (0, nil), weekly: (6, weekly))
        h.usage.set(C, fiveHour: nil, weekly: (40, weekly))
        await readNow(h)
        await h.openMenu()
        h.pressName("Beta"); h.pressName("Gamma")
        await h.openMenu()
        let at = ClockText.time(weekly, now: h.now)
        let drawn = h.drawnTexts
        h.check(drawn.filter { $0 == "0 percent, not started" }.count == 2, "the 5-hour lines of Alpha (in use) and Beta say not started: \(drawn)")
        for value in ["23 percent, resets \(at)", "6 percent, resets \(at)", "40 percent, resets \(at)"] {
            h.check(drawn.contains(value), "a weekly line says its reset: \(value) in \(drawn)")
        }
        h.check(drawn.filter { $0 == "5-hour" }.count == 2, "Gamma's plan has no 5-hour window, so its row lists only Weekly: \(drawn)")
        h.check(!drawn.contains { $0.hasSuffix(" percent") }, "no meter line shows a percent without its reset: \(drawn)")
    },

    Scenario(pair: "(Click Switch on Beta, Claude names Beta)",
             model: "Rohan, 2026-12-01: a switch by hand is done when Claude names the seat; the row's spinner and the Switching line clear then, not a minute later") { h in
        await h.standard()
        h.click("Beta")
        await h.run(until: { h.claude.held == B }, limit: 5 * 60)
        let named = h.now
        await h.run(until: { h.state("Beta") == .inUse && !h.switchInFlight }, limit: 5 * 60)
        h.check(h.now.timeIntervalSince(named) <= h.tickEvery + 2,
                "the switch ends within a tick of the Named line: \(Int(h.now.timeIntervalSince(named))) s")
        h.check(h.noticeHas("Switched to Beta.") && !h.notice.contains { $0.hasPrefix("Switching") }, "the line says it is done: \(h.notice)")
        h.check(h.claude.chats(in: B).contains("local_one"), "the chat came with it")
    },

    Scenario(pair: "(Click Switch on Beta, Claude refuses Beta's saved login)",
             model: "Rohan, 2026-12-01: a switch the person clicks never bounces back; Claude is left where it went, and the row shows Beta needs signing in") { h in
        await h.standard()
        h.claude.stale = [B]
        let lines = Lines()
        h.click("Beta")
        await h.run(until: { lines.note(h); return h.claude.held == B && !h.switchInFlight }, limit: 5 * 60)
        h.check(h.state("Beta") == .inUse && lines.has("Switched to Beta."), "done at the name, nothing spins: \(lines.seen)")
        await h.pass(h.claude.refuseAfter + ClaudeTiming.refusalShows)
        await h.pass(10 * 60)
        lines.note(h)
        h.check(h.quits == 1 && h.launches == 1, "Claude is never quit again to go back: \(h.claude.actions)")
        h.check(h.claude.held?.account == B.account && h.claude.held != A, "Claude stays where it went after the refusal: \(String(describing: h.claude.held))")
        h.check(!lines.has("Back on"), "nothing says it went back: \(lines.seen)")
        h.check(h.state("Beta") == .needsSignIn && h.action("Beta") == .setUp, "Beta's row asks for its sign-in: \(String(describing: h.state("Beta")))")
        h.check(h.claude.chats(in: B).contains("local_one"), "the chat waits with Beta for the sign-in: \(h.claude.chats(in: B))")
    },

    Scenario(pair: "(Click Set Up on Beta, the person signs in a minute later)",
             model: "Rohan, 2026-12-01: once Claude opens at its sign-in page the switch is the person's; nothing spins while they sign in, and Beta is In use as soon as Claude names it") { h in
        try? h.rows([("Alpha", A), ("Beta", B)])
        try? await h.savedLogin("Alpha", A)
        h.claude.addChat("local_one", in: A, lastActivity: h.now)
        h.claudeHoldsSettled(); h.make(); await h.tick()
        h.claude.signsInAs = B
        h.click("Beta")
        await h.run(until: { h.launches == 1 }, limit: 5 * 60)
        let launched = h.now
        await h.run(until: { !h.switchInFlight }, limit: 5 * 60)
        h.check(h.now.timeIntervalSince(launched) <= h.tickEvery + 2 && h.claude.held == nil,
                "the switch ends at the launch, before the person signs in: \(Int(h.now.timeIntervalSince(launched))) s")
        h.check(h.noticeHas("Sign in to Beta in Claude.") && h.state("Beta") != .switching, "the line says what to do, and nothing spins: \(h.notice)")
        await h.run(until: { h.claude.held == B }, limit: 5 * 60)
        await h.tick()
        h.check(h.state("Beta") == .inUse, "Beta is In use as soon as Claude names it: \(String(describing: h.state("Beta")))")
        await h.run(until: { h.hasSavedLogin(B) }, limit: ClaudeTiming.settle + 60)
        h.check(h.hasSavedLogin(B) && h.claude.chats(in: B).contains("local_one"), "Beta's login is saved once it settles, with the chat: \(h.seen)")
        h.check(h.quits == 1 && h.launches == 1, "one quit, one launch: \(h.claude.actions)")
    },
]

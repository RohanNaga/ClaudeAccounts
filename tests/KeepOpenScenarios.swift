import Foundation

// Keep Claude Open: on a Mac nobody watches, a Claude that quit or crashed is opened again, in the
// background, once it has been closed for more than a minute. It is off until the person turns it
// on, never opens Claude while a switch owns it, and stops after five reopens in an hour.

@MainActor extension Harness {
    /// Claude crashes now; the time it did.
    func crash() -> Date {
        claude.stop(crashed: true)
        return now
    }

    var claudeRuns: Bool { !claude.pids().isEmpty }
    var backgroundLaunches: [Date] { claude.at("launch in background") }
}

/// The diagnostics file's lines of one kind.
@MainActor private func diagnostics(_ kind: String) -> [[String: Any]] {
    ((try? String(contentsOf: Diagnostics.url, encoding: .utf8)) ?? "").split(separator: "\n")
        .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        .filter { $0["kind"] as? String == kind }
}

let keepOpenScenarios: [Scenario] = [
    Scenario(pair: "(Keep Claude Open off, Claude crashes)",
             model: "off by default: Claude stays closed") { h in
        await h.standard()
        h.check(!h.store.settings.keepClaudeOpen, "Keep Claude Open is off by default")
        _ = h.crash()
        await h.pass(10 * 60)
        h.check(!h.claudeRuns && h.launches == 0 && h.backgroundLaunches.isEmpty, "nothing opened Claude: \(h.seen)")
        h.check(h.store.keepOpenStatus == nil, "and the menu shows no line for it: \(h.store.keepOpenStatus ?? "nil")")
    },

    Scenario(pair: "(Keep Claude Open on, Claude crashes)",
             model: "Claude is opened again in the background once it has been closed for more than a minute, once, with one diagnostics line and the time in the menu") { h in
        await h.standard()
        h.store.setKeepClaudeOpen(true)
        await h.pass(ClaudeTiming.settle)
        let crashed = h.crash()
        await h.pass(KeepOpen.closedFor - 5)
        h.check(!h.claudeRuns && h.backgroundLaunches.isEmpty, "not opened within the minute: \(h.seen)")
        await h.run(until: { h.claudeRuns }, limit: 5 * 60)
        let opened = h.backgroundLaunches
        h.check(opened.count == 1 && opened.first.map {
            $0.timeIntervalSince(crashed) > KeepOpen.closedFor && $0.timeIntervalSince(crashed) <= KeepOpen.closedFor + Store.tickEvery * 2
        } == true, "opened once in the background just past the minute: \(opened.map { $0.timeIntervalSince(crashed) })")
        await h.pass(10 * 60)
        h.check(h.backgroundLaunches.count == 1 && h.claudeRuns, "and never again while it runs: \(h.seen)")
        let lines = diagnostics("keepOpen")
        h.check(lines.count == 1 && lines.first?["reopensThisHour"] as? Int == 1, "one diagnostics line for the reopen: \(lines)")
        h.check(h.store.keepOpenStatus?.hasPrefix("Last reopened Claude: ") == true, "the menu shows the last reopen: \(h.store.keepOpenStatus ?? "nil")")
        h.check(AppSettings.load().keepClaudeOpen, "the setting is on disk, so it survives a relaunch")
    },

    Scenario(pair: "(Keep Claude Open on, a switch by hand keeps Claude closed for two minutes)",
             model: "a switch owns Claude's process: nothing opens Claude while it runs, however long Claude is closed; the switch's own launch is the only one") { h in
        await h.standard()
        h.store.setKeepClaudeOpen(true)
        await h.pass(ClaudeTiming.settle)
        let clock = h.clock
        // The switch's launch step starts two minutes after its quit.
        h.claude.onStep = { name in if name == "launch" { await clock.sleep(2 * 60) } }
        h.claude.quitBehaviour = .quits
        h.click("Beta")
        await h.run(until: { h.claude.held == B && !h.switchInFlight }, limit: 15 * 60)
        h.claude.onStep = nil
        h.check(h.claude.held == B && h.quits == 1 && h.launches == 1, "setup: one quit, one launch, on Beta: \(h.seen)")
        h.check(h.backgroundLaunches.isEmpty, "Keep Claude Open never opened Claude during the switch: \(h.seen)")
        await h.pass(10 * 60)
        h.check(h.backgroundLaunches.isEmpty && h.launches == 1, "nor after it, with Claude running: \(h.seen)")
    },

    Scenario(pair: "(Keep Claude Open on, Claude crashes six times in an hour)",
             model: "five reopens, then it stops: the menu says so and when it tries again, one notification and one line; an hour after the first reopen it opens Claude again") { h in
        await h.standard()
        h.store.setKeepClaudeOpen(true)
        await h.pass(ClaudeTiming.settle)
        for n in 1...KeepOpen.maxReopens {
            _ = h.crash()
            await h.run(until: { h.claudeRuns }, limit: 5 * 60)
            h.check(h.backgroundLaunches.count == n, "crash \(n): reopened: \(h.seen)")
            await h.pass(60)
        }
        let first = h.backgroundLaunches.first ?? h.now
        _ = h.crash()
        await h.pass(5 * 60)
        h.check(!h.claudeRuns && h.backgroundLaunches.count == KeepOpen.maxReopens, "the sixth crash in the hour is left closed: \(h.seen)")
        h.check(h.store.keepOpenStatus?.hasPrefix("Stopped: Claude closed 5 times in an hour. Tries again at ") == true,
                "the menu says it stopped and when it tries again: \(h.store.keepOpenStatus ?? "nil")")
        h.check(h.claude.notifications.filter { $0.hasPrefix("Claude keeps closing") }.count == 1, "one notification: \(h.claude.notifications)")
        h.check(diagnostics("keepOpenStopped").count == 1 && diagnostics("keepOpen").count == KeepOpen.maxReopens,
                "one line per reopen and one for the stop")
        await h.run(until: { h.claudeRuns }, limit: KeepOpen.window)
        h.check(h.backgroundLaunches.count == KeepOpen.maxReopens + 1
                && h.backgroundLaunches.last.map { $0.timeIntervalSince(first) >= KeepOpen.window } == true,
                "an hour after the first reopen it opens Claude again: \(h.seen)")
    },
]


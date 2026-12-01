import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// The notices come from agents Programa does not control, so these pin the wording each one
/// prints and the rule for times without a date: the next occurrence after now.
final class UsageLimitNoticeTests: XCTestCase {
    private let lisbon = TimeZone(identifier: "Europe/Lisbon")!

    /// 2026-12-01 10:30 in Lisbon (UTC+0 in winter).
    private var now: Date { date(2026, 12, 1, 10, 30, in: lisbon) }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, in zone: TimeZone) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func parse(_ text: String) -> Date? {
        UsageLimitNotice.parse(text, now: now, timeZone: lisbon)
    }

    func testClaudeTimeLaterTodayStaysToday() {
        XCTAssertEqual(parse("You've hit your limit · resets 3pm (Europe/Lisbon)"), date(2026, 12, 1, 15, 0, in: lisbon))
    }

    func testTimeAlreadyPastMovesToTomorrow() {
        XCTAssertEqual(parse("5-hour limit reached ∙ resets 4am"), date(2026, 12, 2, 4, 0, in: lisbon))
    }

    func testParenthesisedZoneOverridesTheLocalZone() {
        let chicago = TimeZone(identifier: "America/Chicago")!
        XCTAssertEqual(
            parse("Claude usage limit reached. Your limit will reset at 3pm (America/Chicago)."),
            date(2026, 12, 1, 15, 0, in: chicago)
        )
    }

    func testClaudeWeeklyLimitWithDate() {
        XCTAssertEqual(
            parse("You've hit your weekly limit · resets Dec 3, 4:30pm (Europe/Lisbon)"),
            date(2026, 12, 3, 16, 30, in: lisbon)
        )
    }

    func testClaudeEpochNotice() {
        XCTAssertEqual(parse("Claude AI usage limit reached|1764601200"), Date(timeIntervalSince1970: 1_764_601_200))
    }

    func testCodexClockTime() {
        XCTAssertEqual(
            parse("You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro) or try again at 4:12 PM."),
            date(2026, 12, 1, 16, 12, in: lisbon)
        )
    }

    func testCodexDatedTimeWithOrdinalDay() {
        XCTAssertEqual(
            parse("You’ve hit your usage limit. Try again at Dec 2nd, 2026 4:12 PM."),
            date(2026, 12, 2, 16, 12, in: lisbon)
        )
    }

    func testRelativeDuration() {
        XCTAssertEqual(
            parse("You've hit your usage limit. Try again in 2 hours 13 minutes."),
            now.addingTimeInterval(2 * 3_600 + 13 * 60)
        )
    }

    func testMidnightAndNoon() {
        XCTAssertEqual(parse("resets 12am"), date(2026, 12, 2, 0, 0, in: lisbon))
        XCTAssertEqual(parse("resets 12pm"), date(2026, 12, 1, 12, 0, in: lisbon))
    }

    func testUnrecognisedWordBeforeTheTimeGivesNil() {
        XCTAssertNil(parse("You've hit your weekly limit · resets Mon 9am"))
        XCTAssertNil(parse("You've hit your limit · resets soon"))
        XCTAssertNil(parse("You've hit your limit"))
    }

    func testFindsNoticeAtTheEndOfTerminalText() {
        let text = """
        ⏺ Running the tests now.

          ⎿  You've hit your limit · resets 3pm (Europe/Lisbon)

        ╭──────────────────────────────╮
        │ >                            │
        ╰──────────────────────────────╯
        """
        let notice = UsageLimitNotice.find(in: text, now: now, timeZone: lisbon)
        XCTAssertEqual(notice?.line, "You've hit your limit · resets 3pm (Europe/Lisbon)")
        XCTAssertEqual(notice?.resetsAt, date(2026, 12, 1, 15, 0, in: lisbon))
    }

    func testFindsWrappedCodexNotice() {
        let text = """
        ■ You’ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro) or try
        again at 4:12 PM.
        """
        XCTAssertEqual(UsageLimitNotice.find(in: text, now: now, timeZone: lisbon)?.resetsAt, date(2026, 12, 1, 16, 12, in: lisbon))
    }

    func testNoticeWithoutResetTimeIsStillFound() {
        let notice = UsageLimitNotice.find(in: "■ You’ve hit your usage limit.", now: now, timeZone: lisbon)
        XCTAssertNotNil(notice)
        XCTAssertNil(notice?.resetsAt)
    }

    func testIgnoresMentionsAndOldScrollback() {
        XCTAssertNil(UsageLimitNotice.find(
            in: "The agent said you've hit your limit · resets 3pm, so I waited.", now: now, timeZone: lisbon
        ))
        XCTAssertNil(UsageLimitNotice.find(in: "Context limit reached", now: now, timeZone: lisbon))
        XCTAssertNil(UsageLimitNotice.find(in: "> You've hit your limit · resets 3pm", now: now, timeZone: lisbon))
        XCTAssertNil(UsageLimitNotice.find(in: "- You've hit your limit · resets 3pm", now: now, timeZone: lisbon))
        let scrolledAway = (["You've hit your limit · resets 3pm"] + (1...20).map { "line \($0)" }).joined(separator: "\n")
        XCTAssertNil(UsageLimitNotice.find(in: scrolledAway, now: now, timeZone: lisbon))
    }

    func testRejectsResetsMoreThanEightDaysAhead() {
        XCTAssertNil(parse("You've hit your usage limit. Try again in 9 days."))
        XCTAssertNil(parse("You've hit your usage limit. Try again in 99999 hours."))
        XCTAssertNil(parse("Claude AI usage limit reached|9999999999"))
        XCTAssertNil(parse("Claude AI usage limit reached|17646012001"))
        XCTAssertNil(parse("You’ve hit your usage limit. Try again at Dec 2nd, 2027 4:12 PM."))
        XCTAssertNotNil(parse("You've hit your usage limit. Try again in 7 days 23 hours."))
    }

    func testBlocksTypingWhileAMenuOrAutoContinueIsUp() {
        let notice = "  ⎿  You've hit your limit · resets 3pm (Europe/Lisbon)"
        XCTAssertTrue(UsageLimitNotice.blocksTyping("""
        \(notice)
         What do you want to do?
         ❯ 1. Stop and wait for limit to reset
           2. Upgrade your plan
        """))
        XCTAssertTrue(UsageLimitNotice.blocksTyping("■ You’ve hit your usage limit.\n› 1. Switch model\n  2. Keep waiting"))
        XCTAssertTrue(UsageLimitNotice.blocksTyping("\(notice)\nUsage limit has reset · Press enter to continue"))
        XCTAssertTrue(UsageLimitNotice.blocksTyping("\(notice)\n1. Wait\n2. Upgrade"))
        XCTAssertTrue(UsageLimitNotice.blocksTyping(
            "\(notice)\nUsage limit reached · limit resets 3pm\nContinuing automatically at 3pm · Esc to cancel"
        ))
    }

    func testDoesNotBlockTypingAtAPlainPrompt() {
        XCTAssertFalse(UsageLimitNotice.blocksTyping("""
        I made three changes:
        1. Fixed the parser
        2. Added tests
          ⎿  You've hit your limit · resets 3pm (Europe/Lisbon)
        ╭──────────────────────────────╮
        │ >                            │
        ╰──────────────────────────────╯
        """))
    }
}

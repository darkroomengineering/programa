import XCTest

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

final class ProviderUsageCreditsTests: XCTestCase {
    private func display(_ balance: String?, locale: String = "en_US") -> String? {
        ProviderUsageCredits(balance: balance, isUnlimited: false)
            .displayBalance(locale: Locale(identifier: locale))
    }

    func testLongDecimalBalanceIsGroupedAndRoundedToTwoDecimals() {
        XCTAssertEqual(display("7599.7999045000"), "7,599.80")
    }

    func testFractionalBalanceKeepsTwoDecimals() {
        XCTAssertEqual(display("12.5"), "12.50")
    }

    func testWholeBalanceHasNoDecimals() {
        XCTAssertEqual(display("100"), "100")
        XCTAssertEqual(display("1234567.0"), "1,234,567")
        XCTAssertEqual(display("0.004"), "0")
    }

    func testHalfCentRoundsUpWithoutBinaryFloatingPointError() {
        XCTAssertEqual(display("1.005"), "1.01")
        XCTAssertEqual(display("2.675"), "2.68")
    }

    func testBalanceFollowsTheLocale() {
        XCTAssertEqual(display("7599.7999045000", locale: "de_DE"), "7.599,80")
    }

    func testNonNumericBalanceIsLeftAsSent() {
        XCTAssertEqual(display("plenty"), "plenty")
        XCTAssertEqual(display("nan"), "nan")
    }

    func testMissingBalanceStaysMissing() {
        XCTAssertNil(display(nil))
    }
}

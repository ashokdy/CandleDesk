import XCTest

final class TradingFlowTests: XCTestCase {
    @MainActor
    func testBuyAndRestoreWalletAfterRelaunch() {
        let app = XCUIApplication()
        app.launchEnvironment["CANDLEDESK_UI_TEST_WALLET"] = UUID().uuidString
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()

        let buy = app.buttons["Buy BTC"]
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: buy)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 10), .completed)
        buy.tap()

        let quantity = app.textFields["BTC amount"]
        XCTAssertTrue(quantity.waitForExistence(timeout: 5))
        quantity.tap()
        quantity.typeText("0.01")
        app.toolbars.buttons["Done"].tap()
        app.buttons["Place paper buy"].tap()

        let receipt = app.navigationBars["Paper order filled"]
        XCTAssertTrue(receipt.waitForExistence(timeout: 5))
        receipt.buttons["Done"].tap()

        app.terminate()
        app.launch()
        let balance = app.descendants(matching: .any)["wallet.bitcoin"].firstMatch
        XCTAssertTrue(balance.waitForExistence(timeout: 10))
        XCTAssertTrue(balance.label.contains("0.01 BTC"))
        app.swipeUp()
        let trade = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Buy", "0.01 BTC"))
            .firstMatch
        XCTAssertTrue(trade.waitForExistence(timeout: 5))
    }
}

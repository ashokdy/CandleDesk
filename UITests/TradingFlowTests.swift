import XCTest

final class TradingFlowTests: XCTestCase {
    @MainActor
    func testBuyAndRestoreWalletAfterRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["CANDLEDESK_UI_TEST_WALLET"] = UUID().uuidString
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()

        let buy = app.buttons["Buy BTC"]
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: buy)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 10), .completed)
        buy.tap()

        let quantity = app.textFields["order.quantity"]
        XCTAssertTrue(quantity.waitForExistence(timeout: 5))
        quantity.tap()
        quantity.typeText("0.01")
        let keyboardDone = app.buttons["order.keyboardDone"]
        if keyboardDone.exists { keyboardDone.tap() }

        let submit = app.buttons["Place paper buy"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), object: submit)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        submit.tap()

        let receipt = app.alerts["Paper order filled"]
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

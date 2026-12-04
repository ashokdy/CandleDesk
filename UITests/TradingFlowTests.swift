import XCTest
#if os(iOS)
import UIKit
#endif

final class TradingFlowTests: XCTestCase {
    @MainActor
    func testHistoryPreviewAdaptsToPlatform() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["CANDLEDESK_UI_TEST_WALLET"] = UUID().uuidString
        app.launchEnvironment["CANDLEDESK_UI_TEST_SEED_HISTORY"] = "1"
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()

        let history = app.staticTexts["Trade history"]
        if !history.waitForExistence(timeout: 5) || !history.isHittable { scrollHistory(in: app) }
        XCTAssertTrue(history.waitForExistence(timeout: 5))
        let previews = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "history.preview."))
        let viewAll = app.buttons["history.viewAll"]
        #if os(macOS)
        let expectsWidePreview = true
        #else
        let expectsWidePreview = UIDevice.current.userInterfaceIdiom == .pad
        #endif
        if expectsWidePreview {
            XCTAssertEqual(previews.count, 4)
            XCTAssertFalse(viewAll.exists)
        } else {
            XCTAssertEqual(previews.count, 3)
            XCTAssertTrue(viewAll.exists)
            activate(viewAll)
            let ledger = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH %@", "history.ledger."))
            XCTAssertEqual(ledger.count, 4)
        }
    }

    @MainActor
    func testBuyAndSellDoneDismissesFocusAndCloseDismissesTicket() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["CANDLEDESK_UI_TEST_WALLET"] = UUID().uuidString
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()

        for side in ["Buy", "Sell"] {
            let order = app.buttons["\(side) BTC"]
            let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: order)
            XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 10), .completed)
            activate(order)

            let quantity = app.textFields["order.quantity"]
            XCTAssertTrue(quantity.waitForExistence(timeout: 5))
            activate(quantity)
            quantity.typeText("0.01")

            let done = app.buttons["order.keyboardDone"]
            XCTAssertTrue(done.waitForExistence(timeout: 5))
            activate(done)

            let close = app.buttons["order.close"]
            XCTAssertTrue(close.waitForExistence(timeout: 5))
            XCTAssertEqual(quantity.value as? String, "0.01")
            activate(close)

            let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: quantity)
            XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 5), .completed)
            XCTAssertFalse(app.alerts["Paper order filled"].exists)
        }
    }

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
        activate(buy)

        let quantity = app.textFields["order.quantity"]
        XCTAssertTrue(quantity.waitForExistence(timeout: 5))
        activate(quantity)
        quantity.typeText("0.01")
        let keyboardDone = app.buttons["order.keyboardDone"]
        XCTAssertTrue(keyboardDone.waitForExistence(timeout: 5))
        activate(keyboardDone)
        XCTAssertTrue(app.buttons["order.close"].waitForExistence(timeout: 5))

        let submit = app.buttons["Place paper buy"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), object: submit)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        activate(submit)

        let receipt = app.alerts["Paper order filled"]
        XCTAssertTrue(receipt.waitForExistence(timeout: 5))
        activate(receipt.buttons["Done"])

        app.terminate()
        app.launch()
        let balance = app.descendants(matching: .any)["wallet.bitcoin"].firstMatch
        XCTAssertTrue(balance.waitForExistence(timeout: 10))
        XCTAssertTrue(balance.label.contains("0.01 BTC"))
        scrollHistory(in: app)
        let trade = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Buy", "0.01 BTC"))
            .firstMatch
        XCTAssertTrue(trade.waitForExistence(timeout: 5))
    }

    @MainActor
    private func activate(_ element: XCUIElement) {
        #if os(macOS)
        element.click()
        #else
        element.tap()
        #endif
    }

    @MainActor
    private func scrollHistory(in app: XCUIApplication) {
        #if os(macOS)
        app.scrollViews.firstMatch.scroll(byDeltaX: 0, deltaY: -500)
        #else
        app.swipeUp()
        #endif
    }

}

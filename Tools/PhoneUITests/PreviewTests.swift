import XCTest

#if targetEnvironment(simulator)
  /// Simulator deliberately has no TrueDepth camera. The offline path must still respond
  /// to play, report the reason, and let the user stop and start again.
  final class PreviewTests: XCTestCase {
    private let app = XCUIApplication()
    override func setUp() {
      super.setUp()
      continueAfterFailure = false
      app.launchArguments = ["-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
      app.launch()
    }

    private func capture(_ name: String) {
      let image = XCTAttachment(screenshot: app.screenshot())
      image.name = name
      image.lifetime = .keepAlways
      add(image)
    }

    private func open(_ page: String) {
      let settings = app.buttons["設定"].firstMatch
      XCTAssertTrue(settings.waitForExistence(timeout: 10))
      settings.tap()
      let entry = app.buttons[page].firstMatch
      XCTAssertTrue(entry.waitForExistence(timeout: 5))
      entry.tap()
      XCTAssertTrue(app.navigationBars[page].waitForExistence(timeout: 5))
    }

    func testAudioOpensWithoutRequestingAccess() {
      open("音声")
      let selector = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "入力方式")).firstMatch
      XCTAssertTrue(selector.waitForExistence(timeout: 5))
      XCTAssertTrue([selector.label, selector.value as? String ?? ""].joined().contains("オフ"))
      XCTAssertFalse(app.alerts.firstMatch.exists)
      capture("audio")
      app.swipeUp()
      let consent = app.switches["この端末のマイクを使う"].firstMatch
      XCTAssertTrue(consent.waitForExistence(timeout: 5))
      XCTAssertEqual(consent.value as? String, "0")
      XCTAssertFalse(app.alerts.firstMatch.exists)
      capture("consent")
    }

    func testExpressionDraftAndDiscard() {
      open("表情")
      let apply = app.buttons["変更を適用"]
      XCTAssertTrue(apply.waitForExistence(timeout: 5))
      XCTAssertFalse(apply.isEnabled)
      let preset = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "プリセット")).firstMatch
      XCTAssertTrue(preset.waitForExistence(timeout: 5))
      capture("expression")
      preset.tap()
      app.buttons["アニメ"].firstMatch.tap()
      XCTAssertTrue(apply.isEnabled)
      app.buttons["下書きを破棄"].tap()
      XCTAssertFalse(apply.isEnabled)
      XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testStandalonePreviewWithoutPairing() {
      let play = app.buttons["ライブプレビュー"].firstMatch
      let stop = app.buttons["プレビューを停止"].firstMatch
      let reason = app.staticTexts["顔追跡が利用できません"]
      XCTAssertTrue(play.waitForExistence(timeout: 10))
      XCTAssertFalse(app.alerts.firstMatch.exists)
      for attempt in 0..<2 {
        play.tap()
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        XCTAssertTrue(reason.waitForExistence(timeout: 5))
        if attempt == 0 { capture("standalone") }
        XCTAssertFalse(app.alerts.firstMatch.exists)
        stop.tap()
        XCTAssertTrue(play.waitForExistence(timeout: 5))
        XCTAssertTrue(reason.waitForNonExistence(timeout: 5))
      }
    }
  }
#endif

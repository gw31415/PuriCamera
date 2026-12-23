#if targetEnvironment(simulator)
import XCTest

final class StoreTests: XCTestCase {
  func testStoreScreens() {
    continueAfterFailure = false
    let app = XCUIApplication()
    XCUIDevice.shared.orientation = .portrait
    app.launchArguments = ["-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
    app.launch()
    let settings = app.buttons["設定"].firstMatch
    XCTAssertTrue(settings.waitForExistence(timeout: 12))
    settings.tap()
    let list = app.collectionViews.firstMatch
    XCTAssertTrue(app.navigationBars["設定"].waitForExistence(timeout: 5))
    func capture(_ name: String) {
      let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
      image.name = name
      image.lifetime = .keepAlways
      add(image)
    }
    capture("settings")
    for (title, name) in [("表情","expression"), ("顔の動き","motion"), ("音声","audio"),
      ("Live2Dパラメータ","parameters"), ("モデル管理","models"),
      ("プライバシーポリシー","privacy"), ("ライセンス","licenses")] {
      let button = app.buttons[title].firstMatch
      for _ in 0..<5 where !button.isHittable { list.swipeUp(velocity: .slow) }
      XCTAssertTrue(button.isHittable, title)
      button.tap()
      let bar = app.navigationBars[title].firstMatch
      XCTAssertTrue(bar.waitForExistence(timeout: 5))
      XCTAssertFalse(app.staticTexts["文書を読み込めませんでした。"].exists)
      if name == "expression" {
        // Keep the live model visible while showing the expression controls in the form.
        let form = app.collectionViews.firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 5))
        let start = form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78))
        start.press(forDuration: 0.1, thenDragTo: form.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.36)), withVelocity: .slow, thenHoldForDuration: 0.4)
      }
      capture(name)
      bar.buttons.firstMatch.tap()
      XCTAssertTrue(app.navigationBars["設定"].waitForExistence(timeout: 5))
    }
  }
}
#endif

#if targetEnvironment(simulator)
final class PreviewLayoutTests: XCTestCase {
  func testCenteredAfterRotatingBothWays() {
    let app = XCUIApplication()
    let device = XCUIDevice.shared
    device.orientation = .portrait
    defer { device.orientation = .portrait }
    app.launch()
    XCTAssertTrue(app.buttons["設定"].firstMatch.waitForExistence(timeout: 12))
    for orientation in [UIDeviceOrientation.landscapeLeft, .landscapeRight, .portrait] {
      device.orientation = orientation
      let preview = app.otherElements["avatar-preview"].firstMatch
      let centered = NSPredicate { _, _ in
        let screen = app.frame
        guard preview.exists, (screen.width > screen.height) == orientation.isLandscape else { return false }
        let bounds = preview.frame
        return abs(screen.midX - bounds.midX) <= 1 && abs(screen.midY - bounds.midY) <= 1
          && abs(bounds.width - min(screen.width, screen.height * 16 / 9)) <= 1
          && abs(bounds.height - min(screen.height, screen.width * 9 / 16)) <= 1
      }
      let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: centered, object: nil)], timeout: 6)
      XCTAssertEqual(result, .completed, "screen=\(app.frame), preview=\(preview.frame)")
      XCTAssertTrue(app.buttons["設定"].firstMatch.isHittable)
      XCTAssertTrue(app.buttons["正面を再設定"].firstMatch.exists)
      let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
      shot.name = "layout-\(orientation.rawValue)"
      shot.lifetime = .keepAlways
      add(shot)
    }
  }
}
#endif

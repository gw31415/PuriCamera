import XCTest

#if targetEnvironment(simulator)
  final class PreviewTests: XCTestCase {
    private let app = XCUIApplication()
    private var needsRigCleanup = false
    override func setUp() {
      super.setUp()
      continueAfterFailure = false
      app.launchArguments = ["-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
      app.launch()
    }

    private func capture(_ name: String) {
      // The application snapshot can crop landscape to the portrait window on Simulator.
      let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
      image.name = name
      image.lifetime = .keepAlways
      add(image)
    }

    private func open(_ page: String) {
      let settings = app.buttons["設定"].firstMatch
      XCTAssertTrue(settings.waitForExistence(timeout: 10))
      settings.tap()
      let entry = app.buttons[page].firstMatch
      for _ in 0..<8 {
        if entry.exists && entry.isHittable { break }
        app.collectionViews.firstMatch.swipeUp(velocity: .slow)
      }
      XCTAssertTrue(entry.isHittable)
      entry.tap()
      XCTAssertTrue(app.navigationBars[page].waitForExistence(timeout: 5))
    }

    func testSettingsPageOrder() {
      let settings = app.buttons["設定"].firstMatch
      XCTAssertTrue(settings.waitForExistence(timeout: 10))
      settings.tap()
      let pages = ["顔の動き", "表情", "音声", "Live2Dパラメータ", "モデル管理"]
      let links = app.collectionViews.buttons.matching(NSPredicate(format: "label IN %@", pages))
      XCTAssertTrue(links.firstMatch.waitForExistence(timeout: 5))
      XCTAssertEqual(links.allElementsBoundByIndex.map(\.label), pages)
      capture("settings")
    }

    func testLive2DSearchBelowNavigationBar() {
      open("Live2Dパラメータ")
      let bar = app.navigationBars["Live2Dパラメータ"]
      let field = app.textFields["名前・IDで検索"]
      XCTAssertTrue(field.waitForExistence(timeout: 5))
      XCTAssertGreaterThanOrEqual(field.frame.minY, bar.frame.maxY)
      XCTAssertFalse(bar.searchFields.firstMatch.exists)
      field.tap()
      field.typeText("Param")
      app.buttons["検索をクリア"].tap()
      XCTAssertFalse(app.buttons["検索をクリア"].exists)
    }

    func testAudioOpensWithoutRequestingAccess() {
      open("音声")
      let selector = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "入力元")).firstMatch
      XCTAssertTrue(selector.waitForExistence(timeout: 5))
      XCTAssertTrue([selector.label, selector.value as? String ?? ""].joined().contains("オフ"))
      XCTAssertFalse(app.alerts.firstMatch.exists)
      capture("audio")
      app.swipeUp()
      let consent = app.switches["プレビュー・配信でこのマイクを使う"].firstMatch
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

    func testModelBackgroundGallery() {
      let background = app.buttons["背景画像"].firstMatch
      XCTAssertTrue(background.waitForExistence(timeout: 15))
      XCTAssertFalse(app.buttons["写真から選択"].exists)
      background.tap()
      XCTAssertTrue(app.buttons["ファイルから選択"].waitForExistence(timeout: 10))
      XCTAssertTrue(app.staticTexts["このモデルに追加"].exists)
      app.buttons["閉じる"].firstMatch.tap()
      app.buttons["設定"].firstMatch.tap()
      XCTAssertTrue(app.staticTexts["モデルと背景"].waitForExistence(timeout: 10))
      app.buttons["settings-background"].firstMatch.tap()
      XCTAssertTrue(app.buttons["ファイルから選択"].waitForExistence(timeout: 10))
    }

    func testDesktopInstallGuide() {
      app.buttons["PCとペアリング"].firstMatch.tap()
      XCTAssertTrue(app.buttons["PCを追加"].firstMatch.waitForExistence(timeout: 10))
      XCTAssertFalse(app.staticTexts["配信先"].exists)
      app.buttons["PC版の入れ方"].firstMatch.tap()
      XCTAssertTrue(app.navigationBars["PC版の入れ方"].waitForExistence(timeout: 5))
      XCTAssertTrue(app.buttons["PC版の入手先を共有"].exists)
    }

    func testStandalonePreviewWithoutPairing() {
      // Simulator has no TrueDepth camera. Its error confirms preview started automatically.
      let reason = app.staticTexts["顔追跡が利用できません"].firstMatch
      XCTAssertTrue(reason.waitForExistence(timeout: 10))
      XCTAssertTrue(app.buttons["正面を再設定"].exists)
      XCTAssertTrue(app.buttons["PCとペアリング"].exists)
      capture("standalone")
      app.buttons["プレビューを一時停止"].tap()
      let play = app.buttons["プレビューを再生"]
      XCTAssertTrue(play.waitForExistence(timeout: 5))
      XCTAssertTrue(reason.waitForNonExistence(timeout: 5))
      app.buttons["プレビューを再開"].tap()
      XCTAssertTrue(reason.waitForExistence(timeout: 5))
      app.buttons["設定"].tap()
      let close = app.buttons["閉じる"].firstMatch
      XCTAssertTrue(close.waitForExistence(timeout: 5))
      close.tap()
      XCTAssertTrue(reason.waitForExistence(timeout: 5))
      XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    /// Drags the leading margin of the settings form, so no slider or toggle is moved, and
    /// slowly enough that a lazily loaded row is not flung past.
    private func reveal(
      _ element: XCUIElement, up: Bool = false, file: StaticString = #filePath, line: UInt = #line
    ) {
      let form = app.collectionViews.firstMatch
      XCTAssertTrue(form.waitForExistence(timeout: 5), file: file, line: line)
      let margin: CGFloat = app.frame.width > app.frame.height ? 0.09 : 0.02
      let top = form.coordinate(withNormalizedOffset: CGVector(dx: margin, dy: 0.25))
      let bottom = form.coordinate(withNormalizedOffset: CGVector(dx: margin, dy: 0.8))
      let bounds = form.frame.insetBy(dx: 0, dy: 18)
      for _ in 0..<24 {
        var previous = up
        if element.exists, !element.frame.isEmpty, element.frame.midY.isFinite {
          // A partly visible row can be hittable while the knob is behind the bottom bar.
          let y = element.frame.midY
          if (bounds.minY...bounds.maxY).contains(y), element.isHittable { return }
          previous = y < bounds.minY
        }
        (previous ? top : bottom).press(
          forDuration: 0.05, thenDragTo: previous ? bottom : top, withVelocity: .slow,
          thenHoldForDuration: 0.1)
      }
      XCTFail("スクロールしても表示されません: \(element)", file: file, line: line)
    }

    private func flip(_ toggle: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
      let target = toggle.value as? String == "1" ? "0" : "1"
      // SwiftUI can expose both the row and an inner switch. Target the visible control.
      let x: CGFloat = toggle.frame.width > 100 ? 0.9 : 0.5
      toggle.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5)).tap()
      let changed = XCTNSPredicateExpectation(
        predicate: NSPredicate(format: "value == %@", target), object: toggle)
      XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed, file: file, line: line)
    }

    private func assertNoDraft(file: StaticString = #filePath, line: UInt = #line) {
      XCTAssertFalse(app.buttons["変更を適用"].isEnabled, file: file, line: line)
      // Also enabled when the applied settings moved away from the draft's base.
      XCTAssertFalse(app.buttons["下書きを破棄"].isEnabled, file: file, line: line)
    }

    /// The options outlive the app, so a test that turns one on puts it back even on failure.
    private func restoreOff(_ title: String, deleting button: String? = nil) {
      needsRigCleanup = true
      addTeardownBlock { [self] in
        guard needsRigCleanup else { return }
        app.terminate()
        app.launch()
        open("表情")
        let toggle = app.switches[title].firstMatch
        reveal(toggle)
        guard toggle.value as? String == "1" else { return }
        if let button {
          let delete = app.buttons[button].firstMatch
          // Absent when nothing was saved; the few rows of this section follow its toggle.
          for _ in 0..<3 where !delete.exists { app.swipeUp(velocity: .slow) }
          if delete.exists {
            reveal(delete)
            delete.tap()
            app.buttons["解析データを削除"].firstMatch.tap()
          }
          reveal(toggle, up: true)
        }
        flip(toggle)
      }
    }

    func testExpressionExtensionsStartOffAndOptInSeparately() {
      open("表情")
      let voice = app.switches["声から口の形を推定"].firstMatch
      let style = app.switches["表情の演出を補う"].firstMatch
      let events = app.switches["笑い声・ため息"].firstMatch
      let camera = app.staticTexts["このiPhoneはTrueDepthによる顔追跡に対応していません。"]
      XCTAssertTrue(camera.firstMatch.waitForExistence(timeout: 5))
      reveal(voice)
      XCTAssertEqual(voice.value as? String, "0")
      reveal(style)
      XCTAssertEqual(style.value as? String, "0")
      flip(style)
      let strength = app.sliders["表情演出の強さ"]
      reveal(strength)
      XCTAssertTrue(app.buttons["変更を適用"].isEnabled)
      capture("inference")
      reveal(events)
      XCTAssertEqual(events.value as? String, "0")
      XCTAssertFalse(events.isEnabled)
      let reason = app.descendants(matching: .any).matching(
        NSPredicate(format: "label CONTAINS %@", "笑い声・ため息の認識精度")
      ).firstMatch
      // A Form creates its footer lazily, after the switch has scrolled into view.
      reveal(reason)
      reveal(style, up: true)
      app.buttons["下書きを破棄"].tap()
      XCTAssertTrue(strength.waitForNonExistence(timeout: 5))
      XCTAssertEqual(style.value as? String, "0")
      reveal(voice, up: true)
      XCTAssertEqual(voice.value as? String, "0")

      let adaptation = app.switches["個人校正を使う"].firstMatch
      reveal(adaptation)
      XCTAssertEqual(adaptation.value as? String, "0")
      XCTAssertFalse(adaptation.isEnabled)
      capture("adaptation")
      assertNoDraft()
      let amount = app.sliders["個人校正の強さ"].firstMatch
      reveal(amount)
      let original = amount.value as? String
      amount.adjust(toNormalizedSliderPosition: 0.3)
      XCTAssertTrue(app.buttons["変更を適用"].isEnabled)
      app.buttons["下書きを破棄"].tap()
      XCTAssertEqual(amount.value as? String, original)
      assertNoDraft()
      XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testRigProposalsLeaveDraftUntilAccepted() {
      open("表情")
      let toggle = app.switches["割り当て候補を表示"].firstMatch
      reveal(toggle)
      XCTAssertEqual(toggle.value as? String, "0")
      let remove = "このモデルの解析データを削除"
      restoreOff("割り当て候補を表示", deleting: remove)
      flip(toggle)

      let analyze = app.buttons["モデルを解析"].firstMatch
      reveal(analyze)
      XCTAssertTrue(analyze.isEnabled)
      analyze.tap()
      let add = app.buttons["採用した候補を下書きに追加"].firstMatch
      // Analysis inserts rows below the current viewport. A lazy Form exposes them on scroll.
      XCTAssertTrue(analyze.waitForExistence(timeout: 60))
      reveal(add)
      XCTAssertFalse(add.isEnabled)
      assertNoDraft()

      let decision = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "判定"))
        .firstMatch
      reveal(decision)
      capture("rig")
      decision.tap()
      app.buttons["採用"].firstMatch.tap()
      assertNoDraft()
      reveal(add, up: true)
      XCTAssertTrue(add.isEnabled)
      add.tap()
      XCTAssertTrue(app.buttons["変更を適用"].isEnabled)
      // The addition stays in the draft: discard it rather than apply it to the live settings.
      app.buttons["下書きを破棄"].tap()
      assertNoDraft()
      reveal(add)
      XCTAssertTrue(add.isEnabled)
      let delete = app.buttons[remove].firstMatch
      reveal(delete)
      delete.tap()
      app.buttons["解析データを削除"].firstMatch.tap()
      XCTAssertTrue(add.waitForNonExistence(timeout: 5))
      reveal(toggle, up: true)
      flip(toggle)
      needsRigCleanup = false
      XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testExpressionInLandscapeWithLargeText() {
      app.terminate()
      app.launchArguments += [
        "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL",
      ]
      let device = XCUIDevice.shared
      let original = device.orientation
      addTeardownBlock {
        device.orientation = original == .unknown ? .portrait : original
      }
      device.orientation = .landscapeLeft
      app.launch()
      XCTAssertTrue(app.buttons["PCとペアリング"].firstMatch.waitForExistence(timeout: 10))
      capture("home")
      open("表情")
      reveal(app.buttons["下書きを破棄"])
      reveal(app.buttons["変更を適用"])
      assertNoDraft()
      let voice = app.switches["声から口の形を推定"].firstMatch
      reveal(voice)
      capture("landscape")
      XCTAssertFalse(app.alerts.firstMatch.exists)
    }
  }
#endif

// メニューバー項目の診断行。矩形が画面に重なるかの判断と、行の形を固定する。

import Foundation
import Testing
import VoxCore

@Suite("Resident: メニューバー項目の診断行")
struct StatusItemDiagnosticsTests {
  @Test("画面に重なる矩形は on_screen=true で残る")
  func testFrameOnScreen() {
    #expect(
      StatusItemDiagnostics.framesLine(
        reason: "startup", visible: true,
        button: .init(x: 1_400, y: 958, width: 30, height: 24),
        screens: [
          .init(x: 0, y: 0, width: 1_512, height: 982),
          .init(x: -1_080, y: -100, width: 1_080, height: 1_920)
        ])
        == "status_item_frames reason=startup visible=true button={1400.0,958.0,30.0,24.0} "
        + "on_screen=true screens={0.0,0.0,1512.0,982.0};{-1080.0,-100.0,1080.0,1920.0}",
      "a clickable status item was not recorded as on screen")
  }

  @Test("どの画面とも重ならない矩形は on_screen=false で残る")
  func testFrameOffScreen() {
    #expect(
      StatusItemDiagnostics.framesLine(
        reason: "screen_change", visible: true,
        button: .init(x: 0, y: -22, width: 76, height: 22),
        screens: [.init(x: 0, y: 0, width: 1_512, height: 982)])
        == "status_item_frames reason=screen_change visible=true button={0.0,-22.0,76.0,22.0} "
        + "on_screen=false screens={0.0,0.0,1512.0,982.0}",
      "a status item outside every screen was not recorded as off screen")
  }

  @Test("2枚目の画面だけに重なる矩形も on_screen=true で残る")
  func testFrameOnSecondScreen() {
    #expect(
      StatusItemDiagnostics.framesLine(
        reason: "setup_opened", visible: true,
        button: .init(x: -600, y: 1_700, width: 30, height: 24),
        screens: [
          .init(x: 0, y: 0, width: 1_512, height: 982),
          .init(x: -1_080, y: -100, width: 1_080, height: 1_920)
        ])
        == "status_item_frames reason=setup_opened visible=true button={-600.0,1700.0,30.0,24.0} "
        + "on_screen=true screens={0.0,0.0,1512.0,982.0};{-1080.0,-100.0,1080.0,1920.0}",
      "a status item on a secondary screen was not recorded as on screen")
  }

  @Test("幅 0 の矩形は画面の内側でも on_screen=unplaced で残る")
  func testEmptyFrameIsUnplaced() {
    #expect(
      StatusItemDiagnostics.framesLine(
        reason: "startup", visible: true, button: .init(x: 700, y: 950, width: 0, height: 24),
        screens: [.init(x: 0, y: 0, width: 1_512, height: 982)])
        == "status_item_frames reason=startup visible=true button={700.0,950.0,0.0,24.0} "
        + "on_screen=unplaced screens={0.0,0.0,1512.0,982.0}",
      "an unplaced status item was not told apart from a placed one")
  }

  @Test("画面の外にある幅 0・高さ 0 の矩形も off screen ではなく unplaced で残る")
  func testEmptyFrameOutsideScreensIsUnplaced() {
    let screens: [StatusItemDiagnostics.Rect] = [.init(x: 0, y: 0, width: 1_512, height: 982)]
    for button: StatusItemDiagnostics.Rect in [
      .init(x: -5_000, y: -5_000, width: 0, height: 24),
      .init(x: 2_000, y: 958, width: 30, height: 0)
    ] {
      #expect(
        Self.onScreen(
          StatusItemDiagnostics.framesLine(
            reason: "startup", visible: true, button: button, screens: screens)) == "unplaced",
        "an unplaced status item was recorded as placed off screen")
    }
  }

  @Test(
    "幅 0 の矩形はどの契機でも on_screen=unplaced で残る",
    arguments: ["startup", "setup_opened", "screen_change"])
  func testEmptyFrameIsUnplacedForEveryReason(reason: String) {
    #expect(
      Self.onScreen(
        StatusItemDiagnostics.framesLine(
          reason: reason, visible: true, button: .init(x: 0, y: 0, width: 0, height: 24),
          screens: [.init(x: 0, y: 0, width: 1_512, height: 982)])) == "unplaced",
      "an unplaced status item was recorded as placed for reason \(reason)")
  }

  @Test("幅か高さが負の矩形は未配置ではなく on_screen=false で残る")
  func testNegativeFrameIsNotUnplaced() {
    let screens: [StatusItemDiagnostics.Rect] = [.init(x: 0, y: 0, width: 1_512, height: 982)]
    for button: StatusItemDiagnostics.Rect in [
      .init(x: 700, y: 950, width: -30, height: 24),
      .init(x: 700, y: 950, width: 30, height: -24)
    ] {
      #expect(
        Self.onScreen(
          StatusItemDiagnostics.framesLine(
            reason: "screen_change", visible: true, button: button, screens: screens)) == "false",
        "a frame with a negative size was recorded outside the unplaced definition (zero only)")
    }
  }

  /// 起動 → セットアップ表示 → 2枚目の画面を外した直後 → 配置し直された後 の順に、
  /// 項目と画面の矩形を合成する。未配置・配置後の画面外・正常が別の値で残ることを確かめる。
  @Test("起動から画面変更までの時系列で未配置・画面外・正常が区別される")
  func testTimelineTellsUnplacedFromOffScreen() {
    let primary = StatusItemDiagnostics.Rect(x: 0, y: 0, width: 1_512, height: 982)
    let secondary = StatusItemDiagnostics.Rect(x: 1_512, y: 0, width: 1_920, height: 1_080)
    let steps: [(reason: String, button: StatusItemDiagnostics.Rect, screens: [StatusItemDiagnostics.Rect])] = [
      ("startup", .init(x: 0, y: 0, width: 0, height: 24), [primary, secondary]),
      ("setup_opened", .init(x: 3_200, y: 1_056, width: 30, height: 24), [primary, secondary]),
      ("screen_change", .init(x: 3_200, y: 1_056, width: 30, height: 24), [primary]),
      ("screen_change", .init(x: 1_300, y: 958, width: 30, height: 24), [primary])
    ]
    let recorded = steps.map {
      Self.onScreen(
        StatusItemDiagnostics.framesLine(
          reason: $0.reason, visible: true, button: $0.button, screens: $0.screens))
    }
    #expect(
      recorded == ["unplaced", "true", "false", "true"],
      "the timeline did not separate an unplaced item from one placed off screen")
  }

  @Test("画面が 1 枚も無ければ矩形があっても on_screen=false で残る")
  func testFrameWithoutScreens() {
    #expect(
      StatusItemDiagnostics.framesLine(
        reason: "screen_change", visible: true,
        button: .init(x: 700, y: 950, width: 30, height: 24), screens: [])
        == "status_item_frames reason=screen_change visible=true button={700.0,950.0,30.0,24.0} "
        + "on_screen=false screens=-",
      "a status item without any screen was reported as on screen")
  }

  @Test("矩形を取れない回は on_screen=unknown で残る")
  func testFrameUnavailable() {
    #expect(
      StatusItemDiagnostics.framesLine(
        reason: "startup", visible: false, button: nil, screens: [])
        == "status_item_frames reason=startup visible=false button=- on_screen=unknown screens=-",
      "a missing status item frame was reported as a placement judgement")
  }

  private static func onScreen(_ line: String) -> String? {
    line.split(separator: " ").first { $0.hasPrefix("on_screen=") }
      .map { String($0.dropFirst("on_screen=".count)) }
  }
}

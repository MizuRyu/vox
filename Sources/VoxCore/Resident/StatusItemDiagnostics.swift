// メニューバー項目の位置と可視性は OS が決める（Vox は矩形を計算しない）。
// 画面外に置かれた回を後から確かめるための診断行を組み立てる。

import Foundation

public enum StatusItemDiagnostics {
  public struct Rect: Sendable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
      self.x = x
      self.y = y
      self.width = width
      self.height = height
    }
  }

  /// `reason` は測った契機。項目の矩形がどの画面とも重ならない回を `on_screen=false` として残す。
  /// 配置前の項目は幅 0 で現れる。画面外に置かれた回と混ざらないよう、幅か高さがちょうど 0 の矩形を
  /// `on_screen=unplaced` で分ける。負の寸法は配置前の形ではないため、従来どおり重なり判定（`false`）に残す。
  public static func framesLine(
    reason: String, visible: Bool, button: Rect?, screens: [Rect]
  ) -> String {
    let list = screens.isEmpty ? "-" : screens.map(describe).joined(separator: ";")
    let head = "status_item_frames reason=\(reason) visible=\(visible)"
    guard let button else {
      return "\(head) button=- on_screen=unknown screens=\(list)"
    }
    let onScreen = isUnplaced(button) ? "unplaced" : String(screens.contains { overlaps(button, $0) })
    return "\(head) button=\(describe(button)) on_screen=\(onScreen) screens=\(list)"
  }

  private static func describe(_ rect: Rect) -> String {
    String(format: "{%.1f,%.1f,%.1f,%.1f}", rect.x, rect.y, rect.width, rect.height)
  }

  private static func isUnplaced(_ rect: Rect) -> Bool { rect.width == 0 || rect.height == 0 }

  private static func isEmpty(_ rect: Rect) -> Bool { rect.width <= 0 || rect.height <= 0 }

  /// 空の矩形はどの画面とも重ならない（`CGRect.intersects` と同じ扱い）。
  private static func overlaps(_ rect: Rect, _ other: Rect) -> Bool {
    guard !isEmpty(rect), !isEmpty(other) else { return false }
    return rect.x < other.x + other.width && other.x < rect.x + rect.width
      && rect.y < other.y + other.height && other.y < rect.y + rect.height
  }
}

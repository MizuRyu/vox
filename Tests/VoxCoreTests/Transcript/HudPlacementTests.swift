import CoreGraphics
import Foundation
import Testing
import VoxCore

@Suite("HUDの表示位置")
struct HudPlacementTests {
  private let visible = CGRect(x: -1200, y: 40, width: 1200, height: 800)
  private let size = CGSize(width: 680, height: 132)

  @Test("未移動または不正な座標なら現在の画面の中央下部に表示する")
  func defaultPosition() {
    let expected = CGPoint(x: -940, y: 64)
    for origin: CGPoint? in [nil, CGPoint(x: CGFloat.nan, y: 70), CGPoint(x: 0, y: CGFloat.infinity)] {
      #expect(HudPlacement.opening(rememberPosition: true, savedOrigin: origin).frame(in: visible, size: size).origin == expected)
    }
  }

  @Test("保存位置を使うのは位置記憶がオンのときだけ")
  func restorePosition() {
    let saved = CGPoint(x: -900, y: 200)
    let enabled = HudPlacement.opening(rememberPosition: true, savedOrigin: saved)
    let disabled = HudPlacement.opening(rememberPosition: false, savedOrigin: saved)
    #expect(enabled.frame(in: visible, size: size).origin == saved)
    #expect(disabled.frame(in: visible, size: size).origin == CGPoint(x: -940, y: 64))
  }

  @Test("他画面の保存位置と可視領域の四隅を現在の画面内に収める")
  func screenEdges() {
    for (x, boundedX) in [(-1800, -1200), (100, -680)] {
      for (y, boundedY) in [(-300, 40), (950, 708)] {
        let expected = CGRect(x: boundedX, y: boundedY, width: 680, height: 132)
        let restored = HudPlacement.opening(rememberPosition: true, savedOrigin: CGPoint(x: x, y: y))
        #expect(restored.frame(in: visible, size: size) == expected)
        #expect(HudPlacement.resizing(currentOrigin: expected.origin).frame(in: visible, size: size) == expected)
      }
    }
  }

  @Test("リサイズは移動後の左下を維持し、上端を越える分だけ下げる")
  func resize() {
    let moved = CGPoint(x: -770, y: 560)
    let placement = HudPlacement.resizing(currentOrigin: moved)
    for height: CGFloat in [132, 240] {
      let frame = placement.frame(in: visible, size: CGSize(width: size.width, height: height))
      #expect(frame.origin == moved)
    }
    let grown = placement.frame(in: visible, size: CGSize(width: size.width, height: 400))
    #expect(grown.origin == CGPoint(x: moved.x, y: 440))
    #expect(grown.maxY == visible.maxY)
  }

  @Test("HUDより小さな可視領域でも全体を収める")
  func smallDisplay() {
    let small = CGRect(x: 28, y: -90, width: 320, height: 120)
    #expect(HudPlacement.opening(rememberPosition: true, savedOrigin: nil).frame(in: small, size: size) == small)
  }
}

import Foundation

public enum HudPlacement {
  case opening(rememberPosition: Bool, savedOrigin: CGPoint?)
  case resizing(currentOrigin: CGPoint)

  private var origin: CGPoint? {
    switch self {
    case .opening(let remember, let saved): remember ? saved : nil
    case .resizing(let current): current
    }
  }

  public func frame(in visible: CGRect, size: CGSize) -> CGRect {
    let width = min(size.width, visible.size.width)
    let height = min(size.height, visible.size.height)
    let minX = visible.origin.x
    let minY = visible.origin.y
    let horizontalRoom = visible.size.width - width
    let verticalRoom = visible.size.height - height
    let fallback = CGPoint(x: minX + horizontalRoom / 2, y: minY + 24)
    let anchor = origin.flatMap { $0.x.isFinite && $0.y.isFinite ? $0 : nil } ?? fallback
    let clamped = CGPoint(
      x: min(max(anchor.x, minX), minX + horizontalRoom),
      y: min(max(anchor.y, minY), minY + verticalRoom))
    return CGRect(origin: clamped, size: CGSize(width: width, height: height))
  }
}

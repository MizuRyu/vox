/// 保護区間はそのまま転記する。通常区間の両端を文頭・文末と誤認しないよう、
/// 入力全体の添字と、保護区間を含む出力を渡す。
enum ProtectedSpans {
  private static let quotePairs: [Character: Character] = ["「": "」", "『": "』", "\"": "\""]

  static func transformOutside(
    _ source: [Character], _ transform: (Range<Int>, inout [Character]) -> Void
  ) -> [Character] {
    var output: [Character] = []
    var start = 0
    var index = 0
    while index < source.count {
      guard let end = protectedEnd(in: source, at: index) else {
        index += 1
        continue
      }
      if start < index { transform(start..<index, &output) }
      output.append(contentsOf: source[index..<end])
      start = end
      index = end
    }
    if start < source.count { transform(start..<source.count, &output) }
    return output
  }

  private static func protectedEnd(in source: [Character], at start: Int) -> Int? {
    let ch = source[start]
    if ch == "h", source[start...].starts(with: "https://") || source[start...].starts(with: "http://") {
      return source[start...].firstIndex(where: \.isWhitespace) ?? source.count
    }
    if ch == "`" { return codeEnd(in: source, at: start) }
    guard let closing = quotePairs[ch] else { return nil }
    var quotes = [closing]
    var index = start + 1
    while index < source.count {
      let current = source[index]
      if current == "`" {
        index = codeEnd(in: source, at: index)
        continue
      }
      if quotes.last == current {
        quotes.removeLast()
        if quotes.isEmpty { return index + 1 }
      } else if let nested = quotePairs[current] {
        quotes.append(nested)
      }
      index += 1
    }
    return source.count
  }

  /// 開始と同じ本数のバッククォートだけで閉じる。未閉鎖なら末尾まで保護する。
  private static func codeEnd(in source: [Character], at start: Int) -> Int {
    let width = source[start...].prefix { $0 == "`" }.count
    var index = start + width
    while let next = source[index...].firstIndex(of: "`") {
      let count = source[next...].prefix { $0 == "`" }.count
      index = next + count
      if count == width { return index }
    }
    return source.count
  }
}

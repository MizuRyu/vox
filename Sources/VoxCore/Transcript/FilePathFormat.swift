// T20。HUD の本文にファイルをペーストしたときのパスの形。

import Foundation

public enum FilePathFormat {
  public static func display(path: String, homeDirectory: String) -> String {
    let file = standardized(path)
    let home = standardized(homeDirectory)
    guard !home.isEmpty, home != "/" else { return file }
    if file == home { return "~" }
    if file.hasPrefix(home + "/") {
      return "~/" + file.dropFirst(home.count + 1)
    }
    return file
  }

  /// 複数ファイルをまとめて 1 つの文字列にする（半角空白区切り）。空のパスは落とす。
  public static func insertion(paths: [String], homeDirectory: String) -> String {
    paths
      .filter { !$0.isEmpty }
      .map { display(path: $0, homeDirectory: homeDirectory) }
      .joined(separator: " ")
  }

  /// 先頭と空白・改行・タブの隣には余分な空白を入れない。位置はUTF-16で指定する。
  public static func spaced(_ path: String, in text: String, at caret: Int) -> String {
    let text = text as NSString
    let location = min(max(0, caret), text.length)
    let leading = location > 0 && !isBoundary(text.character(at: location - 1))
    let trailing = location == text.length || !isBoundary(text.character(at: location))
    return (leading ? " " : "") + path + (trailing ? " " : "")
  }

  private static func isBoundary(_ character: unichar) -> Bool {
    character == 0x20 || character == 0x0A || character == 0x09
  }

  /// 末尾の `/` と `.` / `..` を畳む。`standardizingPath` は `~` の展開もするので
  /// ペーストされた `~` 付きのパスもここで絶対パスになる。
  private static func standardized(_ path: String) -> String {
    let folded = (path as NSString).standardizingPath
    guard folded.count > 1, folded.hasSuffix("/") else { return folded }
    return String(folded.dropLast())
  }
}

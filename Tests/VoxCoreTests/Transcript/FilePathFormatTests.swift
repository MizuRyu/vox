// T20 ペーストのパス表示。

import Foundation
import Testing
import VoxCore

@Suite("Transcript: パス表示")
struct FilePathFormatTests {
  @Test("Path inside the home directory is shortened with tilde")
  func pathInsideTheHomeDirectoryIsShortenedWithTilde() throws {
    let text = FilePathFormat.display(
      path: "/Users/vox/Desktop/shot.png", homeDirectory: "/Users/vox")
    #expect(text == "~/Desktop/shot.png", "~ に短縮されていない: \(text)")
  }

  @Test("Path outside the home directory stays absolute")
  func pathOutsideTheHomeDirectoryStaysAbsolute() throws {
    let text = FilePathFormat.display(
      path: "/tools/bin/vox", homeDirectory: "/Users/vox")
    #expect(text == "/tools/bin/vox", "ホーム外を短縮してしまった: \(text)")
  }

  @Test("パスの前後は既存の空白や改行を重複させず、絵文字の後でも補う")
  func pathSpacing() {
    #expect(FilePathFormat.spaced("a", in: "", at: 0) == "a ")
    #expect(FilePathFormat.spaced("a", in: " \n", at: 1) == "a")
    #expect(FilePathFormat.spaced("a", in: "🍎次", at: 2) == " a ")
  }

  @Test("Multiple files are joined with A single space")
  func multipleFilesAreJoinedWithASingleSpace() throws {
    let text = FilePathFormat.insertion(
      paths: ["/Users/vox/repo/a.swift", "/Users/vox/b.txt", ""],
      homeDirectory: "/Users/vox")
    #expect(text == "~/repo/a.swift ~/b.txt", "空白区切りになっていない: \(text)")
  }
}

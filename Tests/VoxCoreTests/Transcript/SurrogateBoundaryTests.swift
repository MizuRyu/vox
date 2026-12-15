// 編集位置は UTF-16 で受け取るため、ビューとモデルがずれた回に絵文字の途中を指しうる。
// その範囲を当てると孤立サロゲートが残るので、本文を変えずに拒否し、caret も割らない。

import Foundation
import Testing
import VoxCore

@Suite("Transcript: サロゲートペアの境界")
struct SurrogateBoundaryTests {
  // 🙂 は UTF-16 で 2 単位。"a🙂b" の 2 は 🙂 の途中。
  private static let smile = "a🙂b"

  private func hasLoneSurrogate(_ text: String) -> Bool {
    let units = Array(text.utf16)
    for (index, unit) in units.enumerated() {
      if UTF16.isLeadSurrogate(unit) {
        guard index + 1 < units.count, UTF16.isTrailSurrogate(units[index + 1]) else { return true }
      } else if UTF16.isTrailSurrogate(unit) {
        guard index > 0, UTF16.isLeadSurrogate(units[index - 1]) else { return true }
      }
    }
    return text.unicodeScalars.contains("\u{FFFD}")
  }

  @Test("絵文字の途中への手入力を拒否し、本文と caret を変えない")
  func typedInsertInsidePair() {
    var buffer = TranscriptBuffer(head: Self.smile, caret: 1)
    #expect(buffer.canEdit(range: NSRange(location: 2, length: 0)) == false)
    #expect(buffer.insertTyped("X", at: 2) == false)
    #expect(buffer.text == Self.smile)
    #expect(buffer.caret == 1)
  }

  @Test("絵文字の片側だけに掛かる選択削除を拒否する（淡色なし・淡色の前・淡色の後ろ）")
  func deletionSplittingPair() {
    var plain = TranscriptBuffer(head: Self.smile)
    #expect(plain.replace(range: NSRange(location: 1, length: 1), with: "") == false)
    #expect(plain.replace(range: NSRange(location: 2, length: 2), with: "") == false)
    #expect(plain.text == Self.smile && !hasLoneSurrogate(plain.text))

    var beforeDim = TranscriptBuffer(head: Self.smile, tentative: "淡", tail: "")
    #expect(beforeDim.replace(range: NSRange(location: 2, length: 1), with: "") == false)
    #expect(beforeDim.text == Self.smile + "淡")

    var afterDim = TranscriptBuffer(head: "", tentative: "淡", tail: Self.smile)
    #expect(afterDim.replace(range: NSRange(location: 3, length: 1), with: "") == false)
    #expect(afterDim.text == "淡" + Self.smile)
  }

  @Test("変換確定の置換が絵文字の途中から始まる場合は拒否する")
  func compositionCommitInsidePair() {
    var buffer = TranscriptBuffer(head: Self.smile)
    #expect(buffer.replace(range: NSRange(location: 2, length: 0), with: "変換") == false)
    #expect(buffer.text == Self.smile)
  }

  @Test("caret は絵文字の途中に置かず、その先頭へ寄せる")
  func caretSnapsToPairStart() {
    var buffer = TranscriptBuffer(head: Self.smile)
    buffer.setCaret(2)
    #expect(buffer.caret == 1)
    #expect(TranscriptBuffer(head: Self.smile, caret: 2).caret == 1)
    #expect(buffer.clampSelection(NSRange(location: 2, length: 0)) == NSRange(location: 1, length: 0))
  }

  @Test("選択の始点と終点を別々に寄せ、絵文字の途中に端を残さない")
  func selectionEndsSnapIndependently() {
    let buffer = TranscriptBuffer(head: Self.smile)
    // 始点は前へ、終点は後ろへ寄せる。長さを保って終点を選んでいない文字へずらさない。
    #expect(buffer.clampSelection(NSRange(location: 2, length: 2)) == NSRange(location: 1, length: 3))
    #expect(buffer.clampSelection(NSRange(location: 1, length: 1)) == NSRange(location: 1, length: 2))
    #expect(buffer.clampSelection(NSRange(location: 0, length: 2)) == NSRange(location: 0, length: 3))
    for range in [NSRange(location: 2, length: 2), NSRange(location: 1, length: 1)] {
      #expect(buffer.canEdit(range: buffer.clampSelection(range)), "寄せた選択が編集できない: \(range)")
    }
    // 淡色の前後の区画を越えない。
    let dim = TranscriptBuffer(head: Self.smile, tentative: "淡", tail: Self.smile)
    #expect(dim.clampSelection(NSRange(location: 2, length: 3)) == NSRange(location: 1, length: 3))
    #expect(dim.clampSelection(NSRange(location: 6, length: 1)) == NSRange(location: 6, length: 2))
  }

  @Test("位置が NSNotFound の選択は末尾の caret に丸め、終点の計算で溢れない")
  func selectionAtNotFoundDoesNotOverflow() {
    let buffer = TranscriptBuffer(head: Self.smile)
    #expect(buffer.clampSelection(NSRange(location: NSNotFound, length: 1)) == NSRange(location: 4, length: 0))
  }

  @Test("絵文字の途中を指す位置へ音声を入れても割らない")
  func speechInsertInsidePair() {
    // HUD は caret を挿入位置に渡す。ずれた回の caret が途中を指していた場合。
    var final = TranscriptBuffer(head: Self.smile, caret: 2)
    final.commitFinal("音", at: 2)
    #expect(final.text == "a音🙂b" && final.caret == 2)

    var dim = TranscriptBuffer(head: Self.smile, caret: 2)
    dim.applyTentative("淡", at: 2)
    #expect(dim.text == "a淡🙂b" && dim.headEnd == 1)
  }

  @Test("結合文字の内部でもスカラーの境目なら従来どおり編集できる")
  func scalarBoundariesInsideClustersStayEditable() {
    // 👍🏽 は 👍（2 単位）+ 肌色修飾（2 単位）。2 は修飾の前で、スカラーの境目。
    var skin = TranscriptBuffer(head: "👍🏽")
    #expect(skin.replace(range: NSRange(location: 2, length: 2), with: "") == true)
    #expect(skin.text == "👍")
    #expect(skin.insertTyped("x", at: 1) == false)

    // 👨‍👩 は 👨（2）+ ZWJ（1）+ 👩（2）。2 と 3 は境目、1 と 4 は途中。
    let family = "👨\u{200D}👩"
    var zwj = TranscriptBuffer(head: family)
    #expect(zwj.canEdit(range: NSRange(location: 2, length: 1)) == true)
    #expect(zwj.canEdit(range: NSRange(location: 4, length: 0)) == false)
    #expect(zwj.canEdit(range: NSRange(location: 1, length: 2)) == false)
    #expect(zwj.insertTyped("x", at: 3) == true)
    #expect(zwj.text == "👨\u{200D}x👩" && zwj.caret == 4)

    // 結合濁点は BMP の 1 単位。基底文字との間に打っても割れない。
    var voiced = TranscriptBuffer(head: "か\u{3099}")
    #expect(voiced.insertTyped("x", at: 1) == true)
    #expect(voiced.text == "かx\u{3099}")
  }

  @Test("通常の日本語の挿入・削除・変換中の置換は従来どおり通る")
  func ordinaryJapaneseEditsPass() {
    var buffer = TranscriptBuffer(head: "今日は", tentative: "晴れ", tail: "です")
    #expect(buffer.insertTyped("、", at: 3) == true)
    #expect(buffer.replace(range: NSRange(location: 0, length: 2), with: "明日") == true)
    #expect(buffer.replace(range: NSRange(location: 6, length: 2), with: "") == true)
    #expect(buffer.text == "明日は、晴れ")
    #expect(buffer.canEdit(range: NSRange(location: 4, length: 2), markedLength: 2) == true)

    // 変換中の範囲はビューの位置。"あ🙂" の caret 1 に marked "k" があるビューで (1,1) を
    // 置き換えると、本文の位置 2 は 🙂 の途中だが、照合せずに通す。
    let composing = TranscriptBuffer(head: "あ🙂", caret: 1)
    #expect(composing.canEdit(range: NSRange(location: 1, length: 1), markedLength: 1) == true)
  }

  @Test("音声の後ろに結合した手入力があると取り消さず、単独なら絵文字ごと消す")
  func undoAroundEmojiClusters() {
    var skin = TranscriptBuffer()
    skin.commitFinal("👍")
    skin.insertTyped("🏽", at: skin.length)
    #expect(skin.undoLastSpeechSegment() == false && skin.text == "👍🏽")

    var zwj = TranscriptBuffer()
    zwj.commitFinal("👨")
    zwj.insertTyped("\u{200D}👩", at: zwj.length)
    #expect(zwj.undoLastSpeechSegment() == false && zwj.text == "👨\u{200D}👩")

    var alone = TranscriptBuffer(head: "前")
    alone.commitFinal("🙂")
    #expect(alone.undoLastSpeechSegment() == true)
    #expect(alone.text == "前" && alone.caret == 1)
  }
}

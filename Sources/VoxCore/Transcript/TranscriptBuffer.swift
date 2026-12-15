// T11 / T17 / T18 / T20 / T21。HUD の本文は 1 本のテキストで、3 つの区画が並ぶ。
//
//   head（通常色・編集可） + tentative（淡色・読み取り専用） + tail（通常色・編集可）
//
// ADR-033。挿入位置を指定した新しい発話は、確定本文を前後へ分けてその間に置く。
// 表示中の発話は位置を固定する。tailには既存の後続文も残る。
// 以下の時間順の合流は、位置指定のない末尾入力の規則。
//
// T21 の裁定。鍵となる観察は「淡色が出ている時に打ったなら、その音声は打鍵より前に発話されている」。
// だから合流時に音声を打った文字の**前**に入れるのが時間順であり、そうすれば
// **打った文字は一度も動かない**。T17〜T20 はここを取り違えて 3 回並びを変えていた。
//
// - `head`: 淡色より前に確定したもの（音声の final と、それ以前に打った文字）
// - `tentative`: いま出ている淡色（常に 1 つ。区画の真ん中にいる）
// - `tail`: **淡色が出た後に打った文字**
//
// 遷移は 3 つだけ:
// 1. 淡色の更新は `[headEnd, tentativeEnd)` の差し替え。`head` も `tail` も動かない
// 2. 淡色が空 → 非空になるときだけ `head += tail`（打った文字は「その後に喋った音声」より前に確定）
// 3. 確定は `head += final` で淡色を空にする。`tail` は 1 文字も動かない
//
// オフセットはすべて UTF-16（NSTextView の NSRange に合わせる）で、
// 全文（3 区画を連結したもの）を基準に数える。
// caret は編集可能域、すなわち `0...headEnd` か `tentativeEnd...length` にしか置けない。

import Foundation

public struct TranscriptBuffer: Equatable, Sendable {
  /// 淡色より前に確定した分。音声の final と、それ以前に打った文字（T21 で `committed` から改名）。
  public private(set) var head: String
  /// いま出ている淡色。区画の真ん中にある（T20 までは末尾だった）。
  public private(set) var tentative: String
  /// 淡色の後ろにある確定本文と手入力（T21で`trailing`から改名）。
  public private(set) var tail: String
  public private(set) var caret: Int
  // 淡色の伸縮に影響されないよう、head + tail 上の UTF-16 範囲を確定順に保持する。
  private var speechSegments: [NSRange] = []

  /// `caret` に nil を渡すと全体の末尾（= `tail` の末尾）に置く。
  public init(head: String = "", tentative: String = "", tail: String = "", caret: Int? = nil) {
    self.head = head
    self.tentative = tentative
    self.tail = tail
    let length =
      (head as NSString).length + (tentative as NSString).length + (tail as NSString).length
    self.caret = length
    self.caret = clampCaret(caret ?? length)
  }

  /// `head` の終端であり、淡色域の始まり。
  public var headEnd: Int { (head as NSString).length }

  /// 淡色域の終端であり、`tail` の始まり。ここが「淡色が出た後に打った文字」の先頭。
  public var tentativeEnd: Int { headEnd + (tentative as NSString).length }

  /// テキストビューに見えている全文。
  public var text: String { head + tentative + tail }

  public var length: Int { tentativeEnd + (tail as NSString).length }

  /// 淡色域の差し替え。`head` も `tail` も動かない（打っている最中に淡色が伸び縮みしても
  /// 打った文字は 1 文字も動かない。T21 の主目的）。
  ///
  /// 淡色が空から非空に変わるとき（新しい淡色が始まるとき）だけ、先に `head += tail` して
  /// `tail` を空にする。打鍵はその後に喋った音声より前に起きているので、これが時間順。
  ///
  /// caret は
  /// - 全体の末尾なら新しい末尾（淡色の後ろ。次に打つ位置）
  /// - `tail` 内なら同じ文字の上（淡色の伸び縮み分だけずらす）
  /// - `head` 内なら動かさない
  /// `at`は新しい発話の挿入位置。表示中の淡色があれば位置を変えない。
  public mutating func applyTentative(_ text: String, at location: Int? = nil) {
    let wasAtTail = caret >= length
    if tentative.isEmpty, !text.isEmpty {
      if let location {
        beginSpeech(at: location)
      } else if !tail.isEmpty {
        head += tail
        tail = ""
      }
    }
    let previousEnd = tentativeEnd
    let delta = (text as NSString).length - (tentative as NSString).length
    tentative = text
    if wasAtTail {
      caret = length
    } else if caret >= previousEnd {
      caret = clampCaret(caret + delta)
    }
  }

  /// final の到着（T21）。`head += final` として淡色を空にする。**`tail` は動かさない**。
  /// 淡色がその場で通常色に変わるだけで、打った文字は 1 文字も動かない。
  ///
  /// caret は
  /// - `head` の途中なら動かさない
  /// - 淡色の直前（`headEnd`）なら新しい `headEnd`（= 確定した音声の後ろ。意味を保つ）
  /// - `tail` 側なら同じ文字の上（淡色が final に置き換わった分だけずらす）
  /// `at`は淡色を経ない新しい発話の挿入位置。
  public mutating func commitFinal(_ suffix: String, at location: Int? = nil) {
    guard !suffix.isEmpty else { return }
    if tentative.isEmpty, let location { beginSpeech(at: location) }
    let wasBeforeTentative = caret == headEnd
    let previousEnd = tentativeEnd
    let delta = (suffix as NSString).length - (tentative as NSString).length
    let segment = NSRange(location: headEnd, length: suffix.utf16.count)
    trackEdit(NSRange(location: headEnd, length: 0), replacementLength: segment.length, speechChange: true)
    speechSegments.append(segment)
    head += suffix
    tentative = ""
    if wasBeforeTentative {
      caret = headEnd
    } else if caret >= previousEnd {
      caret = clampCaret(caret + delta)
    }
  }

  /// HUD はこの範囲を通常の削除として NSTextView に渡し、標準 Undo にも記録する。
  public var lastSpeechSegmentRange: NSRange? {
    // 手入力の濁点などと結合した文字を、テキストビューがまとめて削除するのを防ぐ。
    guard tentative.isEmpty, let range = speechSegments.last,
      (text as NSString).rangeOfComposedCharacterSequences(for: range) == range else { return nil }
    return range
  }

  @discardableResult
  public mutating func undoLastSpeechSegment() -> Bool {
    guard let range = lastSpeechSegmentRange else { return false }
    return replace(range: range, with: "")
  }

  private mutating func trackEdit(_ range: NSRange, replacementLength: Int, speechChange: Bool) {
    guard range.length > 0 || replacementLength > 0 else { return }
    let delta = replacementLength - range.length
    for index in speechSegments.indices.reversed() {
      let segment = speechSegments[index]
      if NSMaxRange(range) <= segment.location {
        speechSegments[index].location += delta
      } else if speechChange, range.location < NSMaxRange(segment) {
        // 区間内に挿入した音声は必ず先に取り消すため、元の範囲を復元できる。
        speechSegments[index].length += delta
      } else if range.location < NSMaxRange(segment) {
        // 変更した区間を飛ばして、それより前の音声を誤って削除しない。
        speechSegments.removeFirst(index + 1)
        return
      }
    }
  }

  /// `shouldChangeTextIn` の判定。編集可能域 `[0, headEnd]` と `[tentativeEnd, length]` だけ通す。
  /// 淡色域の内部に掛かる範囲は拒否する。
  ///
  /// T15。IME の変換中は未確定文字列（marked text）が caret 位置に置かれ、
  /// 変換のたびに `[caret, caret + markedLength)` が置き換わる。
  /// buffer 側は変換確定まで更新しない（marked text はどの領域にも入っていない）ので、
  /// この範囲に収まる編集だけ追加で許可する。`markedLength` が 0 なら従来どおり。
  ///
  /// ビューとずれた回の範囲が絵文字（サロゲートペア）の途中を指すと、置換で孤立サロゲートが
  /// `U+FFFD` に化ける。その範囲は本文を変えずに拒否する。
  public func canEdit(range: NSRange, markedLength: Int = 0) -> Bool {
    guard range.location >= 0, range.length >= 0 else { return false }
    let end = range.location + range.length
    // 変換中の範囲は marked text を含むビューの位置で、本文の文字境界とは照合できない。
    guard markedLength > 0 else {
      return isEditable(range.location, end)
        && !splitsSurrogatePair(at: range.location) && !splitsSurrogatePair(at: end)
    }
    if isEditable(range.location, end) { return true }
    // marked text の起点は caret だが、ビューが先に動いている場合に備えて
    // 編集可能域の境目も起点として許す。
    for anchor in [caret, headEnd, tentativeEnd, length] {
      if range.location >= anchor, end <= anchor + markedLength { return true }
    }
    return false
  }

  private func isEditable(_ location: Int, _ end: Int) -> Bool {
    // 淡色が無いときは全体がひと続きの編集可能域（`head` と `tail` の境目は見えない）。
    if tentative.isEmpty { return end <= length }
    return end <= headEnd || (location >= tentativeEnd && end <= length)
  }

  /// 位置が上位サロゲートと下位サロゲートの間を指すか。
  private func splitsSurrogatePair(at location: Int) -> Bool {
    let units = text as NSString
    guard location > 0, location < units.length else { return false }
    return UTF16.isLeadSurrogate(units.character(at: location - 1))
      && UTF16.isTrailSurrogate(units.character(at: location))
  }

  /// 打った文字。淡色域の内部なら拒否する。淡色の後ろ（`tail` 側）に打った分は `tail` に入り、
  /// 淡色より前に打った分は `head` に入る（T21。位置と区画が素直に一致する）。
  @discardableResult
  public mutating func insertTyped(_ text: String, at location: Int) -> Bool {
    replace(range: NSRange(location: location, length: 0), with: text)
  }

  /// 選択範囲の置換（削除も含む）。拒否したときは何も変えずに false。
  @discardableResult
  public mutating func replace(range: NSRange, with text: String) -> Bool {
    guard canEdit(range: range) else { return false }
    var committedRange = range
    if range.location >= tentativeEnd { committedRange.location -= tentativeEnd - headEnd }
    let removesSpeech = text.isEmpty && range == lastSpeechSegmentRange
    if removesSpeech { speechSegments.removeLast() }
    trackEdit(committedRange, replacementLength: text.utf16.count, speechChange: removesSpeech)
    if tentative.isEmpty {
      // 淡色が無いので `head` と `tail` は地続き。合流させてから 1 本の文字列として編集する。
      head += tail
      tail = ""
      head = (head as NSString).replacingCharacters(in: range, with: text)
    } else if range.location >= tentativeEnd {
      let local = NSRange(location: range.location - tentativeEnd, length: range.length)
      tail = (tail as NSString).replacingCharacters(in: local, with: text)
    } else {
      head = (head as NSString).replacingCharacters(in: range, with: text)
    }
    caret = range.location + (text as NSString).length
    return true
  }

  public mutating func setCaret(_ location: Int) {
    caret = clampCaret(location)
  }

  /// 新しい発話だけを指定位置へ置く。認識途中の発話は表示位置を変えない。
  private mutating func beginSpeech(at location: Int) {
    let location = clampCaret(location)
    let committed = (head + tail) as NSString
    head = committed.substring(to: location)
    tail = committed.substring(from: location)
  }

  /// caret を編集可能域に丸める。淡色域の内部を指したら**全体の末尾**に寄せる
  /// （T21: `tail` の末尾が次に打つ自然な位置）。絵文字の途中を指したらその先頭に寄せ、
  /// 音声の挿入で絵文字を割らない。
  public func clampCaret(_ location: Int) -> Int {
    let location = editableLocation(location)
    return splitsSurrogatePair(at: location) ? location - 1 : location
  }

  private func editableLocation(_ location: Int) -> Int {
    if location <= 0 { return 0 }
    if location <= headEnd { return location }
    if location >= length { return length }
    if location >= tentativeEnd { return location }
    return length
  }

  /// 選択範囲を編集可能域に収める。淡色域に跨る選択は、掛かっている側だけを残す。
  /// 始点と終点は別々に丸める。始点を絵文字の先頭へ寄せても長さを保つと、終点が選んでいない
  /// 文字へずれるため。終点が絵文字の途中なら後ろへ広げ、選択に絵文字全体を含める。
  public func clampSelection(_ range: NSRange) -> NSRange {
    let start = max(0, range.location)
    let location = clampCaret(start)
    guard range.length > 0 else { return NSRange(location: location, length: 0) }
    let limit = tentative.isEmpty || location > headEnd ? length : headEnd
    // NSNotFound など末尾を越える位置に長さを足すと溢れる。溢れたら区画の終わりで止める。
    let (sum, overflow) = start.addingReportingOverflow(range.length)
    let end = max(location, overflow ? limit : min(sum, limit))
    return NSRange(location: location, length: (splitsSurrogatePair(at: end) ? end + 1 : end) - location)
  }
}

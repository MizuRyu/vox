// DictionaryPass の規則テスト。規則は仕様 05 を参照。
// 表の各行（最長一致、再走査しない、右辺が空、当たらない）と、
// パース（落とす行と 1 始まりの行番号）を固定する。入力は利用者が書く TSV そのままの形で、
// 合成テキストだけを使う。

import Foundation
import Testing
import VoxCore

@Suite("Transcript: 辞書置換")
struct DictionaryTests {
  // MARK: 置換

  @Test("An entry replaces the recognized spelling")
  func anEntryReplacesTheRecognizedSpelling() throws {
    let table = DictionaryTable(contents: "松尾\t末尾")
    #expect(DictionaryPass.apply(to: "配列の松尾を取る", table: table) == "配列の末尾を取る")
  }

  @Test("Every occurrence is replaced")
  func everyOccurrenceIsReplaced() throws {
    let table = DictionaryTable(contents: "松尾\t末尾")
    #expect(DictionaryPass.apply(to: "松尾と松尾", table: table) == "末尾と末尾")
  }

  @Test("An entry replaces at the start and at the end of the text")
  func anEntryReplacesAtTheStartAndAtTheEndOfTheText() throws {
    let table = DictionaryTable(contents: "オルカ\tOrca")
    #expect(DictionaryPass.apply(to: "オルカを開く", table: table) == "Orcaを開く")
    #expect(DictionaryPass.apply(to: "開くのはオルカ", table: table) == "開くのはOrca")
  }

  @Test("カタカナと長音符が前後に続く語の一部は置換しない")
  func katakanaBoundaries() {
    let table = DictionaryTable(contents: "スキル\tskill\nジェミニ\tgemini\nキー\tkey")
    let text = "スキルセット、マイスキル、ジェミニー、キーコード、スキル・キーとジェミニ"
    #expect(DictionaryPass.apply(to: text, table: table) == "スキルセット、マイスキル、ジェミニー、キーコード、skill・keyとgemini")
  }

  @Test("ASCII英数字の連続部分は置換せず、日本語や記号との境界では置換する")
  func asciiBoundaries() {
    let table = DictionaryTable(contents: "ai\tAI\na1\tA1")
    let text = "mail ai2 3ai Xa1 a1Z ai_a1とai"
    #expect(DictionaryPass.apply(to: text, table: table) == "mail ai2 3ai Xa1 a1Z AI_A1とAI")
    #expect(DictionaryPass.apply(to: "ai\u{20DD}ai", table: table) == "ai\u{20DD}AI")
  }

  @Test("漢字、ひらがな、混在表記は語中でも置換する")
  func otherSpellings() {
    let table = DictionaryTable(contents: "松尾\t末尾\nかな\t仮名\nアA\t混在")
    #expect(DictionaryPass.apply(to: "新松尾町とひらかなとカアAB", table: table) == "新末尾町とひら仮名とカ混在B")
  }

  @Test("引用、コード、URLの中と境界をまたぐ辞書項目を保護する", arguments: [true, false])
  func protectedSpans(fillerRemovalEnabled: Bool) {
    let table = DictionaryTable(contents: "松尾\t末尾\n松尾「\t誤り\nなんか\t\nai\tAI")
    let protected = "「松尾『なんか』えっと、、」\"松尾\"`松尾`"
    let code = "``松尾`えっと、、松尾``"
    let urls = "https://example.test/ai?松尾=なんか http://example.test/松尾"
    let text = "松尾\(protected)と\(code)と\(urls) 松尾です"
    let expected = "末尾\(protected)と\(code)と\(urls) 末尾です"
    #expect(DictionaryPass.apply(to: text, table: table) == expected)
    expect(CommittedText.clean(text, dictionary: table, fillerRemovalEnabled: fillerRemovalEnabled,
      completingSentence: true), expected + "。", 0)
  }

  @Test("閉じていない引用・コードは確定差分の末尾まで保護する", arguments: ["「松尾", "``松尾`松尾"])
  func unfinishedSpans(suffix: String) {
    let table = DictionaryTable(contents: "松尾\t末尾")
    let text = "松尾\(suffix)えっと、、です"
    expect(CommittedText.clean(text, dictionary: table, fillerRemovalEnabled: true, completingSentence: true),
      "末尾\(suffix)えっと、、です", 0)
  }

  @Test("保護区間の前後を文末・文頭とみなさず、URLに続く空白の後から変換を再開する")
  func spanContext() {
    let table = DictionaryTable(contents: "松尾\t末尾")
    let text = "確認します「例」はい、あの`値`、https://example.test/松尾\r\n松尾です"
    expect(CommittedText.clean(text, dictionary: table, fillerRemovalEnabled: true, completingSentence: true),
      "確認します「例」はい、あの`値`、https://example.test/松尾\r\n末尾です。", 0)
  }

  // MARK: 最長一致

  /// 書いた順ではなく左辺の長さで決まる（短い行が先に書かれていても長い行が勝つ）。
  @Test("The longest matching entry wins")
  func theLongestMatchingEntryWins() throws {
    let table = DictionaryTable(contents: "松尾\t末尾\n松尾さん\tマツオさん")
    #expect(DictionaryPass.apply(to: "松尾さんと松尾", table: table) == "マツオさんと末尾")
  }

  /// 左辺が重複する行は最初の行だけを採る（後の行はパースで落とす）。
  @Test("The first line wins when the same spelling appears twice")
  func theFirstLineWinsWhenTheSameSpellingAppearsTwice() throws {
    let table = DictionaryTable(contents: "松尾\t末尾\n松尾\t待つ\n")
    #expect(table.entries == [DictionaryEntry(from: "松尾", to: "末尾")])
    #expect(table.skippedLines == [2])
  }

  // MARK: 置換した結果は再走査しない

  @Test("A replacement is not rescanned")
  func aReplacementIsNotRescanned() throws {
    let table = DictionaryTable(contents: "A\tB\nB\tC")
    #expect(DictionaryPass.apply(to: "A", table: table) == "B")
  }

  @Test("An entry that contains its own left side terminates")
  func anEntryThatContainsItsOwnLeftSideTerminates() throws {
    let table = DictionaryTable(contents: "あ\tああ")
    #expect(DictionaryPass.apply(to: "あ", table: table) == "ああ")
  }

  // MARK: 右辺が空（ADR-012 で規則から外した語を利用者が消す）

  @Test("An empty right side deletes the word")
  func anEmptyRightSideDeletesTheWord() throws {
    let table = DictionaryTable(contents: "なんか、\t")
    #expect(DictionaryPass.apply(to: "なんか、それは違う", table: table) == "それは違う")
  }

  /// 辞書自身は畳まない。後段で畳むことは順序の検査で固定している。
  @Test("Deleting a word keeps the commas around it")
  func deletingAWordKeepsTheCommasAroundIt() throws {
    let table = DictionaryTable(contents: "なんか\t")
    #expect(DictionaryPass.apply(to: "これは、なんか、違う", table: table) == "これは、、違う")
  }

  // MARK: 当たらない

  @Test("An empty table keeps the text")
  func anEmptyTableKeepsTheText() throws {
    #expect(DictionaryPass.apply(to: "配列の松尾を取る", table: .empty) == "配列の松尾を取る")
  }

  @Test("A partial match keeps the text")
  func aPartialMatchKeepsTheText() throws {
    let table = DictionaryTable(contents: "松尾\t末尾")
    #expect(DictionaryPass.apply(to: "松の木", table: table) == "松の木")
  }

  /// 左辺が残りの本文より長い回。境界の外を読まない。
  @Test("An entry longer than the remaining text keeps the text")
  func anEntryLongerThanTheRemainingTextKeepsTheText() throws {
    let table = DictionaryTable(contents: "松尾さんです\t末尾です")
    #expect(DictionaryPass.apply(to: "松尾", table: table) == "松尾")
  }

  @Test("Empty text stays empty")
  func emptyTextStaysEmpty() throws {
    #expect(DictionaryPass.apply(to: "", table: DictionaryTable(contents: "あ\tい")) == "")
  }

  // MARK: パース

  @Test("Comments and blank lines are ignored")
  func commentsAndBlankLinesAreIgnored() throws {
    let table = DictionaryTable(contents: "# これは説明\n\n松尾\t末尾\n")
    #expect(table.entries == [DictionaryEntry(from: "松尾", to: "末尾")])
    #expect(table.skippedLines.isEmpty)
  }

  @Test("A line of only spaces is ignored")
  func aLineOfOnlySpacesIsIgnored() throws {
    let table = DictionaryTable(contents: "　 \n松尾\t末尾")
    #expect(table.entries.count == 1)
    #expect(table.skippedLines.isEmpty)
  }

  @Test("A line without A tab is skipped with its line number")
  func aLineWithoutATabIsSkippedWithItsLineNumber() throws {
    let table = DictionaryTable(contents: "松尾\t末尾\n末尾\n")
    #expect(table.entries == [DictionaryEntry(from: "松尾", to: "末尾")])
    #expect(table.skippedLines == [2])
  }

  @Test("A line with three columns is skipped")
  func aLineWithThreeColumnsIsSkipped() throws {
    let table = DictionaryTable(contents: "松尾\t末尾\tおまけ\n")
    #expect(table.entries.isEmpty)
    #expect(table.skippedLines == [1])
  }

  @Test("A line with an empty left side is skipped")
  func aLineWithAnEmptyLeftSideIsSkipped() throws {
    let table = DictionaryTable(contents: "\t末尾\n")
    #expect(table.entries.isEmpty)
    #expect(table.skippedLines == [1])
  }

  /// 行番号はコメントと空行も数えた 1 始まり。利用者が編集する行と一致させる。
  @Test("Line numbers count comments and blank lines")
  func lineNumbersCountCommentsAndBlankLines() throws {
    let table = DictionaryTable(contents: "# 説明\n\n壊れた行\n松尾\t末尾\n")
    #expect(table.entries == [DictionaryEntry(from: "松尾", to: "末尾")])
    #expect(table.skippedLines == [3])
  }

  @Test("A last line without A newline is read")
  func aLastLineWithoutANewlineIsRead() throws {
    let table = DictionaryTable(contents: "松尾\t末尾")
    #expect(table.entries == [DictionaryEntry(from: "松尾", to: "末尾")])
    #expect(table.skippedLines.isEmpty)
  }

  @Test("An empty right side is A valid entry")
  func anEmptyRightSideIsAValidEntry() throws {
    let table = DictionaryTable(contents: "なんか、\t\n")
    #expect(table.entries == [DictionaryEntry(from: "なんか、", to: "")])
    #expect(table.skippedLines.isEmpty)
  }

  /// CRLF で保存されたファイルで、右辺の末尾に見えない改行文字を残さない。
  @Test("Carriage returns are dropped")
  func carriageReturnsAreDropped() throws {
    let table = DictionaryTable(contents: "松尾\t末尾\r\n")
    #expect(table.entries == [DictionaryEntry(from: "松尾", to: "末尾")])
    #expect(table.skippedLines.isEmpty)
  }

  @Test("An empty file has no entries")
  func anEmptyFileHasNoEntries() throws {
    #expect(DictionaryTable(contents: "").entries.isEmpty)
    #expect(DictionaryTable.empty.entries.isEmpty)
    #expect(DictionaryTable.empty.skippedLines.isEmpty)
  }

  // MARK: 順序（辞書 → フィラー除去。ADR-019）

  /// 除去を先に走らせると、`えー` が落ちて `あい` になり辞書の左辺が残らない。
  /// この 1 件が順序を決めている。
  @Test("The dictionary runs before filler removal")
  func theDictionaryRunsBeforeFillerRemoval() throws {
    let table = DictionaryTable(contents: "えーあい\tAI")
    expect(
      CommittedText.clean("えーあいを使う", dictionary: table, fillerRemovalEnabled: true),
      "AIを使う", 0)
  }

  @Test("Filler removal still runs after the dictionary")
  func fillerRemovalStillRunsAfterTheDictionary() throws {
    let table = DictionaryTable(contents: "松尾\t末尾")
    expect(
      CommittedText.clean("えっと、松尾です", dictionary: table, fillerRemovalEnabled: true),
      "末尾です", 1)
  }

  @Test("The dictionary applies while filler removal is off")
  func theDictionaryAppliesWhileFillerRemovalIsOff() throws {
    let table = DictionaryTable(contents: "松尾\t末尾")
    expect(
      CommittedText.clean("えっと、松尾です", dictionary: table, fillerRemovalEnabled: false),
      "えっと、松尾です".replacingOccurrences(of: "松尾", with: "末尾"), 0)
  }

  @Test("辞書で削除した跡の先頭読点と連続読点を整理し、引用直後の読点は残す", arguments: [true, false])
  func dictionaryDeletionCommas(fillerRemovalEnabled: Bool) {
    let table = DictionaryTable(contents: "なんか\t")
    expect(
      CommittedText.clean("なんか、これは、なんか、違う。なんか，「なんか、、」、なんか，確認",
        dictionary: table, fillerRemovalEnabled: fillerRemovalEnabled),
      "これは、違う。「なんか、、」、確認", 0)
  }

  @Test("An empty dictionary leaves filler removal alone")
  func anEmptyDictionaryLeavesFillerRemovalAlone() throws {
    let text = "えっと、開きます。あの、保存します。"
    #expect(
      CommittedText.clean(text, dictionary: .empty, fillerRemovalEnabled: true)
        == FillerPass.remove(from: text))
  }
}

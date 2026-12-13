// 計測・履歴レコードの直列化。

import Foundation
import Testing
import VoxCore

@Suite("Records: JSONL の直列化")
struct SerializationTests {
  @Test("Metrics record always writes twenty two keys")
  func metricsRecordAlwaysWritesTwentyTwoKeys() throws {
    let object = try encodeToObject(sampleMetrics())
    #expect(object.count == 22, "計測 JSONL のキー数が 22 でない: \(object.count)")
    #expect(MetricsRecord.CodingKeys.allCases.count == MetricsRecord.keyCount, "CodingKeys と keyCount が食い違う")
    #expect(object["schema_version"] as? Int == 8, "schema_version が 8 でない")
    for key in [
      "target_activate_ms", "filler_removed_count", "typed_chars", "modifier_wait_ms",
      "pasted_chars", "readback_chars", "pause_commit_count"
    ] {
      #expect(object[key] != nil, "\(key) が無い")
    }
  }

  /// 欠損はキーを落とすのではなく null で出す（M0 からの JSONL 契約）。
  @Test("Metrics record writes null for missing values")
  func metricsRecordWritesNullForMissingValues() throws {
    let object = try encodeToObject(sampleMetrics())
    #expect(object.count == 22, "欠損時にキーが落ちた")
    #expect(
      object["axis_a_ms"] is NSNull && object["error"] is NSNull
        && object["pasted_chars"] is NSNull && object["readback_chars"] is NSNull,
      "欠損値が null になっていない")
  }

  /// T19。挿入の欠落に気づくための長さ。置いた文字数と読み返した文字数がそのまま出る。
  @Test("Metrics record carries paste lengths")
  func metricsRecordCarriesPasteLengths() throws {
    let object = try encodeToObject(sampleMetrics(pastedCharacters: 843, readbackCharacters: 460))
    #expect((object["pasted_chars"] as? Int == 843) && (object["readback_chars"] as? Int == 460), "pasted_chars / readback_chars が出ていない")
  }

  /// ADR-020。1 録音で無音により区切った回数。
  @Test("Metrics record carries pause commit count")
  func metricsRecordCarriesPauseCommitCount() throws {
    let object = try encodeToObject(sampleMetrics(pauseCommitCount: 3))
    #expect(object["pause_commit_count"] as? Int == 3, "pause_commit_count が出ていない")
  }

  /// T15。発話開始の検出が結果より遅れた回の初出遅延は無効なので null にする。
  @Test("Negative first token becomes null")
  func negativeFirstTokenBecomesNull() throws {
    // 発話開始 3000ms が結果 238ms より遅れて検出された回の差。
    let record = sampleMetrics(firstTokenMilliseconds: 238 - 3000)
    #expect(record.firstTokenMilliseconds == nil, "負の first_token_ms が残った")
    let object = try encodeToObject(record)
    #expect(object["first_token_ms"] is NSNull, "負の first_token_ms が null になっていない")
  }

  @Test("History record writes every key including nulls")
  func historyRecordWritesEveryKeyIncludingNulls() throws {
    let record = HistoryRecord(
      at: "2026-09-02T12:00:00+09:00", rawText: "", insertedText: nil, targetApp: nil,
      inserted: false, error: "empty_text", edited: false)
    let object = try encodeToObject(record)
    #expect(object.count == HistoryRecord.CodingKeys.allCases.count, "履歴のキー数が違う: \(object.count)")
    #expect(
      object["schema_version"] as? Int == 1
        && object["error"] as? String == "empty_text"
        && object["inserted"] as? Bool == false
        && object["inserted_text"] is NSNull
        && object["cleaned_text"] is NSNull
        && object["target_app"] is NSNull
        && object["raw_text"] as? String == "",
      "empty_text の行の中身が違う")
  }

  @Test("cleaned_text のない旧履歴を読み込める")
  func legacyHistoryRecord() throws {
    let data = Data(#"{"schema_version":1,"at":"2026-09-02","raw_text":"元","inserted_text":"後","edited":true}"#.utf8)
    let record = try JSONDecoder().decode(HistoryRecord.self, from: data)
    #expect(record.cleanedText == nil)
    #expect(record.rawText == "元" && record.insertedText == "後" && record.edited)
  }

  @Test("History record round trips through JSON")
  func historyRecordRoundTripsThroughJSON() throws {
    let record = HistoryRecord(
      at: "2026-09-02T12:00:00+09:00", rawText: "えっと、テストです", cleanedText: "テストです。", insertedText: "検査です。",
      targetApp: "com.apple.TextEdit", inserted: true, error: nil, edited: true)
    let data = try JSONEncoder().encode(record)
    let decoded = try JSONDecoder().decode(HistoryRecord.self, from: data)
    #expect(
      decoded.rawText == "えっと、テストです"
        && decoded.cleanedText == "テストです。"
        && decoded.insertedText == "検査です。"
        && decoded.targetApp == "com.apple.TextEdit"
        && decoded.inserted
        && decoded.edited
        && decoded.error == nil
        && decoded.at == record.at,
      "履歴の往復で値が変わった")
  }
}

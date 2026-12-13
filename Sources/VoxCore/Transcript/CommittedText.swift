import Foundation

/// 確定差分を「HUD に出して貼り付ける形」に直す。本体（App.swift の clean）と検査が
/// 同じ順序を通るように、順序はここだけに置く。
public enum CommittedText {
  /// why: 辞書 → フィラー除去の順（ADR-019 → ADR-012）。逆順にすると、フィラーと同じ音で
  /// 始まる誤認識（「えーあい」）の頭が先に削られ、利用者が履歴の raw_text で見た左辺が残らない。
  /// 疑問符（ADR-028）はフィラー除去後の文末を見る。
  public static func clean(
    _ delta: String, dictionary: DictionaryTable, fillerRemovalEnabled: Bool, completingSentence: Bool = false
  ) -> FillerRemoval {
    let removal = FillerPass.remove(
      from: DictionaryPass.apply(to: delta, table: dictionary), enabled: fillerRemovalEnabled)
    let source = Array(removal.text)
    let text = ProtectedSpans.transformOutside(source) { range, output in
      let isFinalSegment = range.upperBound == source.count
      let normalized = normalizePunctuation(String(source[range]), atStart: range.lowerBound == 0)
      let marked = QuestionMarkPass.apply(to: normalized, completingSentence: completingSentence && isFinalSegment)
      let result = completingSentence ? SentencePunctuationPass.apply(to: marked, completingEnd: isFinalSegment) : marked
      output.append(contentsOf: result)
    }
    return FillerRemoval(text: String(text), removedCount: removal.removedCount)
  }

  private static func normalizePunctuation(_ text: String, atStart: Bool) -> String {
    let normalized = text.replacingOccurrences(
      of: #"(?<=[?!？！])[ 　]*[。、，]+|[。、，]+(?=[?!？！])|(?<=。)[。、，]+|[、，]+(?=。)|(?<=[、，])[、，]+"#,
      with: "", options: .regularExpression)
    guard atStart else { return normalized }
    return String(normalized.drop(while: { $0 == "、" || $0 == "，" }))
  }
}

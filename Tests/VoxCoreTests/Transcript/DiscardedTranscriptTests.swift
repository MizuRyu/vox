import Testing
import VoxCore

@Suite("直前に破棄した本文")
struct DiscardedTranscriptTests {
  @Test("空白だけの破棄は退避本文を変更せず、非空の破棄は全文を置き換える")
  func keepsLastNonblankTextVerbatim() {
    var discarded = DiscardedTranscript()
    for blank in ["", "　", " \t\r\n"] {
      discarded.remember(blank)
      #expect(discarded.text == nil)
    }
    let transcript = TranscriptBuffer(head: " 甲", tentative: "🟢", tail: "乙\n")
    discarded.remember(transcript.text)
    discarded.remember("\n　")
    #expect(discarded.text == " 甲🟢乙\n")
    discarded.remember("次")
    #expect(discarded.text == "次")
  }
}

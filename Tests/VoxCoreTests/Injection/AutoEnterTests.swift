import Foundation
import Testing
import VoxCore

@Suite("Injection: 自動 Enter")
struct AutoEnterTests {
  /// 検査が共有する「置き換え前 / 計画 / 置き換え後」。
  private func autoEnterFixture() -> (
    before: TextInsertionSnapshot, plan: AutoEnterPlan?, after: TextInsertionSnapshot
  ) {
    let before = TextInsertionSnapshot(value: "前🙂後", selection: NSRange(location: 1, length: 2))
    return (
      before, AutoEnterPlan(before: before, insertedText: "音声"),
      TextInsertionSnapshot(value: "前音声後", selection: NSRange(location: 3, length: 0))
    )
  }

  @Test("auto Enter は入力欄の置き換えを UTF16 で確かめる")
  func autoEnterPlanChecks() {
    let (before, plan, after) = autoEnterFixture()
    #expect(plan?.matches(after) == true, "auto Enter verifies UTF16 selection replacement")
    #expect(
      plan?.matches(before) == false, "clipboard receipt cannot substitute for input value change")
    #expect(
      plan?.matches(.init(value: after.value, selection: NSRange(location: 1, length: 0))) == false,
      "auto Enter rejects moved caret")
    #expect(
      AutoEnterPlan(before: before, insertedText: "") == nil, "auto Enter rejects empty dictation")
    #expect(
      AutoEnterPlan(before: before, insertedText: "🙂") == nil,
      "auto Enter rejects unchanged replacement")
    #expect(
      AutoEnterPlan(
        before: .init(value: "🙂", selection: NSRange(location: 1, length: 0)), insertedText: "a")
        == nil,
      "auto Enter rejects split surrogate selection")
    #expect(
      AutoEnterPlan(
        before: .init(value: "a", selection: NSRange(location: Int.max, length: 1)), insertedText: "b"
      ) == nil,
      "auto Enter rejects overflowing selection")
    #expect(
      AutoEnterPlan(
        before: .init(
          value: String(repeating: "x", count: 65_537), selection: NSRange(location: 0, length: 0)),
        insertedText: "b") == nil,
      "auto Enter bounds input readback")
  }

  @MainActor
  @Test("読み返せる入力欄では各条件で打鍵数と結果が決まる。一致しない時だけ設定が結果を変える")
  func autoEnterGateChecks() async {
    let (before, plan, after) = autoEnterFixture()
    let original = InjectionTarget(processID: 42, focusedElement: .known(1))
    let changed = InjectionTarget(processID: 43, focusedElement: .known(1))
    // 一致した時と拒否された時の結果は「確認できないアプリでも送る」に左右されない。
    for sendWhenUnverified in [false, true] {
      for scenario in [
        "success", "disabled", "unknown", "unsupported", "timeout", "target", "modifier",
        "stalledModifier", "modifierClears", "cancelWhileModifier", "clipboardWhileModifier",
        "targetWhileModifier",
        "cancel", "clipboard", "changedDuringRead", "changedValue", "postFailure", "late", "nil",
        "delayed", "cancelAfterWait", "clipboardDuringRead", "modifierDuringRead"
      ] {
        var reads = 0
        var posts = 0
        var time = 0.0
        let result = await AutoEnterGate.run(
          enabled: scenario != "disabled", sendWhenUnverified: sendWhenUnverified,
          plan: scenario == "unsupported" ? nil : plan,
          original: scenario == "unknown" ? .init(processID: 42, focusedElement: .unknown) : original,
          pastePostedAt: 0,
          probes: .init(
            currentTarget: {
              scenario == "target" || (scenario == "targetWhileModifier" && time > 0)
                || (scenario == "changedDuringRead" && reads > 0) ? changed : original
            },
            modifiersHeld: {
              scenario == "modifier" || scenario == "stalledModifier"
                || ((scenario == "modifierClears" || scenario.hasSuffix("WhileModifier")) && time < 0.3)
                || (scenario == "modifierDuringRead" && reads > 0)
            },
            isCancelled: {
              scenario == "cancel"
                || ((scenario == "cancelAfterWait" || scenario == "cancelWhileModifier") && time > 0)
            },
            clipboardOwned: {
              scenario != "clipboard" && !(scenario == "clipboardDuringRead" && reads > 0)
                && !(scenario == "clipboardWhileModifier" && time > 0)
            },
            readback: {
              reads += 1
              if scenario == "late" { time = 2 }
              if scenario == "nil" { return nil }
              if ["delayed", "cancelAfterWait"].contains(scenario) && time == 0 { return before }
              return scenario == "timeout" || (scenario == "changedValue" && reads > 1) ? before : after
            },
            sameWindow: { true },
            postReturn: {
              posts += 1
              return scenario != "postFailure"
            },
            now: { time }, wait: { if scenario != "stalledModifier" { time += 0.1 } }))
        checkAutoEnterScenario(
          scenario: scenario, sendWhenUnverified: sendWhenUnverified, result: result, posts: posts,
          reads: reads)
      }
    }
    let invalidClock = await AutoEnterGate.run(
      enabled: true, sendWhenUnverified: false, plan: plan, original: original, pastePostedAt: 0,
      probes: .init(
        currentTarget: { original }, modifiersHeld: { false }, isCancelled: { false },
        clipboardOwned: { true }, readback: { after }, sameWindow: { true },
        postReturn: { false }, now: { .nan }, wait: {}))
    #expect(invalidClock == .invalidClock, "verified Enter identifies invalid monotonic clock")
  }

  private func checkAutoEnterScenario(
    scenario: String, sendWhenUnverified: Bool, result: AutoEnterResult, posts: Int, reads: Int
  ) {
    let label = "\(scenario) unverified=\(sendWhenUnverified)"
    // ADR-035。一致しない・読めない入力欄は、設定がオンなら確かめずに送る側と同じ条件で送る。
    let fallsBack =
      sendWhenUnverified
      && ["unknown", "unsupported", "nil", "timeout", "changedValue"].contains(scenario)
    #expect(
      posts
        == (["success", "postFailure", "delayed", "modifierClears"].contains(scenario) || fallsBack
          ? 1 : 0),
      "auto Enter event count: \(label)")
    #expect(
      (result == .posted) == (["success", "delayed", "modifierClears"].contains(scenario)),
      "auto Enter outcome: \(label)")
    #expect(
      (result == .postedUnverified) == fallsBack, "unmatched input follows the setting: \(label)")
    if fallsBack { return }
    if scenario == "unknown" || scenario == "unsupported" || scenario == "nil" {
      #expect(result == .inputUnavailable, "unreadable input reports unavailable input: \(label)")
    } else if scenario == "timeout" || scenario == "late" {
      #expect(result == .timedOut, "expired verification reports timeout: \(label)")
    } else if scenario == "changedValue" {
      #expect(result == .readbackMismatch, "changed final readback reports mismatch: \(label)")
    } else if scenario == "modifier" || scenario == "stalledModifier" {
      #expect(result == .modifiersHeld, "permanent modifier reports modifier rejection: \(label)")
    } else if scenario == "cancelWhileModifier" {
      #expect(result == .cancelled, "cancellation wins while waiting for modifier: \(label)")
    } else if scenario == "clipboardWhileModifier" {
      #expect(result == .clipboardChanged, "clipboard change wins while waiting for modifier: \(label)")
    } else if scenario == "targetWhileModifier" {
      #expect(result == .targetChanged, "target change wins while waiting for modifier: \(label)")
    }
    if scenario == "disabled" {
      #expect(reads == 0, "disabled auto Enter reads no input contents")
    }
  }

  @Test("安全でない入力欄は読まない")
  func inputSubroleChecks() {
    #expect(
      InputSubroleState.missing.allowsTextInspection, "ordinary text fields may omit AXSubrole")
    #expect(
      InputSubroleState.named("AXUnknown").allowsTextInspection, "ordinary subrole permits readback")
    #expect(
      !InputSubroleState.named("AXSecureTextField").allowsTextInspection,
      "secure text fields are never read")
    #expect(
      !InputSubroleState.failed.allowsTextInspection, "AX communication failure remains a rejection")
    #expect(
      !AutoEnterResult.postedUnverified.isVerifiedInsertion,
      "unverified Return is not verified insertion")
    #expect(
      AutoEnterResult.posted.isVerifiedInsertion,
      "readback-verified Return records verified insertion")
  }

  @MainActor
  @Test("貼り付け直後の Enter は単調時計の窓の中で打つ")
  func unverifiedClockChecks() async {
    // 呼び出し側は ms で測った post 時刻を秒に直して渡す。尺度が食い違えば窓がずれる。
    #expect(
      abs(VoxMonotonicClock.nowMilliseconds() / 1_000 - VoxMonotonicClock.nowSeconds()) < 0.1,
      "production monotonic clock reports one scale in milliseconds and seconds")
    let invalidClock = await AutoEnterGate.run(
      enabled: true, sendWhenUnverified: true, plan: nil,
      original: .init(processID: 12, focusedElement: .unknown), pastePostedAt: 1,
      probes: .init(
        currentTarget: { .init(processID: 12, focusedElement: .unknown) },
        modifiersHeld: { false }, isCancelled: { false }, clipboardOwned: { true },
        readback: { nil }, sameWindow: { true },
        postReturn: { false }, now: { .nan }, wait: {}))
    #expect(invalidClock == .invalidClock, "unverified Enter identifies invalid monotonic clock")
  }

  @MainActor
  @Test("読み返せない入力欄では不正な時計より先に取り消しを見る")
  func unverifiedCancelledBeforeInvalidClock() async {
    let result = await AutoEnterGate.run(
      enabled: true, sendWhenUnverified: true, plan: nil,
      original: .init(processID: 12, focusedElement: .unknown), pastePostedAt: .nan,
      probes: .init(
        currentTarget: { .init(processID: 12, focusedElement: .unknown) },
        modifiersHeld: { false }, isCancelled: { true }, clipboardOwned: { true },
        readback: { nil }, sameWindow: { true },
        postReturn: { false }, now: { .nan }, wait: {}))
    #expect(result == .cancelled, "cancellation wins even when the input cannot be read back")
  }

  @MainActor
  @Test("読み返せない入力欄では設定が送るかを決める")
  func unverifiedScenarioChecks() async {
    for sendWhenUnverified in [true, false] {
      for scenario in [
        "normal", "knownFocus", "wrongWindow", "noWindow", "wrongPID", "knownFocusChanged",
        "modifiers", "stalledModifier", "modifierClears", "windowWhileModifier",
        "cancelWhileModifier", "clipboardWhileModifier",
        "cancel", "clipboard", "windowAfterWait", "cancelAfterWait", "eventFailure", "late"
      ] {
        let original = InjectionTarget(
          processID: 12, focusedElement: scenario.hasPrefix("known") ? .known(1) : .unknown)
        var time = 0.1
        var postedAt: Double?
        var posts = 0
        let result = await AutoEnterGate.run(
          enabled: true, sendWhenUnverified: sendWhenUnverified, plan: nil, original: original,
          pastePostedAt: scenario == "late" ? -5 : 0,
          probes: .init(
            currentTarget: {
              .init(
                processID: scenario == "wrongPID" ? 99 : 12,
                focusedElement: scenario == "knownFocusChanged" ? .known(2) : original.focusedElement)
            },
            modifiersHeld: {
              scenario == "modifiers" || scenario == "stalledModifier"
                || (scenario.hasSuffix("WhileModifier") && time < 0.4)
                || (scenario == "modifierClears" && time < 0.3)
            },
            isCancelled: {
              scenario == "cancel" || (scenario == "cancelAfterWait" && time >= 0.5)
                || (scenario == "cancelWhileModifier" && time >= 0.2)
            },
            clipboardOwned: {
              scenario != "clipboard" && !(scenario == "clipboardWhileModifier" && time >= 0.2)
            },
            readback: { nil },
            sameWindow: {
              !["wrongWindow", "noWindow"].contains(scenario)
                && !(scenario == "windowAfterWait" && time >= 0.5)
                && !(scenario == "windowWhileModifier" && time >= 0.2)
            },
            postReturn: {
              posts += 1
              postedAt = time
              return scenario != "eventFailure"
            },
            now: { time }, wait: { if scenario != "stalledModifier" { time += 0.1 } }))
        if sendWhenUnverified {
          checkUnverifiedScenario(
            scenario: scenario, result: result, posts: posts, postedAt: postedAt)
        } else {
          #expect(result == .unverifiable, "unreadable input sends nothing by default: \(scenario)")
          #expect(posts == 0, "unreadable input posts no Return by default: \(scenario)")
        }
      }
    }
  }

  private func checkUnverifiedScenario(
    scenario: String, result: AutoEnterResult, posts: Int, postedAt: Double?
  ) {
    let shouldPost = ["normal", "knownFocus", "modifierClears", "eventFailure"].contains(scenario)
    #expect(posts == (shouldPost ? 1 : 0), "unverified Enter event count: \(scenario)")
    #expect(
      (result == .postedUnverified) == ["normal", "knownFocus", "modifierClears"].contains(scenario),
      "unverified Enter result: \(scenario)")
    if scenario == "late" {
      #expect(result == .timedOut, "unverified expired paste reports timeout")
    } else if scenario == "modifiers" || scenario == "stalledModifier" {
      #expect(result == .modifiersHeld, "unverified permanent modifier reports modifier rejection")
    } else if scenario == "windowWhileModifier" {
      #expect(
        result == .windowUnverified, "unverified window change wins while waiting for modifier")
    } else if scenario == "cancelWhileModifier" {
      #expect(result == .cancelled, "unverified cancellation wins while waiting for modifier")
    } else if scenario == "clipboardWhileModifier" {
      #expect(
        result == .clipboardChanged, "unverified clipboard change wins while waiting for modifier")
    }
    if let postedAt { #expect(postedAt >= 0.5, "unverified Enter waits after paste: \(scenario)") }
  }

  @MainActor
  @Test("ターミナルは画面を読めても読み返しで確かめず、読み返せないアプリと同じ扱いにする")
  func terminalsTakeTheUnverifiedPath() async {
    let (_, plan, _) = autoEnterFixture()
    // ターミナルの画面全体が返る。貼った本文との一致は取れない。
    let screen = TextInsertionSnapshot(value: "$ ls\nfile\n$ 音声", selection: NSRange(location: 0, length: 0))
    let original = InjectionTarget(processID: 1, focusedElement: .known(1))
    func run(sendWhenUnverified: Bool) async -> (AutoEnterResult, Int) {
      var posts = 0
      var time = 0.0
      let result = await AutoEnterGate.run(
        enabled: true, sendWhenUnverified: sendWhenUnverified, readsBack: false, plan: plan,
        original: original, pastePostedAt: 0,
        probes: .init(
          currentTarget: { original }, modifiersHeld: { false }, isCancelled: { false },
          clipboardOwned: { true }, readback: { screen }, sameWindow: { true },
          postReturn: { posts += 1; return true }, now: { time }, wait: { time += 0.1 }))
      return (result, posts)
    }
    let (off, offPosts) = await run(sendWhenUnverified: false)
    #expect(off == .unverifiable && offPosts == 0, "設定オフのターミナルで Enter を送った: \(off)")
    let (on, onPosts) = await run(sendWhenUnverified: true)
    #expect(on == .postedUnverified && onPosts == 1, "設定オンのターミナルで Enter が送られない: \(on)")
  }

  @MainActor
  @Test("読めても一致しない入力欄は、読めない入力欄より送られにくくならない")
  func unmatchedReadbackFollowsTheSetting() async {
    let (before, plan, _) = autoEnterFixture()
    // 貼った本文を組み替えて入れる入力欄。値は変わるが「元の値 + 貼った本文」にはならない。
    let rewritten = TextInsertionSnapshot(value: "前 音声 後", selection: NSRange(location: 5, length: 0))
    let original = InjectionTarget(processID: 1, focusedElement: .known(1))
    func run(
      sendWhenUnverified: Bool, sameWindow: Bool = true
    ) async -> (result: AutoEnterResult, postedAt: Double?) {
      var time = 0.1
      var postedAt: Double?
      let result = await AutoEnterGate.run(
        enabled: true, sendWhenUnverified: sendWhenUnverified, plan: plan, original: original,
        pastePostedAt: 0,
        probes: .init(
          currentTarget: { original }, modifiersHeld: { false }, isCancelled: { false },
          clipboardOwned: { true }, readback: { time < 0.2 ? before : rewritten },
          sameWindow: { sameWindow },
          postReturn: { postedAt = time; return true }, now: { time }, wait: { time += 0.1 }))
      return (result, postedAt)
    }
    let off = await run(sendWhenUnverified: false)
    #expect(off.result == .timedOut && off.postedAt == nil, "設定オフで一致しないのに送った: \(off)")
    let on = await run(sendWhenUnverified: true)
    #expect(on.result == .postedUnverified, "設定オンで一致しない入力欄に送られない: \(on)")
    #expect((on.postedAt ?? 0) >= 0.5, "一致を確かめずに送るのに貼り付けから待っていない: \(on)")
    let otherWindow = await run(sendWhenUnverified: true, sameWindow: false)
    #expect(
      otherWindow.result == .windowUnverified && otherWindow.postedAt == nil,
      "ウィンドウが変わったのに確かめずに送った: \(otherWindow)")
  }

  @Test("ターミナル5種は識別子の大文字小文字にかかわらず読み返さない")
  func readsBackFollowsTheTerminalTable() {
    #expect(!AutoEnterGate.readsBack(bundleIdentifier: "com.mitchellh.ghostty"))
    #expect(!AutoEnterGate.readsBack(bundleIdentifier: "com.apple.Terminal"))
    #expect(!AutoEnterGate.readsBack(bundleIdentifier: "com.cmuxterm.app"))
    #expect(!AutoEnterGate.readsBack(bundleIdentifier: "com.googlecode.iterm2"))
    #expect(!AutoEnterGate.readsBack(bundleIdentifier: "dev.warp.Warp-Stable"))
    #expect(AutoEnterGate.readsBack(bundleIdentifier: "com.example.editor"))
    #expect(AutoEnterGate.readsBack(bundleIdentifier: nil))
  }
}

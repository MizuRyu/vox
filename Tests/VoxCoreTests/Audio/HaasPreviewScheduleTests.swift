import Testing
import VoxCore

struct HaasPreviewScheduleTests {
  @Test("文字表示中は発話終端後だけ200msで確認し、発話再開で500msに戻る")
  func silenceIntervalAndCooldown() {
    var schedule = HaasPreviewSchedule(startMilliseconds: 0)
    schedule.finishUpdate(at: 100, hasPreview: true, speechEnded: true)
    let silent = [199, 200].filter { schedule.beginUpdate(at: Double($0), hasPreview: true) }
    #expect(silent == [200])
    schedule.finishUpdate(at: 410, hasPreview: true, speechEnded: true)
    let delayed = [410, 609, 610].filter { schedule.beginUpdate(at: Double($0), hasPreview: true) }
    #expect(delayed == [610])
    schedule.finishUpdate(at: 650, hasPreview: true, speechEnded: false)
    let resumed = [810, 1109, 1110].filter { schedule.beginUpdate(at: Double($0), hasPreview: true) }
    #expect(resumed == [1110])
  }

  @Test("空の結果が続く間は200ms、文字が出た直後からは500msごとに更新する")
  func previewIntervals() {
    var schedule = HaasPreviewSchedule(startMilliseconds: 1000)
    let empty = [1199, 1200, 1399, 1400].filter {
      schedule.beginUpdate(at: Double($0), hasPreview: false)
    }
    let visible = [1600, 1899, 1900].filter {
      schedule.beginUpdate(at: Double($0), hasPreview: true)
    }
    #expect(empty == [1200, 1400])
    #expect(visible == [1900])
  }

  @Test("確定は周期を待たず、次の区間の初回は確定処理の開始から200msで更新する")
  func firstPreviewAfterCommit() {
    var schedule = HaasPreviewSchedule(startMilliseconds: 0)
    let preview = schedule.beginUpdate(at: 200, hasPreview: false)
    let commit = schedule.beginUpdate(at: 250, hasPreview: true, force: true)
    let next = [449, 450].filter { schedule.beginUpdate(at: Double($0), hasPreview: false) }
    #expect(preview && commit)
    #expect(next == [450])
  }

  @Test("推論が更新周期を超えたら完了時刻から次の周期を待つ")
  func cooldownAfterSlowInference() {
    var schedule = HaasPreviewSchedule(startMilliseconds: 0)
    let started = schedule.beginUpdate(at: 200, hasPreview: false)
    schedule.finishUpdate(at: 450, hasPreview: false)
    let next = [450, 649, 650].filter { schedule.beginUpdate(at: Double($0), hasPreview: false) }
    #expect(started)
    #expect(next == [650])
  }
}

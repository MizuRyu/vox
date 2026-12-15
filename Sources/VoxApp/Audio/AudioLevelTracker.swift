import Foundation
import VoxCore

/// 発話開始の検出（`speech_onset_ms`）、無音の判定（ADR-020）と HUD の波形用のレベル。
/// tap（オーディオスレッド）から書き、MainActor から読むので排他する。
final class AudioLevelTracker: @unchecked Sendable {
  private let lock = NSLock()
  private var floorStartMilliseconds: Double?
  private var floorSum = 0.0
  private var floorCount = 0
  private var noiseFloor: Double?
  private var _onsetMilliseconds: Double?
  private var _lastSpeechMilliseconds: Double?
  private var _level = 0.0
  private var _firstBufferMilliseconds: Double?
  private var signal = InputSignalWatch()

  static let floorWindowMilliseconds = 300.0
  static let onsetMultiplier = 4.0
  static let minimumFloor = 1e-4

  var onsetMilliseconds: Double? { lock.withLock { _onsetMilliseconds } }
  /// 最後に発話レベル（発話開始と同じしきい値）を超えた時刻。
  var lastSpeechMilliseconds: Double? { lock.withLock { _lastSpeechMilliseconds } }
  var level: Double { lock.withLock { _level } }
  /// 最初のバッファを受け取った時刻。マイクが実際に音を渡し始めた時刻として使う（ADR-026）。
  var firstBufferMilliseconds: Double? { lock.withLock { _firstBufferMilliseconds } }

  func inputSignal(atMilliseconds now: Double, since start: Double) -> InputSignal {
    lock.withLock { signal.state(atMilliseconds: now, since: start) }
  }

  func reset() {
    lock.withLock {
      floorStartMilliseconds = nil
      floorSum = 0
      floorCount = 0
      noiseFloor = nil
      _onsetMilliseconds = nil
      _lastSpeechMilliseconds = nil
      _level = 0
      _firstBufferMilliseconds = nil
    }
  }

  func accept(rms: Double, atMilliseconds now: Double) {
    lock.withLock {
      _level = rms
      signal.accept(level: rms, atMilliseconds: now)
      if _firstBufferMilliseconds == nil { _firstBufferMilliseconds = now }
      let start = floorStartMilliseconds ?? now
      floorStartMilliseconds = start
      if noiseFloor == nil {
        if now - start < Self.floorWindowMilliseconds {
          floorSum += rms
          floorCount += 1
          return
        }
        let mean = floorCount > 0 ? floorSum / Double(floorCount) : 0
        noiseFloor = max(mean, Self.minimumFloor)
      }
      guard let floor = noiseFloor, rms > floor * Self.onsetMultiplier else { return }
      _lastSpeechMilliseconds = now
      if _onsetMilliseconds == nil {
        _onsetMilliseconds = now
      }
    }
  }
}

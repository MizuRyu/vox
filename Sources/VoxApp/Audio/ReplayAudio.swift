import AVFoundation
import VoxCore

extension ReplayAudio {
  private static let format = AVAudioFormat(
    commonFormat: .pcmFormatInt16, sampleRate: Double(HaasAudioWindow.sampleRate), channels: 1, interleaved: false)

  mutating func capture(_ input: AVAudioPCMBuffer, converter: BufferConverter) {
    guard !isDiscarded, input.frameLength > 0 else { return }
    // Apple の入力形式は端末によって異なる。変換失敗は通常の録音に影響させない。
    guard let format = Self.format, let buffer = try? converter.convertBuffer(input, to: format),
      let samples = buffer.int16ChannelData?[0] else {
      discard()
      return
    }
    append(UnsafeRawBufferPointer(start: samples, count: Int(buffer.frameLength) * MemoryLayout<Int16>.size))
  }

  static func buffer(_ pcm: Data, for format: AVAudioFormat) throws -> AVAudioPCMBuffer {
    guard !pcm.isEmpty, pcm.count <= maximumBytes, pcm.count.isMultiple(of: MemoryLayout<Int16>.size) else {
      throw SpeechLaneError.noCompatibleAudioFormat
    }
    let frames = AVAudioFrameCount(pcm.count / MemoryLayout<Int16>.size)
    guard let input = Self.format, let buffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: frames),
      let samples = buffer.int16ChannelData?[0] else { throw SpeechLaneError.noCompatibleAudioFormat }
    buffer.frameLength = frames
    pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples, count: pcm.count))
    return try BufferConverter().convertBuffer(buffer, to: format)
  }
}

import Foundation
import Testing
import VoxCore

@Suite("Resident: 実行ファイル整合性の判定")
struct ExecutableIntegrityTests {
  private let baseline = ExecutableFileIdentity(
    device: 1, inode: 100, size: 4_096, modified: .init(seconds: 1_700_000_000, nanoseconds: 250))

  @Test("変化が無ければ基準更新なしで有効を返す")
  func unchangedExecutableStaysValid() {
    let result = ExecutableIntegrityPolicy.evaluate(
      initialFile: baseline, currentFile: .present(baseline),
      initialCodeSignature: .valid, currentCodeSignature: .valid)
    #expect(result == .valid(updatedBaseline: nil))
  }

  @Test("実行ファイルが消えたら executableMissing を返す")
  func missingExecutableIsDetected() {
    let result = ExecutableIntegrityPolicy.evaluate(
      initialFile: baseline, currentFile: .missing,
      initialCodeSignature: .valid, currentCodeSignature: .valid)
    #expect(result == .invalidated(.executableMissing))
  }

  @Test("stat の一時エラーや内容照合不能では誤終了せず deferred を返す")
  func transientErrorsDeferWithoutInvalidating() {
    let statError = ExecutableIntegrityPolicy.evaluate(
      initialFile: baseline, currentFile: .error(EACCES),
      initialCodeSignature: .valid, currentCodeSignature: .valid)
    #expect(statError == .deferred)

    let touched = ExecutableFileIdentity(
      device: baseline.device, inode: baseline.inode, size: baseline.size,
      modified: .init(seconds: 1_700_000_001, nanoseconds: 250))
    let digestError = ExecutableIntegrityPolicy.evaluate(
      initialFile: baseline, currentFile: .present(touched),
      initialCodeSignature: .valid, currentCodeSignature: .valid, contentMatchesBaseline: nil)
    #expect(digestError == .deferred)
  }

  @Test("署名済みで内容一致の置換・mtime 変更だけ基準を更新し、内容不一致なら失効する")
  func signedProcessRequiresMatchingContentToUpdateBaseline() {
    let touched = ExecutableFileIdentity(
      device: baseline.device, inode: baseline.inode, size: baseline.size,
      modified: .init(seconds: 1_700_000_001, nanoseconds: 250))
    let identical = ExecutableIntegrityPolicy.evaluate(
      initialFile: baseline, currentFile: .present(touched),
      initialCodeSignature: .valid, currentCodeSignature: .valid, contentMatchesBaseline: true)
    #expect(identical == .valid(updatedBaseline: touched))

    let modifiedContent = ExecutableIntegrityPolicy.evaluate(
      initialFile: baseline, currentFile: .present(touched),
      initialCodeSignature: .valid, currentCodeSignature: .valid, contentMatchesBaseline: false)
    #expect(modifiedContent == .invalidated(.executableChanged))
  }

  @Test("未署名プロセスでは device・inode・size・mtime の変化を executableChanged とみなす")
  func unsignedProcessTreatsFileAttributeChangesAsInvalid() {
    let variants: [ExecutableFileIdentity] = [
      .init(device: 2, inode: baseline.inode, size: baseline.size, modified: baseline.modified),
      .init(device: baseline.device, inode: 101, size: baseline.size, modified: baseline.modified),
      .init(device: baseline.device, inode: baseline.inode, size: 4_097, modified: baseline.modified),
      .init(
        device: baseline.device, inode: baseline.inode, size: baseline.size,
        modified: .init(seconds: 1_700_000_001, nanoseconds: 250)),
      .init(
        device: baseline.device, inode: baseline.inode, size: baseline.size,
        modified: .init(seconds: 1_700_000_000, nanoseconds: 251))
    ]
    for candidate in variants {
      let result = ExecutableIntegrityPolicy.evaluate(
        initialFile: baseline, currentFile: .present(candidate),
        initialCodeSignature: .unsigned, currentCodeSignature: .unsigned)
      #expect(result == .invalidated(.executableChanged))
    }
  }

  @Test("動的コード署名が invalid なら初回から codeSignatureInvalid を返す")
  func invalidCodeSignatureIsRejectedEvenInitially() {
    let initialMismatch = ExecutableIntegrityPolicy.evaluate(
      initialFile: baseline, currentFile: .present(baseline),
      initialCodeSignature: .invalid(-67034), currentCodeSignature: .invalid(-67034))
    #expect(initialMismatch == .invalidated(.codeSignatureInvalid(-67034)))

    let unsignedRun = ExecutableIntegrityPolicy.evaluate(
      initialFile: baseline, currentFile: .present(baseline),
      initialCodeSignature: .unsigned, currentCodeSignature: .unsigned)
    #expect(unsignedRun == .valid(updatedBaseline: nil))
  }

  @Test("ファイル差し替えと署名失効が同時に起きたら codeSignatureInvalid を返す")
  func codeSignatureInvalidTakesPrecedence() {
    let replaced = ExecutableFileIdentity(
      device: baseline.device, inode: 200, size: baseline.size, modified: baseline.modified)
    let result = ExecutableIntegrityPolicy.evaluate(
      initialFile: baseline, currentFile: .present(replaced),
      initialCodeSignature: .valid, currentCodeSignature: .invalid(-67034))
    #expect(result == .invalidated(.codeSignatureInvalid(-67034)))
  }
}

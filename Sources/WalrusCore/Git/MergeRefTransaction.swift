import Foundation

/// A prepared update-ref transaction keeps Git's own ref locks across the checkout write.
/// Updating through HEAD locks its symbolic target as well. The caller checks that target
/// under the lock before allowing either the checkout write or the commit.
final class MergeRefTransaction {
  private let process = Process()
  private let input = Pipe()
  private let output = Pipe()
  private let exited = DispatchSemaphore(value: 0)
  private let errors: FileHandle
  private var closed = false

  init(repo: String, reason: String, scratch: String) throws {
    // A reference-transaction hook can write arbitrary stderr without blocking the protocol.
    let log = scratch + "/ref-errors"
    let fd = open(log, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw GitError("Couldn't open the Git transaction log.") }
    errors = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    unlink(log)
    guard let git = Shell.which("git"),
      fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0
    else { throw GitError("Couldn't open the Git ref transaction.") }
    process.executableURL = URL(fileURLWithPath: git)
    process.arguments = ["-C", repo, "update-ref", "-m", reason, "--stdin", "-z"]
    process.environment = Shell.repositoryNeutral()
    process.standardInput = input
    process.standardOutput = output
    process.standardError = errors
    process.terminationHandler = { [exited] _ in exited.signal() }
    try process.run()
  }

  func prepare(ref: String, old: String, new: String, verifyingHead: String?) throws {
    var commands = ["start", "update " + ref, new, old]
    if let verifyingHead { commands += ["verify HEAD", verifyingHead] }
    try exchange(commands + ["prepare"], expecting: "start: ok\nprepare: ok\n")
  }

  func commit() throws {
    try exchange(["commit"], expecting: "commit: ok\n")
  }

  /// EOF after an explicit start aborts an uncommitted transaction and releases its locks.
  func close() {
    guard !closed else { return }
    closed = true
    defer {
      try? output.fileHandleForReading.close()
      try? errors.close()
    }
    try? input.fileHandleForWriting.close()
    if exited.wait(timeout: .now() + 5) == .timedOut, process.isRunning {
      process.terminate()
      if exited.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
      }
    }
  }

  private func exchange(_ commands: [String], expecting reply: String) throws {
    try input.fileHandleForWriting.write(contentsOf: Data((commands.joined(separator: "\0") + "\0").utf8))
    let expected = Array(reply.utf8)
    var received: [UInt8] = []
    var fd = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
    let deadline = ProcessInfo.processInfo.systemUptime + 30
    while received.count < expected.count {
      let ms = Int32(max(0, (deadline - ProcessInfo.processInfo.systemUptime) * 1000))
      let ready = poll(&fd, 1, ms)
      if ready < 0, errno == EINTR { continue }
      guard ready > 0 else { throw GitError("Timed out waiting for Git's ref transaction.") }
      var buffer = [UInt8](repeating: 0, count: expected.count - received.count)
      let count = read(fd.fd, &buffer, buffer.count)
      if count < 0, errno == EINTR { continue }
      guard count > 0 else {
        try errors.seek(toOffset: 0)
        let detail = String(decoding: try errors.read(upToCount: 4096) ?? Data(), as: UTF8.self)
        throw GitError(detail.isEmpty ? "Git closed the ref transaction." : detail)
      }
      received.append(contentsOf: buffer.prefix(count))
    }
    guard received == expected else { throw GitError("Unexpected response from Git's ref transaction.") }
  }
}

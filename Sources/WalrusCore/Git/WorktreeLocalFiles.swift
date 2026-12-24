import Foundation

extension Git {
  /// Ignored files aren't saved by recovery commits. Only compare local files during
  /// removal, never during sidebar scans. Any uncertainty keeps a bulk candidate out.
  package static func localFileWarning(_ path: String, main: String? = nil) -> String? {
    var inventory = RemovalInventory()
    do { try inventory.walk(path) } catch { return error.message }
    return localFileWarning(path, main: main, inventory: inventory)
  }

  static func localFileWarning(_ path: String, main: String?, inventory: RemovalInventory) -> String? {
    let unknown = "Couldn't verify ignored local files."
    guard let main = main ?? mainWorktreePath(path), !inventory.tooManyCandidates,
      let ignored = try? ignoredOutputs(path, inventory) else { return unknown }
    let excluded = ignored.map { ":(exclude,literal)\($0)" }
    let config = volumeIgnoresCase(path) ? [] : ["-c", "core.ignorecase=false"]
    let listing = Shell.runBounded(["git"] + config + ["--no-optional-locks", "-c", "core.fsmonitor=false",
      "-c", "core.untrackedCache=false", "ls-files",
      "-z", "--others", "--ignored", "--exclude-standard", "--"] + excluded,
      cwd: path, timeout: 5, maxStdoutBytes: 128 * 1024)
    guard listing.ok, listing.stderr.isEmpty, !listing.truncated, !listing.stdout.contains("\u{fffd}") else {
      return unknown
    }
    // Even in a wholly ignored build folder, a key or database may be irreplaceable.
    let sensitive = inventory.sensitive.filter { file in ignored.contains { file.hasPrefix($0 + "/") } }
    // Git can still print a nested repository as "Dep/" under an excluded
    // directory. The physical inventory verifies those repositories separately.
    let names = sensitive + listing.stdout.split(separator: "\0").map(String.init).filter { name in
      !(name.hasSuffix("/") && ignored.contains { name.hasPrefix($0 + "/") })
    }
    let source = canonicalPath(path), destination = canonicalPath(main)
    var budget = 8 * 1024 * 1024
    var local: [String] = []
    for file in names.prefix(256) {
      if (file as NSString).lastPathComponent == ".DS_Store" { continue }
      if !sameLocalFile(source + "/" + file, destination + "/" + file, budget: &budget) {
        local.append(file.debugDescription)
      }
    }
    if names.count > 256 { local.append(unknown) }
    guard !local.isEmpty else { return nil }
    let extra = local.count > 12 ? " and \(local.count - 12) more" : ""
    return "Ignored files without a verified identical copy in the main checkout: "
      + local.prefix(12).joined(separator: ", ") + extra
  }

  /// Don't follow even an intermediate link, block on a FIFO, or read an unbounded database.
  private static func sameLocalFile(_ lhs: String, _ rhs: String, budget: inout Int) -> Bool {
    let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY
    let a = open(lhs, flags)
    guard a >= 0 else { return false }
    defer { close(a) }
    let b = open(rhs, flags)
    guard b >= 0 else { return false }
    defer { close(b) }
    var left = stat(), right = stat()
    guard fstat(a, &left) == 0, fstat(b, &right) == 0,
      left.st_mode & S_IFMT == S_IFREG, right.st_mode & S_IFMT == S_IFREG,
      left.st_size == right.st_size, left.st_size <= budget else { return false }
    let size = Int(left.st_size)
    budget -= size
    func contents(_ fd: Int32) throws -> Data {
      try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: size + 1) ?? Data()
    }
    guard let data = try? contents(a), data.count == size else { return false }
    return (try? contents(b)) == data
  }
}

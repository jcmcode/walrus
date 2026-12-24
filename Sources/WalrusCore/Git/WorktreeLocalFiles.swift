import CryptoKit
import Foundation

extension Git {
  /// Ignored files aren't saved by recovery commits. Only compare local files during
  /// removal, never during sidebar scans. Any uncertainty keeps a bulk candidate out.
  package static func localFileWarning(_ path: String, main: String? = nil, skills: SkillStore? = nil) -> String? {
    do throws(GitError) {
      let common = try checked(g(path, ["rev-parse", "--path-format=absolute", "--git-common-dir"]))
      let hold = try holdSkills(path, common: common, skills)
      hold?.release()
      return localFileWarning(path, main: main, inventory: try inspectRemoval(path, exempt: hold?.placed ?? []))
    } catch { return error.message }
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
      cwd: path, timeout: 5, maxStdoutBytes: 128 * 1024 + inventory.exempt.reduce(0) { $0 + $1.utf8.count + 1 })
    guard listing.ok, listing.stderr.isEmpty, !listing.truncated, !listing.stdout.contains("\u{fffd}") else {
      return unknown
    }
    // Even in a wholly ignored build folder, a key or database may be irreplaceable.
    let sensitive = inventory.sensitive.filter { file in ignored.contains { file.hasPrefix($0 + "/") } }
    // Git can still print a nested repository as "Dep/" under an excluded
    // directory. The physical inventory verifies those repositories separately.
    let names = sensitive + listing.stdout.split(separator: "\0").map(String.init).filter { name in
      !inventory.exempt.contains(name) && !(name.hasSuffix("/") && ignored.contains { name.hasPrefix($0 + "/") })
    }
    let source = canonicalPath(path), destination = canonicalPath(main)
    var budget = 8 * 1024 * 1024
    var local: [String] = []
    for file in names.prefix(256) {
      if (file as NSString).lastPathComponent == ".DS_Store" { continue }
      if file.hasSuffix(".build/build.db"), isBuildDatabase(source + "/" + file) { continue }
      if file.hasSuffix("/certifi/cacert.pem"), installedCertificate(source, file, budget: &budget) { continue }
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

  /// SwiftPM's llbuild database is disposable. A name alone is insufficient
  /// evidence for deleting another database, even inside an ignored .build.
  private static func isBuildDatabase(_ file: String) -> Bool {
    let dir = (file as NSString).deletingLastPathComponent
    var info = stat()
    guard (dir as NSString).lastPathComponent == ".build", entryExists(dir + "/workspace-state.json"),
      lstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      !entryExists(file + "-wal"), !entryExists(file + "-journal") else { return false }
    do {
      let db = try SQLiteFile(file, readOnly: true)
      var tables = [String]()
      try db.run("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name LIMIT 4") { tables.append($0.text(0)) }
      guard tables == ["info", "key_names", "rule_results"] else { return false }
      try db.run("SELECT client_version, iteration FROM info LIMIT 0")
      try db.run("SELECT signature, built_at, computed_at, dependencies FROM rule_results LIMIT 0")
      return true
    } catch { return false }
  }

  /// A default venv installs pip's CA bundle. Exempt only the exact bytes
  /// recorded by its wheel. A locally edited certificate still needs review.
  private static func installedCertificate(_ root: String, _ file: String, budget: inout Int) -> Bool {
    let parts = file.split(separator: "/")
    guard let venv = parts.lastIndex(of: ".venv"), let site = parts.lastIndex(of: "site-packages"),
      site > venv, site < parts.count - 1 else { return false }
    let name = parts[(site + 1)...].joined(separator: "/")
    guard name == "pip/_vendor/certifi/cacert.pem" || name == "certifi/cacert.pem" else { return false }
    let folder = root + "/" + parts[...site].joined(separator: "/")
    let prefix = name.hasPrefix("pip/") ? "pip-" : "certifi-"
    guard let entries = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return false }
    let records = entries.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".dist-info") }
    guard records.count == 1, let record = readLocalFile(folder + "/" + records[0] + "/RECORD", budget: &budget),
      let data = readLocalFile(root + "/" + file, budget: &budget) else { return false }
    let digest = Data(SHA256.hash(data: data)).base64EncodedString()
      .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    let expected = "\(name),sha256=\(digest),\(data.count)"
    return String(decoding: record, as: UTF8.self).split(whereSeparator: \.isNewline).contains { $0 == expected }
  }

  private static func readLocalFile(_ path: String, budget: inout Int) -> Data? {
    let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= budget else { return nil }
    let size = Int(info.st_size)
    budget -= size
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    do {
      let bytes = try handle.read(upToCount: size + 1) ?? Data()
      return bytes.count == size ? bytes : nil
    } catch { return nil }
  }

  /// Don't follow even an intermediate link, block on a FIFO, or read an unbounded database.
  private static func sameLocalFile(_ lhs: String, _ rhs: String, budget: inout Int) -> Bool {
    guard let data = readLocalFile(lhs, budget: &budget) else { return false }
    var length = data.count
    return readLocalFile(rhs, budget: &length) == data
  }
}

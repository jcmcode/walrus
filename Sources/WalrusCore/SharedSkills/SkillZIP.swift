import Foundation
import zlib

/// Decodes only regular, unencrypted, single-disk stored/deflated entries. Nothing in the archive
/// (including extra fields) gets to choose a filesystem operation.
struct SkillZIP {
  let bytes: Data
  private var invalid: SkillProblem { SkillProblem("Invalid or unsupported ZIP file.") }

  private func slice(_ start: Int, _ length: Int) throws -> Data {
    guard start >= 0, start + length <= bytes.count else { throw invalid }
    return bytes.subdata(in: start..<(start + length))
  }

  private func number(_ offset: Int, _ width: Int = 2) throws -> Int {
    guard offset >= 0, offset + width <= bytes.count else { throw invalid }
    return bytes[offset..<(offset + width)].reversed().reduce(0) { ($0 << 8) | Int($1) }
  }

  func unpack() throws -> SkillFiles {
    guard let end = bytes.range(of: Data([80, 75, 5, 6]), options: .backwards,
      in: max(0, bytes.count - 65557)..<bytes.count)?.lowerBound,
      try number(end + 4, 4) == 0, try number(end + 20) + end + 22 == bytes.count else { throw invalid }
    let count = try number(end + 10)
    var cursor = try number(end + 16, 4)
    let central = cursor
    guard try number(end + 8) == count, count <= SkillFiles.maxCount,
      try cursor + number(end + 12, 4) == end else { throw invalid }
    var files = SkillFiles()
    var expanded = 0
    for _ in 0..<count {
      guard try number(cursor, 4) == 0x02014b50, try number(cursor + 34) == 0 else { throw invalid }
      let flags = try number(cursor + 8), method = try number(cursor + 10)
      let packed = try number(cursor + 20, 4), size = try number(cursor + 24, 4)
      let length = try number(cursor + 28), mode = try number(cursor + 40)
      let offset = try number(cursor + 42, 4), path = try slice(cursor + 46, length)
      guard flags & ~0x80e == 0, method == 0 || method == 8,
        try number(offset, 4) == 0x04034b50, try number(offset + 6) == flags,
        try number(offset + 8) == method, try number(offset + 26) == length,
        try slice(offset + 30, length) == path, var name = String(data: path, encoding: .utf8)
      else { throw invalid }
      expanded += size
      guard expanded <= SkillFiles.maxSize, size <= 3 * 1024 * 1024 || size <= packed * 200,
        expanded <= 3 * 1024 * 1024 || expanded <= bytes.count * 200
      else { throw SkillProblem("The ZIP exceeds the size or compression limit.") }
      let folder = name.hasSuffix("/")
      if folder { name.removeLast() }
      let kind = mode & 0o170000
      let link = !folder && kind == 0o120000
      guard link || kind == 0 || kind == (folder ? 0o040000 : 0o100000), !folder || size == 0
      else { throw SkillProblem("ZIP special files are unsupported.") }
      let start = try offset + 30 + length + number(offset + 28)
      guard start + packed <= central else { throw invalid }
      let input = try slice(start, packed)
      let data = try method == 0 ? input : decompress(input, size)
      let crc = data.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32(data.count)) }
      guard data.count == size, try crc == number(cursor + 16, 4) else { throw invalid }
      if link { try files.addLink(name, data: data) }
      else { try files.add(name, data: folder ? nil : data, mode: mode & 0o111) }
      cursor += try 46 + length + number(cursor + 30) + number(cursor + 32)
    }
    guard cursor == end else { throw invalid }
    return files
  }

  private func decompress(_ input: Data, _ size: Int) throws -> Data {
    var stream = z_stream()
    guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
    else { throw invalid }
    defer { inflateEnd(&stream) }
    var result = Data(count: size + 1)
    try result.withUnsafeMutableBytes { out in
      try input.withUnsafeBytes { raw in
        stream.next_in = UnsafeMutablePointer(mutating: raw.bindMemory(to: UInt8.self).baseAddress)
        stream.avail_in = UInt32(input.count)
        stream.next_out = out.bindMemory(to: UInt8.self).baseAddress
        stream.avail_out = UInt32(size + 1)
        guard inflate(&stream, Z_FINISH) == Z_STREAM_END, stream.total_out == size,
          stream.avail_in == 0 else { throw invalid }
      }
    }
    result.removeLast()
    return result
  }
}

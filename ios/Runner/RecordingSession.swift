import Foundation

/// Preserve the first segment on a failed start, short write or incompatible
/// format. The SDK must never reopen a completed file for recording.
final class RecordingSession {
  private(set) var path = ""
  private var part: URL?
  var active: Bool { part != nil }

  func start(_ base: URL, request: (String) throws -> Void) throws {
    let dir = base.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var target = base
    var index = 2
    while target.path == path || FileManager.default.fileExists(atPath: target.path) {
      target = dir.appendingPathComponent("\(base.deletingPathExtension().lastPathComponent) (\(index)).wav")
      index += 1
    }
    try request(target.path)
    part = target
  }

  func finish() throws {
    guard let file = part else { return }
    part = nil
    let source = try FileHandle(forUpdating: file)
    defer { try? source.close() }
    let format = try header(source)
    let size = try source.seekToEnd()
    try update(source, size)
    if path.isEmpty {
      path = file.path
      return
    }
    let target = try FileHandle(forUpdating: URL(fileURLWithPath: path))
    defer { try? target.close() }
    guard try header(target) == format else { throw CocoaError(.fileReadCorruptFile) }
    let before = try target.seekToEnd()
    do {
      try source.seek(toOffset: 44)
      while let bytes = try source.read(upToCount: 65536), !bytes.isEmpty {
        try target.write(contentsOf: bytes)
      }
      try update(target, before + size - 44)
    } catch {
      try target.truncate(atOffset: before)
      try update(target, before)
      throw error
    }
    try FileManager.default.removeItem(at: file)
  }

  private func header(_ f: FileHandle) throws -> Data {
    let data = try f.read(upToCount: 44) ?? Data()
    guard data.count == 44, data.prefix(4) == Data("RIFF".utf8),
          data[8..<12] == Data("WAVE".utf8), data[36..<40] == Data("data".utf8),
          data[28..<32].contains(where: { $0 != 0 }) else { throw CocoaError(.fileReadCorruptFile) }
    return data[20..<36]
  }

  private func update(_ f: FileHandle, _ size: UInt64) throws {
    guard size > 44, size - 8 <= UInt64(UInt32.max), try f.seekToEnd() == size else {
      throw CocoaError(.fileReadCorruptFile)
    }
    for offset: UInt64 in [4, 40] {
      try f.seek(toOffset: offset)
      var bytes = UInt32(size - offset - 4).littleEndian
      try withUnsafeBytes(of: &bytes) { try f.write(contentsOf: Data($0)) }
    }
    try f.synchronize()
  }
}

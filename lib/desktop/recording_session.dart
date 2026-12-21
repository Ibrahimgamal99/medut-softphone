import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

/// A history row points to one PCM WAV. Never hand that file to a second
/// recordStart: some SDKs truncate the destination even on failure.
class RecordingSession {
  String path = '';
  String? _part;
  bool get active => _part != null;

  Future<void> start(String base, Future<void> Function(String) request) async {
    await File(base).parent.create(recursive: true);
    var target = base;
    for (var i = 2; target == path || await File(target).exists(); i++) {
      target = '${p.withoutExtension(base)} ($i).wav';
    }
    await request(target);
    _part = target;
  }

  Future<void> finish() async {
    final part = _part;
    if (part == null) return;
    _part = null;
    final source = await File(part).open(mode: FileMode.append);
    try {
      final header = await _header(source);
      final size = await source.length();
      await _update(source, size);
      if (path.isEmpty) {
        path = part;
        return;
      }
      final target = await File(path).open(mode: FileMode.append);
      try {
        final before = await target.length();
        final previous = await _header(target);
        for (var i = 20; i < 36; i++) {
          if (header[i] != previous[i]) throw const FormatException('WAV format changed');
        }
        try {
          await target.setPosition(before);
          await source.setPosition(44);
          while (true) {
            final buffer = await source.read(65536);
            if (buffer.isEmpty) break;
            await target.writeFrom(buffer);
          }
          await _update(target, before + size - 44);
        } catch (_) {
          await target.truncate(before);
          await _update(target, before);
          rethrow;
        }
      } finally {
        await target.close();
      }
    } finally {
      await source.close();
    }
    await File(part).delete();
  }

  static Future<Uint8List> _header(RandomAccessFile f) async {
    await f.setPosition(0);
    final h = await f.read(44);
    final size = await f.length();
    String tag(int i) => String.fromCharCodes(h, i, i + 4);
    if (size <= 44 ||
        h.length < 44 ||
        tag(0) != 'RIFF' ||
        tag(8) != 'WAVE' ||
        tag(36) != 'data' ||
        ByteData.sublistView(h).getUint32(28, Endian.little) == 0) {
      throw const FormatException('Unreadable WAV');
    }
    return h;
  }

  static Future<void> _update(RandomAccessFile f, int size) async {
    if (size - 8 > 0xffffffff || await f.length() != size) throw const FormatException('Invalid WAV size');
    final bytes = ByteData(4);
    for (final offset in [4, 40]) {
      bytes.setUint32(0, size - offset - 4, Endian.little);
      await f.setPosition(offset);
      await f.writeFrom(bytes.buffer.asUint8List());
    }
    await f.flush();
  }
}

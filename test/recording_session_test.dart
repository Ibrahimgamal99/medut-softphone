import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/desktop/recording_session.dart';

void main() {
  late Directory dir;
  late RecordingSession recording;
  late String path;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('medut_wav_');
    recording = RecordingSession();
    path = '${dir.path}/call.wav';
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<void> write(String target) async {
    final data = Uint8List(48);
    data.setAll(0, 'RIFF'.codeUnits);
    data.setAll(8, 'WAVEfmt '.codeUnits);
    data.setAll(36, 'data'.codeUnits);
    data[28] = 4;
    data[32] = 2;
    data.setAll(44, [1, 2, 3, 4]);
    await File(target).writeAsBytes(data);
  }

  test('SDK rejection leaves no path', () async {
    await expectLater(
      recording.start(path, (_) async => throw const FileSystemException('full')),
      throwsA(isA<FileSystemException>()),
    );
    expect(recording.active, isFalse);
    expect(recording.path, isEmpty);
  });

  test('remote hangup repairs sizes and a second stop preserves both parts', () async {
    await recording.start(path, write);
    await recording.finish();
    expect((await File(path).readAsBytes())[40], 4);
    await recording.start(path, write);
    await recording.finish();
    final data = await File(recording.path).readAsBytes();
    expect(data.length, 52);
    expect(data[40], 8);
    expect(data.sublist(44), [1, 2, 3, 4, 1, 2, 3, 4]);
  });

  test('full disk on a later part keeps the first file', () async {
    await recording.start(path, write);
    await recording.finish();
    await recording.start(path, (p) async {
      await File(p).writeAsBytes([]);
    });
    await expectLater(recording.finish(), throwsFormatException);
    expect(recording.path, path);
    expect(await File(path).length(), 48);
  });
}

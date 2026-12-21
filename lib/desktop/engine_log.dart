import 'dart:async';
import 'dart:collection';
import 'dart:io';

/// The two logs Settings shows: the connection log (registration, network,
/// SDK lines) and the SIP message trace, as EngineLog.kt keeps them. Each line
/// gets a sequence number so Flutter fetches only what it has not seen.
///
/// Every line is redacted first ([redact]): passwords, digest answers and
/// tokens never reach the screen, the file or a shared log. Both logs are
/// also written to `<app support>/logs/medut.log` (and one older file, 1 MB
/// each) every 2 s; the file stays on this computer.
class EngineLog {
  EngineLog._();

  static final _conn = _Ring(1000);
  static final _sip = _Ring(400);
  static final _unwritten = StringBuffer();
  static Directory? _dir;
  static Timer? _timer;
  static const _maxFileBytes = 1024 * 1024;

  /// At engine start: where the file goes.
  static void init(String dir) {
    if (_dir != null) return;
    final d = Directory('$dir${Platform.pathSeparator}logs');
    try {
      d.createSync(recursive: true);
    } catch (_) {
      return;
    }
    _dir = d;
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _flush());
  }

  static String _two(int v) => v.toString().padLeft(2, '0');

  static void conn(String line) {
    final clean = redact(line.trimRight());
    final t = DateTime.now();
    _conn.add('${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}  $clean');
    _toFile('CONN', clean);
  }

  static void sip(String entry) {
    final clean = redact(entry.trimRight());
    _sip.add(clean);
    _toFile('SIP ', clean);
  }

  static void _toFile(String tag, String text) {
    if (_dir == null) return;
    final t = DateTime.now();
    final ms = t.millisecond.toString().padLeft(3, '0');
    _unwritten
      ..write('${t.year}-${_two(t.month)}-${_two(t.day)} ${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}.$ms $tag ')
      ..writeln(text.replaceAll('\n', '\n    '));
  }

  static _Ring _ring(String kind) => kind == 'sip' ? _sip : _conn;

  static int seq(String kind) => _ring(kind).seq;

  /// {seq, lines, reset}: reset when the caller must drop what it has.
  static Map<String, Object?> read(String kind, int since) {
    final r = _ring(kind);
    final reset = since <= 0 || since > r.seq || r.seq - since > r.lines.length;
    return {'seq': r.seq, 'lines': reset ? r.lines.toList() : r.after(since), 'reset': reset};
  }

  static File _file(String name) => File('${_dir!.path}${Platform.pathSeparator}$name');

  /// Everything in the files, oldest first, with what is not written yet.
  static Future<String> full() async {
    if (_dir == null) return _conn.lines.join('\n');
    _flush();
    final out = StringBuffer();
    for (final name in ['medut.log.1', 'medut.log']) {
      final f = _file(name);
      if (f.existsSync()) out.write(await f.readAsString());
    }
    return out.toString();
  }

  /// Both logs, on screen and in the files.
  static void clear() {
    _conn
      ..lines.clear()
      ..seq += 1;
    _sip
      ..lines.clear()
      ..seq += 1;
    _unwritten.clear();
    if (_dir == null) return;
    for (final name in ['medut.log', 'medut.log.1']) {
      try {
        _file(name).deleteSync();
      } catch (_) {}
    }
  }

  /// Appends what is pending, moving the full file aside first.
  static void _flush() {
    if (_dir == null || _unwritten.isEmpty) return;
    final batch = _unwritten.toString();
    _unwritten.clear();
    try {
      final f = _file('medut.log');
      if (f.existsSync() && f.lengthSync() + batch.length > _maxFileBytes) {
        final old = _file('medut.log.1');
        if (old.existsSync()) old.deleteSync();
        f.renameSync(old.path);
      }
      _file('medut.log').writeAsStringSync(batch, mode: FileMode.append, flush: true);
    } catch (_) {}
  }

  /// Stops the writer (tests).
  static void stop() {
    _timer?.cancel();
    _timer = null;
  }

  // ── Redaction ──────────────────────────────────────────────────────────

  /// Each keeps the name visible (that an Authorization header was there helps), never the value.
  static final _redactions = <(RegExp, String Function(Match))>[
    // A quoted value to its closing quote, commas and spaces too; a bare one
    // to a space, ; or >. pn-prid is the phone's push token, in every REGISTER.
    (
      RegExp(r'''(password|passwd|pwd|secret|token|credential|auth_pass|turn_pass|turnpass|pass|ice-pwd|apikey|api_key|pn-prid)("?\s*[:=]\s*)"(?:[^"\\]|\\.)*"''', caseSensitive: false),
      (m) => '${m[1]}${m[2]}"***"',
    ),
    (
      RegExp(r'''(password|passwd|pwd|secret|token|credential|auth_pass|turn_pass|turnpass|pass|ice-pwd|apikey|api_key|pn-prid)("?\s*[:=]\s*)([^\s"';})>]+)''', caseSensitive: false),
      (m) => '${m[1]}${m[2]}***',
    ),
    (RegExp(r'(Bearer|Basic)\s+[A-Za-z0-9\-._~+/=]{8,}', caseSensitive: false), (m) => '${m[1]} ***'),
    (RegExp(r'(response|nonce|cnonce|opaque)="([^"]*)"', caseSensitive: false), (m) => '${m[1]}="***"'),
    (RegExp(r'eyJ[A-Za-z0-9_\-]{6,}\.[A-Za-z0-9_\-]{6,}\.[A-Za-z0-9_\-]+'), (_) => '<jwt>'),
  ];

  static String redact(String text) {
    var out = text;
    for (final (re, replace) in _redactions) {
      out = out.replaceAllMapped(re, replace);
    }
    return out;
  }
}

class _Ring {
  _Ring(this.max);
  final int max;
  final lines = ListQueue<String>();
  int seq = 0; // lines ever added

  void add(String line) {
    lines.addLast(line);
    seq++;
    while (lines.length > max) {
      lines.removeFirst();
    }
  }

  /// Lines after [since], or all that are left when [since] is too old.
  List<String> after(int since) {
    final missing = (seq - since).clamp(0, 1 << 30);
    final all = lines.toList();
    return missing >= all.length ? all : all.sublist(all.length - missing);
  }
}

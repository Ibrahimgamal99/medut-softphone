import 'package:easy_localization/easy_localization.dart';
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';

import '../core/bidi.dart';
import '../core/db.dart';
import '../core/providers.dart';
import '../core/theme.dart';
import '../desktop/desktop_shell.dart';
import '../desktop/platform.dart';
import '../sip/sip_service.dart';
import '../ui/widgets.dart';
import 'keypad_sheets.dart';
import 'status.dart';
import 'settings_screen.dart';
import 'sign_in.dart';

/// Ask for the microphone before the first call; returns false if refused.
Future<bool> ensureMic(BuildContext context) async {
  if (isDesktop) return true; // no microphone permission to ask for
  final s = await Permission.microphone.request();
  return s.isGranted;
}

/// The longest number or address the dialer takes.
const maxDialLength = 128;

/// A number for the keypad from outside (a tapped link): the open dialer
/// takes it, or the next one to open does.
final dialFill = ValueNotifier<String?>(null);

/// A key that starts a number when typed on the desktop with no text field
/// in use: digits (Arabic-Indic too), * # +.
final dialable = RegExp(r'^[0-9*#+\u0660-\u0669\u06F0-\u06F9]$');

/// What the keypad holds: numbers only, 0-9 * # + (Arabic-Indic and Persian
/// digits as 0-9). Letters, spaces, dashes and brackets, typed or pasted,
/// are left out: "+20 (100) 123-4567" is +201001234567.
String dialOnly(String s) => latinDigits(s).replaceAll(RegExp(r'[^0-9*#+]'), '');

Future<void> placeCall(BuildContext context, WidgetRef ref, String number, {String? accountId, String? name}) async {
  if (number.trim().isEmpty) return;
  if (!await ensureMic(context)) return;
  ref.read(sipProvider).dial(number, accountId: accountId, name: name);
}

/// Pocket · Keypad: you (the avatar) on top; the number with live matches,
/// the account it calls from when there is a choice; big round keys. A tab
/// of its own on the phone and the computer.
class DialerScreen extends ConsumerStatefulWidget {
  const DialerScreen({super.key, required this.addCallMode, this.onShow});
  final ValueNotifier<bool> addCallMode;


  /// Desktop, the keypad tab: brings the tab up when a number is typed
  /// while another tab is showing.
  final VoidCallback? onShow;

  @override
  ConsumerState<DialerScreen> createState() => _DialerScreenState();
}

class _DialerScreenState extends ConsumerState<DialerScreen> {
  /// The number, with a cursor: keys go in where it stands, and the field's
  /// own menu copies, pastes and selects.
  final _ctrl = TextEditingController();
  late final _handles = _NoCaretHandle(_ctrl);
  final _focus = FocusNode();
  String get _number => _ctrl.text;

  /// The phone's own keyboard instead of the keypad, for a name or address.
  String? _accountId;
  List<CallRecord> _recent = const [];
  // Kept from initState: ref can't be used in dispose.
  late final LocalDb _db = ref.read(dbProvider);
  late final SipService _sip = ref.read(sipProvider);

  /// Call was pressed: the number goes once the engine reports the call (a
  /// moment later), and stays for another try if no call comes.
  Timer? _clearOnCall;

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(_changed);
    _loadRecent();
    _db.addListener(_loadRecent);
    _sip.addListener(_callUp);
    if (isDesktop) HardwareKeyboard.instance.addHandler(_typedAnywhere);
    dialFill.addListener(_takeFill);
    _takeFill();
  }

  void _takeFill() {
    final n = dialFill.value;
    if (n == null) return;
    dialFill.value = null;
    _set(n);
  }

  @override
  void dispose() {
    if (isDesktop) HardwareKeyboard.instance.removeHandler(_typedAnywhere);
    dialFill.removeListener(_takeFill);
    _db.removeListener(_loadRecent);
    _sip.removeListener(_callUp);
    _clearOnCall?.cancel();
    _ctrl.removeListener(_changed);
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _changed() => setState(() {});

  void _callUp() {
    if (_clearOnCall?.isActive != true || !_sip.hasCall) return;
    _clearOnCall!.cancel();
    _ctrl.clear();
  }

  /// Desktop: back on the keypad tab, the number takes the keyboard.
  bool _shown = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final shown = Visibility.of(context);
    if (isDesktop && shown && !_shown) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focus.requestFocus();
      });
    }
    _shown = shown;
  }

  /// The whole number (numbers only, see [dialOnly]), the cursor after it.
  void _set(String number) {
    var n = dialOnly(number);
    if (n.length > maxDialLength) n = n.substring(0, maxDialLength);
    _ctrl.value = TextEditingValue(text: n, selection: TextSelection.collapsed(offset: n.length));
  }

  /// Desktop: what is typed while no text field has the keyboard goes into
  /// the number, so a number can be typed straight away; from another tab,
  /// the keypad tab comes up with it.
  bool _typedAnywhere(KeyEvent e) {
    if (e is KeyUpEvent || !mounted || _focus.hasFocus) return false;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
    // The call over the app takes its own keys (tones), and Flutter gives
    // them to it as well as to this: a PIN must not land in the keypad.
    if (DesktopShell.instance.callOpen.value && ref.read(sipProvider).hasCall) return false;
    final keys = HardwareKeyboard.instance;
    if (keys.isControlPressed || keys.isAltPressed || keys.isMetaPressed) return false;
    final c = e.character;
    if (c == null || c.length != 1 || !dialable.hasMatch(c)) return false;
    final focused = FocusManager.instance.primaryFocus?.context;
    if (focused != null && (focused.widget is EditableText || focused.findAncestorStateOfType<EditableTextState>() != null)) {
      return false;
    }
    if (!Visibility.of(context)) {
      final show = widget.onShow;
      if (show == null) return false;
      show(); // the tab takes the keyboard once it is up (didChangeDependencies)
    } else {
      _focus.requestFocus();
    }
    _insert(latinDigits(c));
    return true;
  }

  Future<void> _loadRecent() async {
    final r = await _db.calls(limit: 200);
    if (mounted) setState(() => _recent = r);
  }

  // Memoized: build() re-runs for reasons unrelated to the query (status
  // ticks, presence), so only rescan when the query or the lists change.
  String? _matchSig;
  List<_Match> _matchCache = const [];

  /// Live matches while dialing: colleagues (extensions), the
  /// phone's contacts and recent numbers whose NUMBER contains the typed
  /// digits. When the list is long each source keeps a fair share.
  List<_Match> _matches(String query) {
    final q = query.replaceAll(RegExp(r'\D'), '');
    if (q.isEmpty) return const [];
    final watched = ref.read(settingsProvider).watched;
    final contacts = ref.read(contactsProvider).contacts;
    final sig = '$q|${watched.length}|${contacts.length}|${_recent.length}';
    if (sig == _matchSig) return _matchCache;

    final seen = <String>{};
    final team = <_Match>[], phone = <_Match>[], recent = <_Match>[];
    bool hit(String name, String n) => latinDigits(n).replaceAll(RegExp(r'\D'), '').contains(q);
    void add(List<_Match> l, String name, String number, _Source src) {
      final key = latinDigits(number).replaceAll(RegExp(r'[^\d+]'), '');
      if (key.isEmpty || l.length >= 30 || !seen.add(key)) return;
      l.add(_Match(name: name, number: number, source: src));
    }

    for (final w in watched) {
      if (hit(w.name, w.ext)) add(team, w.name, w.ext, _Source.team);
    }
    for (final c in contacts) {
      for (final n in c.numbers) {
        if (hit(c.name, n)) add(phone, c.name, n, _Source.contact);
      }
    }
    for (final c in _recent) {
      if (hit(c.name, c.number)) add(recent, c.name, c.number, _Source.recent);
    }

    const maxTotal = 40;
    final groups = [team, phone, recent].where((g) => g.isNotEmpty).toList();
    final out = <_Match>[];
    if (groups.length > 1) {
      final share = maxTotal ~/ groups.length;
      for (final g in groups) {
        out.addAll(g.take(share));
      }
    } else if (groups.isNotEmpty) {
      out.addAll(groups.first.take(maxTotal));
    }
    _matchSig = sig;
    _matchCache = out;
    return out;
  }

  void _press(String d) {
    HapticFeedback.selectionClick();
    _insert(d);
  }

  /// [s] in place of the selection, or where the cursor is (at the end
  /// when the number was never touched).
  void _insert(String s) {
    final v = _ctrl.value;
    if (v.text.length + s.length > maxDialLength) return;
    final sel = v.selection.isValid ? v.selection : TextSelection.collapsed(offset: v.text.length);
    _ctrl.value = TextEditingValue(
      text: v.text.replaceRange(sel.start, sel.end, s),
      selection: TextSelection.collapsed(offset: sel.start + s.length),
    );
  }

  /// The selection, or the character before the cursor.
  void _backspace() {
    final v = _ctrl.value;
    if (v.text.isEmpty) return;
    HapticFeedback.selectionClick();
    final sel = v.selection.isValid ? v.selection : TextSelection.collapsed(offset: v.text.length);
    if (!sel.isCollapsed) {
      _ctrl.value =
          TextEditingValue(text: v.text.replaceRange(sel.start, sel.end, ''), selection: TextSelection.collapsed(offset: sel.start));
    } else if (sel.start > 0) {
      _ctrl.value = TextEditingValue(
          text: v.text.replaceRange(sel.start - 1, sel.start, ''), selection: TextSelection.collapsed(offset: sel.start - 1));
    }
  }

  void _clear() {
    if (_number.isEmpty) return;
    HapticFeedback.mediumImpact();
    _ctrl.clear();
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = dialOnly(data?.text ?? '');
    if (text.isNotEmpty) _set(text);
  }

  Future<void> _call() async {
    final sip = ref.read(sipProvider);
    if (_number.isEmpty) {
      // Empty: bring back the last number dialled, like a desk phone.
      final last = (await ref.read(dbProvider).calls(limit: 20)).where((c) => c.direction.name == 'outgoing').firstOrNull;
      if (last != null) _set(last.number);
      return;
    }
    if (!mounted) return;
    final hadCall = sip.hasCall;
    await placeCall(context, ref, _number.trim(), accountId: _accountId);
    widget.addCallMode.value = false;
    if (hadCall) {
      _ctrl.clear(); // a second call: the first one is up already
    } else {
      _clearOnCall?.cancel();
      _clearOnCall = Timer(const Duration(seconds: 10), () {});
      _callUp(); // in case it is up already
    }
  }

  Future<void> _pickAccount(String? selectedId) async {
    if (selectedId == null) {
      await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const SignInScreen(another: true)));
      return;
    }
    final id = await showAccountSheet(context, selectedId: selectedId);
    if (id != null && mounted) setState(() => _accountId = id);
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final sip = ref.watch(sipProvider);
    final store = ref.watch(accountsProvider);
    final explicit = _accountId == null ? null : store.byId(_accountId!);
    final staleSelection = _accountId != null && explicit?.enabled != true;
    final ruleLine = ref.watch(settingsProvider).dialRules
        .where((rule) => _number.isNotEmpty && rule.matches(_number))
        .map((rule) => store.byId(rule.accountId))
        .where((a) => a?.enabled == true)
        .firstOrNull;
    final selected = explicit ?? ruleLine ?? store.shownAccount;
    final rt = selected == null ? null : sip.runtimes[selected.id];
    final reg = rt?.status ?? RegStatus.off;
    final match = _matchFor(_number);
    ref.watch(contactsProvider); // contacts join the matches once loaded
    final matches = _number.isEmpty ? const <_Match>[] : _matches(_number);

    // Which account calls: asked only with more than one (or none yet).
    final enabled = store.accounts.where((a) => a.enabled).length;
    final chooseFrom = enabled != 1 || staleSelection;

    final body = Column(children: [
      // One control for you: the avatar (status and accounts). The account
      // a call goes out from is under the number, when there is a choice.
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
        // At the start: left in English, right in Arabic.
        child: Row(children: [
          // The keypad has no title: your name and status fill its header.
          MeAvatar(
            withName: true,
            callFromId: selected?.id,
            onAccount: (id) => setState(() => _accountId = id),
          ),
          const Spacer(),
        ]),
      ),
      // Said only when something is wrong: a registered account stays quiet.
      if (selected != null && reg != RegStatus.registered)
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
          child: InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => _pickAccount(selected.id),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Dot(regColor(t, reg)),
              const SizedBox(width: 7),
              Flexible(
                child: Text(regText(rt),
                    textAlign: TextAlign.center, style: TextStyle(fontSize: 12.5, color: regColor(t, reg), fontWeight: FontWeight.w600)),
              ),
            ]),
          ),
        ),
      // Android blocking calls from ringing (battery saver, full-screen alerts).
      const Padding(padding: EdgeInsets.fromLTRB(16, 10, 16, 0), child: ReachabilityBanner()),
      ValueListenableBuilder<bool>(
        valueListenable: widget.addCallMode,
        builder: (_, adding, _) => !adding || !sip.hasCall
            ? const SizedBox.shrink()
            : Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                child: Container(
                  padding: const EdgeInsetsDirectional.fromSTEB(14, 4, 4, 4),
                  decoration: BoxDecoration(color: t.warnSoft, borderRadius: BorderRadius.circular(18)),
                  child: Row(children: [
                    Icon(Icons.pause_circle_outline, color: t.warn),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text('${'addCallTitle'.tr()} · ${sip.focused?.title ?? ''} ${'onHold'.tr()}',
                          style: TextStyle(color: t.warn, fontWeight: FontWeight.w600)),
                    ),
                    TextButton(onPressed: () => widget.addCallMode.value = false, child: Text('cancel'.tr())),
                  ]),
                ),
              ),
      ),
      // Matches above the number, then the number and who it is, then the
      // keys. A long press around the number pastes; on it, the field's own
      // menu does. The keys give way to the lines above (offline, the battery
      // card) so one whole match still fits; they never move while typing.
      Expanded(
        child: _middle(LayoutBuilder(builder: (context, box) => Column(children: [
          Expanded(
            child: matches.isEmpty
                ? GestureDetector(onLongPress: _paste, behavior: HitTestBehavior.opaque)
                : _MatchList(
                    matches: matches,
                    query: latinDigits(_number).replaceAll(RegExp(r'\D'), ''),
                    onFill: _set,
                    onCall: (m) async {
                      await placeCall(context, ref, m.number, accountId: _accountId, name: m.name);
                      if (mounted) _ctrl.clear();
                    },
                  ),
          ),
          Padding(
            padding: EdgeInsets.symmetric(horizontal: isDesktop ? 24 : 8),
            child: _NumberField(
              controller: _ctrl,
              focusNode: _focus,
              onSubmit: _call,
              selectionControls: Theme.of(context).platform == TargetPlatform.android ? _handles : null,
            ),
          ),
          const SizedBox(height: 6),
          GestureDetector(
            onLongPress: _paste,
            behavior: HitTestBehavior.opaque,
            child: SizedBox(
              height: 32,
              child: match != null
                  ? Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                        decoration: BoxDecoration(color: t.accentSoft, borderRadius: BorderRadius.circular(16)),
                        child: Row(mainAxisSize: MainAxisSize.min, children: [
                          if (match.$2 != null) ...[Dot(match.$2!), const SizedBox(width: 7)],
                          Flexible(
                            child: Text(match.$1,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: t.accentText)),
                          ),
                        ]),
                      ),
                    )
                  : (_number.isEmpty
                      ? Center(child: Text('dialHint'.tr(), style: TextStyle(fontSize: 13, color: t.text2)))
                      : const SizedBox.shrink()),
            ),
          ),
          if (chooseFrom)
            SizedBox(
              height: _callFromHeight,
              child: Center(
                child: _AccountPill(
                  label: staleSelection ? 'accountsOff'.tr() : selected == null ? 'noAccountsYet'.tr() : '${selected.label} · ${selected.aor}',
                  prefix: selected == null ? null : 'callFrom'.tr(),
                  dot: selected == null ? null : regColor(t, reg),
                  onTap: () => _pickAccount(selected?.id),
                ),
              ),
            ),
          const SizedBox(height: 10),
          _Keypad(
            onKey: _press,
            onCall: _call,
            onBackspace: _number.isEmpty ? null : _backspace,
            onClear: _clear,
            maxKey: _Keypad.keyFor(box.maxHeight - _aboveKeys - (chooseFrom ? _callFromHeight : 0)),
          ),
        ]))),
      ),
    ]);
    // A phone keeps the keys low, under the thumb. A computer's pane, as
    // wide and tall as the screen in a maximised window, holds them as one
    // block across the middle, the avatar lined up over the keys: the
    // avatar's row at the top, level with the tabs' header beside it, and
    // the number and keys in the middle of the room under it ([_middle]).
    if (!isDesktop) return body;
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: _blockWidth), child: body),
    );
  }

  /// The number and the keys: on a computer, in the middle of the room
  /// under the header, at most [_keysHeight] tall, however tall the window.
  static Widget _middle(Widget keys) =>
      isDesktop ? Center(child: ConstrainedBox(constraints: const BoxConstraints(maxHeight: _keysHeight), child: keys)) : keys;

  /// The keypad's block on a computer, at most.
  static const _blockWidth = 440.0;
  static const _keysHeight = 760.0;

  /// Above the keys: one match row (56 + the list's 8), the number (62),
  /// the gap, the name line and the gap under it.
  static const _aboveKeys = 64.0 + 62 + 6 + 32 + 10;

  /// The "Call from" pill under the number.
  static const _callFromHeight = 44.0;

  /// Name (and presence colour) for what is typed: a watched colleague or a contact.
  (String, Color?)? _matchFor(String number) {
    number = number.trim();
    if (number.length < 2) return null;
    final sip = ref.read(sipProvider);
    final t = context.t;
    for (final w in ref.read(settingsProvider).watched) {
      if (w.ext == number) {
        final p = sip.presence[w.ext];
        return ('${w.name} · ${presenceText(p).toLowerCase()}', presenceColor(t, p));
      }
    }
    final name = ref.read(contactsProvider).nameFor(number);
    return name.isEmpty ? null : (name, null);
  }
}

/// The number: big, in the middle, left to right in every language, with a
/// cursor to put keys where they go and the field's own Copy / Paste /
/// Select all. The phone's keyboard stays away unless [typing]: the keypad is
/// the way in. Enter calls. A long number gets smaller before it scrolls.
class _NumberField extends StatelessWidget {
  const _NumberField({required this.controller, required this.focusNode, required this.onSubmit, this.selectionControls});
  final TextEditingController controller;
  final FocusNode focusNode;
  final VoidCallback onSubmit;

  /// The field's own when null (see [_NoCaretHandle]).
  final TextSelectionControls? selectionControls;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final base = mono(context, size: 36, weight: FontWeight.w500, color: t.text);
    return LayoutBuilder(builder: (context, box) {
      final room = box.maxWidth - 8;
      final tp = TextPainter(
        text: TextSpan(text: controller.text, style: base),
        textDirection: ui.TextDirection.ltr,
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: 1,
      )..layout();
      final width = tp.width;
      tp.dispose();
      final size = width <= room ? 36.0 : math.max(20.0, 36 * room / width);
      return TextField(
        controller: controller,
        focusNode: focusNode,
        autofocus: isDesktop,
        // Desktop fields select everything on focus: a digit typed from
        // another tab, or after coming back to this one, would replace the number.
        selectAllOnFocus: false,
        textAlign: TextAlign.center,
        textDirection: ui.TextDirection.ltr,
        // The phone's keyboard stays away: the keypad types.
        keyboardType: isDesktop ? TextInputType.phone : TextInputType.none,
        textInputAction: TextInputAction.go,
        autocorrect: false,
        enableSuggestions: false,
        showCursor: true,
        selectionControls: selectionControls,
        inputFormatters: [_DialFormatter(), LengthLimitingTextInputFormatter(maxDialLength)],
        onSubmitted: (_) => onSubmit(),
        // Enter calls and the field keeps the keyboard.
        onEditingComplete: () {},
        style: base.copyWith(fontSize: size),
        cursorColor: t.accent,
        decoration: const InputDecoration(
          filled: false,
          border: InputBorder.none,
          enabledBorder: InputBorder.none,
          focusedBorder: InputBorder.none,
          isDense: true,
          contentPadding: EdgeInsets.symmetric(vertical: 4),
        ),
      );
    });
  }
}

/// Android's text handles without the one under the cursor: it would sit
/// over the name under the number from the first tap on, and take the taps
/// meant for it. The keypad types at the cursor and a tap in the number moves
/// it; the two handles of a selected range stay, to pick part of a number.
class _NoCaretHandle extends MaterialTextSelectionControls with TextSelectionHandleControls {
  _NoCaretHandle(this.controller);
  final TextEditingController controller;

  // A handle's size is its touch area too, asked for without saying which
  // handle: while nothing is selected, the only one is the cursor's.
  @override
  Size getHandleSize(double textLineHeight) => controller.selection.isCollapsed ? Size.zero : super.getHandleSize(textLineHeight);

  @override
  Widget buildHandle(BuildContext context, TextSelectionHandleType type, double textHeight, [VoidCallback? onTap]) =>
      type == TextSelectionHandleType.collapsed ? const SizedBox.shrink() : super.buildHandle(context, type, textHeight, onTap);
}

/// Keeps the number to [dialOnly], the cursor where it was among what stays.
class _DialFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final text = dialOnly(newValue.text);
    if (text == newValue.text) return newValue;
    int kept(int offset) => offset < 0 ? offset : dialOnly(newValue.text.substring(0, math.min(offset, newValue.text.length))).length;
    final sel = newValue.selection;
    return TextEditingValue(
      text: text,
      selection: TextSelection(baseOffset: kept(sel.baseOffset), extentOffset: kept(sel.extentOffset)),
    );
  }
}

/// "Call from · Office · 1001": the account a call goes out from, with its
/// registration dot; tap to pick another.
class _AccountPill extends StatelessWidget {
  const _AccountPill({required this.label, required this.dot, required this.onTap, this.prefix});
  final String label;
  final String? prefix;
  final Color? dot;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Material(
      color: t.surface,
      shape: StadiumBorder(side: BorderSide(color: t.border)),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 36),
          padding: const EdgeInsetsDirectional.fromSTEB(12, 0, 8, 0),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (prefix != null) ...[Text(prefix!, style: TextStyle(fontSize: 12.5, color: t.text2)), const SizedBox(width: 8)],
            if (dot != null) ...[Dot(dot!), const SizedBox(width: 8)],
            Flexible(
              child: Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: dot == null ? t.accentText : t.text)),
            ),
            const SizedBox(width: 2),
            Icon(Icons.expand_more, size: 18, color: t.text2),
          ]),
        ),
      ),
    );
  }
}

/// Round keys sized to the screen (smaller phones get smaller keys rather
/// than a squeezed number area), then call and backspace.
class _Keypad extends StatelessWidget {
  const _Keypad(
      {required this.onKey, required this.onCall, required this.onBackspace, required this.onClear, this.maxKey = double.infinity});
  final ValueChanged<String> onKey;
  final VoidCallback onCall;
  final VoidCallback? onBackspace, onClear;

  /// The largest key that leaves the room it was given.
  final double maxKey;

  /// The key that makes the keypad [height] tall: four rows of keys with
  /// their gaps (1.17 each), the call row (1.04) and 12 under it.
  static double keyFor(double height) => (height - 12) / (4 * 1.17 + 1.04);

  static const _keys = [
    ('1', ''), ('2', 'ABC'), ('3', 'DEF'), ('4', 'GHI'), ('5', 'JKL'), ('6', 'MNO'),
    ('7', 'PQRS'), ('8', 'TUV'), ('9', 'WXYZ'), ('*', ''), ('0', '+'), ('#', ''),
  ];

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return LayoutBuilder(builder: (context, box) {
      final size = [(box.maxWidth - 48) / 3.76, MediaQuery.sizeOf(context).height * 0.092, maxKey].reduce(math.min).clamp(54.0, isDesktop ? 92.0 : 78.0);
      final gap = size * 0.38;
      // 1 2 3 from the left in every language, as on any phone's keypad.
      Widget row(List<Widget> cells) => Row(mainAxisAlignment: MainAxisAlignment.center, textDirection: ui.TextDirection.ltr, children: [
            for (var i = 0; i < cells.length; i++) ...[if (i > 0) SizedBox(width: gap), cells[i]],
          ]);
      return Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Column(children: [
          for (var r = 0; r < 4; r++) ...[
            row([
              for (final k in _keys.sublist(r * 3, r * 3 + 3))
                _Key(
                  digit: k.$1,
                  letters: k.$2,
                  size: size,
                  onTap: () => onKey(k.$1),
                  onLongPress: k.$1 == '0' ? () => onKey('+') : null,
                ),
            ]),
            SizedBox(height: size * 0.17),
          ],
          row([
            SizedBox(width: size),
            Semantics(
              button: true,
              label: 'call'.tr(),
              child: Material(
                color: t.accent,
                shape: const CircleBorder(),
                child: InkWell(
                  customBorder: const CircleBorder(),
                  onTap: onCall,
                  child: SizedBox.square(dimension: size * 1.04, child: Icon(Icons.call, size: size * 0.4, color: t.onAccent)),
                ),
              ),
            ),
            SizedBox.square(
              dimension: size,
              child: onBackspace == null
                  ? null
                  : IconButton(
                      tooltip: 'delete'.tr(),
                      iconSize: 26,
                      color: t.text2,
                      onPressed: onBackspace,
                      icon: GestureDetector(onLongPress: onClear, child: const Icon(Icons.backspace_outlined)),
                    ),
            ),
          ]),
        ]),
      );
    });
  }
}

class _Key extends StatelessWidget {
  const _Key({required this.digit, required this.letters, required this.size, required this.onTap, this.onLongPress});
  final String digit, letters;
  final double size;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return Semantics(
      button: true,
      label: digit,
      child: Material(
        color: t.surface2,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          onLongPress: onLongPress,
          child: SizedBox.square(
            dimension: size,
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              Text(digit, style: TextStyle(fontSize: size * 0.39, fontWeight: FontWeight.w500, height: 1)),
              SizedBox(
                height: size * 0.17,
                child: Text(letters,
                    style: TextStyle(fontSize: size * 0.125, fontWeight: FontWeight.w700, letterSpacing: 1.8, color: t.text2)),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

enum _Source { team, contact, recent }

class _Match {
  const _Match({required this.name, required this.number, required this.source});
  final String name, number;
  final _Source source;
}

/// Match list: tap a row to put its number in the field, tap
/// the green handset to call it. The typed digits are highlighted.
class _MatchList extends ConsumerWidget {
  const _MatchList({required this.matches, required this.query, required this.onFill, required this.onCall});
  final List<_Match> matches;
  final String query;
  final ValueChanged<String> onFill;
  final ValueChanged<_Match> onCall;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.t;
    final presence = ref.watch(sipProvider).presence;
    return ListView.builder(
      reverse: true, // closest to the number = best match
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      itemCount: matches.length,
      itemBuilder: (_, i) {
        final m = matches[i];
        final label = m.name.isNotEmpty ? m.name : m.number;
        final (tint, icon) = switch (m.source) {
          _Source.team => (t.accent, null),
          _Source.contact => (t.purple, null),
          _Source.recent => (t.text2, Icons.history),
        };
        return InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () => onFill(m.number),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
            child: Row(children: [
              Stack(clipBehavior: Clip.none, children: [
                Container(
                  width: 40,
                  height: 40,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(color: tint.withValues(alpha: 0.14), shape: BoxShape.circle),
                  child: icon != null
                      ? Icon(icon, size: 18, color: tint)
                      : Text(initials(label), style: TextStyle(color: tint, fontWeight: FontWeight.w700, fontSize: 13)),
                ),
                if (m.source == _Source.team)
                  PositionedDirectional(
                    end: -2,
                    bottom: -2,
                    child: Container(
                      width: 12,
                      height: 12,
                      decoration: BoxDecoration(
                        color: presenceColor(t, presence[m.number]),
                        shape: BoxShape.circle,
                        border: Border.all(color: t.bg, width: 2),
                      ),
                    ),
                  ),
              ]),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  NameText(label, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
                  if (m.name.isNotEmpty) _highlight(context, m.number),
                ]),
              ),
              IconButton(
                tooltip: 'call'.tr(),
                icon: Icon(Icons.call, size: 20, color: t.accentText),
                onPressed: () => onCall(m),
              ),
            ]),
          ),
        );
      },
    );
  }

  /// The number with the typed digits in bold.
  Widget _highlight(BuildContext context, String number) {
    final t = context.t;
    final base = mono(context, size: 12);
    final digitsOnly = latinDigits(number).replaceAll(RegExp(r'\D'), '');
    final start = digitsOnly.indexOf(query);
    if (query.isEmpty || start < 0) return Text(number, style: base, textDirection: ui.TextDirection.ltr);
    // Map digit positions back onto the formatted number.
    final spans = <TextSpan>[];
    var d = 0;
    for (final ch in number.characters) {
      final isDigit = RegExp(r'\d').hasMatch(ch);
      final on = isDigit && d >= start && d < start + query.length;
      spans.add(TextSpan(text: ch, style: on ? base.copyWith(color: t.accentText, fontWeight: FontWeight.w700) : base));
      if (isDigit) d++;
    }
    return Text.rich(TextSpan(children: spans), textDirection: ui.TextDirection.ltr);
  }
}

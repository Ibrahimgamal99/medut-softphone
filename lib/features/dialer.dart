import 'package:easy_localization/easy_localization.dart';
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
/// in use: digits (Arabic-Indic too), * # +, and letters for a name or address.
final dialable = RegExp(r'^[0-9*#+a-zA-Z\u0660-\u0669\u06F0-\u06F9]$');

/// Arabic-Indic and Persian digits as 0-9, one for one, so the cursor stays.
String dialDigits(String s) => s.replaceAllMapped(RegExp('[\u0660-\u0669\u06F0-\u06F9]'), (m) {
      final c = m[0]!.codeUnitAt(0);
      return String.fromCharCode(0x30 + c - (c >= 0x06F0 ? 0x06F0 : 0x0660));
    });

/// A letter in what is typed: look it up by name and address, not digits.
bool matchesByName(String typed) => RegExp(r'\p{L}', unicode: true).hasMatch(typed);

Future<void> placeCall(BuildContext context, WidgetRef ref, String number, {String? accountId, String? name}) async {
  if (number.trim().isEmpty) return;
  if (!await ensureMic(context)) return;
  ref.read(sipProvider).dial(number, accountId: accountId, name: name);
}

/// Pocket · Keypad: you, the account that places the call and your status on
/// top; the number with live matches; big round keys.
/// The keypad, opened full screen from the dial button on Calls and Contacts.
class KeypadPage extends StatelessWidget {
  const KeypadPage({super.key, required this.addCallMode});
  final ValueNotifier<bool> addCallMode;

  @override
  Widget build(BuildContext context) => Scaffold(
        body: SafeArea(child: DialerScreen(addCallMode: addCallMode, onClose: () => Navigator.maybePop(context))),
      );
}

class DialerScreen extends ConsumerStatefulWidget {
  const DialerScreen({super.key, required this.addCallMode, this.onClose, this.onShow});
  final ValueNotifier<bool> addCallMode;

  /// Shown as a close button in place of the avatar (the keypad page).
  final VoidCallback? onClose;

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
  bool _typing = false;
  String? _accountId;
  List<CallRecord> _recent = const [];
  // Kept from initState: ref can't be used in dispose.
  late final LocalDb _db = ref.read(dbProvider);

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(_changed);
    _loadRecent();
    _db.addListener(_loadRecent);
    if (isDesktop) HardwareKeyboard.instance.addHandler(_typedAnywhere);
    dialFill.addListener(_takeFill);
    _takeFill();
  }

  void _takeFill() {
    final n = dialFill.value;
    if (n == null) return;
    dialFill.value = null;
    _set(dialDigits(n).trim());
  }

  @override
  void dispose() {
    if (isDesktop) HardwareKeyboard.instance.removeHandler(_typedAnywhere);
    dialFill.removeListener(_takeFill);
    _db.removeListener(_loadRecent);
    _ctrl.removeListener(_changed);
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _changed() => setState(() {});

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

  /// The whole number, the cursor after it.
  void _set(String number) =>
      _ctrl.value = TextEditingValue(text: number, selection: TextSelection.collapsed(offset: number.length));

  /// Desktop: what is typed while no text field has the keyboard goes into
  /// the number, so a number can be typed straight away; from another tab,
  /// the keypad tab comes up with it.
  bool _typedAnywhere(KeyEvent e) {
    if (e is KeyUpEvent || !mounted || _focus.hasFocus) return false;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return false;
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
    _insert(dialDigits(c));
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
  /// digits, or, once a letter is typed, whose name or address contains
  /// what is typed. When the list is long each source keeps a fair share.
  List<_Match> _matches(String query) {
    final words = matchesByName(query);
    final q = words ? query.trim().toLowerCase() : query.replaceAll(RegExp(r'\D'), '');
    if (q.isEmpty) return const [];
    final watched = ref.read(settingsProvider).watched;
    final contacts = ref.read(contactsProvider).contacts;
    final sig = '$words|$q|${watched.length}|${contacts.length}|${_recent.length}';
    if (sig == _matchSig) return _matchCache;

    final seen = <String>{};
    final team = <_Match>[], phone = <_Match>[], recent = <_Match>[];
    bool hit(String name, String n) => words
        ? name.toLowerCase().contains(q) || n.toLowerCase().contains(q)
        : n.replaceAll(RegExp(r'\D'), '').contains(q);
    void add(List<_Match> l, String name, String number, _Source src) {
      final key = words ? number.toLowerCase() : number.replaceAll(RegExp(r'[^\d+]'), '');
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
    final text = dialDigits(data?.text?.trim() ?? '');
    if (text.isNotEmpty) _set(text.length > maxDialLength ? text.substring(0, maxDialLength) : text);
  }

  /// Phone: the keypad or the phone's keyboard. The field takes the
  /// keyboard's type when it connects, so it lets go and takes it again.
  void _toggleTyping() {
    HapticFeedback.selectionClick();
    final typing = !_typing;
    setState(() => _typing = typing);
    _focus.unfocus();
    if (typing) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focus.requestFocus();
      });
    }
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
    await placeCall(context, ref, _number.trim(), accountId: _accountId);
    widget.addCallMode.value = false;
    if (sip.hasCall) _ctrl.clear();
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
    final settings = ref.watch(settingsProvider);
    final selected = (_accountId != null ? store.byId(_accountId!) : null) ?? store.defaultAccount;
    final rt = selected == null ? null : sip.runtimes[selected.id];
    final reg = rt?.status ?? RegStatus.off;
    final me = selected == null ? '?' : (selected.displayName.isNotEmpty ? selected.displayName : selected.user);
    final match = _matchFor(_number);
    ref.watch(contactsProvider); // contacts join the matches once loaded
    final matches = _number.isEmpty ? const <_Match>[] : _matches(_number);

    return Column(children: [
      // You (status, accounts) · the account that places the call · your status.
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
        child: Row(children: [
          if (widget.onClose != null)
            RoundIcon(icon: Icons.keyboard_arrow_down, size: 40, tooltip: 'close'.tr(), onTap: widget.onClose)
          else
            Semantics(
              button: true,
              label: 'yourStatus'.tr(),
              child: InkWell(
                customBorder: const CircleBorder(),
                onTap: () => showMeSheet(context),
                child: Avatar(me, size: 40, dot: statusColor(t, settings.effectiveStatus())),
              ),
            ),
          const SizedBox(width: 8),
          Expanded(
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: _AccountPill(
                label: selected?.label ?? 'noAccountsYet'.tr(),
                dot: selected == null ? null : regColor(t, reg),
                onTap: () => _pickAccount(selected?.id),
              ),
            ),
          ),
          const SizedBox(width: 8),
          StatusPill(compact: MediaQuery.sizeOf(context).width < 420),
          const SizedBox(width: 8),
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
      // Matches above the number, then the number and who it is. A long
      // press around the number pastes; on it, the field's own menu does.
      Expanded(
        child: Column(children: [
          Expanded(
            child: matches.isEmpty
                ? GestureDetector(onLongPress: _paste, behavior: HitTestBehavior.opaque)
                : _MatchList(
                    matches: matches,
                    query: matchesByName(_number) ? _number.trim() : _number.replaceAll(RegExp(r'\D'), ''),
                    onFill: _set,
                    onCall: (m) async {
                      await placeCall(context, ref, m.number, accountId: _accountId, name: m.name);
                      if (mounted) _ctrl.clear();
                    },
                  ),
          ),
          Padding(
            padding: EdgeInsets.symmetric(horizontal: isDesktop ? 24 : 8),
            child: Row(children: [
              // The phone's keyboard, for a name or an address; balanced on
              // the other side so the number stays in the middle.
              if (!isDesktop)
                SizedBox.square(
                  dimension: 44,
                  child: IconButton(
                    tooltip: (_typing ? 'dialShowKeypad' : 'dialTypeKeyboard').tr(),
                    onPressed: _toggleTyping,
                    color: t.text2,
                    icon: Icon(_typing ? Icons.dialpad : Icons.keyboard_outlined, size: 22),
                  ),
                ),
              Expanded(
                child: _NumberField(
                  controller: _ctrl,
                  focusNode: _focus,
                  typing: _typing,
                  onSubmit: _call,
                  selectionControls: Theme.of(context).platform == TargetPlatform.android ? _handles : null,
                ),
              ),
              if (!isDesktop) const SizedBox(width: 44),
            ]),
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
          const SizedBox(height: 10),
        ]),
      ),
      _Keypad(
        // Under the phone's keyboard while typing: only Call and delete.
        digits: !_typing,
        onKey: _press,
        onCall: _call,
        onBackspace: _number.isEmpty ? null : _backspace,
        onClear: _clear,
      ),
    ]);
  }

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
  const _NumberField(
      {required this.controller, required this.focusNode, required this.typing, required this.onSubmit, this.selectionControls});
  final TextEditingController controller;
  final FocusNode focusNode;
  final bool typing;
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
        textAlign: TextAlign.center,
        textDirection: ui.TextDirection.ltr,
        keyboardType: isDesktop
            ? TextInputType.text
            // An address is matched letter for letter: no corrections.
            : (typing ? TextInputType.visiblePassword : TextInputType.none),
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

class _DialFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final text = dialDigits(newValue.text);
    return text == newValue.text ? newValue : newValue.copyWith(text: text);
  }
}

class _AccountPill extends StatelessWidget {
  const _AccountPill({required this.label, required this.dot, required this.onTap});
  final String label;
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
          constraints: const BoxConstraints(minHeight: 40),
          padding: const EdgeInsetsDirectional.fromSTEB(14, 0, 10, 0),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (dot != null) ...[Dot(dot!), const SizedBox(width: 8)],
            Flexible(
              child: Text(label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: dot == null ? t.accentText : t.text)),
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
  const _Keypad({this.digits = true, required this.onKey, required this.onCall, required this.onBackspace, required this.onClear});
  final bool digits;
  final ValueChanged<String> onKey;
  final VoidCallback onCall;
  final VoidCallback? onBackspace, onClear;

  static const _keys = [
    ('1', ''), ('2', 'ABC'), ('3', 'DEF'), ('4', 'GHI'), ('5', 'JKL'), ('6', 'MNO'),
    ('7', 'PQRS'), ('8', 'TUV'), ('9', 'WXYZ'), ('*', ''), ('0', '+'), ('#', ''),
  ];

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    return LayoutBuilder(builder: (context, box) {
      final size = math.min((box.maxWidth - 48) / 3.76, MediaQuery.sizeOf(context).height * 0.092).clamp(54.0, 78.0);
      final gap = size * 0.38;
      // 1 2 3 from the left in every language, as on any phone's keypad.
      Widget row(List<Widget> cells) => Row(mainAxisAlignment: MainAxisAlignment.center, textDirection: ui.TextDirection.ltr, children: [
            for (var i = 0; i < cells.length; i++) ...[if (i > 0) SizedBox(width: gap), cells[i]],
          ]);
      return Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Column(children: [
          for (var r = 0; r < (digits ? 4 : 0); r++) ...[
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
                  _words(context, label, const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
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

  /// [text] with what was typed in colour, when it was looked up by name.
  Widget _words(BuildContext context, String text, TextStyle style) {
    final at = matchesByName(query) ? text.toLowerCase().indexOf(query.toLowerCase()) : -1;
    if (at < 0 || at + query.length > text.length) return NameText(text, style: style);
    final on = style.copyWith(color: context.t.accentText);
    // A Latin name in an Arabic list is cut at its own end (see NameText).
    final own = directionOf(text);
    final line = Directionality.of(context);
    return Text.rich(
      TextSpan(children: [
        TextSpan(text: text.substring(0, at), style: style),
        TextSpan(text: text.substring(at, at + query.length), style: on),
        TextSpan(text: text.substring(at + query.length), style: style),
      ]),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      textDirection: own,
      textAlign: own == null || own == line ? null : (line == ui.TextDirection.rtl ? TextAlign.right : TextAlign.left),
    );
  }

  /// The number with the typed digits in bold.
  Widget _highlight(BuildContext context, String number) {
    final t = context.t;
    final base = mono(context, size: 12);
    if (matchesByName(query)) return _words(context, number, base);
    final digitsOnly = number.replaceAll(RegExp(r'\D'), '');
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

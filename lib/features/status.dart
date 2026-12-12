import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../ui/panels.dart';
import '../core/providers.dart';
import '../core/settings.dart';
import '../core/theme.dart';
import '../sip/sip_service.dart';
import '../core/accounts.dart';
import '../ui/widgets.dart';
import 'accounts.dart';
import 'contacts_screen.dart' show StatusRulesScreen;
import 'sign_in.dart';
import 'status_codes.dart';

/// Your status: Available, Ready, Do not disturb — a label, a
/// colour and an icon.
(String, Color, IconData) statusLook(Tokens t, MyStatus s) => switch (s) {
      MyStatus.available => ('statusAvailable'.tr(), t.info, Icons.radio_button_checked),
      MyStatus.ready => ('statusReady'.tr(), t.success, Icons.headset_mic),
      MyStatus.dnd => ('statusDnd'.tr(), t.danger, Icons.do_not_disturb_on),
    };

/// `4:07`, or `1:02:09` past an hour.
String _elapsed(Duration d) {
  // A day or more reads as days ("35 days"), not 843:31:09.
  if (d.inDays >= 1) return 'daysSince'.plural(d.inDays);
  String two(int v) => v.toString().padLeft(2, '0');
  final h = d.inHours, m = d.inMinutes % 60, s = d.inSeconds % 60;
  return h > 0 ? '$h:${two(m)}:${two(s)}' : '$m:${two(s)}';
}

/// You, as the app shows it everywhere: your status and how your accounts
/// are doing, for the avatar and the sheet behind it.
class _Me {
  _Me(this.name, this.account, this.status, this.trouble, this.othersDown);

  /// The default account's display name (or its user), '' with no account.
  final String name;
  final SipAccountConfig? account;
  final MyStatus status;

  /// The default account is not registered: reconnecting (or registering) or failed.
  final RegStatus? trouble;

  /// Other accounts reconnecting or failed.
  final int othersDown;

  static bool _down(RegStatus? s) => s == RegStatus.failed || s == RegStatus.reconnecting || s == RegStatus.registering;

  static _Me of(WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final sip = ref.watch(sipProvider);
    final store = ref.watch(accountsProvider);
    final def = store.defaultAccount ?? store.shownAccount;
    final defStatus = def == null ? null : sip.runtimes[def.id]?.status;
    final others = store.accounts.where((a) => a.enabled && a.id != def?.id && _down(sip.runtimes[a.id]?.status)).length;
    final name = def == null ? '' : (def.displayName.isNotEmpty ? def.displayName : def.user);
    return _Me(name, def, settings.effectiveStatus(), _down(defStatus) && def!.enabled ? defStatus : null, others);
  }

  bool get failed => trouble == RegStatus.failed;
  bool get reconnecting => trouble != null && !failed;

  /// The ring: trouble with the default account over your status.
  Color ring(Tokens t) => failed ? t.danger : (reconnecting ? t.warn : statusLook(t, status).$2);

  /// In words: "Ready", or what is wrong with the default account.
  String word(Tokens t) => failed ? 'notConnected'.tr() : (reconnecting ? 'regReconnecting'.tr() : statusLook(t, status).$1);
}

/// Your avatar: one control for you, in place of an account pill and a
/// status pill side by side. The ring is your status (Ready green, Available
/// blue, Do not disturb red); trouble with the default account takes it over
/// (reconnecting turns amber and spins, failed is red with "!"); any other
/// account reconnecting or failed adds an amber dot. Each state has its own
/// badge shape too, so colour is never the only sign. Tap for [showMeSheet];
/// [onAccount] gets the account picked there to call from (the keypad).
/// [withName] (a computer's wider header) puts your name and status beside it.
class MeAvatar extends ConsumerWidget {
  const MeAvatar({super.key, this.size = 40, this.withName = false, this.callFromId, this.onAccount, this.tappable = true});
  final double size;
  final bool withName;
  final String? callFromId;
  final ValueChanged<String>? onAccount;

  /// Off for the copy inside the sheet itself.
  final bool tappable;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.t;
    final me = _Me.of(ref);
    final ring = me.ring(t);
    final word = me.word(t);
    final still = MediaQuery.disableAnimationsOf(context);
    final badge = size * 0.42;
    final (IconData? glyph, Color ink) = me.failed
        ? (Icons.priority_high, Colors.white)
        : me.reconnecting
            ? (Icons.sync, t.dark ? const Color(0xFF1A1205) : Colors.white)
            : switch (me.status) {
                MyStatus.ready => (Icons.check, t.onSuccess),
                MyStatus.available => (null, Colors.white),
                MyStatus.dnd => (Icons.remove, Colors.white),
              };
    final avatar = SizedBox(
      width: size + 8,
      height: size + 8,
      child: Stack(clipBehavior: Clip.none, alignment: Alignment.center, children: [
        if (me.reconnecting)
          SizedBox.expand(child: CircularProgressIndicator(strokeWidth: 2.5, color: ring, value: still ? 0.75 : null))
        else
          Container(decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: ring, width: 2.5))),
        Avatar(me.name.isEmpty ? '?' : me.name, size: size, wholeNumber: true),
        PositionedDirectional(
          end: -1,
          bottom: -1,
          child: Container(
            width: badge,
            height: badge,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: ring, shape: BoxShape.circle, border: Border.all(color: t.bg, width: 2)),
            child: glyph == null
                ? Container(width: badge * 0.3, height: badge * 0.3, decoration: BoxDecoration(color: ink, shape: BoxShape.circle))
                : Icon(glyph, size: badge * 0.62, color: ink),
          ),
        ),
        if (me.othersDown > 0)
          PositionedDirectional(
            end: 0,
            top: 0,
            child: Container(
              width: size * 0.3,
              height: size * 0.3,
              decoration: BoxDecoration(color: t.warn, shape: BoxShape.circle, border: Border.all(color: t.bg, width: 2)),
            ),
          ),
      ]),
    );
    if (!tappable) return avatar;

    final account = me.account;
    final label = [
      'you'.tr(),
      if (me.name.isNotEmpty) me.name,
      word,
      if (me.othersDown > 0) 'accountsDown'.plural(me.othersDown),
    ].join(', ');
    void open() {
      // Not connected: tapping tries again at once, and the sheet shows how it goes.
      if (me.failed && account != null) ref.read(sipProvider).retryNow(account.id);
      unawaited(showMeSheet(context, callFromId: callFromId).then((id) {
        if (id != null) onAccount?.call(id);
      }));
    }

    if (!withName) {
      return Semantics(
        button: true,
        label: label,
        excludeSemantics: true,
        child: Tooltip(
          message: label,
          child: InkResponse(onTap: open, radius: size * 0.75, child: avatar),
        ),
      );
    }
    return Semantics(
      button: true,
      label: label,
      excludeSemantics: true,
      child: Material(
        color: t.surface,
        shape: StadiumBorder(side: BorderSide(color: t.border)),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: open,
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(2, 2, 8, 2),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              avatar,
              const SizedBox(width: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 150),
                child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(me.name.isEmpty ? 'you'.tr() : me.name,
                      maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
                  Text.rich(
                    TextSpan(children: [
                      TextSpan(text: word, style: TextStyle(color: ring, fontWeight: FontWeight.w600)),
                      if (account != null) TextSpan(text: ' · ${account.label}', style: TextStyle(color: t.text2)),
                    ]),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11.5),
                  ),
                ]),
              ),
              Icon(Icons.keyboard_arrow_down, size: 18, color: t.text2),
            ]),
          ),
        ),
      ),
    );
  }
}

/// The sheet behind your avatar: you, your status (Ready, Available, Do not
/// disturb; each dials its feature codes on the PBX), every account with how
/// it is registered and Retry, and Add account. Opened from the keypad
/// ([callFromId] set) a tap on an account picks it to call from and pops its id.
Future<String?> showMeSheet(BuildContext context, {String? callFromId}) => showPickerPanel<String>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => _MeSheet(callFromId: callFromId),
    );

class _MeSheet extends ConsumerWidget {
  const _MeSheet({this.callFromId});
  final String? callFromId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = context.t;
    final settings = ref.watch(settingsProvider);
    final sip = ref.watch(sipProvider);
    final accounts = ref.watch(accountsProvider).accounts.where((a) => a.enabled).toList();
    final me = _Me.of(ref);
    final current = settings.status;
    final nav = Navigator.of(context);
    final picking = callFromId != null;

    Widget option(MyStatus s, String help) {
      final (label, color, icon) = statusLook(t, s);
      final on = current == s;
      return ListTile(
        leading: Icon(icon, color: color),
        title: Text(label, style: const TextStyle(fontWeight: FontWeight.w700)),
        subtitle: Text(help, style: TextStyle(fontSize: 12.5, color: t.text2)),
        trailing: on ? Icon(Icons.check, color: color) : null,
        selected: on,
        selectedTileColor: color.withValues(alpha: 0.08),
        onTap: () {
          nav.pop();
          sip.setMyStatus(s);
        },
      );
    }

    Widget link(IconData icon, String title, Widget page, {String? subtitle}) => ListTile(
          leading: Icon(icon, color: t.text2),
          title: Text(title),
          subtitle: subtitle == null ? null : Text(subtitle, style: TextStyle(fontSize: 12.5, color: t.text2)),
          trailing: Icon(Icons.chevron_right, color: t.text2),
          onTap: () {
            nav.pop();
            nav.push(MaterialPageRoute(builder: (_) => page));
          },
        );

    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.only(bottom: 8),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          ListTile(
            leading: const MeAvatar(size: 44, tappable: false),
            title: Text(me.name.isEmpty ? 'you'.tr() : me.name, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
            subtitle: StreamBuilder<void>(
              stream: Stream.periodic(const Duration(seconds: 1)),
              builder: (_, _) {
                final since = settings.statusSince;
                final time = me.trouble == null && since.millisecondsSinceEpoch > 0 && me.status == current
                    ? ' · ${_elapsed(DateTime.now().difference(since))}'
                    : '';
                return Text.rich(TextSpan(children: [
                  TextSpan(text: me.word(t), style: TextStyle(color: me.ring(t), fontWeight: FontWeight.w600)),
                  if (time.isNotEmpty) TextSpan(text: time, style: mono(context, size: 12.5)),
                  if (me.othersDown > 0) TextSpan(text: '\n${'accountsDown'.plural(me.othersDown)}', style: TextStyle(color: t.warn)),
                ]));
              },
            ),
          ),
          Divider(height: 1, color: t.border),
          option(MyStatus.ready, 'helpReady'.tr()),
          option(MyStatus.available, 'helpAvailable'.tr()),
          option(MyStatus.dnd, 'helpDnd'.tr()),
          Divider(height: 1, color: t.border),
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(16, 4, 16, 0),
            child: SectionLabel(picking ? 'callFrom'.tr() : 'tabAccounts'.tr()),
          ),
          for (final a in accounts)
            Builder(builder: (context) {
              final rt = sip.runtimes[a.id];
              final status = rt?.status ?? RegStatus.registering;
              final down = status == RegStatus.failed || status == RegStatus.reconnecting;
              return ListTile(
                leading: Padding(padding: const EdgeInsetsDirectional.only(start: 6), child: Dot(regColor(t, status), size: 11)),
                minLeadingWidth: 20,
                title: Text('${a.label} · ${a.user}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w700)),
                subtitle: Text(regText(rt), style: mono(context, size: 11.5, color: regColor(t, status))),
                trailing: down
                    ? TextButton(onPressed: () => sip.retryNow(a.id), child: Text('retryNow'.tr()))
                    : (picking && a.id == callFromId ? Icon(Icons.check_circle, color: t.accentText) : null),
                onTap: () {
                  if (picking) {
                    nav.pop(a.id);
                  } else {
                    nav.pop();
                    nav.push(MaterialPageRoute(builder: (_) => const AccountsScreen()));
                  }
                },
              );
            }),
          ListTile(
            leading: Padding(padding: const EdgeInsetsDirectional.only(start: 2), child: Icon(Icons.add, color: t.accentText)),
            minLeadingWidth: 20,
            title: Text('addAccount'.tr(), style: TextStyle(fontWeight: FontWeight.w700, color: t.accentText)),
            onTap: () {
              nav.pop();
              nav.push(MaterialPageRoute(builder: (_) => const SignInScreen(another: true)));
            },
          ),
          Divider(height: 1, color: t.border),
          link(Icons.schedule, 'statusRules'.tr(), const StatusRulesScreen()),
          link(Icons.dialpad, 'statusCodes'.tr(), const StatusCodesScreen(), subtitle: 'statusCodesSub'.tr()),
          link(Icons.dns_outlined, 'manageAccounts'.tr(), const AccountsScreen()),
        ]),
      ),
    );
  }
}

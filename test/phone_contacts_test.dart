import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medut_phone/core/contacts.dart';
import 'package:medut_phone/features/contacts_screen.dart' show saveToContacts;

/// The phone's address book through the contacts plugin, faked.
const _channel = MethodChannel('flutter_contacts');

Map<String, Object?> _contact(String id, String? name, List<String> numbers) => {
      'id': id,
      'displayName': name,
      'phones': [
        for (final n in numbers) {'number': n, 'label': {'label': 'mobile'}},
      ],
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <MethodCall>[];
  var permission = 'granted';

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    calls.clear();
    permission = 'granted';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'permissions.request' || 'permissions.check':
          return permission;
        case 'crud.getAll':
          return [
            _contact('1', 'Sara Adel', ['214', '+20 100 123 4567']),
            _contact('2', null, ['220']),
            _contact('3', 'No number', []),
          ];
      }
      return null;
    });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
  });

  test('loads the phone contacts that have a number, asking for read access and the numbers only', () async {
    final contacts = ContactsService();
    await contacts.load(ask: true);

    expect(contacts.permitted, isTrue);
    final request = calls.firstWhere((c) => c.method == 'permissions.request');
    expect((request.arguments as Map)['type'], 'read');
    final getAll = calls.firstWhere((c) => c.method == 'crud.getAll');
    expect((getAll.arguments as Map)['properties'], ['phone']);

    expect(contacts.contacts.map((c) => c.name), ['', 'Sara Adel']); // a contact with no name keeps its number
    expect(contacts.nameFor('214'), 'Sara Adel');
    expect(contacts.nameFor('+201001234567'), 'Sara Adel');
  });

  test('without read access nothing is loaded', () async {
    permission = 'denied';
    final contacts = ContactsService();
    await contacts.load(ask: true);

    expect(contacts.permitted, isFalse);
    expect(calls.where((c) => c.method == 'crud.getAll'), isEmpty);
    expect(contacts.contacts, isEmpty);
  });

  testWidgets("Save to contacts on a phone: when the new-contact screen can't open, it returns false instead of failing", (tester) async {
    // The plugin opens the phone's own screen only on a real Android or iOS
    // device (checked on the phone); here it refuses, as a phone without a
    // contacts app would.
    late BuildContext context;
    await tester.pumpWidget(Builder(builder: (c) {
      context = c;
      return const SizedBox();
    }));
    expect(await saveToContacts(context, ContactsService(), '01009876543'), isFalse);
    debugDefaultTargetPlatformOverride = null; // a widget test must end with it unset
  });
}

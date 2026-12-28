// The twelve words, asked for after the first conversation: a reminder until
// they are written down, and a place to see them after that.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/crypto_ui/recovery_setup_screen.dart';
import 'package:lumen/crypto_ui/recovery_show_screen.dart';
import 'package:lumen/crypto_ui/recovery_words.dart';
import 'package:lumen/providers/auth_provider.dart';
import 'package:lumen/providers/key_manager_provider.dart';
import 'package:lumen/providers/words_pending_provider.dart';
import 'package:lumen/screens/dashboard/privacy_sheet.dart';
import 'package:lumen/security/app_lock_provider.dart';
import 'package:lumen/services/words_pending_store.dart';
import 'package:lumen/theme/lumen_theme.dart';

import '../app_lock_test.dart' show FakeAuthenticator;
import '../support/memory_words_pending.dart';
import '../support/signed_in.dart';

void main() {
  test('the file holds account ids, one a line, and only those owed', () async {
    final dir = Directory.systemTemp.createTempSync('words_pending');
    addTearDown(() => dir.deleteSync(recursive: true));
    final store = FileWordsPendingStore(directoryProvider: () async => dir);
    expect(await store.read('a'), isFalse);
    await store.write('a');
    await store.write('b');
    await store.clear('a');
    expect(await store.read('a'), isFalse);
    expect(await store.read('b'), isTrue);
    expect(File('${dir.path}/words_pending').readAsStringSync(), 'b');
    await store.clearAll();
    expect(await store.read('b'), isFalse);
  });

  late MemoryWordsPending words;
  setUp(() => words = MemoryWordsPending());

  Future<void> mount(WidgetTester tester, Widget child) async {
    tester.view
      ..physicalSize = const Size(390, 844)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final keys = FakeKeyManager();
    await tester.runAsync(() => keys.createAccountKeys('user-1'));
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ...signedInWithKeys,
        keyManagerProvider.overrideWithValue(keys),
        wordsPendingStoreProvider.overrideWithValue(words),
        lockAuthenticatorProvider.overrideWithValue(FakeAuthenticator()),
      ],
      child: MaterialApp(
        theme: LumenTheme.light(),
        home: Scaffold(
          body: Consumer(builder: (_, ref, __) {
            ref.watch(authProvider);
            return child;
          }),
        ),
      ),
    ));
    await _frames(tester);
  }

  const reminder = Key('wordsReminder');

  testWidgets('owed: the reminder opens the writing down, and stays until then',
      (tester) async {
    words.ids.add('user-1');
    await mount(tester, const WordsReminder());
    await tester.tap(find.byKey(reminder));
    await _frames(tester);
    expect(find.byType(RecoverySetupScreen), findsOneWidget);
    tester.state<NavigatorState>(find.byType(Navigator).first).pop();
    await _frames(tester);
    expect(find.byKey(reminder), findsOneWidget);

    final scope =
        ProviderScope.containerOf(tester.element(find.byType(WordsReminder)));
    await scope.read(wordsPendingProvider.notifier).written('user-1');
    await _frames(tester);
    expect(find.byKey(reminder), findsNothing);
  });

  testWidgets('not owed: no reminder, and Privacy still shows the words',
      (tester) async {
    await mount(
        tester,
        const Column(children: [
          WordsReminder(),
          Expanded(child: SingleChildScrollView(child: PrivacySheet())),
        ]));
    expect(find.byKey(reminder), findsNothing);
    final tile = find.byKey(const Key('recoveryWordsTile'));
    await tester.ensureVisible(tile);
    await tester.pump();
    await tester.tap(tile);
    await _frames(tester);
    expect(find.byType(RecoveryShowScreen), findsOneWidget);
  });
}

Future<void> _frames(WidgetTester tester) async {
  await tester
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
  for (var i = 0; i < 50; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

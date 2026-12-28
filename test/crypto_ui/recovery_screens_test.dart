// ignore_for_file: avoid_print
// LM-91 screens: warning placement, confirmation gate, re-entry, show-later
// re-auth, and that nothing prints the phrase.
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/crypto_ui/recovery_copy.dart';
import 'package:lumen/crypto_ui/recovery_entry_controller.dart';
import 'package:lumen/crypto_ui/recovery_entry_screen.dart';
import 'package:lumen/crypto_ui/recovery_setup_controller.dart';
import 'package:lumen/crypto_ui/recovery_setup_screen.dart';
import 'package:lumen/crypto_ui/recovery_show_controller.dart';
import 'package:lumen/crypto_ui/recovery_show_screen.dart';
import 'package:lumen/crypto_ui/recovery_word_list.dart';
import 'package:lumen/security/app_lock.dart';
import 'package:lumen/security/app_lock_provider.dart';
import 'package:lumen/theme/lumen_theme.dart';

const _user = 'user-1';

/// A tall screen so all 12 fields and the button are on it at once.
void _tall(WidgetTester tester) {
  tester.view.physicalSize = const Size(800, 2600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget _app(Widget home, {List<Override> overrides = const []}) =>
    ProviderScope(
      overrides: overrides,
      child: MaterialApp(theme: LumenTheme.light(), home: home),
    );

/// Runs [body] while capturing every line printed in the zone.
Future<List<String>> _capturePrints(Future<void> Function() body) async {
  final lines = <String>[];
  await runZoned(body,
      zoneSpecification: ZoneSpecification(
          print: (self, parent, zone, line) => lines.add(line)));
  return lines;
}

class _Auth implements LockAuthenticator {
  _Auth(this.passes);
  final bool passes;
  final reasons = <String>[];
  @override
  Future<bool> isAvailable() async => true;
  @override
  Future<bool> authenticate(String reason) async {
    reasons.add(reason);
    return passes;
  }
}

void main() {
  group('setup screen', () {
    testWidgets('warning before the phrase; phrase; warning at confirmation',
        (tester) async {
      final keys = FakeKeyManager();
      await tester.runAsync(() => keys.createAccountKeys(_user));
      var completed = 0;
      final c = RecoverySetupController(
          keyManager: keys,
          reauth: (_) async => true,
          onComplete: () async => completed++);
      await tester.pumpWidget(_app(RecoverySetupScreen(controller: c)));

      // 1. Explanation: warning visible, no words anywhere.
      expect(find.text(RecoveryCopy.lossWarning), findsOneWidget);
      expect(find.byKey(const Key('phraseGrid')), findsNothing);

      await tester.ensureVisible(find.byKey(const Key('explainContinue')));
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('explainContinue')));
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });
      await tester.pump();

      // 2. Phrase shown, 12 numbered words, not selectable.
      expect(find.byKey(const Key('phraseGrid')), findsOneWidget);
      final words = c.words;
      expect(words.length, 12);
      for (var i = 0; i < 12; i++) {
        expect(find.text('${i + 1}. ${words[i]}'), findsOneWidget);
      }
      expect(find.byType(SelectableText), findsNothing);

      await tester.ensureVisible(find.byKey(const Key('phraseContinue')));
      await tester.tap(find.byKey(const Key('phraseContinue')));
      await tester.pump();

      // 3. Confirmation: warning again, no words on screen.
      expect(find.text(RecoveryCopy.lossWarning), findsOneWidget);
      expect(find.byKey(const Key('phraseGrid')), findsNothing);
      for (final w in words) {
        expect(_phraseLine(w), findsNothing);
      }

      // Wrong words: refused, setup not completed, no hint of which.
      for (var i = 0; i < 3; i++) {
        await tester.enterText(find.byKey(Key('confirmField-$i')), 'zoo');
      }
      await tester.ensureVisible(find.byKey(const Key('confirmSubmit')));
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('confirmSubmit')));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pump();
      expect(find.text(RecoveryCopy.confirmWrong), findsOneWidget);
      expect(completed, 0);

      // Right words finish.
      for (var i = 0; i < 3; i++) {
        await tester.enterText(
            find.byKey(Key('confirmField-$i')), words[c.confirmPositions[i]]);
      }
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('confirmSubmit')));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pump();
      expect(completed, 1);
      expect(c.step, RecoverySetupStep.done);
    });

    testWidgets('the setup screens turn the capture guard on, then off',
        (tester) async {
      final calls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('lumen/secure_screen'), (call) async {
        calls.add(call);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('lumen/secure_screen'), null));
      final c = RecoverySetupController(
          keyManager: FakeKeyManager(),
          reauth: (_) async => true,
          onComplete: () async {});
      await tester.pumpWidget(_app(RecoverySetupScreen(controller: c)));
      expect(calls.map((m) => m.arguments), [true]);
      await tester.pumpWidget(_app(const SizedBox()));
      expect(calls.map((m) => m.arguments), [true, false]);
    });
  });

  group('the explanation step', () {
    RecoverySetupController controller() => RecoverySetupController(
        keyManager: FakeKeyManager(),
        reauth: (_) async => true,
        onComplete: () async {});

    const title = 'Your conversations have their own key.';
    const lost = 'What if I lose my phone?';
    const lostAnswer =
        'Type your twelve words on the new one and your journal opens again.';
    const both = 'What if I lose the words too?';
    const bothAnswer =
        'Then your saved conversations stay locked for good, even for us. What '
        'Lumen remembers about people and places is stored separately.';

    testWidgets('the new wording, with two questions that open one at a time',
        (tester) async {
      _tall(tester);
      await tester
          .pumpWidget(_app(RecoverySetupScreen(controller: controller())));
      await tester.pumpAndSettle();
      expect(find.text(title, findRichText: true), findsNothing,
          reason: 'broken into two lines at normal size');
      expect(find.text(title.replaceFirst(' have', '\nhave')), findsOneWidget);
      expect(
          find.text('It lives on this phone. Twelve words are your spare, so '
              'grab a pen and paper.'),
          findsOneWidget);
      expect(find.text(RecoveryCopy.lossWarning), findsOneWidget);
      expect(find.text('I have a pen. Show my words'), findsOneWidget);
      expect(find.text('Not now'), findsOneWidget);
      expect(find.text(lostAnswer), findsNothing);
      expect(find.text(bothAnswer), findsNothing);

      await tester.tap(find.text(lost));
      await tester.pump();
      expect(find.text(lostAnswer), findsOneWidget);
      await tester.tap(find.text(both));
      await tester.pump();
      expect(find.text(bothAnswer), findsOneWidget);
      expect(find.text(lostAnswer), findsNothing);
      await tester.tap(find.text(both));
      await tester.pump();
      expect(find.text(bothAnswer), findsNothing);
    });

    testWidgets(
        'a release build without the owner approval shows the old '
        'explanation, with the warning', (tester) async {
      _tall(tester);
      await tester.pumpWidget(_app(
          RecoverySetupScreen(controller: controller(), releaseMode: true)));
      await tester.pumpAndSettle();
      expect(find.text(RecoveryCopy.explainTitle), findsOneWidget);
      for (final p in RecoveryCopy.explainParagraphs) {
        expect(find.text(p), findsOneWidget);
      }
      expect(find.textContaining('have their own key'), findsNothing);
      expect(find.text(lost), findsNothing);
      expect(find.text(both), findsNothing);
      expect(find.text(RecoveryCopy.lossWarning), findsOneWidget);
      expect(find.byKey(const Key('explainContinue')), findsOneWidget);
      expect(find.byKey(const Key('explainBack')), findsOneWidget);
    });

    test('the new wording waits for approval in release builds only', () {
      final old = RecoveryCopy.explanation(releaseMode: true);
      expect(old.title, RecoveryCopy.explainTitle);
      expect(old.paragraphs, RecoveryCopy.explainParagraphs);
      expect(old.questions, isEmpty);
      for (final copy in [
        RecoveryCopy.explanation(releaseMode: true, approved: true),
        RecoveryCopy.explanation(releaseMode: false),
      ]) {
        expect(copy.title, title);
        expect(copy.questions.map((q) => q.answer), [lostAnswer, bothAnswer]);
      }
    });

    testWidgets(
        'a small phone at 200% text scrolls, without overflow, to '
        'both buttons', (tester) async {
      tester.view.physicalSize = const Size(375, 667);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      for (final releaseMode in [false, true]) {
        await tester.pumpWidget(MaterialApp(
          theme: LumenTheme.light(),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(2),
                disableAnimations: true),
            child: child!,
          ),
          home: RecoverySetupScreen(
              key: ValueKey(releaseMode),
              controller: controller(),
              releaseMode: releaseMode),
        ));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        for (final key in ['explainContinue', 'explainBack']) {
          await tester.ensureVisible(find.byKey(Key(key)));
          await tester.pump();
          expect(find.byKey(Key(key)).hitTestable(), findsOneWidget);
          expect(tester.getSize(find.byKey(Key(key))).height,
              greaterThanOrEqualTo(44));
        }
      }
    });
  });

  group('re-entry screen', () {
    Future<(FakeKeyManager, AccountKeys)> oldPhone() async {
      final k = FakeKeyManager();
      return (k, await k.createAccountKeys(_user));
    }

    testWidgets('typing 12 words with autocomplete restores the phone',
        (tester) async {
      final (_, account) = await oldPhone();
      final newPhone = FakeKeyManager();
      final c = RecoveryEntryController(
          keyManager: newPhone,
          userId: _user,
          fetchBundle: () async => account.bundle);
      _tall(tester);
      await tester.pumpWidget(_app(RecoveryEntryScreen(controller: c)));

      // Autocomplete: a prefix offers list words; tapping one fills the field.
      final first = account.phrase.words[0];
      // The shortest prefix whose first five matches include the word.
      final prefix = [
        for (var n = 1; n <= first.length; n++) first.substring(0, n),
      ].firstWhere((p) => const Bip39WordList().suggest(p).contains(first));
      await tester.tap(find.byKey(const Key('entryField-0')));
      await tester.enterText(find.byKey(const Key('entryField-0')), prefix);
      await tester.pump();
      expect(find.byKey(Key('suggestion-$first')), findsOneWidget);
      await tester.tap(find.byKey(Key('suggestion-$first')));
      await tester.pump();
      expect(c.wordAt(0), first);

      for (var i = 1; i < 12; i++) {
        await tester.ensureVisible(find.byKey(Key('entryField-$i')));
        await tester.enterText(
            find.byKey(Key('entryField-$i')), account.phrase.words[i]);
      }
      await tester.ensureVisible(find.byKey(const Key('entrySubmit')));
      await tester.pump();
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('entrySubmit')));
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });
      await tester.pump();
      expect(c.restored, isTrue);
      expect(newPhone.isUnlocked, isTrue);
    });

    testWidgets('a wrong phrase shows the fixed refusal and stays',
        (tester) async {
      final (_, account) = await oldPhone();
      final c = RecoveryEntryController(
          keyManager: FakeKeyManager(),
          userId: _user,
          fetchBundle: () async => account.bundle);
      _tall(tester);
      await tester.pumpWidget(_app(RecoveryEntryScreen(controller: c)));
      final other = RecoveryPhrase.generate().words;
      for (var i = 0; i < 12; i++) {
        await tester.ensureVisible(find.byKey(Key('entryField-$i')));
        await tester.enterText(find.byKey(Key('entryField-$i')), other[i]);
      }
      await tester.ensureVisible(find.byKey(const Key('entrySubmit')));
      await tester.pump();
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('entrySubmit')));
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });
      await tester.pump();
      expect(find.text(RecoveryCopy.entryWrongPhrase), findsOneWidget);
      expect(c.restored, isFalse);
    });
  });

  group('show screen', () {
    testWidgets('denied re-auth keeps the words hidden', (tester) async {
      final keys = FakeKeyManager();
      final account = await keys.createAccountKeys(_user);
      final auth = _Auth(false);
      await tester.pumpWidget(_app(
        Builder(
          builder: (context) => RecoveryShowScreen(
              controller: RecoveryShowController(
                  keyManager: keys, reauth: appReauth(context))),
        ),
        overrides: [lockAuthenticatorProvider.overrideWithValue(auth)],
      ));
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('showReveal')));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pump();
      expect(auth.reasons, [RecoveryCopy.showReauthReason]);
      expect(find.byKey(const Key('phraseGrid')), findsNothing);
      expect(find.text(RecoveryCopy.showDenied), findsOneWidget);
      for (final w in account.phrase.words) {
        expect(_phraseLine(w), findsNothing);
      }
    });

    testWidgets('passed re-auth shows the words; leaving the app hides them',
        (tester) async {
      final keys = FakeKeyManager();
      final account = await keys.createAccountKeys(_user);
      final auth = _Auth(true);
      await tester.pumpWidget(_app(
        Builder(
          builder: (context) => RecoveryShowScreen(
              controller: RecoveryShowController(
                  keyManager: keys, reauth: appReauth(context))),
        ),
        overrides: [lockAuthenticatorProvider.overrideWithValue(auth)],
      ));
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('showReveal')));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pump();
      expect(find.text('1. ${account.phrase.words[0]}'), findsOneWidget);
      expect(find.text(RecoveryCopy.lossWarning), findsOneWidget);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(find.byKey(const Key('phraseGrid')), findsNothing);
      expect(find.byKey(const Key('showReveal')), findsOneWidget);
    });
  });

  group('the phrase stays out of logs, clipboard and source', () {
    test('a full setup, re-entry and show run prints nothing with a word',
        () async {
      final printed = await _capturePrints(() async {
        final keys = FakeKeyManager();
        final done = await keys.createAccountKeys(_user);
        final s = RecoverySetupController(
            keyManager: keys,
            reauth: (_) async => true,
            onComplete: () async {});
        await s.start();
        final words = [...s.words];
        s.continueToConfirm();
        await s.submitConfirmation(['zoo', 'zoo', 'zoo']);
        await s
            .submitConfirmation([for (final i in s.confirmPositions) words[i]]);

        final e = RecoveryEntryController(
            keyManager: FakeKeyManager(),
            userId: _user,
            fetchBundle: () async => done.bundle);
        for (var i = 0; i < 12; i++) {
          e.setWord(i, words[i]);
        }
        await e.submit();

        final shown =
            RecoveryShowController(keyManager: keys, reauth: (_) async => true);
        await shown.reveal();
        // Errors and string forms too.
        print(s.error);
        print(e.error);
        print(done.phrase);
        print(KeyManagementException(KeyFailure.wrongPhrase));
        expect(shown.words, words);
        printedWords = words;
      });
      for (final line in printed) {
        for (final w in printedWords) {
          expect(RegExp('\\b$w\\b').hasMatch(line), isFalse,
              reason: 'a printed line carries a phrase word');
        }
      }
    });

    test('the screens never touch the clipboard or print', () {
      final banned =
          RegExp(r'\b(Clipboard|print|debugPrint|developer\.log|stderr|stdout|'
              r'SelectableText|Share)\b');
      final offenders = <String>[];
      for (final f in Directory('lib/crypto_ui')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))) {
        final lines = f.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final code = lines[i].split('//').first;
          if (banned.hasMatch(code)) offenders.add('${f.path}:${i + 1}');
        }
      }
      expect(offenders, isEmpty);
    });

    test('the loss warning is the ticket draft, verbatim', () {
      expect(
          RecoveryCopy.lossWarning,
          "If you lose all your devices and this phrase, your journal is gone "
          "for good. We can't get it back, because we never have your key. "
          "That's the point.");
    });
  });
}

List<String> printedWords = const [];

/// A phrase word as the grid draws it ("3. hat"). Matching the whole numbered
/// line, not a substring, keeps a random word like "hat" from matching the
/// static copy ("that").
Finder _phraseLine(String word) => find.byWidgetPredicate((w) =>
    w is Text &&
    RegExp('^\\d+\\. ${RegExp.escape(word)}\$').hasMatch(w.data ?? ''));

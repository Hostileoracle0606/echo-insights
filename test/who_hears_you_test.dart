// LM-53: the "Who hears you" screen, its first-mic-tap gate, and the privacy
// sheet entry.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/audio/voice_engine.dart' show MicPermission;
import 'package:lumen/logic/turn_state.dart';
import 'package:lumen/models/journal_state.dart';
import 'package:lumen/privacy/draft_copy.dart';
import 'package:lumen/privacy/privacy_claims.dart';
import 'package:lumen/providers/auth_provider.dart';
import 'package:lumen/services/key_setup_service.dart' show OldRows;
import 'package:lumen/providers/journal_provider.dart';
import 'package:lumen/providers/privacy_screen_provider.dart';
import 'package:lumen/screens/dashboard/privacy_sheet.dart';
import 'package:lumen/screens/journal/journal_screen.dart';
import 'package:lumen/screens/privacy/who_hears_you_screen.dart';
import 'package:lumen/screens/setup/microphone_screen.dart';
import 'package:lumen/theme/lumen_theme.dart';

import 'support/signed_in.dart';

class _Journal extends JournalNotifier {
  int starts = 0;

  /// Leaving for the card, not yet done.
  final leaving = Completer<NotebookTransitionResult>();

  @override
  Future<NotebookTransitionResult> leaveNotebookForCard() => leaving.future;

  @override
  JournalState build() => JournalState.empty();

  @override
  SessionStatus get status => SessionStatus.idle;

  @override
  List<ConversationTurn> get conversation => const [];

  @override
  Future<NotebookTransitionResult> startSession() async {
    starts += 1;
    return const NotebookTransitionResult.success();
  }
}

class _OpeningJournal extends _Journal {
  final entered = <({bool autoStart, bool offTheRecord, bool opened})>[];

  @override
  Future<NotebookTransitionResult> enterNotebook(
    String notebookId, {
    bool autoStart = false,
    bool offTheRecord = false,
    Future<bool> Function()? beforeOpening,
  }) async {
    // As a new notebook: Lumen opens it unless the gate says no.
    final opened = await beforeOpening!();
    entered.add((
      autoStart: autoStart,
      offTheRecord: offTheRecord,
      opened: opened,
    ));
    return const NotebookTransitionResult.success();
  }
}

/// [read] decides the profile read; [marked] counts the RPC calls.
class _Seen extends PrivacyScreenSeen {
  _Seen(this.read);
  final Future<bool> Function() read;
  int marked = 0;

  @override
  Future<bool> build() {
    // As the real one: the account is watched from the notebook's first frame.
    ref.watch(authProvider);
    return read();
  }

  @override
  Future<void> markSeen() async {
    marked += 1;
    state = const AsyncData(true);
  }
}

/// The microphone already allowed: the gate's last step shows nothing.
final _micAllowed =
    micPermissionProvider.overrideWithValue(() async => MicPermission.granted);

Future<void> _frames(WidgetTester tester, {int count = 30}) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

Future<void> _pumpScreen(WidgetTester tester, WhoHearsYouScreen screen) async {
  tester.view
    ..physicalSize = const Size(402, 3200)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(theme: LumenTheme.light(), home: screen),
  );
}

Future<(_Journal, _Seen)> _pumpJournal(
  WidgetTester tester,
  Future<bool> Function() read, {
  Override? mic,
}) async {
  final journal = _Journal();
  final seen = _Seen(read);
  tester.view
    ..physicalSize = const Size(402, 874)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        journalProvider.overrideWith(() => journal),
        privacyScreenSeenProvider.overrideWith(() => seen),
        mic ?? _micAllowed,
        ...signedInWithKeys,
      ],
      child: MaterialApp(
        theme: LumenTheme.light(),
        home: const JournalScreen(),
      ),
    ),
  );
  await _frames(tester);
  return (journal, seen);
}

Future<void> _tapMic(WidgetTester tester) async {
  await tester.tap(find.bySemanticsLabel('Microphone'));
  await _frames(tester);
}

void main() {
  group('the screen', () {
    testWidgets(
        'shows the MVP privacy lines, labelled draft, only for an '
        'encrypted account', (t) async {
      await _pumpScreen(
          t, const WhoHearsYouScreen(conversationsEncrypted: true));
      expect(find.byKey(const Key('draftPrivacyNote')), findsOneWidget);
      expect(find.text(draftPrivacyLabel), findsOneWidget);
      for (final line in draftPrivacyLines) {
        expect(find.text(line), findsOneWidget);
      }
    });

    testWidgets(
        'no draft line while keys are missing or old plaintext rows '
        'remain', (t) async {
      await _pumpScreen(t, const WhoHearsYouScreen());
      expect(find.byKey(const Key('draftPrivacyNote')), findsNothing);
    });

    test('the draft is off in a release build until the owner approves it', () {
      expect(
          showDraftPrivacyCopy(conversationsEncrypted: true, releaseMode: true),
          isFalse);
      expect(
          showDraftPrivacyCopy(
              conversationsEncrypted: true, releaseMode: true, approved: true),
          isTrue);
      expect(
          showDraftPrivacyCopy(
              conversationsEncrypted: false, releaseMode: true, approved: true),
          isFalse,
          reason: 'approval never overrides a missing key');
      expect(ownerApprovedPrivacyCopy, isFalse);
    });

    test(
        'the draft limits "cannot read" to at rest in our database, gives the '
        'real retention, and says whose log it is', () {
      final all = draftPrivacyLines.join(' ');
      expect(all, contains('At rest in our database we cannot read them'));
      expect('cannot read'.allMatches(all).length, 1,
          reason: 'the only "cannot read" is the one limited to the database');
      expect(all, contains('about a week'));
      expect(all,
          contains('Google may keep prompts and responses in its own logs'));
      expect(all, contains('stored readable'));
      expect(all, contains('we keep a written log of our own access'));
      expect(all, contains('live voice conversation'));
      expect(all, isNot(contains('briefly')));
      expect(all, isNot(contains('locked and logged')));
    });

    testWidgets('names every party, with the "today" Google line', (t) async {
      await _pumpScreen(t, const WhoHearsYouScreen());
      for (final name in [
        'Google',
        'Amazon Web Services',
        'Supabase',
        'Us',
        'Anyone holding your phone',
      ]) {
        expect(find.text(name), findsOneWidget);
      }
      expect(find.text(googleClaim(verified: false)), findsOneWidget);
      expect(find.text(googleClaim(verified: true)), findsNothing);
      expect(find.textContaining('train'), findsNothing);
      expect(find.text(supabaseClaim), findsOneWidget);
      expect(find.textContaining('could technically read it'), findsOneWidget);
      expect(find.text(usClaim), findsOneWidget);
      expect(find.text(phoneClaim), findsOneWidget);
      expect(find.text(exportClaim), findsOneWidget);
      expect(find.text(reachClaim), findsOneWidget);
      expect(find.textContaining('everyone'), findsNothing);
      // Not the first time: no start button.
      expect(find.byKey(const Key('privacyContinue')), findsNothing);
    });

    testWidgets('paid tier verified shows the "after billing" claim',
        (t) async {
      await _pumpScreen(t, const WhoHearsYouScreen(paidTierVerified: true));
      expect(find.text(googleClaim(verified: true)), findsOneWidget);
      expect(find.text(googleClaim(verified: false)), findsNothing);
      expect(
        find.textContaining('does not use them to train its models'),
        findsOneWidget,
      );
      expect(
        find.textContaining('abuse detection and legal reasons'),
        findsOneWidget,
      );
    });

    testWidgets('the encryption line needs verification', (t) async {
      await _pumpScreen(t, const WhoHearsYouScreen());
      expect(find.text(supabaseEncryptedClaim), findsNothing);
      await _pumpScreen(
        t,
        const WhoHearsYouScreen(supabaseEncryptionVerified: true),
      );
      expect(find.text(supabaseEncryptedClaim), findsOneWidget);
    });

    testWidgets('lines for unshipped controls stay hidden', (t) async {
      await _pumpScreen(t, const WhoHearsYouScreen(shipped: {}));
      for (final line in gatedClaims.values) {
        expect(find.text(line), findsNothing);
      }
    });

    testWidgets('the app shows every shipped control', (t) async {
      await _pumpScreen(t, const WhoHearsYouScreen());
      for (final entry in gatedClaims.entries) {
        expect(
          find.text(entry.value),
          shipped.contains(entry.key) ? findsOneWidget : findsNothing,
          reason: '${entry.key}',
        );
      }
    });

    testWidgets(
        'for a sealed account the Forget line says the name is always '
        'replaced in saved words (no opt-in)', (t) async {
      await _pumpScreen(
        t,
        const WhoHearsYouScreen(
            shipped: {PrivacyFeature.forgetPerson}, sealedAccount: true),
      );
      expect(find.text(forgetPersonSealedClaim), findsOneWidget);
      expect(
          find.text(gatedClaims[PrivacyFeature.forgetPerson]!), findsNothing);
      expect(forgetPersonSealedClaim, isNot(contains('you can also erase')));
      expect(forgetPersonSealedClaim, contains('always'));
      expect(forgetPersonSealedClaim, contains('two or more words'));
    });

    testWidgets('Supabase says what is true for each kind of account',
        (t) async {
      // Old account (plaintext rows): the existing line.
      await _pumpScreen(t, const WhoHearsYouScreen());
      expect(find.textContaining("isn't encrypted with a key only you hold"),
          findsOneWidget);

      // Sealed account, no plaintext left: conversations are ciphertext, the
      // memory graph is readable by us.
      await _pumpScreen(
          t,
          const WhoHearsYouScreen(
              sealedAccount: true,
              conversationsEncrypted: true,
              oldRows: OldRows.none));
      expect(find.textContaining("isn't encrypted"), findsNothing);
      expect(find.text(supabaseSealedClaim), findsOneWidget);
      expect(supabaseSealedClaim, contains('ciphertext'));
      expect(supabaseSealedClaim, contains('stored readable'));
      expect(supabaseSealedClaim, contains('written rule'));

      // Sealed account that still has old plaintext rows: says so.
      await _pumpScreen(t,
          const WhoHearsYouScreen(sealedAccount: true, oldRows: OldRows.some));
      expect(find.text(supabaseSealedWithOldRowsClaim), findsOneWidget);
      expect(supabaseSealedWithOldRowsClaim, contains('older'));

      // Sealed account, the check could not be made (offline): the sealed line
      // without any sentence about older rows either way.
      await _pumpScreen(t, const WhoHearsYouScreen(sealedAccount: true));
      expect(find.text(supabaseSealedUnknownClaim), findsOneWidget);
      expect(supabaseSealedUnknownClaim, isNot(contains('older')));
      expect(supabaseSealedUnknownClaim, contains('from now on'));
      expect(find.text(supabaseSealedWithOldRowsClaim), findsNothing);
    });

    test(
        'the new claims promise a written log, not automatic logging, and use '
        'none of the banned phrases', () {
      for (final claim in [
        supabaseSealedClaim,
        supabaseSealedWithOldRowsClaim,
        supabaseSealedUnknownClaim,
      ]) {
        expect(claim, isNot(contains('and logged')));
        for (final banned in [
          "can't read",
          'cannot read',
          'end-to-end',
          'never stored'
        ]) {
          expect(claim.toLowerCase(), isNot(contains(banned)));
        }
      }
    });

    testWidgets('a shipped control shows only its own line', (t) async {
      await _pumpScreen(
        t,
        const WhoHearsYouScreen(shipped: {PrivacyFeature.forgetPerson}),
      );
      expect(
        find.text(gatedClaims[PrivacyFeature.forgetPerson]!),
        findsOneWidget,
      );
      expect(
          find.text(gatedClaims[PrivacyFeature.offTheRecord]!), findsNothing);
      expect(find.text(gatedClaims[PrivacyFeature.autoForget]!), findsNothing);
    });
  });

  group('the continue button', () {
    for (final (label, expected) in [
      (null, 'Got it, start'),
      ('Got it', 'Got it'),
    ]) {
      testWidgets('reads "$expected"', (t) async {
        await t.pumpWidget(MaterialApp(
          theme: LumenTheme.light(),
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => label == null
                  ? showWhoHearsYou(context, firstTime: true)
                  : showWhoHearsYou(context,
                      firstTime: true, continueLabel: label),
              child: const Text('open'),
            ),
          ),
        ));
        await t.tap(find.text('open'));
        await t.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byKey(const Key('privacyContinue')),
            matching: find.text(expected),
          ),
          findsOneWidget,
        );
      });
    }
  });

  group('first mic tap', () {
    testWidgets('shows once, starts on continue, then never again', (t) async {
      final (journal, seen) = await _pumpJournal(t, () async => false);

      await _tapMic(t);
      expect(find.byType(WhoHearsYouScreen), findsOneWidget);
      expect(journal.starts, 0);
      expect(seen.marked, 1);

      await t.tap(find.byKey(const Key('privacyContinue')));
      await _frames(t);
      expect(find.byType(WhoHearsYouScreen), findsNothing);
      expect(journal.starts, 1);

      await _tapMic(t);
      expect(find.byType(WhoHearsYouScreen), findsNothing);
      expect(journal.starts, 2);
      expect(seen.marked, 1);
    });

    testWidgets('closing it does not start, and still counts as seen',
        (t) async {
      final (journal, seen) = await _pumpJournal(t, () async => false);

      await _tapMic(t);
      await t.tap(find.byKey(const Key('privacyClose')));
      await _frames(t);
      expect(journal.starts, 0);
      expect(seen.marked, 1);

      await _tapMic(t);
      expect(find.byType(WhoHearsYouScreen), findsNothing);
      expect(journal.starts, 1);
    });

    testWidgets('already seen: no screen, starts at once', (t) async {
      final (journal, seen) = await _pumpJournal(t, () async => true);
      await _tapMic(t);
      expect(find.byType(WhoHearsYouScreen), findsNothing);
      expect(journal.starts, 1);
      expect(seen.marked, 0);
    });

    testWidgets('a second tap during the read stacks no second screen',
        (t) async {
      final read = Completer<bool>();
      final (journal, seen) = await _pumpJournal(t, () => read.future);
      await t.tap(find.bySemanticsLabel('Microphone'));
      await t.pump();
      await t.tap(find.bySemanticsLabel('Microphone'));
      await t.pump();
      read.complete(false);
      await _frames(t);
      expect(find.byType(WhoHearsYouScreen), findsOneWidget);
      expect(seen.marked, 1);

      await t.tap(find.byKey(const Key('privacyContinue')));
      await _frames(t);
      expect(find.byType(WhoHearsYouScreen), findsNothing);
      expect(journal.starts, 1);
    });

    testWidgets(
        'a microphone not yet allowed is explained first, and putting '
        'it off starts nothing', (t) async {
      final (journal, _) = await _pumpJournal(
        t,
        () async => true,
        mic: micPermissionProvider
            .overrideWithValue(() async => MicPermission.notAsked),
      );
      await _tapMic(t);
      expect(find.byType(MicrophoneScreen), findsOneWidget);
      expect(journal.starts, 0);

      await _frames(t, count: 60); // the last button has risen into place
      await t.tap(find.text('Not now'));
      await _frames(t);
      expect(find.byType(MicrophoneScreen), findsNothing);
      expect(journal.starts, 0);
    });

    testWidgets('gone home during the read: no screen over the way out',
        (t) async {
      final read = Completer<bool>();
      final (journal, seen) = await _pumpJournal(t, () => read.future);
      await _tapMic(t);
      await t.tap(find.bySemanticsLabel('Your notebooks'));
      await t.pump();
      read.complete(false);
      await _frames(t);
      expect(find.byType(WhoHearsYouScreen), findsNothing);
      expect(seen.marked, 0);
      expect(journal.starts, 0);
      await t.pumpWidget(const SizedBox());
    });

    testWidgets('a failed profile read does not block the mic', (t) async {
      final (journal, seen) =
          await _pumpJournal(t, () async => throw StateError('offline'));
      await _tapMic(t);
      expect(find.byType(WhoHearsYouScreen), findsNothing);
      expect(journal.starts, 1);
      expect(seen.marked, 0);
    });

    testWidgets('a read that never answers waits briefly, then starts',
        (t) async {
      final never = Completer<bool>();
      final (journal, _) = await _pumpJournal(t, () => never.future);
      await t.tap(find.bySemanticsLabel('Microphone'));
      await t.pump(); // the gate takes its first frame, then asks
      await t.pump(const Duration(seconds: 3));
      await _frames(t);
      expect(find.byType(WhoHearsYouScreen), findsNothing);
      expect(journal.starts, 1);
    });
  });

  // A new notebook opens with Lumen by itself, so these go through the
  // ?start=true entry, not the mic.
  group('opening a new notebook', () {
    Future<_OpeningJournal> pumpOpening(
      WidgetTester tester,
      Future<bool> Function() read,
    ) async {
      final journal = _OpeningJournal();
      tester.view
        ..physicalSize = const Size(402, 874)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            journalProvider.overrideWith(() => journal),
            privacyScreenSeenProvider.overrideWith(() => _Seen(read)),
            _micAllowed,
            ...signedInWithKeys,
          ],
          child: MaterialApp(
            theme: LumenTheme.light(),
            home: const JournalScreen(
              notebookId: 'nb-1',
              autoStart: true,
              offTheRecord: true,
            ),
          ),
        ),
      );
      await _frames(tester);
      return journal;
    }

    testWidgets('closing the screen opens it quietly, still off the record',
        (t) async {
      final journal = await pumpOpening(t, () async => false);
      expect(find.byType(WhoHearsYouScreen), findsOneWidget);
      expect(journal.entered, isEmpty, reason: 'Lumen waits for the answer');

      await t.tap(find.byKey(const Key('privacyClose')));
      await _frames(t);
      final entry = journal.entered.single;
      expect(entry.opened, isFalse);
      expect(entry.offTheRecord, isTrue);
      expect(journal.starts, 0, reason: 'the gate is not asked twice');
    });

    testWidgets('continuing starts it, off the record', (t) async {
      final journal = await pumpOpening(t, () async => false);
      await t.tap(find.byKey(const Key('privacyContinue')));
      await _frames(t);
      final entry = journal.entered.single;
      expect(entry.autoStart, isTrue);
      expect(entry.opened, isTrue);
      expect(entry.offTheRecord, isTrue);
    });

    testWidgets('already seen: no screen, it starts', (t) async {
      final journal = await pumpOpening(t, () async => true);
      expect(find.byType(WhoHearsYouScreen), findsNothing);
      expect(journal.entered.single.opened, isTrue);
    });
  });

  testWidgets('the privacy sheet opens it, without a start button', (t) async {
    t.view
      ..physicalSize = const Size(402, 874)
      ..devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: LumenTheme.light(),
          home: const Scaffold(body: PrivacySheet()),
        ),
      ),
    );
    // As in the app, who is signed in is known by now.
    await ProviderScope.containerOf(t.element(find.byType(PrivacySheet)))
        .read(authProvider.future);
    await t.ensureVisible(find.byKey(const Key('whoHearsYouTile')));
    await t.pump();
    await t.tap(find.byKey(const Key('whoHearsYouTile')));
    await _frames(t);
    expect(find.byType(WhoHearsYouScreen), findsOneWidget);
    expect(find.byKey(const Key('privacyContinue')), findsNothing);
  });
}

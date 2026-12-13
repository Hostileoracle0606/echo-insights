// LM-91 controllers: setup, re-entry, show-later. FakeKeyManager throughout.
import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/crypto_ui/recovery_copy.dart';
import 'package:lumen/crypto_ui/recovery_entry_controller.dart';
import 'package:lumen/crypto_ui/recovery_setup_controller.dart';
import 'package:lumen/crypto_ui/recovery_show_controller.dart';
import 'package:lumen/crypto_ui/recovery_word_list.dart';

const _user = 'user-1';

/// Words of the phrase the controller made, read straight from the key
/// manager (what a person copied onto paper).
Future<List<String>> _paper(KeyManager keys) async =>
    (await keys.recoveryPhrase()).words;

void main() {
  group('setup', () {
    late FakeKeyManager keys;
    late List<AccountKeys> completed;
    late RecoverySetupController c;

    setUp(() {
      keys = FakeKeyManager();
      completed = [];
      c = RecoverySetupController(
        keyManager: keys,
        userId: _user,
        onComplete: (k) async => completed.add(k),
        random: Random(1),
      );
    });

    test('nothing exists before the explanation is accepted', () {
      expect(c.step, RecoverySetupStep.explain);
      expect(c.words, isEmpty);
      expect(keys.vault.hasBlobFor(_user), isFalse);
    });

    test('words appear only on the phrase step', () async {
      await c.start();
      expect(c.step, RecoverySetupStep.phrase);
      expect(c.words.length, 12);
      c.continueToConfirm();
      expect(c.step, RecoverySetupStep.confirm);
      expect(c.words, isEmpty);
    });

    test('three distinct ascending positions of twelve', () async {
      await c.start();
      final p = c.confirmPositions;
      expect(p.length, 3);
      expect(p.toSet().length, 3);
      expect([...p]..sort(), p);
      expect(p.every((i) => i >= 0 && i < 12), isTrue);
    });

    test('setup cannot finish without the right words', () async {
      await c.start();
      c.continueToConfirm();
      expect(await c.submitConfirmation(['', '', '']), isFalse);
      expect(await c.submitConfirmation(['a', 'b']), isFalse);
      expect(await c.submitConfirmation([]), isFalse);
      expect(completed, isEmpty);
      expect(c.step, RecoverySetupStep.confirm);
      expect(c.confirmWrong, isTrue);
    });

    test('right words finish setup once, case and spaces forgiven', () async {
      await c.start();
      final paper = await _paper(keys);
      c.continueToConfirm();
      final answers = [
        for (final i in c.confirmPositions) '  ${paper[i].toUpperCase()} ',
      ];
      expect(await c.submitConfirmation(answers), isTrue);
      expect(completed.length, 1);
      expect(c.step, RecoverySetupStep.done);
      expect(c.words, isEmpty);
    });

    test('a wrong answer looks the same whichever word is wrong', () async {
      await c.start();
      final paper = await _paper(keys);
      c.continueToConfirm();
      final right = [for (final i in c.confirmPositions) paper[i]];
      final seen = <String>{};
      for (var bad = 0; bad < 3; bad++) {
        final answers = [...right]..[bad] =
            right[bad] == 'zoo' ? 'abandon' : 'zoo';
        expect(await c.submitConfirmation(answers), isFalse);
        seen.add('${c.confirmWrong}|${c.error}|${c.step}');
      }
      expect(seen.length, 1, reason: 'no signal about which word was wrong');
      expect(RecoveryCopy.confirmWrong, isNot(contains('word 1')));
      expect(completed, isEmpty);
    });

    test('showing the words again keeps the same phrase', () async {
      await c.start();
      final first = [...c.words];
      c.continueToConfirm();
      c.showWordsAgain();
      expect(c.words, first);
    });

    test('a failing upload keeps the person on the confirm step', () async {
      final bad = RecoverySetupController(
        keyManager: keys,
        userId: _user,
        onComplete: (_) async => throw StateError('offline'),
      );
      await bad.start();
      final paper = await _paper(keys);
      bad.continueToConfirm();
      final answers = [for (final i in bad.confirmPositions) paper[i]];
      expect(await bad.submitConfirmation(answers), isFalse);
      expect(bad.step, RecoverySetupStep.confirm);
      expect(bad.error, RecoveryCopy.setupFailed);
    });

    test('no Secure Enclave: fixed copy, still on the explanation', () async {
      final noSe = FakeKeyManager(
          vault: _NoEnclaveVault());
      final cc = RecoverySetupController(
          keyManager: noSe, userId: _user, onComplete: (_) async {});
      await cc.start();
      expect(cc.step, RecoverySetupStep.explain);
      expect(cc.error, RecoveryCopy.setupUnavailable);
    });
  });

  group('re-entry', () {
    late FakeKeyManager oldPhone;
    late AccountKeys account;
    late FakeKeyManager newPhone;
    late RecoveryEntryController c;

    setUp(() async {
      oldPhone = FakeKeyManager();
      account = await oldPhone.createAccountKeys(_user);
      newPhone = FakeKeyManager();
      c = RecoveryEntryController(
        keyManager: newPhone,
        userId: _user,
        fetchBundle: () async => account.bundle,
      );
    });

    void fill(List<String> words) {
      for (var i = 0; i < 12; i++) {
        c.setWord(i, words[i]);
      }
    }

    test('the right phrase restores this phone', () async {
      fill(account.phrase.words);
      expect(await c.submit(), isTrue);
      expect(newPhone.isUnlocked, isTrue);
      expect(c.restored, isTrue);
      expect(c.error, isNull);
      expect(c.wordAt(0), isEmpty, reason: 'words are dropped after use');
    });

    test('restored phone opens the same journal', () async {
      final nk = await oldPhone.createNotebookKey(notebookId: 'nb');
      const ctx = RecordContext(
          userId: _user,
          notebookId: 'nb',
          table: 't',
          rowId: 'r',
          fieldSet: 'f');
      final sealed = await oldPhone.encrypt(
          keyId: nk.keyId, plaintext: [1, 2, 3], context: ctx);
      fill(account.phrase.words);
      await c.submit();
      await newPhone.loadWrappedKey(nk);
      expect(await newPhone.decrypt(envelope: sealed, context: ctx), [1, 2, 3]);
    });

    test('a valid but different phrase is refused as wrong', () async {
      fill(RecoveryPhrase.generate().words);
      expect(await c.submit(), isFalse);
      expect(c.error, RecoveryCopy.entryWrongPhrase);
      expect(newPhone.isUnlocked, isFalse);
    });

    test('a bad checksum is refused as invalid, naming no word', () async {
      final words = [...account.phrase.words];
      // Swapping two different words breaks the checksum almost always;
      // find a swap that does.
      String? bad;
      for (var i = 1; i < 12 && bad == null; i++) {
        final w = [...words];
        final t = w[0];
        w[0] = w[i];
        w[i] = t;
        try {
          RecoveryPhrase.fromWords(w);
        } on KeyManagementException {
          bad = 'found';
          fill(w);
        }
      }
      expect(bad, isNotNull);
      expect(await c.submit(), isFalse);
      expect(c.error, RecoveryCopy.entryInvalid);
      expect(c.flagged, isEmpty);
    });

    test('a word not on the list is flagged (the list allows that)', () async {
      fill(account.phrase.words);
      c.setWord(4, 'zzzzz');
      expect(await c.submit(), isFalse);
      expect(c.flagged, {4});
      expect(c.error, RecoveryCopy.entryWordNotInList);
    });

    test('missing words are refused', () async {
      fill(account.phrase.words);
      c.setWord(11, '');
      expect(await c.submit(), isFalse);
      expect(c.error, RecoveryCopy.entryIncomplete);
    });

    test('no bundle on the server is its own message', () async {
      final none = RecoveryEntryController(
          keyManager: newPhone, userId: _user, fetchBundle: () async => null);
      for (var i = 0; i < 12; i++) {
        none.setWord(i, account.phrase.words[i]);
      }
      expect(await none.submit(), isFalse);
      expect(none.error, RecoveryCopy.entryNoJournal);
    });

    test('autocomplete suggests list words by prefix', () {
      c.setWord(0, 'aban');
      expect(c.suggestionsFor(0), contains('abandon'));
      c.setWord(1, '');
      expect(c.suggestionsFor(1), isEmpty);
      expect(const Bip39WordList().contains('Abandon'), isTrue);
      expect(const Bip39WordList().contains('abandonx'), isFalse);
    });
  });

  group('show later', () {
    test('without re-auth nothing is revealed and the phrase is not read',
        () async {
      final keys = _CountingKeys();
      await keys.createAccountKeys(_user);
      final c =
          RecoveryShowController(keyManager: keys, reauth: (_) async => false);
      await c.reveal();
      expect(c.revealed, isFalse);
      expect(c.words, isEmpty);
      expect(c.error, RecoveryCopy.showDenied);
      expect(keys.phraseReads, 0);
    });

    test('after re-auth the phrase shows, and hide clears it', () async {
      final fake = FakeKeyManager();
      final account = await fake.createAccountKeys(_user);
      final reasons = <String>[];
      final c = RecoveryShowController(
          keyManager: fake,
          reauth: (r) async {
            reasons.add(r);
            return true;
          });
      await c.reveal();
      expect(c.words, account.phrase.words);
      expect(reasons, [RecoveryCopy.showReauthReason]);
      c.hide();
      expect(c.revealed, isFalse);
      expect(c.words, isEmpty);
    });

    test('a key manager failure shows fixed copy', () async {
      final c = RecoveryShowController(
          keyManager: FakeKeyManager(), reauth: (_) async => true);
      await c.reveal(); // nothing created: no device key
      expect(c.revealed, isFalse);
      expect(c.error, RecoveryCopy.showFailed);
    });
  });
}

class _CountingKeys extends FakeKeyManager {
  int phraseReads = 0;

  @override
  Future<RecoveryPhrase> recoveryPhrase() {
    phraseReads++;
    return super.recoveryPhrase();
  }
}

class _NoEnclaveVault extends InMemoryDeviceKeyVault {
  @override
  Future<void> save(String userId, Uint8List secrets) =>
      throw KeyManagementException(KeyFailure.secureEnclaveUnavailable);
}

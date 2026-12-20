import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/crypto/lumen_crypto.dart';

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

void main() {
  test('no logging or printing call exists in the module', () {
    // LM-44's scan, applied to this folder.
    final banned = RegExp(
        r'\b(print|debugPrint|vlog|developer\.log|stderr|stdout|log)\s*\(');
    final offenders = <String>[];
    for (final f in Directory('lib/crypto')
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

  test('the module imports nothing from the rest of the app', () {
    final bad = <String>[];
    for (final f in Directory('lib/crypto')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))) {
      for (final line in f.readAsLinesSync()) {
        if (line.startsWith('import') &&
            (line.contains('package:lumen/') || line.contains("'../.."))) {
          bad.add(f.path);
        }
      }
    }
    expect(bad, isEmpty);
  });

  test(
      'errors, phrase and ids never print key bytes, phrase words or '
      'plaintext', () async {
    final keys = FakeKeyManager();
    final account = await keys.createAccountKeys('u');
    final nk = await keys.createNotebookKey(notebookId: 'nb');
    const ctx = RecordContext(
        userId: 'u', notebookId: 'nb', table: 't', rowId: 'r', fieldSet: 'f');
    const secretText = 'my very private sentence';
    final sealed = await keys.encrypt(
        keyId: nk.keyId, plaintext: utf8.encode(secretText), context: ctx);

    final texts = <String>[
      account.phrase.toString(),
      nk.keyId.toString(),
    ];
    // Failures of every kind.
    final bad = Uint8List.fromList(sealed)..[40] ^= 1;
    for (final attempt in <Future<Object?>>[
      keys.decrypt(envelope: bad, context: ctx),
      keys.decrypt(
          envelope: sealed,
          context: const RecordContext(
              userId: 'u', table: 'x', rowId: 'r', fieldSet: 'f')),
      FakeKeyManager().restoreFromPhrase(
          userId: 'u',
          phrase: RecoveryPhrase.generate(),
          bundle: account.bundle),
      Future(() => RecoveryPhrase.parse('one two three')),
    ]) {
      try {
        await attempt;
        fail('should have thrown');
      } on KeyManagementException catch (e) {
        texts.add(e.toString());
        texts.add(e.message);
      }
    }
    final mustNotAppear = <String>[
      ...account.phrase.words,
      secretText,
      _hex(sealed),
      _hex(nk.wrapped),
      _hex(account.bundle.wrappedMaster),
    ];
    for (final t in texts) {
      for (final s in mustNotAppear) {
        expect(t, isNot(contains(s)));
      }
    }
  });
}

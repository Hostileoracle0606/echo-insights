// Review fix 7: a lost wrapping key means this phone has no usable key (the
// phrase is needed); a phone not yet unlocked since restart has the key and
// only has to wait. Each has its own typed error and message.
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/services/card_brief_sealing.dart';
import 'package:lumen/services/graph_sealing.dart';
import 'package:lumen/services/key_errors.dart';

const _user = 'user-1';
const _nb = '8e03b8f4-4f20-4df3-8398-d854adc32b14';

Future<(FakeKeyManager, InMemoryDeviceKeyVault)> _phone() async {
  final vault = InMemoryDeviceKeyVault();
  final keys = FakeKeyManager(vault: vault);
  await keys.createAccountKeys(_user);
  keys.lock();
  return (keys, vault);
}

GraphSealer _graph(KeyManager keys) => GraphSealer(
      keys: keys,
      notebookKey: (_) async => throw StateError('unused'),
      userId: () => _user,
      rows: (table, nb) async => [
        {'id': 'x', 'enc_v': 1, 'payload': '\\x0102'}
      ],
      revision: (_) async => 1,
    );

CardBriefSealer _cards(KeyManager keys) => CardBriefSealer(
      keys: keys,
      notebookKey: (_) async => throw StateError('unused'),
      userId: () => _user,
    );

void main() {
  test('a lost wrapping key is a missing key (graph and card sealers)',
      () async {
    final (keys, vault) = await _phone();
    vault.wrappingKeyLost = true;
    await expectLater(
        _graph(keys).readSnapshot(_nb), throwsA(isA<KeysMissingException>()));
    await expectLater(_cards(keys).sealCard(_nb, 1, {'a': 1}, draft: false),
        throwsA(isA<KeysMissingException>()));
  });

  test('a phone not yet unlocked since restart is locked, with its own message',
      () async {
    final (keys, vault) = await _phone();
    vault.lockedBeforeFirstUnlock = true;
    await expectLater(
        _graph(keys).readSnapshot(_nb), throwsA(isA<KeysLockedException>()));
    await expectLater(_cards(keys).sealCard(_nb, 1, {'a': 1}, draft: false),
        throwsA(isA<KeysLockedException>()));
    expect(KeysLockedException.message, isNot(contains('connection')));
    expect(KeysLockedException.message, contains('Unlock your phone'));
  });

  test('a phone with no key at all is a missing key', () async {
    final keys = FakeKeyManager();
    await expectLater(
        _graph(keys).readSnapshot(_nb), throwsA(isA<KeysMissingException>()));
  });
}

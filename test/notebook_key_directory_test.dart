// LM-93: finding or making the key that seals a notebook, with the real key
// logic (FakeKeyManager). The server only ever receives the wrapped key.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/services/card_brief_sealing.dart';
import 'package:lumen/services/notebook_key_directory.dart';

const _user = 'user-1';
const _nb = '8e03b8f4-4f20-4df3-8398-d854adc32b14';

void main() {
  late FakeKeyManager keys;
  late List<Map<String, dynamic>> stored;
  late List<({String fn, Map<String, dynamic> params})> calls;

  NotebookKeyDirectory directory() => NotebookKeyDirectory(
        keys: keys,
        readKeys: (id) async => [
          for (final r in stored)
            if (r['notebook_id'] == id) r
        ],
        rpc: (fn, [params]) async {
          calls.add((fn: fn, params: params!));
          return {'status': 'saved'};
        },
      );

  setUp(() async {
    keys = FakeKeyManager();
    await keys.createAccountKeys(_user);
    stored = [];
    calls = [];
  });

  test('a notebook with no key gets one, registered as a wrapped key',
      () async {
    final id = await directory().notebookKey(_nb);
    final call = calls.single;
    expect(call.fn, 'put_wrapped_key');
    expect(call.params['p_key_id'], id.toString());
    expect(call.params['p_purpose'], 'notebook');
    expect(call.params['p_notebook_id'], _nb);
    expect(call.params['p_mk_version'], 1);
    // What the server gets is the key sealed under the master key, not the key.
    final wrapped = byteaFromJson(call.params['p_wrapped'])!;
    expect(wrapped.length, greaterThan(32));
  });

  test('asked again, it answers from memory: one registration', () async {
    final dir = directory();
    final first = await dir.notebookKey(_nb);
    final second = await dir.notebookKey(_nb);
    expect(second, first);
    expect(calls, hasLength(1));
  });

  test('two asks at once make one key', () async {
    final dir = directory();
    final ids = await Future.wait([dir.notebookKey(_nb), dir.notebookKey(_nb)]);
    expect(ids[0], ids[1]);
    expect(calls, hasLength(1));
  });

  test('a stored key is fetched, unwrapped and used; none is made', () async {
    // Another phone made the key and sealed a record with it.
    final made = await keys.createNotebookKey(notebookId: _nb);
    final sealed = await keys.encrypt(
      keyId: made.keyId,
      plaintext: utf8.encode('hello'),
      context: const RecordContext(
        userId: _user,
        notebookId: _nb,
        table: 'session_cards',
        rowId: _nb,
        fieldSet: 'card',
      ),
    );
    stored = [
      {
        'key_id': made.keyId.toString(),
        'purpose': 'notebook',
        'notebook_id': _nb,
        'wrapped': byteaLiteral(made.wrapped),
        'mk_version': made.mkVersion,
        'retired_at': null,
      },
    ];
    // This phone starts afresh: unlock loads the master key only.
    keys.lock();
    await keys.unlock(_user);

    final id = await directory().notebookKey(_nb);
    expect(id, made.keyId);
    expect(calls, isEmpty, reason: 'nothing to register');
    final opened = await keys.decrypt(
      envelope: sealed,
      context: const RecordContext(
        userId: _user,
        notebookId: _nb,
        table: 'session_cards',
        rowId: _nb,
        fieldSet: 'card',
      ),
    );
    expect(utf8.decode(opened), 'hello');
  });

  test('a retired key is not used for new writes', () async {
    final made = await keys.createNotebookKey(notebookId: _nb);
    stored = [
      {
        'key_id': made.keyId.toString(),
        'purpose': 'notebook',
        'notebook_id': _nb,
        'wrapped': byteaLiteral(made.wrapped),
        'mk_version': 1,
        'retired_at': '2026-12-01T00:00:00Z',
      },
    ];
    final id = await directory().notebookKey(_nb);
    expect(id, isNot(made.keyId));
    expect(calls.single.fn, 'put_wrapped_key');
  });

  test('the user-data key is registered by id, with a placeholder wrap',
      () async {
    await directory().registerUserDataKey();
    final call = calls.single;
    expect(call.params['p_key_id'], keys.userDataKeyId.toString());
    expect(call.params['p_purpose'], 'user_data');
    expect(call.params['p_notebook_id'], isNull);
    expect(byteaFromJson(call.params['p_wrapped']), hasLength(1));
  });

  test('a refused registration is an error, not a silent success', () async {
    final dir = NotebookKeyDirectory(
      keys: keys,
      readKeys: (_) async => [],
      rpc: (fn, [params]) async => {'status': 'rejected', 'code': 'keyIdTaken'},
    );
    await expectLater(dir.notebookKey(_nb), throwsFormatException);
  });
}

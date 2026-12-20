// LM-90 real-iPhone probe. NOT part of the shipped app: a debug-only helper
// for the device checks in docs/superpowers/plans/2026-12-lm-90-results.md.
//
//   flutter run -t tool/key_vault_probe_app.dart -d <your iPhone>
//
// It uses the throw-away account id "lumen-probe" and never touches a real
// account. Output lines hold outcome names, byte counts and timings, never
// key bytes. Build in debug: the native locked-phone probe is DEBUG-only.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:lumen/crypto/lumen_crypto.dart';
import 'package:lumen/crypto/src/recovery_kdf.dart';

const _probeUser = 'lumen-probe';
const _channel = MethodChannel('lumen/key_vault');

void main() => runApp(const MaterialApp(home: _Probe()));

class _Probe extends StatefulWidget {
  const _Probe();
  @override
  State<_Probe> createState() => _ProbeState();
}

class _ProbeState extends State<_Probe> {
  final _log = <String>[];
  final _vault = SecureEnclaveDeviceKeyVault();
  late final DefaultKeyManager _keys = DefaultKeyManager(vault: _vault);

  void _say(String line) => setState(() => _log.insert(0, line));

  Future<void> _run(String name, Future<void> Function() body) async {
    try {
      await body();
    } on KeyManagementException catch (e) {
      _say('$name -> ${e.failure.name}'
          '${e.platformCode == null ? '' : ' (${e.platformCode})'}');
    } catch (e) {
      _say('$name -> ${e.runtimeType}');
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget b(String label, Future<void> Function() f) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child:
              FilledButton(onPressed: () => _run(label, f), child: Text(label)),
        );
    return Scaffold(
      appBar: AppBar(title: const Text('LM-90 key vault probe')),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(children: [
            b('1 Secure Enclave available?', () async {
              _say('available: ${await _vault.isSecureEnclaveAvailable()}');
            }),
            b('2 Create keys + store blob (64 MiB Argon2id)', () async {
              final sw = Stopwatch()..start();
              await _keys.createAccountKeys(_probeUser);
              _say('created in ${sw.elapsedMilliseconds} ms');
            }),
            b('3 Lock memory, unlock via Secure Enclave', () async {
              _keys.lock();
              final sw = Stopwatch()..start();
              final ok = await _keys.unlock(_probeUser);
              _say('unlock=$ok in ${sw.elapsedMilliseconds} ms');
            }),
            b('4 Encrypt + decrypt round trip', () async {
              final nk = await _keys.createNotebookKey(notebookId: 'nb');
              const ctx = RecordContext(
                  userId: _probeUser,
                  notebookId: 'nb',
                  table: 't',
                  rowId: 'r',
                  fieldSet: 'f');
              final sealed = await _keys.encrypt(
                  keyId: nk.keyId,
                  plaintext: utf8.encode('probe'),
                  context: ctx);
              final clear = await _keys.decrypt(envelope: sealed, context: ctx);
              _say('round trip ok: ${utf8.decode(clear) == 'probe'}');
            }),
            b('5 Arm locked probe (20 s): then LOCK the phone', () async {
              await _channel.invokeMethod<void>('armLockedProbe',
                  {'userId': _probeUser, 'delaySeconds': 20.0});
              _say(
                  'armed: lock the phone now, wait 40 s, unlock, read results');
            }),
            b('6 Read probe results', () async {
              final r = await _channel
                  .invokeMethod<List<Object?>>('readProbeResults');
              for (final line in (r ?? const []).reversed) {
                _say('probe: $line');
              }
              if (r == null || r.isEmpty) _say('probe: no results yet');
            }),
            b('7 Unwrap now (use after a reboot, before/after unlock)',
                () async {
              final blob = await _vault.load(_probeUser);
              _say(blob == null
                  ? 'unwrap: no blob'
                  : 'unwrap ok (${blob.length} bytes)');
              if (blob != null) {
                blob.fillRange(0, blob.length, 0);
              }
            }),
            b('8 Delete probe blob + device key', () async {
              await _vault.delete(_probeUser);
              await _vault.deleteDeviceKey();
              await _channel.invokeMethod<void>('clearProbeResults');
              _say('deleted');
            }),
            b('9 Argon2id timing on this phone', () async {
              final salt = Uint8List(16);
              for (final cost in const [(65536, 3), (19456, 2)]) {
                final sw = Stopwatch()..start();
                await deriveRecoveryWrapKey(
                  phraseEntropy: salt,
                  params: KdfParams(
                      memoryKiB: cost.$1,
                      iterations: cost.$2,
                      parallelism: 1,
                      salt: salt),
                );
                _say('argon2id ${cost.$1 ~/ 1024} MiB t=${cost.$2}: '
                    '${sw.elapsedMilliseconds} ms');
              }
            }),
            const Divider(),
            Expanded(
              child: ListView(children: [
                for (final l in _log)
                  Text(l,
                      style: const TextStyle(fontFamily: 'Menlo', fontSize: 12))
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}

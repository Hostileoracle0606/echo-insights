import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/crypto/lumen_crypto.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('lumen/key_vault');
  final calls = <MethodCall>[];

  void handler(Future<Object?>? Function(MethodCall) fn) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) {
      calls.add(call);
      return fn(call);
    });
  }

  setUp(calls.clear);
  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));

  test('save and load pass the user id and the bytes through', () async {
    final stored = <String, Uint8List>{};
    handler((call) async {
      final a = call.arguments as Map;
      switch (call.method) {
        case 'save':
          stored[a['userId'] as String] = a['secrets'] as Uint8List;
          return null;
        case 'load':
          return stored[a['userId']];
      }
      return null;
    });
    final vault = SecureEnclaveDeviceKeyVault();
    await vault.save('u', Uint8List.fromList([1, 2, 3]));
    expect(await vault.load('u'), [1, 2, 3]);
    expect(await vault.load('other'), isNull);
  });

  test('platform errors map to the failure, with only the status number',
      () async {
    const secret = 'SECRET-PLATFORM-TEXT-with-bytes';
    final cases = <String, KeyFailure>{
      'locked': KeyFailure.deviceLocked,
      'no_secure_enclave': KeyFailure.secureEnclaveUnavailable,
      'key_lost': KeyFailure.deviceKeyLost,
      'failure': KeyFailure.vaultFailure,
      'anything': KeyFailure.vaultFailure,
    };
    for (final entry in cases.entries) {
      handler((_) async => throw PlatformException(
          code: entry.key, message: secret, details: -25308));
      try {
        await SecureEnclaveDeviceKeyVault().load('u');
        fail('should have thrown');
      } on KeyManagementException catch (e) {
        expect(e.failure, entry.value);
        expect(e.platformCode, -25308);
        expect(e.toString(), isNot(contains('SECRET')));
      }
    }
  });

  test('a missing native side reads as no Secure Enclave', () async {
    // No handler registered: MissingPluginException.
    await expectLater(
        SecureEnclaveDeviceKeyVault().load('u'),
        throwsA(isA<KeyManagementException>().having(
            (e) => e.failure, 'failure', KeyFailure.secureEnclaveUnavailable)));
  });
}

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/providers/supabase_provider.dart'
    show
        mem0RecallEnabledProvider,
        mem0RecallPausedProvider,
        mem0RecallStatusFetchProvider,
        mem0SignedInUserIdProvider;
import 'package:lumen/screens/dashboard/mem0_paused_notice.dart';
import 'package:lumen/services/mem0_memory_service.dart';

/// A server: each user's status, and who asked.
class _Server {
  final status = <String, bool>{};
  final asked = <String?>[];
  String? user;
  Future<Object?> fetch() async {
    asked.add(user);
    return {'blocked': status[user] ?? false, 'paused': status[user] ?? false};
  }
}

final _user = StateProvider<String?>((ref) => null);

List<Override> _overrides(_Server server) => [
      mem0RecallEnabledProvider.overrideWithValue(true),
      mem0SignedInUserIdProvider.overrideWith((ref) => ref.watch(_user)),
      mem0RecallStatusFetchProvider.overrideWith((ref) {
        ref.watch(_user);
        return server.fetch;
      }),
    ];

void main() {
  test('paused only when the server says so', () {
    expect(mem0RecallPausedFrom({'blocked': true, 'paused': true}), isTrue);
    expect(mem0RecallPausedFrom({'blocked': true, 'paused': false}), isFalse);
    expect(mem0RecallPausedFrom(null), isFalse);
    expect(mem0RecallPausedFrom('paused'), isFalse);
  });

  test('sign-out, then sign-in as another user: never the first user\'s state',
      () async {
    final server = _Server()..status['a'] = true;
    final container = ProviderContainer(overrides: _overrides(server));
    addTearDown(container.dispose);
    final sub = container.listen(mem0RecallPausedProvider, (_, __) {});
    addTearDown(sub.close);

    container.read(_user.notifier).state = server.user = 'a';
    expect(await container.read(mem0RecallPausedProvider.future), isTrue);

    container.read(_user.notifier).state = server.user = null;
    expect(await container.read(mem0RecallPausedProvider.future), isFalse);

    container.read(_user.notifier).state = server.user = 'b';
    expect(await container.read(mem0RecallPausedProvider.future), isFalse);
    expect(server.asked, ['a', 'b'], reason: 'asked again for b; nobody asked while signed out');
  });

  testWidgets('the notice clears when the app resumes after the erasure resolved',
      (tester) async {
    final server = _Server()..status['a'] = true;
    final container = ProviderContainer(overrides: _overrides(server));
    addTearDown(container.dispose);
    container.read(_user.notifier).state = server.user = 'a';
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: Mem0PausedNotice())),
    ));
    await tester.pumpAndSettle();
    expect(find.text(Mem0PausedNotice.message), findsOneWidget);

    server.status['a'] = false; // resolved by hand
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text(Mem0PausedNotice.message), findsNothing);
  });

  testWidgets('with Mem0 off nothing is shown or asked', (tester) async {
    final server = _Server()..status['a'] = true;
    await tester.pumpWidget(ProviderScope(
      overrides: [
        mem0SignedInUserIdProvider.overrideWith((ref) => 'a'),
        mem0RecallStatusFetchProvider.overrideWith((ref) => server.fetch),
      ],
      child: const MaterialApp(home: Scaffold(body: Mem0PausedNotice())),
    ));
    await tester.pumpAndSettle();
    expect(find.textContaining('paused'), findsNothing);
    expect(server.asked, isEmpty);
  });
}

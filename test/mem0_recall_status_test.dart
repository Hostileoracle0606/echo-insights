import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/providers/supabase_provider.dart' show mem0RecallPausedProvider;
import 'package:lumen/screens/dashboard/mem0_paused_notice.dart';
import 'package:lumen/services/mem0_memory_service.dart';

void main() {
  test('paused only when the server says so', () {
    expect(mem0RecallPausedFrom({'blocked': true, 'paused': true}), isTrue);
    expect(mem0RecallPausedFrom({'blocked': true, 'paused': false}), isFalse);
    expect(mem0RecallPausedFrom(null), isFalse);
    expect(mem0RecallPausedFrom('paused'), isFalse);
  });

  Future<void> pump(WidgetTester tester, bool paused) => tester.pumpWidget(
        ProviderScope(
          overrides: [
            mem0RecallPausedProvider.overrideWith((ref) async => paused),
          ],
          child: const MaterialApp(home: Scaffold(body: Mem0PausedNotice())),
        ),
      );

  testWidgets('a capped erasure shows the paused line', (tester) async {
    await pump(tester, true);
    await tester.pumpAndSettle();
    expect(find.text("Memory recall is paused; we're looking into it."),
        findsOneWidget);
  });

  testWidgets('otherwise nothing is shown', (tester) async {
    await pump(tester, false);
    await tester.pumpAndSettle();
    expect(find.textContaining('paused'), findsNothing);
  });
}

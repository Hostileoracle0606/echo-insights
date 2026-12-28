// Eyebrow shows its text as written, so it reads the same by eye and ear.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/theme/lumen_colors.dart';
import 'package:lumen/theme/lumen_theme.dart';
import 'package:lumen/widgets/eyebrow.dart';

void main() {
  testWidgets('shows and announces the text as written', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: LumenTheme.light(),
        home: const Scaffold(body: Eyebrow('This week · 3 wins')),
      ),
    );
    expect(find.text('This week · 3 wins'), findsOneWidget);
    expect(find.bySemanticsLabel('This week · 3 wins'), findsOneWidget);
  });

  testWidgets('defaults to mutedForeground and takes a colour', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: LumenTheme.light(),
        home: Scaffold(
          body: Column(
            children: [
              const Eyebrow('Ask'),
              Eyebrow('Top win', color: LumenColors.light.youLabel),
            ],
          ),
        ),
      ),
    );
    final ask = tester.widget<Text>(find.text('Ask'));
    final top = tester.widget<Text>(find.text('Top win'));
    expect(ask.style!.color, LumenColors.light.mutedForeground);
    expect(top.style!.color, LumenColors.light.youLabel);
    expect(ask.style!.fontSize, 13);
  });
}

import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/logic/conversation_policy.dart';
import 'package:lumen/providers/journal_provider.dart';

void main() {
  test('Lumen can look up questions while talking, and knows the order', () {
    final names = [
      for (final d
          in JournalNotifier.liveTools.single['function_declarations'] as List)
        (d as Map)['name'],
    ];
    expect(names, contains('get_questions'));

    final order = geminiLiveSystemInstruction
        .split('WHAT TO ASK')
        .last
        .split('PRESUPPOSITIONAL PROBES')
        .first;
    final steps = [
      '1. The `justMentioned`',
      '2. If none is close',
      '3. One from `others`',
      '4. A `mayConnect`',
      '5. If nothing fits',
    ].map(order.indexOf).toList();
    expect(steps, isNot(contains(-1)));
    expect(steps, orderedEquals([...steps]..sort()));
  });

  test('some moments are not for a question', () {
    expect(geminiLiveSystemInstruction,
        contains('They asked you something. Answer it, and stop there.'));
    expect(geminiLiveSystemInstruction, contains('has died'));
  });

  test('the literal habits stay gone', () {
    expect(geminiLiveSystemInstruction,
        contains("DON'T HAND THEIR SENTENCE BACK"));
    expect(geminiLiveSystemInstruction, isNot(contains('OFTEN (most turns)')));
  });
}

import 'package:flutter/foundation.dart';

import '../privacy/draft_copy.dart' show ownerApprovedPrivacyCopy;

/// The words of the explanation step, before the phrase appears.
/// [titleBroken] is [title] broken as the prototype breaks it.
typedef KeyExplanationCopy = ({
  String title,
  String? titleBroken,
  List<String> paragraphs,
  List<({String question, String answer})> questions,
});

/// Every word the recovery-phrase screens (LM-91) show the user, in one place
/// for copy review. NOT SIGNED OFF: the user has not approved this text yet.
/// The permanent-loss sentence is the ticket's draft, verbatim.
///
/// Rules this copy keeps: plain words, no jargon; it does not claim more
/// than the loss sentence says about who can read what.
class RecoveryCopy {
  RecoveryCopy._();

  /// The ticket's draft warning (docs/phase3-device-keys-tickets.md, LM-91).
  /// Shown before the phrase appears and again at confirmation.
  static const String lossWarning =
      "If you lose all your devices and this phrase, your journal is gone "
      "for good. We can't get it back, because we never have your key. "
      "That's the point.";

  // ---- Step 1: explanation, before the phrase appears ----
  static const String explainTitle = 'Your recovery phrase';
  static const List<String> explainParagraphs = [
    'Your journal is locked with a key that lives on your phone. If you get '
        'a new phone, or lose this one, the key does not come with you.',
    'To get your journal back, you need 12 words. We will show them to you '
        'next. They are the only other way in.',
    'Write them down on paper, in order, and keep the paper somewhere safe '
        'that is not on a screen. Do not take a screenshot or save them in '
        'a note.',
  ];
  static const String explainContinue = 'I have a pen. Show my words';
  static const String explainBack = 'Not now';

  /// The new explanation makes privacy promises the owner has not approved,
  /// so a release build keeps the one above until [ownerApprovedPrivacyCopy]
  /// (as `showDraftPrivacyCopy` does for its line).
  static KeyExplanationCopy explanation({
    bool releaseMode = kReleaseMode,
    bool approved = ownerApprovedPrivacyCopy,
  }) =>
      approved || !releaseMode
          ? (
              title: 'Your conversations have their own key.',
              titleBroken: 'Your conversations\nhave their own key.',
              paragraphs: const [
                'It lives on this phone. Twelve words are your spare, so grab '
                    'a pen and paper.',
              ],
              questions: const [
                (
                  question: 'What if I lose my phone?',
                  answer: 'Type your twelve words on the new one and your '
                      'journal opens again.',
                ),
                (
                  question: 'What if I lose the words too?',
                  answer: 'Then your saved conversations stay locked for good, '
                      'even for us. What Lumen remembers about people and '
                      'places is stored separately.',
                ),
              ],
            )
          : (
              title: explainTitle,
              titleBroken: null,
              paragraphs: explainParagraphs,
              questions: const [],
            );

  // ---- Step 2: the phrase, shown once at setup ----
  static const String phraseTitle = 'Write these 12 words down';
  static const String phraseHint =
      'In this order. Anyone with these words can open your journal, so '
      'keep the paper to yourself.';
  static const String phraseContinue = "I've written them down";
  static const String phraseHidden = 'Words are hidden while the screen is '
      'being recorded.';

  // ---- Step 3: confirmation ----
  static const String confirmTitle = 'Check your words';
  static const String confirmIntro =
      'Type the words from your paper to make sure you copied them right.';
  static const String confirmShowAgain = 'Show my words again';
  static const String confirmSubmit = 'Done';
  static const String confirmFailed = "That didn't save. Try again.";

  /// Label for one confirmation field; [position] counts from 1.
  static String confirmFieldLabel(int position) => 'Word $position';

  /// A wrong answer. Never says which word was wrong.
  static const String confirmWrong =
      "That doesn't match. Check your paper and try again.";

  // ---- Re-entry on a new phone or after a reinstall ----
  static const String entryTitle = 'Enter your recovery phrase';
  static const String entryIntro =
      'Type your 12 words, in order, to open your journal on this phone.';
  static const String entrySubmit = 'Open my journal';
  static String entryFieldLabel(int position) => 'Word $position';
  static const String entryWordNotInList =
      "Not a recovery word. Check the spelling.";
  static const String entryIncomplete = 'Fill in all 12 words.';
  static const String entryInvalid =
      "Those words aren't a valid recovery phrase. Check the words and "
      'their order.';
  static const String entryWrongPhrase =
      "That phrase doesn't open this journal. Check it against your paper.";
  static const String entryNoJournal =
      "We couldn't find a journal to open. Check your connection and try "
      'again.';
  static const String entryDeviceLocked = 'Unlock your phone and try again.';
  static const String entryUnavailable =
      "This phone can't keep the key safe, so the journal can't be opened "
      'here.';
  static const String entryFailed = 'Something went wrong. Try again.';

  // ---- Show my recovery phrase, later ----
  static const String showTitle = 'Your recovery phrase';
  static const String showIntro =
      'Anyone with these words can open your journal. Check that nobody is '
      'looking at your screen.';
  static const String showReveal = 'Show my recovery phrase';
  static const String showHide = 'Hide';
  static const String showReauthReason = 'Show your recovery phrase';
  static const String showDenied =
      "We couldn't confirm it's you, so the words stay hidden.";
  static const String showFailed =
      "The words can't be shown on this phone right now.";

  // ---- Setup problems ----
  static const String setupFailed =
      "Couldn't set up your key. Check your connection and try again.";
  static const String setupUnavailable =
      "This phone can't keep the key safe, so a conversation can't start "
      'here.';

  // ---- While the words have not been written down ----
  static const String reminderTitle = 'Write down your twelve words.';
  static const String reminderBody =
      'They open your journal if you ever lose this phone.';

  // ---- Shared ----
  static const String back = 'Back';
}

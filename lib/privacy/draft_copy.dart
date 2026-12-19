import 'package:flutter/foundation.dart' show kReleaseMode;

/// DRAFT privacy copy for the owner to approve in review (MVP conversation
/// encryption, 2026-12-18). Not final wording and not yet approved.
///
/// Why this lives in its own file: test/privacy_copy_test.dart bans phrases
/// such as "can't read" in the shipped claims files on purpose, so a claim of
/// that strength is only allowed through an explicit review. To approve it:
/// move the lines into `privacy_claims.dart`, add the matching exemption to
/// that test, set [ownerApprovedPrivacyCopy], and delete [DraftPrivacyNote].
///
/// What the lines rest on (docs/security/admin-access.md, "Founder access
/// lock"): conversations are sealed on the phone and stored as ciphertext; each
/// turn is still processed by our servers and Google to build memory, cards
/// and briefs (docs/security/ai-processing.md: our cache keeps what is pulled
/// out of a turn for about a week; Google may keep prompts and responses in its
/// own logs for a period it does not state); memory of people, places and facts
/// is stored readable so search works; access to it is limited by rule and we
/// keep a written log of our own access, which is not a technical barrier.

/// Flip to true only when the owner has approved the wording below. Until then
/// the draft is shown in debug and profile builds and never in a release build.
const bool ownerApprovedPrivacyCopy = false;

/// Whether the line may be shown. It needs three things: the account's keys are
/// on this phone, the account is flagged encrypted and no old plaintext row is
/// left ([conversationsEncrypted], from `KeySetupService.conversationsEncrypted`),
/// and either the owner approved the copy or this is not a release build.
bool showDraftPrivacyCopy({
  required bool conversationsEncrypted,
  bool releaseMode = kReleaseMode,
  bool approved = ownerApprovedPrivacyCopy,
}) =>
    conversationsEncrypted && (approved || !releaseMode);

const draftPrivacyLabel = 'Draft copy, awaiting owner approval';

const draftPrivacyLines = <String>[
  'Your conversations are encrypted on your phone before they reach our '
      'database, with a key that only your devices hold. At rest in our '
      'database we cannot read them.',
  'To build memory, cards and briefs, each turn goes through our servers and '
      'Google, with names swapped out first. Our servers keep what they pull '
      'out of it (people, places, notes) in a cache for about a week. Google '
      'may keep prompts and responses in its own logs for a limited period it '
      'does not state.',
  'The memory of people, places and facts is stored readable on our servers '
      'so search works. Access is limited by a written rule, and we keep a '
      'written log of our own access.',
  'The live voice conversation itself goes to Google as before. That has not '
      'changed.',
];

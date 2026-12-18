/// DRAFT privacy copy for the owner to approve in review (MVP conversation
/// encryption, 2026-12-18). Not final wording and not yet approved.
///
/// Why this lives in its own file: test/privacy_copy_test.dart bans phrases
/// such as "can't read" in the shipped claims files on purpose, so a claim of
/// that strength is only allowed through an explicit review. To approve it:
/// move the line into `privacy_claims.dart`, add the matching exemption to
/// that test, and delete this file and [DraftPrivacyNote].
///
/// What the line rests on (see docs/security/admin-access.md, "Founder access
/// lock"): conversations are sealed on the phone; memory notes stay readable
/// by the server so Lumen can search them, with access locked by rule and
/// logged by hand. The "locked and logged" half is procedural, not a technical
/// barrier, and the existing claims keep saying so.
library;

/// Shown until the owner approves or replaces it.
const bool showDraftPrivacyCopy = true;

const draftPrivacyLabel = 'Draft copy, awaiting owner approval';

const draftPrivacyLine =
    "Your conversations are encrypted on your phone, so we can't read them. "
    'Lumen keeps short memory notes on our servers so it can remember you; we '
    "don't look at them, and access is locked and logged.";

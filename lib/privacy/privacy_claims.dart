/// Every privacy claim the app makes about where a journal goes (LM-53).
///
/// The source is docs/security/ai-processing.md (LM-43), sections 1 and 6.
/// Nothing here claims zero retention or that Lumen is unable to read a
/// journal: neither is true today. A claim gets stronger only by flipping a
/// flag below, and only after the fact behind it is verified.
library;

/// Flip to true only once billing is on for the paid Gemini API and the
/// checks in LM-43 section 4 are done (including the web key, Groq and
/// ElevenLabs paths, since the claim is about the iOS app's surface).
const bool paidTierVerified = false;

/// Flip to true only once "Your journal is encrypted on Supabase's servers"
/// has been checked against Supabase's own documentation for this project.
const bool supabaseEncryptionVerified = false;

/// Controls whose lines render only when the feature is in this set. A line
/// joins it only once the control is in the app.
enum PrivacyFeature { forgetPerson, offTheRecord, autoForget, deviceList }

const Set<PrivacyFeature> shipped = <PrivacyFeature>{
  PrivacyFeature.forgetPerson,
  PrivacyFeature.offTheRecord,
  PrivacyFeature.autoForget,
  // deviceList: off until the staging check in docs/security/launch-checklist.md
  // section 9 passes (DELETE on auth.sessions, JWT expiry of 3600 s or less).
};

/// The Google line for the screen and the page.
String googleClaim({bool verified = paidTierVerified}) => verified
    ? "Your voice and text are processed by Google's paid Gemini API, which "
        'under Google\'s terms does not use them to train its models. Google '
        'may keep them for a limited period for abuse detection and legal '
        'reasons.'
    : "Lumen sends your voice and text to Google's Gemini service to talk "
        'with you.';

// LM-56: extraction, cards and briefs get stand-in names (ruling R24); the
// live voice path and the spoken opening line do not.
const googleDetail =
    'While you talk, your voice goes to Google live. What Lumen tells '
    'Google during a conversation can also carry things you said in '
    'earlier conversations and your opening brief, with names as you said '
    "them. In the iPhone app, Lumen's text model gets made-up names "
    'instead: the text of each turn, sent as you go to pick out people '
    'and places, and the text sent when a conversation ends to write your '
    'cards and brief. Your phone swaps the names of people, private '
    'places and organizations it recognizes before sending and swaps them '
    "back when the answer returns. A name it doesn't recognize, such as a "
    "nickname it hasn't learned, can still go through as you said it. The "
    "one line Lumen opens your next conversation with goes to Google's "
    'voice with real names, so it is read aloud right.';

const awsClaim =
    'Amazon Web Services runs the processing behind Lumen. It handles the '
    'text of your conversations while that work happens, and keeps the '
    'people, places and notes it pulls out of each turn in a cache for '
    'about a week.';

const reachClaim =
    'The companies running these services can in principle reach data on '
    'their own systems, and backups can outlive a delete for a limited '
    'time.';

const supabaseClaim =
    'Supabase stores your journal: your conversations, cards and the map of '
    "people and places. It isn't encrypted with a key only you hold, so the "
    'people with admin access to the database could technically read it. A '
    'written rule limits that access.';

/// Supabase, for an account whose conversations are sealed on the phone and
/// that has no old plaintext rows left. Only the conversation text is sealed:
/// the map of people, places and facts is readable by us so search works.
const supabaseSealedClaim =
    'Supabase stores your journal. Your conversations, cards and briefs are '
    'encrypted on your phone first, so Supabase holds ciphertext it cannot '
    'open. The map of people, places and facts is stored readable, so the '
    'people with admin access to the database could technically read that '
    'part. A written rule limits that access.';

/// The same, for a sealed account that still has older conversations stored
/// the old way (they are encrypted only once deleted and re-recorded; there is
/// no in-place conversion yet).
const supabaseSealedWithOldRowsClaim =
    'Supabase stores your journal. Conversations, cards and briefs from now on '
    'are encrypted on your phone first, so Supabase holds ciphertext it cannot '
    'open. Your older ones are still stored readable until you delete them. '
    'The map of people, places and facts is stored readable too, so the '
    'people with admin access to the database could technically read those '
    'parts. A written rule limits that access.';

/// The same for a sealed account when it is not known whether older rows
/// remain (offline, or the check failed): nothing is said about older ones.
const supabaseSealedUnknownClaim =
    'Supabase stores your journal. Conversations, cards and briefs from now on '
    'are encrypted on your phone first, so Supabase holds ciphertext it cannot '
    'open. The map of people, places and facts is stored readable, so the '
    'people with admin access to the database could technically read that '
    'part. A written rule limits that access.';

const supabaseEncryptedClaim =
    "Your journal is encrypted on Supabase's servers.";

// docs/security/admin-access.md (LM-45): dashboard SQL is not reliably logged
// by the platform, so the promise is the written log, and only that.
const usClaim =
    "Our rule is that we don't read journals, except for a security incident "
    'or a request from you about your own data. Each exception goes in a '
    'written log. Nothing technically stops us.';

const phoneClaim =
    'Anyone who can unlock your phone and open Lumen can read your journal. '
    'App lock asks for Face ID or your passcode first. You can turn it on '
    'under Privacy.';

const exportClaim =
    'Your journal is yours to take: Privacy has "Export my journal", a zip '
    'of your conversations, cards and map as data and as notes.';

// LM-57. The live voice conversation is not in the log, so the line says so.
const sharedLogClaim =
    'In the iPhone app you can see exactly what Lumen sent for each session, '
    'kept on your phone for 7 days. The live voice conversation is not '
    'part of it, and neither is anything sent while the phone is locked. '
    'Removing or forgetting a person clears it.';

/// The Forget line for an account whose conversations are sealed on the phone
/// (LM-86): there the name is always replaced in saved words, with no switch.
/// A one-word name is the exception, as it always was.
const forgetPersonSealedClaim =
    "Forget (beta): you can forget a person from their page. Lumen won't bring "
    "them up again, and they're gone from your maps. Their name is replaced "
    'with “someone” in everything Lumen reads, and, for a name of two or more '
    'words, always in your saved words too, as it was saved, for good. '
    'Mentioning that name later doesn\'t bring them back. A one-word name, a '
    'nickname or a first name alone can slip through.';

/// Lines for controls that may not have shipped; shown only when listed in
/// the `shipped` set passed to the screen.
const Map<PrivacyFeature, String> gatedClaims = {
  PrivacyFeature.forgetPerson:
      "Forget (beta): you can forget a person from their page. Lumen won't bring them up "
      "again, and they're gone from your maps. Their name is replaced with "
      '“someone” in everything Lumen reads: your past conversations, your '
      'cards and what it remembers about others. Mentioning that name later '
      "doesn't bring them back. Lumen matches the name they were saved under, "
      'so a nickname or a first name alone can slip through. Your saved '
      'transcripts keep your words for you to read. For a name of two or more '
      'words you can also erase it, as it was saved, from what you and Lumen '
      'said there, which replaces it with “someone” for good.',
  PrivacyFeature.offTheRecord:
      "Off the record: Lumen doesn't save what you say while it is on, and "
      'writes no card from it. Your voice still goes to Google so Lumen can '
      'answer.',
  PrivacyFeature.autoForget:
      'You can have old transcripts deleted automatically after 7, 30 or 90 '
      'days. Cards and what Lumen remembers stay.',
  PrivacyFeature.deviceList:
      'Privacy lists the devices signed in to your account, and you can sign '
      'one out. It can no longer renew its sign-in, but it may keep working '
      'for up to an hour.',
};

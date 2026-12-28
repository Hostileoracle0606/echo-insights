// Copy guard for the privacy claims (LM-53): the files that carry them may
// never say what isn't true today.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lumen/privacy/privacy_claims.dart';

const _files = [
  'lib/privacy/privacy_claims.dart',
  'lib/screens/privacy/who_hears_you_screen.dart',
  'src/routes/security.tsx',
  'src/routes/privacy.tsx',
  // The first run: the introduction, the first conversation, the plans, the
  // account screens, setup and the key.
  'lib/screens/welcome/welcome_screen.dart',
  'lib/screens/welcome/kept_private_screen.dart',
  'lib/screens/welcome/film/film_controller.dart',
  'lib/screens/welcome/film/film_ends.dart',
  'lib/screens/welcome/film/film_panes.dart',
  'lib/screens/welcome/film/film_parts.dart',
  'lib/screens/first_run/first_card_screen.dart',
  'lib/screens/first_run/first_conversation_screen.dart',
  'lib/screens/first_run/keep_screen.dart',
  'lib/screens/first_run/paywall_screen.dart',
  'lib/screens/first_run/save_screen.dart',
  'lib/screens/auth/signup_screen.dart',
  'lib/screens/auth/login_screen.dart',
  'lib/screens/auth/social_sign_in.dart',
  'lib/screens/auth/auth_error.dart',
  'lib/screens/setup/key_explanation.dart',
  'lib/screens/setup/microphone_screen.dart',
  'lib/crypto_ui/recovery_copy.dart',
];

const _banned = [
  'keeps nothing',
  'never stored',
  "can't read",
  'cannot read',
  'military-grade',
  'end-to-end',
];

void main() {
  for (final path in _files) {
    test('$path has no banned phrase', () {
      // Normalise curly and escaped quotes, and join a sentence written over
      // two Dart strings, so "can’t read" can't slip past.
      final text = File(path)
          .readAsStringSync()
          .toLowerCase()
          .replaceAll('’', "'")
          .replaceAll(r"\'", "'")
          .replaceAll(RegExp(r"""['"]\s*\n\s*['"]"""), '');
      for (final phrase in _banned) {
        final offending =
            text.split('\n').where((l) => l.contains(phrase)).toList();
        expect(offending, isEmpty, reason: '"$phrase" in $path');
      }
    });
  }

  test('both Google claims avoid the banned phrases', () {
    for (final verified in [false, true]) {
      final claim = googleClaim(verified: verified).toLowerCase();
      for (final phrase in _banned) {
        expect(claim, isNot(contains(phrase)));
      }
    }
  });

  test('the web page repeats the iOS Google line word for word', () {
    final page = File('src/routes/security.tsx').readAsStringSync();
    expect(page, contains(googleClaim(verified: false)));
    expect(page, contains(googleDetail));
    expect(page, contains(awsClaim));
    expect(page, contains(reachClaim));
    expect(page, contains(phoneClaim));
    expect(page, contains(exportClaim));
    expect(page, contains(sharedLogClaim));
    expect(page, contains(supabaseClaim));
    expect(page, contains(usClaim));
    // Only the controls that are shipped; the rest stay off the page.
    for (final entry in gatedClaims.entries) {
      if (shipped.contains(entry.key)) {
        expect(page, contains(entry.value));
      } else {
        expect(page, isNot(contains(entry.value)),
            reason: '${entry.key} is not shipped');
      }
    }
  });

  // LM-56 (R24): names are swapped for the text model only, on the iPhone;
  // the live voice path and the spoken opening line carry real names.
  test('the Google detail says where names are swapped and where not', () {
    expect(googleDetail, contains('In the iPhone app'));
    expect(googleDetail, contains('made-up names'));
    expect(googleDetail, contains('your voice goes to Google live'));
    expect(googleDetail, contains('with names as you said them'));
    expect(googleDetail, contains("Google's voice with real names"));
    expect(googleDetail, contains('can still go through'));
    expect(googleDetail.toLowerCase(), isNot(contains('every name')));
  });

  test('the cache line does not promise an exact expiry', () {
    expect(awsClaim, contains('about a week'));
    expect(awsClaim, isNot(contains('7 days')));
  });

  // What the controls really do: transcripts keep the name for the user and
  // Lumen reads them redacted (LM-63) unless the user also erases it from
  // them, off the record still reaches Google, and auto-forget leaves cards
  // and memory.
  test('the shipped controls claim only what they do', () {
    final forget = gatedClaims[PrivacyFeature.forgetPerson]!;
    // Forget ships as a beta for the first release.
    expect(forget, startsWith('Forget (beta):'));
    expect(forget, contains("Lumen won't bring them up again"));
    expect(forget, contains("they're gone from your maps"));
    expect(forget, contains('transcripts keep your words for you to read'));
    expect(forget, contains('For a name of two or more words'));
    expect(forget, contains('as it was saved'));
    expect(forget, contains('what you and Lumen said'));
    expect(forget, contains('replaces it with “someone” for good'));
    expect(forget, isNot(contains('may bring the name up')));
    expect(forget, isNot(contains('Lumen can still read')));
    expect(forget, contains('a nickname or a first name alone'));
    expect(forget, isNot(contains('leave your journal')));
    expect(gatedClaims[PrivacyFeature.offTheRecord]!, contains('Google'));
    expect(
      gatedClaims[PrivacyFeature.autoForget]!,
      contains('Cards and what Lumen remembers stay.'),
    );
  });

  // LM-45: dashboard SQL is not reliably logged, so the control is a written
  // log. LM-52: the export leaves out briefs and their audio.
  test('access claims promise a written log, not automatic logging', () {
    for (final claim in [supabaseClaim, usClaim]) {
      expect(claim, isNot(contains('and logged')));
    }
    expect(usClaim, contains('written log'));
    expect(usClaim, contains('security incident'));
    expect(usClaim, contains('Nothing technically stops us.'));
  });

  test('the export claim does not say everything', () {
    expect(exportClaim.toLowerCase(), isNot(contains('everything')));
    final page = File('src/routes/security.tsx').readAsStringSync();
    expect(page.toLowerCase(), isNot(contains('zip of everything')));
    expect(page, contains(exportClaim));
  });

  // R30: the device-list claim rests on hosted facts nobody has checked yet
  // (DELETE on auth.sessions, JWT expiry of an hour or less). It ships with
  // the checklist's staging check, not before.
  test('unverified claims stay off; the verified controls are shipped', () {
    expect(paidTierVerified, isFalse);
    expect(supabaseEncryptionVerified, isFalse);
    expect(shipped, {
      PrivacyFeature.forgetPerson,
      PrivacyFeature.offTheRecord,
      PrivacyFeature.autoForget,
    });
    expect(shipped, isNot(contains(PrivacyFeature.deviceList)));
  });

  test('the page has no wording the security review ruled out', () {
    final page = File('src/routes/security.tsx').readAsStringSync();
    expect(page, isNot(contains('rows from other accounts')));
    expect(page, isNot(contains('stops us yet')));
  });

  // LM-119: the /privacy page carries the same claims and no more than the
  // `shipped` set and the verified flags allow.
  group('the /privacy page', () {
    late String page;
    setUpAll(() => page = File('src/routes/privacy.tsx').readAsStringSync());

    test('carries every always-on claim word for word', () {
      for (final claim in [
        googleClaim(verified: false),
        googleDetail,
        awsClaim,
        reachClaim,
        supabaseClaim,
        usClaim,
        phoneClaim,
        exportClaim,
        sharedLogClaim,
      ]) {
        expect(page, contains(claim));
      }
    });

    test('carries gated claims only for shipped features', () {
      for (final entry in gatedClaims.entries) {
        if (shipped.contains(entry.key)) {
          expect(page, contains(entry.value));
        } else {
          expect(page, isNot(contains(entry.value)),
              reason: '${entry.key} is not shipped');
        }
      }
    });

    test('carries the sign-in records and account deletion lines', () {
      expect(
        page,
        contains("Sign-in records in our provider's logs are kept for a "
            'limited time set by the provider, then removed.'),
      );
      expect(page, contains('Delete my account: Privacy has'));
      expect(page, contains('This cannot be undone.'));
      // What the deletion screen promises and no more: no instant-erasure or
      // "nothing is kept anywhere" claim, since backups can outlive a delete.
      expect(page.toLowerCase(), isNot(contains('immediately')));
      expect(page, contains(reachClaim));
    });

    test('does not claim what is unverified', () {
      expect(paidTierVerified, isFalse);
      expect(supabaseEncryptionVerified, isFalse);
      expect(page, isNot(contains(googleClaim(verified: true))));
      expect(page, isNot(contains(supabaseEncryptedClaim)));
      expect(page.toLowerCase(), isNot(contains('train its models')));
    });

    test('says Forget is a beta and names ElevenLabs as web only', () {
      expect(page, contains('"Forget (beta): you can forget'));
      expect(page, contains('ElevenLabs (web app only)'));
      // Release 1 deploys only /privacy and the passkey file, not /security.
      expect(page, isNot(contains('href="/security"')));
      expect(page, isNot(contains('security.txt')));
    });
  });
}

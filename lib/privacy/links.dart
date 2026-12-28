import 'package:url_launcher/url_launcher.dart';

/// The published terms and privacy policy, given to the build
/// (`--dart-define=TERMS_URL=…`, `PRIVACY_URL=…`). Until they exist nothing
/// links to them; Apple requires both wherever a subscription is offered.
const termsUrl = String.fromEnvironment('TERMS_URL');
const privacyUrl = String.fromEnvironment('PRIVACY_URL');

Future<void> openLink(String url) async {
  await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
}

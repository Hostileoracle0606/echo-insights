import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../providers/opening_prep_provider.dart';
import '../../providers/supabase_provider.dart';
import '../welcome/scene_parts.dart';
import 'auth_error.dart';
import 'social_sign_in.dart';

class SignupScreen extends ConsumerStatefulWidget {
  const SignupScreen({super.key});

  @override
  ConsumerState<SignupScreen> createState() => _SignupScreenState();
}

class _SignupScreenState extends ConsumerState<SignupScreen> {
  final _email = TextEditingController();
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  bool _loading = false;
  bool _checkEmail = false;
  String? _error;

  @override
  void dispose() {
    _email.dispose();
    _password.dispose();
    _confirm.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_loading) return;
    if (_password.text != _confirm.text) {
      setState(() => _error = 'Passwords do not match.');
      return;
    }

    setState(() {
      _loading = true;
      _error = null;
    });
    // Read now: a session takes this screen away before the call ends.
    final prep = ref.read(openingPrepProvider);
    try {
      final needsConfirmation = await ref
          .read(supabaseServiceProvider)
          .signUpWithEmail(_email.text.trim(), _password.text);
      prep.markNewAccount();
      if (mounted) setState(() => _checkEmail = needsConfirmation);
    } catch (error) {
      if (mounted) {
        setState(() => _error = authErrorMessage(
            error, 'Could not create your account. Try again.'));
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: ScenePage(
        safeTop: MediaQuery.paddingOf(context).top,
        topPadding: isShortPhone(context) ? 16 : 40,
        top: [
          Semantics(
            header: true,
            liveRegion: _checkEmail,
            child: Text(
              _checkEmail ? 'Check your email, then sign in' : 'Create Lumen',
              style: introTitle(context),
            ),
          ),
          const SizedBox(height: 24),
        ],
        bottom: _checkEmail ? _confirmation(context) : _form(context),
      ),
    );
  }

  List<Widget> _confirmation(BuildContext context) => [
        IntroButton(
          label: 'Sign in',
          onPressed: () => context.go('/auth/login'),
        ),
      ];

  List<Widget> _form(BuildContext context) => [
        const SocialSignInButtons(signup: true),
        TextField(
          controller: _email,
          keyboardType: TextInputType.emailAddress,
          autofillHints: const [AutofillHints.email],
          decoration: const InputDecoration(labelText: 'Email'),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _password,
          obscureText: true,
          decoration: const InputDecoration(labelText: 'Password'),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _confirm,
          obscureText: true,
          decoration: const InputDecoration(labelText: 'Confirm password'),
          onSubmitted: (_) => _submit(),
        ),
        if (_error != null) ...[
          const SizedBox(height: 12),
          Text(
            _error!,
            style: introText(context,
                size: 14, color: Theme.of(context).colorScheme.error),
          ),
        ],
        const SizedBox(height: 24),
        IntroButton(
          key: const Key('signupSubmit'),
          label: 'Create account',
          busy: _loading,
          onPressed: _submit,
        ),
        const SizedBox(height: 6),
        IntroTextButton(
          label: 'Sign in',
          onPressed: () => context.go('/auth/login'),
        ),
      ];
}

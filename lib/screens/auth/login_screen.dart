import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../providers/login_notice_provider.dart';
import '../../providers/supabase_provider.dart';
import '../../theme/lumen_colors.dart';
import '../welcome/scene_parts.dart';
import 'auth_error.dart';
import 'social_sign_in.dart';

class LoginScreen extends ConsumerStatefulWidget {
  const LoginScreen({super.key});

  @override
  ConsumerState<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends ConsumerState<LoginScreen> {
  final _email = TextEditingController();
  final _password = TextEditingController();
  bool _loading = false;
  String? _error;

  @override
  void dispose() {
    _email.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final service = ref.read(supabaseServiceProvider);
      await service.signInWithEmail(_email.text.trim(), _password.text);
    } catch (error) {
      if (mounted) {
        setState(() =>
            _error = authErrorMessage(error, 'Could not sign in. Try again.'));
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    // Left by a flow that signed the person out (account deletion, LM-116).
    final notice = ref.watch(loginNoticeProvider);
    return Scaffold(
      body: ScenePage(
        safeTop: MediaQuery.paddingOf(context).top,
        topPadding: isShortPhone(context) ? 16 : 40,
        top: [
          Semantics(
            header: true,
            child: Text('Lumen', style: introTitle(context)),
          ),
          if (notice != null) ...[
            const SizedBox(height: 12),
            Text(
              notice,
              key: const Key('loginNotice'),
              style: introText(context, color: context.lumenColors.ink),
            ),
          ],
          const SizedBox(height: 24),
        ],
        bottom: [
          const SocialSignInButtons(signup: false),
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
            autofillHints: const [AutofillHints.password],
            decoration: const InputDecoration(labelText: 'Password'),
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
            key: const Key('loginSubmit'),
            label: 'Sign in',
            busy: _loading,
            onPressed: _submit,
          ),
          const SizedBox(height: 6),
          IntroTextButton(
            label: 'Create account',
            onPressed: () => context.go('/auth/signup'),
          ),
        ],
      ),
    );
  }
}

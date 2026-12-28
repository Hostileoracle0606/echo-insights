import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../providers/login_notice_provider.dart';
import '../../providers/supabase_provider.dart';
import '../../widgets/lumen_ui.dart';
import 'auth_error.dart';
import 'auth_page.dart';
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
    return AuthPage(
      title: 'Welcome back.',
      intro: 'Sign in to pick up where you left off.',
      notice: notice,
      children: [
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
        if (_error != null) AuthErrorText(_error!),
        const SizedBox(height: 24),
        LumenButton(
          key: const Key('loginSubmit'),
          label: 'Sign in',
          busy: _loading,
          onPressed: _submit,
        ),
        const SizedBox(height: 6),
        LumenLink(
          label: 'Create account',
          onPressed: () => context.pushReplacement('/auth/signup'),
        ),
        LumenLink(
          key: const Key('forgotPassword'),
          label: 'Forgot your password?',
          onPressed: () =>
              context.push('/auth/forgot', extra: _email.text.trim()),
        ),
      ],
    );
  }
}

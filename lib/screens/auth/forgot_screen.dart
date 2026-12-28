import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../providers/supabase_provider.dart';
import '../../widgets/lumen_ui.dart';
import 'auth_error.dart';
import 'auth_page.dart';

/// "Forgot your password?": sends a link that opens Lumen to choose a new one.
class ForgotScreen extends ConsumerStatefulWidget {
  const ForgotScreen({super.key, this.email = ''});

  /// What was already typed on the sign-in screen.
  final String email;

  @override
  ConsumerState<ForgotScreen> createState() => _ForgotScreenState();
}

class _ForgotScreenState extends ConsumerState<ForgotScreen> {
  late final _email = TextEditingController(text: widget.email);
  bool _loading = false;
  bool _sent = false;
  String? _error;

  @override
  void dispose() {
    _email.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final email = _email.text.trim();
    if (_loading) return;
    if (email.isEmpty) {
      setState(() => _error = 'Type your email first.');
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await ref.read(supabaseServiceProvider).sendPasswordReset(email);
      if (mounted) setState(() => _sent = true);
    } catch (error) {
      if (mounted) {
        setState(() => _error =
            authErrorMessage(error, 'Could not send the email. Try again.'));
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => AuthPage(
        title: _sent ? 'Check your email.' : 'Forgot your password?',
        titleSize: 36,
        changed: _sent,
        intro: _sent
            // The server never says whether the address has an account.
            ? 'If there is an account for ${_email.text.trim()}, a link is on '
                'its way. Open it on this phone to choose a new password.'
            : "That's all right. I'll email you a link to choose a new one.",
        children: _sent
            ? [
                LumenButton(
                  label: 'Back to sign in',
                  onPressed: () => context.canPop()
                      ? context.pop()
                      : context.go('/auth/login'),
                ),
              ]
            : [
                TextField(
                  key: const Key('forgotEmail'),
                  controller: _email,
                  keyboardType: TextInputType.emailAddress,
                  autofillHints: const [AutofillHints.email],
                  decoration: const InputDecoration(labelText: 'Email'),
                  onSubmitted: (_) => _submit(),
                ),
                if (_error != null) AuthErrorText(_error!),
                const SizedBox(height: 24),
                LumenButton(
                  key: const Key('forgotSubmit'),
                  label: 'Email me a link',
                  busy: _loading,
                  onPressed: _submit,
                ),
              ],
      );
}

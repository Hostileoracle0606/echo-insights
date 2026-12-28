import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../providers/password_recovery_provider.dart';
import '../../providers/supabase_provider.dart';
import '../../widgets/lumen_ui.dart';
import 'auth_error.dart';
import 'auth_page.dart';

/// Choosing a new password, from the link in the email. The link has already
/// signed them in; the router moves on once [passwordRecoveryProvider] is done.
class NewPasswordScreen extends ConsumerStatefulWidget {
  const NewPasswordScreen({super.key});

  @override
  ConsumerState<NewPasswordScreen> createState() => _NewPasswordScreenState();
}

class _NewPasswordScreenState extends ConsumerState<NewPasswordScreen> {
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  bool _loading = false;
  String? _error;

  @override
  void dispose() {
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
    final recovery = ref.read(passwordRecoveryProvider.notifier);
    try {
      await ref.read(supabaseServiceProvider).setPassword(_password.text);
      recovery.done();
    } catch (error) {
      if (mounted) {
        setState(() => _error = authErrorMessage(
            error, 'Could not save your new password. Try again.'));
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => AuthPage(
        title: 'Choose a new password.',
        titleSize: 36,
        back: false,
        children: [
          TextField(
            key: const Key('newPassword'),
            controller: _password,
            obscureText: true,
            autofillHints: const [AutofillHints.newPassword],
            decoration: const InputDecoration(labelText: 'New password'),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('newPasswordAgain'),
            controller: _confirm,
            obscureText: true,
            decoration: const InputDecoration(labelText: 'Type it again'),
            onSubmitted: (_) => _submit(),
          ),
          if (_error != null) AuthErrorText(_error!),
          const SizedBox(height: 24),
          LumenButton(
            key: const Key('newPasswordSubmit'),
            label: 'Save my password',
            busy: _loading,
            onPressed: _submit,
          ),
          const SizedBox(height: 6),
          LumenLink(
            label: 'Not now',
            onPressed: ref.read(passwordRecoveryProvider.notifier).done,
          ),
        ],
      );
}

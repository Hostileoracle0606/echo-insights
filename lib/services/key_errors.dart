/// This phone holds no key for the signed-in account: the user needs the
/// recovery phrase (a new or replacement phone, a reinstall). Thrown by the
/// sealers when a sealed row has to be opened or sealed and there is no key,
/// so the app can open the phrase screen instead of saying "check your
/// connection".
class KeysMissingException implements Exception {
  const KeysMissingException();

  @override
  String toString() => 'KeysMissingException: this phone holds no key for the account';
}

/// The phone has the key but cannot use it yet: it has not been unlocked since
/// it restarted. Not a missing key and not a connection problem: unlock the
/// phone once and try again.
class KeysLockedException implements Exception {
  const KeysLockedException();

  static const message = 'Unlock your phone once, then try again.';

  @override
  String toString() => 'KeysLockedException';
}

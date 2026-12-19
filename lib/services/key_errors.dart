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

/// A conversation could not start because Lumen, or the service behind it,
/// refused or is down. The phone reached it, so the connection is not to
/// blame and nobody should be told to check theirs.
class LumenUnavailable implements Exception {
  const LumenUnavailable(this.detail);

  /// For the log only.
  final String detail;

  @override
  String toString() => 'LumenUnavailable($detail)';
}

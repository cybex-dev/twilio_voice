/// What the incoming call screen shows as the caller's name. See
/// [TwilioVoicePlatform.setIncomingCallDisplay].
enum IncomingCallDisplay {
  /// Only the caller, e.g. "+15551234567". The default.
  caller,

  /// The caller, then the recipient, e.g. "+15551234567 · Sales".
  callerAndRecipient,

  /// Only the recipient, e.g. "Sales".
  recipient;

  /// The value for [name], or [caller] if [name] is unknown.
  static IncomingCallDisplay fromName(String? name) {
    for (final value in values) {
      if (value.name == name) return value;
    }
    return caller;
  }
}

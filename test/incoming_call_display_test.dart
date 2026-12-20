import 'package:flutter_test/flutter_test.dart';
import 'package:twilio_voice/twilio_voice.dart';

void main() {
  test('IncomingCallDisplay.fromName reads every mode back from its name', () {
    for (final display in IncomingCallDisplay.values) {
      expect(IncomingCallDisplay.fromName(display.name), display);
    }
  });

  test('IncomingCallDisplay.fromName falls back to caller', () {
    expect(IncomingCallDisplay.fromName(null), IncomingCallDisplay.caller);
    expect(IncomingCallDisplay.fromName('unknown'), IncomingCallDisplay.caller);
  });
}

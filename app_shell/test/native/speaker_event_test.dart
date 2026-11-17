import 'package:echofold_app/native/asr_event.dart';
import 'package:flutter_test/flutter_test.dart';

import '../recording/speaker_persistence_test.dart' show speaker;

void main() {
  test('speaker协议往返与未确认身份约束', () {
    final event = speaker();
    final parsed = AsrEvent.fromJson(event.toJson()) as AsrSpeaker;
    expect(parsed.toJson(), event.toJson());
    for (final patch in <Map<String, Object?>>[
      {'status': 'PENDING'}, {'speakerId': null}, {'revision': -1},
      {'capturedEndMs': 0}, {'confidence': double.nan}, {'confidence': 1.1},
    ]) {
      expect(() => AsrEvent.fromJson({...event.toJson(), ...patch}), throwsFormatException);
    }
    final pending = AsrEvent.fromJson({...event.toJson(), 'status': 'PENDING', 'speakerId': null}) as AsrSpeaker;
    expect(pending.speakerId, isNull);
  });
}

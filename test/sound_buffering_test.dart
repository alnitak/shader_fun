import 'package:flutter_test/flutter_test.dart';
import 'package:shader_fun/shader_fun.dart';

void main() {
  test('the presets have the documented block sizes and latencies', () {
    expect(SoundBuffering.lowLatency.blockSamples, 512);
    expect(SoundBuffering.lowLatency.minBlocks, 2);
    expect(SoundBuffering.balanced.blockSamples, kReactiveSoundChunkSamples);
    expect(SoundBuffering.balanced.minBlocks, 2);
    expect(SoundBuffering.smooth.blockSamples, 4096);
    expect(SoundBuffering.smooth.minBlocks, 3);

    double ms(SoundBuffering b) => b.minLatency(44100) * 1000;
    expect(ms(SoundBuffering.lowLatency), closeTo(23.2, 0.1));
    expect(ms(SoundBuffering.balanced), closeTo(92.9, 0.1));
    expect(ms(SoundBuffering.smooth), closeTo(278.6, 0.1));
  });

  test('buffering compares by value', () {
    expect(const SoundBuffering(blockRows: 2), SoundBuffering.lowLatency);
    expect(
      const SoundBuffering(blockRows: 2).hashCode,
      SoundBuffering.lowLatency.hashCode,
    );
    expect(SoundBuffering.balanced, isNot(SoundBuffering.smooth));
  });

  test('the controller passes its buffering to the sound engine', () {
    final controller = ShaderController(
      soundBuffering: SoundBuffering.lowLatency,
    );
    expect(controller.soundBuffering, SoundBuffering.lowLatency);
    expect(controller.soundPassEngine.buffering, SoundBuffering.lowLatency);

    controller.soundBuffering = SoundBuffering.smooth;
    expect(controller.soundPassEngine.buffering, SoundBuffering.smooth);
    controller.dispose();

    final byDefault = ShaderController();
    expect(byDefault.soundBuffering, SoundBuffering.balanced);
    expect(byDefault.soundPassEngine.buffering, SoundBuffering.balanced);
    byDefault.dispose();
  });
}

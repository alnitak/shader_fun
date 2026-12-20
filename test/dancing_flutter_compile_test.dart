import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shader_fun/shader_fun.dart';

void main() {
  test('Dancing Flutter: the song is on the Image pass, Buffer A listens to '
      'it, and every pass compiles', () async {
    final file = File('example/shaders/Dancing_Flutter.json');
    final project = ShaderProject.fromJson(
      jsonDecode(file.readAsStringSync()) as Map<String, dynamic>,
    );

    expect(project.passes.map((p) => p.type), [
      PassType.common,
      PassType.bufferA,
      PassType.image,
    ]);

    // The song is iChannel0 of the Image pass, where the studio opens, so
    // that picking another one there works. Buffer A's music input has no
    // file: it shows the track the Image pass plays. Both read Buffer A, the
    // dance state, on iChannel1.
    final image = project.passes[2];
    expect(image.channels[0], isA<SoLoudAudioChannel>());
    expect(
      (image.channels[0]! as SoLoudAudioChannel).src,
      'assets/audio/tropical_beeper.mp3',
    );
    final bufferA = project.passes[1];
    expect(bufferA.channels[0], isA<SoLoudAudioChannel>());
    expect((bufferA.channels[0]! as SoLoudAudioChannel).src, isNull);
    for (final pass in [bufferA, image]) {
      final state = pass.channels[1];
      expect(state, isA<BufferChannel>(), reason: pass.name);
      expect((state! as BufferChannel).bufferIndex, 0, reason: pass.name);
      expect(state.filter, ChannelFilter.nearest, reason: pass.name);
    }

    for (final pass in project.passes.skip(1)) {
      final compiled = await ImpellerCompiler.compile(
        shaderGlsl: pass.code,
        commonGlsl: project.commonPass?.code,
      );
      expect(
        compiled.isSuccess,
        isTrue,
        reason: '${pass.name}: ${compiled.errorMessage}',
      );
      expect(compiled.bundleBytes, isNotNull);
    }
  });
}

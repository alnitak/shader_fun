import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shader_fun/shader_fun.dart';

void main() {
  late ShaderProject project;

  setUpAll(() {
    final file = File('example/shaders/GPU_sound3_Rain.json');
    expect(file.existsSync(), isTrue);
    project = ShaderProject.fromJson(
      jsonDecode(file.readAsStringSync()) as Map<String, dynamic>,
    );
  });

  test('GPU Sound 3: Rain compiles its Sound and Image passes', () async {
    expect(project.passes.length, 3);
    expect(project.hasSoundPass, isTrue);
    expect(project.commonPass, isNotNull);

    final commonCode = project.commonPass!.code;

    final soundRes = await ImpellerCompiler.compile(
      shaderGlsl: project.soundPass!.code,
      commonGlsl: commonCode,
      passType: PassType.sound,
    );
    expect(
      soundRes.isSuccess,
      isTrue,
      reason: 'Sound compilation failed: ${soundRes.errorMessage}',
    );

    final imagePass = project.passes.firstWhere(
      (p) => p.type == PassType.image,
    );
    final imageRes = await ImpellerCompiler.compile(
      shaderGlsl: imagePass.code,
      commonGlsl: commonCode,
      passType: PassType.image,
    );
    expect(
      imageRes.isSuccess,
      isTrue,
      reason: 'Image compilation failed: ${imageRes.errorMessage}',
    );
  });

  test('GPU Sound 3: Rain keeps its parameters as constants in Common', () {
    final commonCode = project.commonPass!.code;

    // Constants, not custom uniforms: the sound is rendered in the large
    // blocks of a static pass.
    expect(ImpellerCompiler.extractCustomUniforms(commonCode), isEmpty);
    expect(
      SoundPassEngine.detectReactivePass(
        project.soundPass!,
        commonCode: commonCode,
      ),
      isFalse,
    );

    // The parameters the README lists.
    const parameters = [
      'ENABLE_RAIN',
      'ENABLE_WIND',
      'ENABLE_THUNDER',
      'ENABLE_BIRDS',
      'ENABLE_CRICKETS',
      'RAIN_INTENSITY',
      'RAIN_VARIATION',
      'DROP_SIZE',
      'SURFACE',
      'CLOSENESS',
      'DRIPS',
      'WIND',
      'WIND_GUSTS',
      'WIND_DIRECTION',
      'WIND_TREES',
      'TREE_TYPE',
      'WIND_HOWL',
      'WIND_WHISTLE',
      'WIND_RUMBLE',
      'THUNDER',
      'THUNDER_DISTANCE',
      'THUNDER_CLAPS',
      'THUNDER_STROKES',
      'THUNDER_INTRACLOUD',
      'THUNDER_LENGTH',
      'THUNDER_REVERB',
      'THUNDER_BRIGHTNESS',
      'THUNDER_WIDTH',
      'BIRDS',
      'BIRD_SINGERS',
      'BIRD_DISTANCE',
      'BIRD_ECHO',
      'CRICKETS',
      'CRICKET_DISTANCE',
      'TREE_CRICKETS',
      'TEMPERATURE',
      'RAIN_GAIN',
      'WIND_GAIN',
      'THUNDER_GAIN',
      'BIRDS_GAIN',
      'CRICKETS_GAIN',
      'STEREO_WIDTH',
      'MASTER_GAIN',
      'SEED',
    ];
    for (final name in parameters) {
      expect(
        RegExp('const\\s+(float|int|bool)\\s+$name\\s*=').hasMatch(commonCode),
        isTrue,
        reason: '$name is not a constant of the Common pass',
      );
    }
  });
}

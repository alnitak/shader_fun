import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shader_fun/shader_fun.dart';
import 'package:shader_fun/src/core/keyboard_state.dart';

void main() {
  group('computeBundleHash', () {
    // The build hook names a shader's bundle and WGSL by this hash and the
    // app looks them up by it, on the web as well. These are the values the
    // VM gave before the multiply was made safe for dart2js, where an int is
    // a double: they must not move, or every bundle already built is lost.
    test('keeps the values bundles were named by', () {
      final long = List.generate(
        4000,
        (i) => String.fromCharCode(32 + (i * 7919) % 95),
      ).join();
      String hash(String vertex, String fragment) =>
          ImpellerCompiler.computeBundleHash(
            vertexGlsl: vertex,
            fragmentGlsl: fragment,
          );

      expect(hash('', ''), 'fec67cbc96b64d7a');
      expect(
        hash('void main() {}', 'void main() { gl_FragColor = vec4(1.0); }'),
        '8dad58bd0d6d0e6d',
      );
      expect(hash('a\r\nb', '  c\r\n  '), 'b211b818243da418');
      expect(hash(long, long.split('').reversed.join()), '6a3676de57a9e889');
      expect(
        hash(
          'è✓ unicode 🎵',
          'vec2 mainSound(int s, float t){return vec2(0.);}',
        ),
        '3fa021bca19bde7f',
      );
    });

    test('ignores line-ending style and surrounding blank space', () {
      expect(
        ImpellerCompiler.computeBundleHash(
          vertexGlsl: 'a\nb',
          fragmentGlsl: 'c\nd',
        ),
        ImpellerCompiler.computeBundleHash(
          vertexGlsl: '\r\na\r\nb  ',
          fragmentGlsl: 'c\r\nd\r\n',
        ),
      );
    });
  });

  group('channelUsageMask', () {
    test('sets one bit per channel the code samples', () {
      expect(ImpellerCompiler.channelUsageMask('void main() {}'), 0);
      expect(
        ImpellerCompiler.channelUsageMask(
          'vec4 a = texture(iChannel0, uv) + texture(iChannel2, uv);',
        ),
        0x5,
      );
      expect(
        ImpellerCompiler.channelUsageMask(
          'texture(iChannel3, uv); texture(iChannel1, uv);',
        ),
        0xA,
      );
    });

    test('agrees with shaderUsesChannel, comments included', () {
      const code = '''
// iChannel1 is only mentioned here
/* and iChannel2 here */
vec4 c = texture(iChannel0, uv) * iChannelResolution[3].x;
''';
      final mask = ImpellerCompiler.channelUsageMask(code);
      for (var i = 0; i < 4; i++) {
        expect(
          mask & (1 << i) != 0,
          ImpellerCompiler.shaderUsesChannel(code, i),
          reason: 'iChannel$i',
        );
      }
      expect(mask, 0x1);
    });
  });

  group('CompileResult', () {
    test('a pre-built shader carries its asset key and no bytes', () {
      const result = CompileResult.prebuilt(
        'flutter_scene_generated/sf_0123456789abcdef.shaderbundle',
      );
      expect(result.isSuccess, isTrue);
      expect(result.bundleBytes, isNull);
      expect(
        result.bundleAssetKey,
        'flutter_scene_generated/sf_0123456789abcdef.shaderbundle',
      );
      expect(result.errorMessage, isNull);
    });

    test('a compiled shader can hand its library to the renderer', () {
      final library = Object();
      final result = CompileResult.success(
        Uint8List(4),
        shaderLibrary: library,
      );
      expect(result.isSuccess, isTrue);
      expect(result.shaderLibrary, same(library));
      expect(result.bundleAssetKey, isNull);
    });
  });

  group('upload revisions', () {
    test('the keyboard revision moves only when its texture changes', () {
      final keyboard = ShaderKeyboardState();
      final initial = keyboard.revision;
      expect(keyboard.revision, initial);

      keyboard.handleKeyEvent(
        const KeyDownEvent(
          physicalKey: PhysicalKeyboardKey.keyA,
          logicalKey: LogicalKeyboardKey.keyA,
          timeStamp: Duration.zero,
        ),
      );
      final pressed = keyboard.revision;
      expect(pressed, isNot(initial));
      expect(keyboard.revision, pressed);

      // The "pressed this frame" row clears at the end of the frame.
      keyboard.endFrame();
      final held = keyboard.revision;
      expect(held, isNot(pressed));
      keyboard.endFrame();
      expect(keyboard.revision, held);
    });

    test('the mic channel smooths a rise as a fall unless given an attack', () {
      final channel = MicAudioChannel();
      addTearDown(channel.dispose);
      expect(channel.fftSmoothing, 0.4);
      // Null: the recorder is asked for the same factor in both directions.
      expect(channel.fftAttack, isNull);

      final sharp = MicAudioChannel(fftSmoothing: 0.8, fftAttack: 0);
      addTearDown(sharp.dispose);
      expect(sharp.fftSmoothing, 0.8);
      expect(sharp.fftAttack, 0);
    });

    test('the audio data version moves with each update', () {
      final channel = MicAudioChannel();
      addTearDown(channel.dispose);
      final initial = channel.dataVersion;
      channel.updateAudioData(newFft: Float32List(256)..[3] = 0.5);
      expect(channel.dataVersion, initial + 1);
      channel.updateAudioData(newWave: Float32List(256));
      expect(channel.dataVersion, initial + 2);
    });
  });

  group('compileAllPasses', () {
    TestWidgetsFlutterBinding.ensureInitialized();

    test('a call made during another takes over from it', () async {
      final controller = ShaderController(
        initialProject: ShaderProject.empty(),
      );
      addTearDown(controller.dispose);

      final compiling = <bool>[controller.isCompiling];
      controller.isCompilingNotifier.addListener(() {
        if (compiling.last != controller.isCompiling) {
          compiling.add(controller.isCompiling);
        }
      });

      final first = controller.compileAllPasses();
      final second = controller.compileAllPasses();
      final results = await Future.wait([first, second]);

      expect(results, [isTrue, isTrue]);
      expect(controller.hasError, isFalse);
      // Compiling from the start, and done once: the call that was taken
      // over did not report the work finished ahead of the one that ran.
      expect(compiling, [true, false]);
    });

    test('the controller compiles by itself when nobody asks', () async {
      final controller = ShaderController(
        initialProject: ShaderProject.empty(),
      );
      addTearDown(controller.dispose);
      expect(controller.isCompiling, isTrue);

      final done = DateTime.now().add(const Duration(seconds: 30));
      while (controller.isCompiling && DateTime.now().isBefore(done)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(controller.isCompiling, isFalse);
      expect(controller.hasError, isFalse);
    });
  });
}

import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:shader_fun/shader_fun.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Custom Uniforms', () {
    test('CommonUniforms buffer constants and size consistency', () {
      expect(
        CommonUniforms.customUniformsSizeBytes,
        CommonUniforms.maxCustomUniformSlots * 16,
      );
      expect(
        CommonUniforms.totalUniformBufferSize,
        CommonUniforms.standardUniformsSizeBytes +
            CommonUniforms.customUniformsSizeBytes,
      );
    });

    test('CommonUniforms stores and packs custom uniform types', () {
      final uniforms = CommonUniforms();

      uniforms.setCustomUniform('progress', 0.75);
      uniforms.setCustomUniform('count', 42);
      uniforms.setCustomUniform('center', const Offset(0.5, 0.25));
      uniforms.setCustomUniform('dimensions', const Size(1920, 1080));
      uniforms.setCustomUniform('tint', const Color.fromARGB(255, 255, 128, 0));

      expect(uniforms.getCustomUniform('progress'), 0.75);
      expect(uniforms.getCustomUniform('count'), 42);
      expect(uniforms.getCustomUniform('center'), const Offset(0.5, 0.25));
      expect(uniforms.getCustomUniform('dimensions'), const Size(1920, 1080));

      final progressSlot = uniforms.getOrAssignSlot('progress');
      expect(uniforms.customData[progressSlot * 4], closeTo(0.75, 0.0001));

      final centerSlot = uniforms.getOrAssignSlot('center');
      expect(uniforms.customData[centerSlot * 4], closeTo(0.5, 0.0001));
      expect(uniforms.customData[centerSlot * 4 + 1], closeTo(0.25, 0.0001));

      final tintSlot = uniforms.getOrAssignSlot('tint');
      expect(uniforms.customData[tintSlot * 4], closeTo(1.0, 0.0001)); // r
      expect(
        uniforms.customData[tintSlot * 4 + 1],
        closeTo(128 / 255.0, 0.01),
      ); // g
      expect(uniforms.customData[tintSlot * 4 + 2], closeTo(0.0, 0.0001)); // b
      expect(uniforms.customData[tintSlot * 4 + 3], closeTo(1.0, 0.0001)); // a
    });

    test('ImpellerCompiler extracts and wraps custom uniforms', () {
      const glsl = '''
uniform float progress;
uniform vec2 focusPoint;
uniform vec4 glowColor;

void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    fragColor = glowColor * progress;
}
''';

      final extracted = ImpellerCompiler.extractCustomUniforms(glsl);
      expect(extracted.length, 3);
      expect(extracted[0].name, 'progress');
      expect(extracted[0].type, 'float');
      expect(extracted[1].name, 'focusPoint');
      expect(extracted[1].type, 'vec2');
      expect(extracted[2].name, 'glowColor');
      expect(extracted[2].type, 'vec4');

      final wrapped = ImpellerCompiler.wrapShaderGlsl(glsl);
      expect(wrapped, contains('vec4 iCustom[16];'));
      expect(wrapped, contains('#define progress (iCustom[0].x)'));
      expect(wrapped, contains('#define focusPoint (iCustom[1].xy)'));
      expect(wrapped, contains('#define glowColor (iCustom[2])'));
      // Verifies original bare uniform lines are sanitized/commented out
      expect(wrapped, contains('// uniform float progress;'));
    });

    test('a blank line before a declaration does not keep it in place', () {
      // With the indent matched by `\s*`, the blank line became part of the
      // match and the `// ` landed on it, so the declaration stayed and the
      // #define turned it into `uniform vec4 (iCustom[0]);`.
      const glsl = '''
// Parameters.

uniform vec4 uScene;
  uniform float uLevel;


\tuniform vec2 uPan;
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    fragColor = uScene * uLevel + vec4(uPan, 0.0, 0.0);
}
''';
      final extracted = ImpellerCompiler.extractCustomUniforms(glsl);
      expect([for (final u in extracted) u.name], ['uScene', 'uLevel', 'uPan']);

      final wrapped = ImpellerCompiler.wrapShaderGlsl(glsl);
      final lines = wrapped.split('\n');
      for (final name in ['uScene', 'uLevel', 'uPan']) {
        final decl = lines.where(
          (l) => RegExp('uniform\\s+\\w+\\s+$name\\b').hasMatch(l),
        );
        expect(decl, isNotEmpty, reason: name);
        for (final l in decl) {
          expect(l.trimLeft(), startsWith('// '), reason: l);
        }
      }
      // The blank lines are kept as they were.
      expect(wrapped, contains('// Parameters.\n\n// uniform vec4 uScene;'));
    });

    test('ShaderController setUniform updates uniforms without error', () {
      final project = ShaderProject(
        name: 'Uniform Test',
        passes: [
          ShaderPass(
            name: 'Image',
            type: PassType.image,
            code: '''
uniform float progress;
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    fragColor = vec4(progress);
}
''',
          ),
        ],
      );

      final controller = ShaderController(initialProject: project);
      controller.setUniform('progress', 0.85);

      expect(controller.getUniform('progress'), 0.85);
      expect(controller.customUniforms['progress'], 0.85);
      controller.dispose();
    });
  });
}

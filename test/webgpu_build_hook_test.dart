// The translator and its pinned binary are flutter_scene's build internals.
// ignore_for_file: implementation_imports
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hooks/hooks.dart';
import 'package:scene_world_3d/src/generated_assets/tint_binary.dart';
import 'package:scene_world_3d/src/generated_assets/wgsl_sidecar.dart';
import 'package:shader_fun/shader_fun.dart';
import 'package:shader_fun/src/compiler/build_hook.dart';

const _imageShader = '''
uniform float uGain;

const vec3 kTints[3] = vec3[3](vec3(1.0, 0.2, 0.1), vec3(0.1, 1.0, 0.3), vec3(0.2, 0.3, 1.0));

void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    vec2 uv = fragCoord / iResolution.xy;
    vec3 tint = kTints[int(mod(iTime, 3.0))];
    fragColor = vec4(texture(iChannel0, uv).rgb * tint * uGain, 1.0);
}
''';

/// A translator that takes nothing, as Tint does for SPIR-V it cannot read.
final class _RefusingTranslator implements WgslBatchTranslator {
  @override
  String get revision => 'refusing 1';

  @override
  Future<Map<String, String>> translateAll(List<WgslTranslationJob> jobs) =>
      throw WgslSidecarException('ShaderFragment: not today');
}

void main() {
  late Directory packageRoot;
  late Directory generatedDir;
  late Directory sharedOutDir;
  String? tintBinary;
  String? tintUnavailable;

  setUpAll(() async {
    // Downloaded once and kept with the other tool outputs: a build does the
    // same, into the hook's shared output directory.
    try {
      tintBinary = await resolvePinnedTintBinary(
        Directory('.dart_tool/shader_fun_test/tint/').absolute.uri,
      );
    } catch (e) {
      tintUnavailable = 'flutter_scene_tint could not be fetched: $e';
    }
  });

  setUp(() async {
    packageRoot = await Directory.systemTemp.createTemp('hook_wgsl_');
    generatedDir = Directory('${packageRoot.path}/flutter_scene_generated');
    sharedOutDir = Directory('${packageRoot.path}/out_shared')..createSync();
    Directory('${packageRoot.path}/shaders').createSync();
    File('${packageRoot.path}/shaders/tinted.json').writeAsStringSync(
      jsonEncode({
        'Shader': {
          'renderpass': [
            {'name': 'Image', 'type': 'image', 'code': _imageShader},
          ],
        },
      }),
    );
    addTearDown(() async {
      if (await packageRoot.exists()) {
        await packageRoot.delete(recursive: true);
      }
    });
  });

  BuildInput inputWith(Map<String, Object?> defines) => BuildInput({
    'assets': <String, Object?>{},
    'config': <String, Object?>{
      'build_asset_types': <String>[],
      'linking_enabled': false,
    },
    'out_dir_shared': sharedOutDir.uri.toFilePath(),
    'out_file': File('${packageRoot.path}/output.json').uri.toFilePath(),
    'package_name': 'test_pkg',
    'package_root': packageRoot.uri.toFilePath(),
    'user_defines': <String, Object?>{
      'workspace_pubspec': <String, Object?>{
        'base_path': File('${packageRoot.path}/pubspec.yaml').uri.toFilePath(),
        'defines': defines,
      },
    },
  });

  /// The asset key the app would ask for the shader of `tinted.json` by.
  String tintedAssetKey() {
    final uniforms = CommonUniforms();
    for (final u in ImpellerCompiler.extractCustomUniforms(_imageShader)) {
      uniforms.registerCustomUniformSlot(u.name, u.slot);
    }
    final prepared = ImpellerCompiler.prepareShaderSources(
      shaderGlsl: _imageShader,
      customUniformSlots: uniforms.customSlots,
    );
    return ImpellerCompiler.bundleAssetKeyForHash(
      ImpellerCompiler.computeBundleHash(
        vertexGlsl: prepared.vertexGlsl,
        fragmentGlsl: prepared.fragmentGlsl,
      ),
    );
  }

  List<String> generatedNames() => generatedDir.existsSync()
      ? (generatedDir
            .listSync()
            .map((e) => e.uri.pathSegments.last)
            .where((name) => name.startsWith('sf_'))
            .toList()
          ..sort())
      : const [];

  group('WebGPU build hook', () {
    test('writes nothing for a web build that did not ask for WGSL', () async {
      await buildShaderFunBundles(
        buildInput: inputWith(const {}),
        buildOutput: BuildOutputBuilder(),
      );
      expect(generatedDir.existsSync(), isFalse);
    });

    test('translates every shader to a WGSL sidecar when asked', () async {
      if (tintBinary == null) {
        markTestSkipped(tintUnavailable!);
        return;
      }
      final input = inputWith({
        'flutter_scene_webgpu': true,
        'flutter_scene_tint': tintBinary,
      });
      final output = BuildOutputBuilder();
      await buildShaderFunBundles(buildInput: input, buildOutput: output);

      final names = generatedNames();
      expect(names, isNotEmpty);
      expect(
        names.every((name) => name.endsWith('.shaderbundle.wgsl.json')),
        isTrue,
        reason:
            'Only sidecars ship on the web, the bundles they came from '
            'stay in the hook cache: $names',
      );
      expect(
        Directory('${sharedOutDir.path}/shader_fun_bundles').listSync().length,
        names.length,
      );

      final sidecarFile = File(
        '${packageRoot.path}/${tintedAssetKey()}.wgsl.json',
      );
      expect(
        sidecarFile.existsSync(),
        isTrue,
        reason: 'No sidecar under the key the app computes: $names',
      );
      final sidecar =
          jsonDecode(sidecarFile.readAsStringSync()) as Map<String, Object?>;
      expect(sidecar['format'], kWgslSidecarFormat);
      final shaders = sidecar['shaders']! as Map<String, Object?>;
      expect(shaders.keys, containsAll(['QuadVertex', 'ShaderFragment']));
      final fragment = shaders['ShaderFragment']! as Map<String, Object?>;
      expect(fragment['stage'], 'fragment');
      expect(fragment['wgsl'], contains('@fragment'));
      expect(
        (fragment['textures']! as List).map((t) => (t as Map)['name']),
        contains('iChannel0'),
      );

      // A second run finds everything in place and leaves it alone.
      final written = sidecarFile.lastModifiedSync();
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await buildShaderFunBundles(
        buildInput: input,
        buildOutput: BuildOutputBuilder(),
      );
      expect(sidecarFile.lastModifiedSync(), written);
      expect(generatedNames(), names);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('rewrites a sidecar another translator wrote', () async {
      if (tintBinary == null) {
        markTestSkipped(tintUnavailable!);
        return;
      }
      final version = await Process.run(tintBinary!, ['--version']);
      final translator = TintProcessTranslator(
        tintBinary!,
        (version.stdout as String).trim(),
      );
      await precompilePackageShaders(
        packageRoot: packageRoot,
        writeBundles: false,
        wgslTranslator: translator,
      );
      final sidecarFile = File(
        '${packageRoot.path}/${tintedAssetKey()}.wgsl.json',
      );
      final current = sidecarFile.readAsStringSync();
      expect(current, contains(translator.revision));

      sidecarFile.writeAsStringSync(
        current.replaceFirst(translator.revision, 'an older tint'),
      );
      await precompilePackageShaders(
        packageRoot: packageRoot,
        writeBundles: false,
        wgslTranslator: translator,
      );
      expect(sidecarFile.readAsStringSync(), current);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('records a shader the translator refuses and goes on', () async {
      final count = await precompilePackageShaders(
        packageRoot: packageRoot,
        writeBundles: false,
        wgslTranslator: _RefusingTranslator(),
      );
      final names = generatedNames();
      expect(names, hasLength(count));
      expect(
        names.every((name) => name.endsWith('.shaderbundle.wgsl.error')),
        isTrue,
        reason: '$names',
      );
      expect(
        File('${packageRoot.path}/${tintedAssetKey()}.wgsl.error')
            .readAsStringSync(),
        'ShaderFragment: not today',
      );
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('deletes what a shader that is gone left behind', () async {
      generatedDir.createSync();
      final stale = [
        'sf_0123456789abcdef.shaderbundle',
        'sf_0123456789abcdef.shaderbundle.wgsl.json',
        'sf_0123456789abcdef.shaderbundle.wgsl.error',
      ];
      for (final name in stale) {
        File('${generatedDir.path}/$name').writeAsStringSync('stale');
      }
      File('${generatedDir.path}/manifest.json').writeAsStringSync('{}');

      await precompilePackageShaders(packageRoot: packageRoot);

      final names = generatedNames();
      expect(names.where(stale.contains), isEmpty);
      expect(names, contains(tintedAssetKey().split('/').last));
      expect(File('${generatedDir.path}/manifest.json').existsSync(), isTrue);
    }, timeout: const Timeout(Duration(minutes: 2)));
  });
}

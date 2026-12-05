// The GPU layer shader_fun draws through: flutter_scene's backend-neutral
// interface, which Impeller implements on native (over `package:flutter_gpu`)
// and WebGL2 or WebGPU implement on the web.
//
// flutter_scene's public `gpu.dart` leaves out command buffers, render passes
// and device buffers, so this imports the engine's internal library.
// ignore_for_file: implementation_imports
import 'dart:math' as math;

import 'package:flutter_scene/scene.dart' show FlutterScene;
import 'package:scene_core/src/gpu/gpu.dart';

// `Texture.asImage()` and `GpuImageSurface.currentUiImage`, Flutter's view of
// an engine texture.
export 'package:flutter_scene/gpu.dart' show ImageSurfaceImage, TextureAsImage;
export 'package:scene_core/src/gpu/gpu.dart';

/// Installs Flutter as the engine's host, and with it the GPU backend the
/// platform draws through. Does nothing once a host is in place.
///
/// Flutter runs this before `main` in an app's root isolate. A test or a
/// background isolate has not had it run, so the renderer calls it before it
/// first asks for [gpuContext].
void ensureGpuHostInstalled() => FlutterScene.ensureInitialized();

/// Loads the shader library of the pre-built bundle asset [assetKey], looking
/// among the app's own generated bundles first and then among the ones
/// shader_fun ships. Null when neither holds it.
///
/// On WebGPU this reads the WGSL sidecar the build wrote next to the bundle,
/// so a bundle built without one is reported as missing.
Future<ShaderLibrary?> loadPrebuiltShaderLibrary(String assetKey) async {
  for (final key in [assetKey, 'packages/shader_fun/$assetKey']) {
    try {
      final library = await loadShaderLibraryAsync(key);
      if (library != null) return library;
    } catch (_) {
      // Not under this key (a missing asset is reported by throwing); the
      // next one may have it.
    }
  }
  return null;
}

extension GpuContextExt on GpuContext {
  /// Probes whether a given [format] is supported by testing a minimal texture allocation.
  bool supportsTextureFormat(
    PixelFormat format, {
    bool renderTarget = false,
    bool shaderRead = false,
  }) {
    try {
      final tex = createTexture(
        StorageMode.devicePrivate,
        1,
        1,
        format: format,
        enableRenderTargetUsage: renderTarget,
        enableShaderReadUsage: shaderRead,
      );
      final valid = tex.isValid;
      // The probe texture has served its purpose; on the web it would
      // otherwise live until its wrapper is garbage collected.
      try {
        gpuHost.releaseTexture(tex);
      } catch (_) {}
      return valid;
    } catch (_) {
      return false;
    }
  }
}

extension TextureMipExt on Texture {
  /// Calculates the mip level width for 2D textures.
  int getMipLevelWidth(int level) => math.max(1, width >> level);

  /// Calculates the mip level height for 2D textures.
  int getMipLevelHeight(int level) => math.max(1, height >> level);
}

import 'dart:typed_data';
import 'dart:ui' as ui;

import '../channels/audio_texture_provider.dart';
import '../compiler/impeller_compiler.dart' show CompileResult;
import '../core/shader_pass.dart';
import '../core/common_uniforms.dart';
import 'compositor_renderer.dart';
import 'gpu_renderer.dart';

/// Unified rendering engine coordinating GPU pipelines and fallback compositing.
class ShaderRenderer {
  ShaderRenderer({int width = 800, int height = 450})
    : _width = width,
      _height = height {
    _gpuRenderer = FlutterGpuRenderer(width: width, height: height);
    _compositorRenderer = CompositorRenderer(width: width, height: height);
  }

  int _width;
  int _height;
  late final FlutterGpuRenderer _gpuRenderer;
  late final CompositorRenderer _compositorRenderer;

  int get width => _width;
  int get height => _height;
  bool get isUsingGpu => _gpuRenderer.isGpuAvailable;
  FlutterGpuRenderer get gpuRenderer => _gpuRenderer;

  Future<bool> loadShaderBundle(
    Uint8List bytes, {
    PassType passType = PassType.image,
    String? activeCode,
  }) {
    return _gpuRenderer.loadShaderBundle(
      bytes,
      passType: passType,
      activeCode: activeCode,
    );
  }

  /// Installs what a successful compile produced as the pipeline of
  /// [passType], whichever form the [result] carries it in.
  Future<bool> loadCompiledShader(
    CompileResult result, {
    PassType passType = PassType.image,
    String? activeCode,
  }) {
    return _gpuRenderer.loadCompiledShader(
      result,
      passType: passType,
      activeCode: activeCode,
    );
  }

  void resize(int newWidth, int newHeight) {
    if (newWidth <= 0 || newHeight <= 0) return;
    if (_width == newWidth && _height == newHeight) return;

    _width = newWidth;
    _height = newHeight;
    _gpuRenderer.resize(newWidth, newHeight);
    _compositorRenderer.resize(newWidth, newHeight);
  }

  /// Renders a single frame and returns the resulting [ui.Image].
  ///
  /// [keyboardRevision] identifies the contents of [keyboardData]; the
  /// keyboard texture is uploaded again only when it changes.
  Future<ui.Image?> renderFrame({
    required CommonUniforms uniforms,
    required List<ShaderPass> passes,
    ShaderPass? activePass,
    AudioChannel? activeAudioChannel,
    Uint8List? keyboardData,
    int? keyboardRevision,
  }) async {
    // 1. If Flutter GPU is supported on this device, execute on GPU. A
    // backend that is still starting up (WebGPU acquiring its device) yields
    // no frame yet rather than the CPU fallback.
    if (_gpuRenderer.isGpuAvailable || _gpuRenderer.isInitializing) {
      // The audio texture itself is uploaded by the GPU renderer, once per
      // frame and only when the channel has new data.
      if (activeAudioChannel == null) {
        _gpuRenderer.clearAudioTexture();
      }
      if (keyboardData != null) {
        _gpuRenderer.uploadKeyboardTexture(
          keyboardData,
          revision: keyboardRevision,
        );
      }
      final gpuImage = await _gpuRenderer.renderFrame(
        uniforms: uniforms,
        passes: passes,
        activePass: activePass,
        activeAudioChannel: activeAudioChannel,
      );
      // Return the GPU rendered frame. If the shader pipeline is still compiling,
      // return null so the UI waits cleanly for the real shader rather than flashing
      // an unrelated CPU compositor fallback scene.
      return gpuImage;
    }

    // 2. Fallback to Canvas Compositor ONLY when Flutter GPU is completely unsupported.
    // It draws only a picture, so an Image pass that is turned off draws nothing.
    if (passes.any((p) => p.type == PassType.image && !p.enabled)) return null;
    return _compositorRenderer.renderFrame(
      uniforms: uniforms,
      passes: passes,
      activeAudioChannel: activeAudioChannel,
    );
  }

  /// Clears active audio texture on the GPU renderer.
  void clearAudio() {
    _gpuRenderer.clearAudioTexture();
  }

  /// Clears active keyboard texture on the GPU renderer.
  void clearKeyboard() {
    _gpuRenderer.clearKeyboardTexture();
  }

  void dispose() {
    _gpuRenderer.dispose();
    _compositorRenderer.dispose();
  }
}

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' as flutter_foundation;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:listen/listen.dart' as listen;

import '../audio/sound_pass_engine.dart';
import '../channels/audio_texture_provider.dart';
import '../channels/shader_channel.dart';
import '../compiler/impeller_compiler.dart';
import '../core/keyboard_state.dart';
import '../core/shader_pass.dart';
import '../core/common_uniforms.dart';
import '../models/shader_project.dart';
import '../renderer/shader_renderer.dart';

/// State, compilation, and playback controller for a Shader session.
/// Exposes package capabilities for compiling shaders via `impellerc`, managing
/// channels (audio, mic, textures, buffers), pass sources, and GPU rendering.
///
/// Implements [listen.ChangeNotifier] and provides fine-grained [listen.ValueListenable]
/// properties for reactive UI bindings while also implementing [flutter_foundation.Listenable]
/// for direct Flutter widget interoperability.
class ShaderController
    with listen.ChangeNotifier
    implements flutter_foundation.Listenable {
  ShaderController({
    ShaderProject? initialProject,
    ui.Size initialResolution = const ui.Size(800, 450),
    TickerProvider? vsync,
    bool autoPlay = false,
    this._soundBuffering = SoundBuffering.balanced,
  }) : _project = initialProject ?? ShaderProject.empty(),
       _uniforms = CommonUniforms(resolution: initialResolution),
       _vsync = vsync,
       isPlayingNotifier = listen.ValueNotifier<bool>(autoPlay),
       isCompilingNotifier = listen.ValueNotifier<bool>(true),
       lastErrorNotifier = listen.ValueNotifier<String?>(null),
       activePassIndexNotifier = listen.ValueNotifier<int>(0),
       currentImageNotifier = listen.ValueNotifier<ui.Image?>(null) {
    _renderer = ShaderRenderer(
      width: initialResolution.width.toInt(),
      height: initialResolution.height.toInt(),
    );

    if (vsync != null) {
      _ticker = vsync.createTicker(_onTick);
      if (isPlaying) {
        _startTicker();
      }
    }
    _bindAudioChannelListener();
    unawaited(_initInitialChannels());

    // Perform initial compilation in background for all passes. It waits
    // for the end of the current turn: a caller who asks for a compile right
    // after constructing the controller then gets that one compile, where
    // starting here would have run two side by side.
    scheduleMicrotask(() {
      if (!_isDisposed && _compileAllGeneration == 0) compileAllPasses();
    });
  }

  /// Loads the initial project's channels alongside its first compile. A
  /// texture that arrives after the first frame was drawn would not show
  /// while paused, so the frame is drawn again once it is there.
  Future<void> _initInitialChannels() async {
    final uploadsBefore = _textureUploadCount;
    await _initProjectChannels();
    if (_isDisposed || isPlaying || isCompiling) return;
    if (_textureUploadCount != uploadsBefore) {
      unawaited(renderSingleFrame());
    }
  }

  TickerProvider? _vsync;
  TickerProvider? _attachedVsync;
  ShaderProject _project;
  final CommonUniforms _uniforms;
  late final ShaderRenderer _renderer;
  final ShaderKeyboardState _keyboard = ShaderKeyboardState();
  Ticker? _ticker;

  bool _isDisposed = false;
  bool _isRendering = false;
  bool _isRenderingFrame = false;
  Future<void>? _activeRenderFuture;
  int _rewindGeneration = 0;
  AudioChannel? _boundAudioChannel;
  SoundPassEngine? _soundPassEngine;

  SoundBuffering _soundBuffering;

  /// Dedicated audio synthesis engine for [PassType.sound].
  SoundPassEngine get soundPassEngine => _soundPassEngine ??= SoundPassEngine(
    renderer: _renderer.gpuRenderer,
    uniformsProvider: () => _uniforms,
    commonCodeProvider: () => _project.commonPass?.code,
    buffering: _soundBuffering,
  );

  /// How a reactive sound pass (one that reads custom uniforms or channels)
  /// is buffered: small blocks and a short queue for a low latency, larger
  /// ones for a steady ambience. A change applies from the next block, while
  /// the sound plays. See [SoundBuffering].
  SoundBuffering get soundBuffering => _soundBuffering;
  set soundBuffering(SoundBuffering value) {
    if (value == _soundBuffering) return;
    _soundBuffering = value;
    _soundPassEngine?.buffering = value;
  }

  /// Fine-grained [listen.ValueNotifier] reactive state properties.
  final listen.ValueNotifier<bool> isPlayingNotifier;
  final listen.ValueNotifier<bool> isCompilingNotifier;
  final listen.ValueNotifier<String?> lastErrorNotifier;
  final listen.ValueNotifier<int> activePassIndexNotifier;
  final listen.ValueNotifier<ui.Image?> currentImageNotifier;

  // Frame timing calculation
  double _lastTimestamp = 0.0;

  /// The frame rates of the last frames, as a ring, averaged into
  /// `iFrameRate`.
  static const int _fpsWindow = 20;
  final Float64List _fpsSamples = Float64List(_fpsWindow);
  int _fpsSampleCount = 0;
  int _fpsCursor = 0;

  /// Textures handed to the GPU so far.
  int _textureUploadCount = 0;

  // Getters
  ShaderProject get project => _project;
  CommonUniforms get uniforms => _uniforms;
  ShaderRenderer get renderer => _renderer;
  ShaderKeyboardState get keyboard => _keyboard;
  ui.Image? get currentImage => currentImageNotifier.value;
  bool get isPlaying => isPlayingNotifier.value;
  bool get isCompiling => isCompilingNotifier.value;
  int get activePassIndex => activePassIndexNotifier.value;

  ShaderPass? get activePass =>
      activePassIndex >= 0 && activePassIndex < _project.passes.length
      ? _project.passes[activePassIndex]
      : null;

  String? get activePassCode => activePass?.code;
  String? get imagePassCode => _project.imagePass?.code;

  /// Whether the Image pass draws the picture. See [setImagePassEnabled].
  bool get isImagePassEnabled => _project.imagePass?.enabled ?? false;

  double get time => _uniforms.time;
  int get frame => _uniforms.frame;
  double get fps => _uniforms.frameRate;
  ui.Size get resolution => _uniforms.resolution;

  String? get lastError => lastErrorNotifier.value;
  bool get hasError => lastErrorNotifier.value != null;

  // ===========================================================================
  // Compilation
  // ===========================================================================

  /// Compiles the active shader pass via `impellerc` or evaluates the Sound pass.
  /// Invoked when clicking "Compile & Run Shader" or pressing Alt+Enter.
  /// If [sourceCode] is provided, it is compiled and, upon success, committed
  /// to the active pass.
  /// Captures compiler error diagnostics from `stderr` on failure.
  Future<bool> compile({String? sourceCode}) async {
    if (sourceCode == null && _project.passes.length > 1) {
      return compileAllPasses();
    }
    final pass = activePass ?? _project.imagePass;
    final codeToCompile = sourceCode ?? pass?.code ?? '';
    if (codeToCompile.trim().isEmpty) {
      lastErrorNotifier.value = 'Shader code is empty';
      notifyListeners();
      return false;
    }

    // 1. Common pass: update code and recompile all visual passes
    if (pass?.type == PassType.common) {
      pass!.code = codeToCompile;
      return compileAllPasses();
    }

    // 2. Image and Buffer passes
    return compilePass(pass, codeOverride: codeToCompile);
  }

  /// Counts the [compileAllPasses] calls, so a call can tell that a later
  /// one has taken over.
  int _compileAllGeneration = 0;
  Future<bool>? _latestCompileAll;

  /// Compiles all enabled visual passes in the project (Buffer A..D, Image).
  ///
  /// A call made while an earlier one is still compiling takes over from it:
  /// the earlier call installs nothing and completes with the result of the
  /// later one, so the controller always ends on the code as it last was.
  Future<bool> compileAllPasses() {
    final generation = ++_compileAllGeneration;
    return _latestCompileAll = _compileAllPasses(generation);
  }

  Future<bool> _compileAllPasses(int generation) async {
    bool superseded() => generation != _compileAllGeneration;

    isCompilingNotifier.value = true;
    notifyListeners();

    try {
      _renderer.gpuRenderer.clearPassPipelines();
      final commonCode = _project.commonPass?.code;
      final visualPasses = _project.passes.where(
        (p) => p.enabled && p.type != PassType.common,
      );

      // Every pass is handed to the compiler before any result is awaited,
      // so the passes compile side by side: one `impellerc` process each on
      // desktop, and on the web the driver's parallel shader compiles. Each
      // call still captures the custom uniform slots as they stand after its
      // own pass registered, which is what the pre-built bundle hashes
      // assume.
      final pending =
          <
            ({ShaderPass pass, String fullCode, Future<CompileResult> result})
          >[];

      for (final pass in visualPasses) {
        if (pass.code.trim().isEmpty) continue;

        final declaredUniforms = ImpellerCompiler.extractCustomUniforms(
          pass.code,
          existingSlots: _uniforms.customSlots,
        );
        for (final u in declaredUniforms) {
          _uniforms.registerCustomUniformSlot(u.name, u.slot);
        }

        if (pass.vertexCode != null && pass.vertexCode!.isNotEmpty) {
          final declaredVertUniforms = ImpellerCompiler.extractCustomUniforms(
            pass.vertexCode!,
            existingSlots: _uniforms.customSlots,
          );
          for (final u in declaredVertUniforms) {
            _uniforms.registerCustomUniformSlot(u.name, u.slot);
          }
        }

        final fullCode = (commonCode != null && commonCode.isNotEmpty)
            ? '$commonCode\n${pass.code}'
            : pass.code;
        pending.add((
          pass: pass,
          fullCode: fullCode,
          result:
              ImpellerCompiler.compile(
                shaderGlsl: pass.code,
                vertexGlsl: pass.vertexCode,
                commonGlsl: commonCode,
                passType: pass.type,
                mode: pass.mode,
                customUniformSlots: _uniforms.customSlots,
              ).then<CompileResult>(
                (result) => result,
                onError: (Object e) =>
                    CompileResult.error('Compilation exception: $e'),
              ),
        ));
      }

      final results = await Future.wait([
        for (final entry in pending) entry.result,
      ]);
      if (_isDisposed) return false;
      if (superseded()) return await _latestCompileAll!;

      // Report the first failure in pass order, as a sequential compile did.
      for (int i = 0; i < pending.length; i++) {
        final result = results[i];
        if (result.isSuccess) continue;
        final pass = pending[i].pass;
        if (!_isDisposed) {
          lastErrorNotifier.value =
              '${pass.name}: ${result.errorMessage ?? "Shader compilation failed"}';
          notifyListeners();
        }
        flutter_foundation.debugPrint(
          'Shader error in ${pass.name}: ${result.errorMessage}',
        );
        return false;
      }

      while (_activeRenderFuture != null) {
        await _activeRenderFuture;
        if (_isDisposed) return false;
      }
      if (superseded()) return await _latestCompileAll!;

      for (int i = 0; i < pending.length; i++) {
        await _renderer.loadCompiledShader(
          results[i],
          passType: pending[i].pass.type,
          activeCode: pending[i].fullCode,
        );
      }

      if (_isDisposed) return false;
      if (superseded()) return await _latestCompileAll!;
      lastErrorNotifier.value = null;

      // Reset playback state right before Frame 0 so buffers always initialize
      // cleanly with iFrame == 0 and iTime == 0.0 even when compilation took
      // multiple ticker frames.
      _resetPlaybackState();

      // Render Frame 0 first so upstream buffers (e.g. iFrame == 0 init) are
      // populated before the sound pass samples them for its initial chunks.
      await renderSingleFrame(force: true);
      if (_isDisposed) return false;
      _uniforms.frame = 1;
      _lastTimestamp = 0.0;

      if (_project.hasSoundPass && _project.soundPass!.enabled) {
        await soundPassEngine.start(
          soundPass: _project.soundPass!,
          sampleRate: _uniforms.sampleRate,
          paused: !isPlaying,
        );
      }

      if (!_isDisposed) {
        notifyListeners();
      }
      return true;
    } catch (e) {
      if (!_isDisposed) {
        lastErrorNotifier.value = 'Compilation exception: $e';
        notifyListeners();
      }
      flutter_foundation.debugPrint('Compilation exception: $e');
      return false;
    } finally {
      // A call that was taken over leaves the flag to the one still running.
      if (!_isDisposed && !superseded()) {
        isCompilingNotifier.value = false;
        notifyListeners();
      }
    }
  }

  /// Compiles an individual [ShaderPass] without recompiling unaffected passes.
  /// If [codeOverride] is specified, it compiles that code and updates [pass.code].
  /// If [vertexCodeOverride] is specified, it updates [pass.vertexCode].
  Future<bool> compilePass(
    ShaderPass? pass, {
    String? codeOverride,
    String? vertexCodeOverride,
  }) async {
    final targetPass = pass ?? activePass;
    final codeToCompile = codeOverride ?? targetPass?.code;
    final vertexCodeToCompile = vertexCodeOverride ?? targetPass?.vertexCode;
    if (codeToCompile == null || codeToCompile.trim().isEmpty) {
      return false;
    }

    isCompilingNotifier.value = true;
    notifyListeners();

    try {
      final commonCode = (targetPass?.type != PassType.common)
          ? _project.commonPass?.code
          : null;

      final declaredUniforms = ImpellerCompiler.extractCustomUniforms(
        codeToCompile,
        existingSlots: _uniforms.customSlots,
      );
      for (final u in declaredUniforms) {
        _uniforms.registerCustomUniformSlot(u.name, u.slot);
      }

      if (vertexCodeToCompile != null && vertexCodeToCompile.isNotEmpty) {
        final declaredVertUniforms = ImpellerCompiler.extractCustomUniforms(
          vertexCodeToCompile,
          existingSlots: _uniforms.customSlots,
        );
        for (final u in declaredVertUniforms) {
          _uniforms.registerCustomUniformSlot(u.name, u.slot);
        }
      }

      final result = await ImpellerCompiler.compile(
        shaderGlsl: codeToCompile,
        vertexGlsl: vertexCodeToCompile,
        commonGlsl: commonCode,
        passType: targetPass?.type ?? PassType.image,
        mode: targetPass?.mode ?? ShaderPassMode.shaderToy,
        customUniformSlots: _uniforms.customSlots,
      );
      if (!result.isSuccess) {
        if (!_isDisposed) {
          lastErrorNotifier.value =
              result.errorMessage ?? 'Shader compilation failed';
          notifyListeners();
        }
        flutter_foundation.debugPrint('Shader error: ${result.errorMessage}');
        return false;
      }

      if (targetPass != null) {
        targetPass.code = codeToCompile;
        if (vertexCodeOverride != null) {
          targetPass.vertexCode = vertexCodeOverride;
        }
      }

      if (!_isDisposed) {
        lastErrorNotifier.value = null;
      }
      final fullCode = (commonCode != null && commonCode.isNotEmpty)
          ? '$commonCode\n$codeToCompile'
          : codeToCompile;
      await _renderer.loadCompiledShader(
        result,
        passType: targetPass?.type ?? PassType.image,
        activeCode: fullCode,
      );

      if (_isDisposed) return false;
      await renderSingleFrame(force: true);

      if (!_isDisposed &&
          targetPass?.type == PassType.sound &&
          (targetPass?.enabled ?? true)) {
        await soundPassEngine.start(
          soundPass: targetPass!,
          sampleRate: _uniforms.sampleRate,
          paused: !isPlaying,
        );
      }

      if (!_isDisposed) {
        notifyListeners();
      }
      return true;
    } catch (e) {
      if (!_isDisposed) {
        lastErrorNotifier.value = 'Compilation exception: $e';
        notifyListeners();
      }
      flutter_foundation.debugPrint('Compilation exception: $e');
      return false;
    } finally {
      if (!_isDisposed) {
        isCompilingNotifier.value = false;
        notifyListeners();
      }
    }
  }

  // ===========================================================================
  // Custom Uniforms Management
  // ===========================================================================

  /// Sets a custom uniform value by [name].
  ///
  /// Supports:
  /// - [num] / [double] / [int] (maps to GLSL `float` or `int`)
  /// - [ui.Offset] / [ui.Size] (maps to GLSL `vec2`)
  /// - [ui.Color] (maps to GLSL `vec4`, normalized 0.0..1.0)
  /// - [List<num>] (length 1..4 maps to `float`, `vec2`, `vec3`, `vec4`)
  ///
  /// Up to [CommonUniforms.maxCustomUniformSlots] `vec4` uniform registers
  /// ([CommonUniforms.customUniformsSizeBytes] bytes total) are available by default.
  /// This pool is sized to align with typical GPU driver pagination and offset boundaries
  /// (`minUniformBufferOffsetAlignment` in Vulkan and Metal is typically 256 bytes).
  /// If a project requires more uniform bytes, simply update [CommonUniforms.maxCustomUniformSlots]
  /// (for example to 32); all GLSL wrappers, GPU buffers, and WebGL structures automatically scale
  /// to match [CommonUniforms.totalUniformBufferSize].
  ///
  /// If playback is currently paused or inactive, a single frame is
  /// rendered to reflect the updated uniform immediately.
  void setUniform(String name, Object value) {
    _uniforms.setCustomUniform(name, value);
    if (!isPlaying) {
      renderSingleFrame();
    }
  }

  /// Retrieves the current value of a custom uniform by [name], if set.
  Object? getUniform(String name) => _uniforms.getCustomUniform(name);

  /// Map of all current custom uniform values.
  Map<String, Object> get customUniforms => _uniforms.customValues;

  // ===========================================================================
  // Shader Source & Settings Management
  // ===========================================================================

  /// Updates the GLSL code of the active pass without auto-compiling.
  void updateActivePassCode(String newCode) {
    if (activePass != null && activePass!.code != newCode) {
      activePass!.code = newCode;
      notifyListeners();
    }
  }

  /// Turns the Image pass on or off.
  ///
  /// With the Image pass off the shader draws no picture: [currentImage] is
  /// cleared and the frames no longer cost GPU time. The Sound pass keeps
  /// playing and time keeps running. Buffer passes still run every frame,
  /// since the sound may read them. Use it when only a shader's sound is
  /// wanted.
  ///
  /// To start without the picture, turn the pass off before the project is
  /// compiled (`project.imagePass!.enabled = false`): its compile is skipped
  /// too. Turning it on later compiles it then. The result is false when
  /// that compile fails, and the pass stays off.
  Future<bool> setImagePassEnabled(bool enabled) async {
    final pass = _project.imagePass;
    if (pass == null) return false;
    if (pass.enabled == enabled) return true;
    if (!enabled) {
      pass.enabled = false;
      final image = currentImageNotifier.value;
      currentImageNotifier.value = null;
      image?.dispose();
      notifyListeners();
      return true;
    }
    pass.enabled = true;
    final gpuRenderer = _renderer.gpuRenderer;
    if ((gpuRenderer.isGpuAvailable || gpuRenderer.isInitializing) &&
        !gpuRenderer.hasPassPipeline(PassType.image)) {
      // compilePass draws a frame once the pipeline is in.
      final compiled = await compilePass(pass);
      if (!compiled && !_isDisposed) {
        pass.enabled = false;
        notifyListeners();
      }
      return compiled;
    }
    if (!isPlaying && !isCompiling) unawaited(renderSingleFrame());
    notifyListeners();
    return true;
  }

  /// Sets the GLSL code of the Image pass.
  void setImagePassCode(String code) {
    final pass = _project.imagePass;
    if (pass != null) {
      pass.code = code;
      notifyListeners();
    }
  }

  /// Sets the GLSL code of a specific Buffer pass (Buffer A, B, C, D).
  void setBufferPassCode(PassType type, String code) {
    final pass = _project.getPass(type);
    if (pass != null) {
      pass.code = code;
      notifyListeners();
    }
  }

  /// Sets the code for the pass at [passIndex].
  void setPassCode(int passIndex, String code) {
    if (passIndex >= 0 && passIndex < _project.passes.length) {
      _project.passes[passIndex].code = code;
      notifyListeners();
    }
  }

  /// Gets the code for the pass at [passIndex].
  String? getPassCode(int passIndex) {
    if (passIndex >= 0 && passIndex < _project.passes.length) {
      return _project.passes[passIndex].code;
    }
    return null;
  }

  /// Sets the active project (backwards compatibility).
  Future<void> setProject(ShaderProject newProject) => loadProject(newProject);

  /// Loads a complete [ShaderProject] and optionally compiles.
  Future<void> loadProject(
    ShaderProject newProject, {
    bool autoCompile = true,
    int? activePassIndex,
  }) async {
    _rewindGeneration++;
    // The outgoing project's channels are not disposed with it (it may be
    // loaded again), so their tracks are stopped here. Only shader_fun's own
    // sources go: the app's other SoLoud sounds and filters stay as they are.
    try {
      await SoLoudAudioChannel.releaseAllAudio();
    } catch (_) {}
    try {
      _soundPassEngine?.stop();
    } catch (_) {}

    for (final pass in _project.passes) {
      for (final ch in pass.channels) {
        if (ch is MicAudioChannel) {
          try {
            await ch.stopListening();
          } catch (_) {}
        }
      }
    }

    if (_isDisposed) return;

    lastErrorNotifier.value = null;

    _project = newProject;
    final defaultIdx = _project.passes.indexWhere(
      (p) => p.type == PassType.image,
    );
    activePassIndexNotifier.value =
        activePassIndex ?? (defaultIdx >= 0 ? defaultIdx : 0);
    _uniforms.clearCustomUniforms();
    _resetPlaybackState();
    _renderer.gpuRenderer.clearTextureChannels();

    await _initProjectChannels();
    if (_isDisposed) return;

    if (autoCompile) {
      await compileAllPasses();
    } else {
      rewind();
    }
    if (!_isDisposed) {
      if (isPlaying) {
        _startTicker();
      }
      notifyListeners();
    }
  }

  /// Loads project settings from a JSON string (supporting standard shader and concise JSON formats).
  Future<void> loadProjectFromJson(
    String jsonString, {
    bool autoCompile = true,
  }) async {
    final parsed = ShaderProject.parseJsonString(jsonString);
    await loadProject(parsed, autoCompile: autoCompile);
  }

  /// Loads a custom shader setup directly from source strings and channel configurations.
  Future<void> loadShaderSettings({
    required String imageSource,
    String shaderName = 'Custom Shader',
    Map<PassType, String>? bufferSources,
    Map<int, ShaderChannel>? channels,
    bool autoCompile = true,
  }) async {
    final passes = <ShaderPass>[];
    final imagePass = ShaderPass(
      type: PassType.image,
      name: 'Image',
      code: imageSource,
    );
    passes.add(imagePass);

    if (bufferSources != null) {
      bufferSources.forEach((type, code) {
        passes.add(ShaderPass(type: type, name: type.displayName, code: code));
      });
    }

    if (channels != null) {
      channels.forEach((idx, ch) {
        imagePass.setChannel(idx, ch);
      });
    }

    final newProj = ShaderProject(name: shaderName, passes: passes);

    await loadProject(newProj, autoCompile: autoCompile);
  }

  // ===========================================================================
  // iChannel Management
  // ===========================================================================

  /// Assigns an audio channel to [channelIndex] (supports URLs, local files, assets, or live microphone).
  Future<void> setAudioChannel(
    int channelIndex, {
    String? src,
    bool isMic = false,
    int? passIndex,
  }) async {
    final targetPass = passIndex != null
        ? (passIndex >= 0 && passIndex < _project.passes.length
              ? _project.passes[passIndex]
              : activePass)
        : activePass;

    if (targetPass == null) return;

    if (isMic) {
      final micChannel = MicAudioChannel();
      await micChannel.initMicrophone();
      targetPass.setChannel(channelIndex, micChannel);
    } else {
      final audioChannel = SoLoudAudioChannel(src: src);
      if (src != null && src.isNotEmpty) {
        await audioChannel.initAudio(src: src);
      }
      targetPass.setChannel(channelIndex, audioChannel);
    }

    _bindAudioChannelListener();
    notifyListeners();
  }

  /// Assigns a 2D image texture channel to [channelIndex] (supports URLs, local files, assets, or byte data).
  Future<void> setTextureChannel(
    int channelIndex, {
    String? src,
    Uint8List? bytes,
    int? width,
    int? height,
    int? passIndex,
  }) async {
    final targetPass = passIndex != null
        ? (passIndex >= 0 && passIndex < _project.passes.length
              ? _project.passes[passIndex]
              : activePass)
        : activePass;

    if (targetPass == null) return;

    final channel = TextureChannel(
      src: src,
      imageBytes: bytes,
      initialResolution: width != null && height != null
          ? ui.Size(width.toDouble(), height.toDouble())
          : null,
    );

    await _uploadTextureChannel(channelIndex, channel);

    targetPass.setChannel(channelIndex, channel);
    if (!isPlaying) {
      unawaited(renderSingleFrame());
    }
    notifyListeners();
  }

  /// Assigns a buffer feedback channel to [channelIndex].
  void setBufferChannel(
    int channelIndex,
    PassType bufferType, {
    int? passIndex,
  }) {
    final targetPass = passIndex != null
        ? (passIndex >= 0 && passIndex < _project.passes.length
              ? _project.passes[passIndex]
              : activePass)
        : activePass;

    if (targetPass == null) return;

    int bufIdx = 0;
    if (bufferType == PassType.bufferB) bufIdx = 1;
    if (bufferType == PassType.bufferC) bufIdx = 2;
    if (bufferType == PassType.bufferD) bufIdx = 3;

    targetPass.setChannel(channelIndex, BufferChannel(bufferIndex: bufIdx));
    notifyListeners();
  }

  /// Clears an iChannel slot.
  void removeChannel(int channelIndex, {int? passIndex}) {
    final targetPass = passIndex != null
        ? (passIndex >= 0 && passIndex < _project.passes.length
              ? _project.passes[passIndex]
              : activePass)
        : activePass;

    if (targetPass != null) {
      targetPass.setChannel(channelIndex, null);
      _renderer.gpuRenderer.removeTextureChannel(channelIndex);
      _bindAudioChannelListener();
      notifyListeners();
    }
  }

  /// Returns the channel connected to [channelIndex].
  ShaderChannel? getChannel(int channelIndex, [int? passIndex]) {
    final targetPass = passIndex != null
        ? (passIndex >= 0 && passIndex < _project.passes.length
              ? _project.passes[passIndex]
              : activePass)
        : activePass;
    if (targetPass != null &&
        channelIndex >= 0 &&
        channelIndex < targetPass.channels.length) {
      return targetPass.channels[channelIndex];
    }
    return null;
  }

  /// Returns the list of channels for a pass.
  List<ShaderChannel?> getChannels([int? passIndex]) {
    final targetPass = passIndex != null
        ? (passIndex >= 0 && passIndex < _project.passes.length
              ? _project.passes[passIndex]
              : activePass)
        : activePass;
    return targetPass?.channels ?? [];
  }

  /// Legacy helper for assigning channels directly.
  void setChannel(int channelIndex, ShaderChannel? channel) {
    if (activePass != null) {
      activePass!.setChannel(channelIndex, channel);
      if (channel is SoLoudAudioChannel &&
          channel.src != null &&
          channel.src!.isNotEmpty) {
        channel.initAudio(src: channel.src, paused: !isPlaying).then((_) {
          if (!isPlaying) {
            channel.pause();
          }
          // The track has moved to this channel.
          if (!_isDisposed) _bindAudioChannelListener();
        });
      } else if (channel is MicAudioChannel) {
        channel.startListening();
      } else if (channel is TextureChannel) {
        _uploadTextureChannel(channelIndex, channel).then((_) {
          if (!_isDisposed && !isPlaying) {
            renderSingleFrame();
          }
        });
      } else if (channel == null) {
        _renderer.gpuRenderer.removeTextureChannel(channelIndex);
      }
      _bindAudioChannelListener();
      notifyListeners();
    }
  }

  // ===========================================================================
  // Tab / Pass Selection & Dynamic Management
  // ===========================================================================

  /// Sets the active pass tab (e.g. Image, Buffer A, Common).
  void setActivePass(int index) {
    if (index >= 0 && index < _project.passes.length) {
      activePassIndexNotifier.value = index;
      _bindAudioChannelListener();
      notifyListeners();
    }
  }

  /// Adds a pass of [type] to the project.
  Future<ShaderPass?> addPass(PassType type, {String? code}) async {
    final newPass = _project.addPass(type, code: code);
    if (newPass == null) return null;

    final newIdx = _project.passes.indexOf(newPass);
    if (newIdx != -1) {
      activePassIndexNotifier.value = newIdx;
    }

    await compile();
    notifyListeners();
    return newPass;
  }

  /// Removes the pass of [type] from the project (Image pass cannot be removed).
  Future<bool> removePass(PassType type) async {
    if (type == PassType.image) return false;

    if (type == PassType.sound) {
      try {
        _soundPassEngine?.stop();
      } catch (_) {}
    }

    final success = _project.removePass(type);
    if (!success) return false;

    final imgIdx = _project.passes.indexWhere((p) => p.type == PassType.image);
    activePassIndexNotifier.value = imgIdx != -1 ? imgIdx : 0;

    await compile();
    notifyListeners();
    return true;
  }

  // ===========================================================================
  // Playback Controls
  // ===========================================================================

  /// Attaches a ticker if one was not provided in the constructor.
  void attachTicker(TickerProvider vsync) {
    if (_vsync != null) {
      // External vsync was provided in constructor; ensure ticker is alive
      _ticker ??= _vsync!.createTicker(_onTick);
      if (isPlaying) {
        _startTicker();
      }
      return;
    }
    if (_attachedVsync == vsync && _ticker != null) {
      if (isPlaying) {
        _startTicker();
      }
      return;
    }
    _stopTicker();
    _ticker?.dispose();
    _attachedVsync = vsync;
    _ticker = vsync.createTicker(_onTick);
    if (isPlaying) {
      _startTicker();
    }
  }

  /// Detaches the ticker if it was attached by [vsync].
  /// If vsync was provided in the constructor, detaching by a viewport is a no-op.
  void detachTicker([TickerProvider? vsync]) {
    if (_vsync != null) {
      // Controller is driven by constructor vsync; do not let child views detach it.
      return;
    }
    if (vsync != null && _attachedVsync != vsync) {
      return;
    }
    _stopTicker();
    _ticker?.dispose();
    _ticker = null;
    _attachedVsync = null;
  }

  void _startTicker() {
    if (_ticker == null) {
      final provider = _vsync ?? _attachedVsync;
      if (provider != null) {
        _ticker = provider.createTicker(_onTick);
      }
    }
    if (_ticker != null && !_ticker!.isActive) {
      _ticker!.start();
    }
  }

  void _stopTicker() {
    if (_ticker != null && _ticker!.isActive) {
      _ticker!.stop();
    }
  }

  void play() {
    isPlayingNotifier.value = true;
    _lastTimestamp = 0.0;
    _uniforms.timeDelta = 0.016;
    if (_ticker == null) {
      final provider = _vsync ?? _attachedVsync;
      if (provider != null) {
        _ticker = provider.createTicker(_onTick);
      }
    }
    _startTicker();
    final audio = _findActiveAudioChannel();
    if (audio is SoLoudAudioChannel) {
      audio.resume();
    }
    if (_project.hasSoundPass && _project.soundPass!.enabled) {
      if (soundPassEngine.isStreaming) {
        if (soundPassEngine.isPaused) {
          soundPassEngine.resume();
        }
      } else if (!isCompiling) {
        unawaited(
          soundPassEngine.start(
            soundPass: _project.soundPass!,
            sampleRate: _uniforms.sampleRate,
          ),
        );
      }
    }
    notifyListeners();
  }

  void pause() {
    isPlayingNotifier.value = false;
    _stopTicker();
    _uniforms.timeDelta = 0.0;
    _uniforms.frameRate = 0.0;
    final audio = _findActiveAudioChannel();
    if (audio is SoLoudAudioChannel) {
      audio.pause();
    }
    _soundPassEngine?.pause();
    notifyListeners();
  }

  void togglePlay() {
    if (isPlaying) {
      pause();
    } else {
      play();
    }
  }

  void _resetPlaybackState() {
    _uniforms.time = 0.0;
    _uniforms.frame = 0;
    _uniforms.timeDelta = isPlaying ? 0.016 : 0.0;
    _uniforms.frameRate = 60.0;
    _uniforms.mouse = const Offset4(0, 0, 0, 0);
    _uniforms.date = DateTime.now();
    _uniforms.channelTime = List<double>.filled(4, 0.0);
    _lastTimestamp = 0.0;
    _fpsSampleCount = 0;
    _fpsCursor = 0;
    _renderer.clearAudio();
    _keyboard.reset();
    _renderer.gpuRenderer.clearPingPongBuffers();
    final audio = _findActiveAudioChannel();
    if (audio is SoLoudAudioChannel) {
      audio.seek(Duration.zero);
    }
  }

  /// Rewinds/restarts playback to time 0, resetting frame count, iMouse, iDate,
  /// iChannelTime, keyboard buffers, and ping-pong buffers to initial defaults.
  void rewind() {
    _rewindGeneration++;
    _resetPlaybackState();
    _soundPassEngine?.stop();
    unawaited(_rewindAndRenderAndStartSound(_rewindGeneration));
    notifyListeners();
  }

  Future<void> _rewindAndRenderAndStartSound(int gen) async {
    _uniforms.frame = 0;
    _uniforms.time = 0.0;
    _uniforms.timeDelta = isPlaying ? 0.016 : 0.0;
    await renderSingleFrame(force: true);
    if (_isDisposed || gen != _rewindGeneration) return;
    _uniforms.frame = 1;
    _lastTimestamp = 0.0;
    if (_project.hasSoundPass && _project.soundPass!.enabled) {
      await soundPassEngine.start(
        soundPass: _project.soundPass!,
        sampleRate: _uniforms.sampleRate,
        paused: !isPlaying,
      );
    }
  }

  /// Alias for [rewind], restarting shader execution from the beginning with default uniforms.
  void restart() => rewind();

  void resize(ui.Size newSize) {
    if (newSize.width <= 0 || newSize.height <= 0) return;
    if (_uniforms.resolution == newSize) return;

    _uniforms.resolution = newSize;
    _renderer.resize(newSize.width.toInt(), newSize.height.toInt());
    renderSingleFrame();
  }

  void handlePointerDown(ui.Offset localPosition) {
    final flippedY = _uniforms.resolution.height - localPosition.dy;
    _uniforms.mouse = Offset4(
      localPosition.dx,
      flippedY,
      localPosition.dx,
      flippedY,
    );
    notifyListeners();
  }

  void handlePointerMove(ui.Offset localPosition) {
    final flippedY = _uniforms.resolution.height - localPosition.dy;
    _uniforms.mouse = Offset4(
      localPosition.dx,
      flippedY,
      _uniforms.mouse.z,
      _uniforms.mouse.w,
    );
    notifyListeners();
  }

  void handlePointerUp([ui.Offset? localPosition]) {
    final hasValidPos =
        localPosition != null && localPosition != ui.Offset.zero;
    final x = hasValidPos ? localPosition.dx : _uniforms.mouse.x;
    final y = hasValidPos
        ? (_uniforms.resolution.height - localPosition.dy)
        : _uniforms.mouse.y;
    _uniforms.mouse = Offset4(
      x,
      y,
      -_uniforms.mouse.z.abs(),
      -_uniforms.mouse.w.abs(),
    );
    notifyListeners();
  }

  /// Handles a keyboard event and updates the 256x3 keyboard texture state.
  bool handleKeyEvent(KeyEvent event) {
    final handled = _keyboard.handleKeyEvent(event);
    if (handled) {
      notifyListeners();
      if (!isPlaying) {
        renderSingleFrame();
      }
    }
    return handled;
  }

  void _onTick(Duration elapsed) {
    if (!isPlaying || _isRendering || _isRenderingFrame) return;

    final currentSeconds = elapsed.inMicroseconds / 1000000.0;
    double dt = currentSeconds - _lastTimestamp;
    if (dt < 0.0 || _lastTimestamp == 0.0 || dt > 0.5) {
      dt = 0.016;
    }
    _lastTimestamp = currentSeconds;

    final engine = _soundPassEngine;
    final hasActiveSound =
        _project.hasSoundPass &&
        _project.soundPass!.enabled &&
        engine != null &&
        engine.isStreaming &&
        !engine.isPaused;

    if (hasActiveSound && engine.isReactive) {
      // Keep visual iTime aligned with (and never ahead of) the next sound
      // chunk's blockOffset so event timestamps (iTime) written to buffers
      // never have t0 > time in mainSound(samp, time).
      final targetTime = engine.currentBlockOffset;
      final effectiveDt = targetTime > _uniforms.time
          ? (targetTime - _uniforms.time)
          : 0.0;
      _uniforms.timeDelta = effectiveDt > 0.0 ? effectiveDt : dt;
      _uniforms.time = targetTime;
    } else if (hasActiveSound) {
      final audioTime = engine.playbackTime;
      if (audioTime != null && audioTime > 0.0) {
        final audioDt = audioTime - _uniforms.time;
        _uniforms.timeDelta = (audioDt > 0.0 && audioDt < 0.5) ? audioDt : dt;
        _uniforms.time = audioTime;
      } else {
        _uniforms.timeDelta = dt;
        _uniforms.time += dt;
      }
    } else {
      _uniforms.timeDelta = dt;
      _uniforms.time += dt;
    }

    if (dt > 0.0) {
      _fpsSamples[_fpsCursor] = 1.0 / dt;
      _fpsCursor = (_fpsCursor + 1) % _fpsWindow;
      if (_fpsSampleCount < _fpsWindow) _fpsSampleCount++;
      double sum = 0.0;
      for (int i = 0; i < _fpsSampleCount; i++) {
        sum += _fpsSamples[i];
      }
      _uniforms.frameRate = sum / _fpsSampleCount;
    }

    // iDate is the wall clock, so it keeps running while the shader plays.
    _uniforms.date = DateTime.now();

    final audioChannel = _findActiveAudioChannel();
    if (audioChannel is SoLoudAudioChannel) {
      audioChannel.updatePlaybackTime(dt);
    }

    unawaited(_renderFrameAndNotifySound());
  }

  Future<void> _renderFrameAndNotifySound() async {
    if (_isRenderingFrame) return;
    _isRenderingFrame = true;
    try {
      bool soundStreaming() =>
          _project.hasSoundPass &&
          _project.soundPass!.enabled &&
          _soundPassEngine != null &&
          _soundPassEngine!.isStreaming;
      // The sound first: a slow frame should start with a full buffer.
      if (soundStreaming()) await _soundPassEngine!.beforeFrameRendered();
      if (_isDisposed || !isPlaying) return;
      final frameClock = Stopwatch()..start();
      await renderSingleFrame();
      frameClock.stop();
      if (_isDisposed || !isPlaying) return;
      _uniforms.frame++;
      if (soundStreaming()) {
        await _soundPassEngine!.onFrameRendered(frameTime: frameClock.elapsed);
      }
    } finally {
      _isRenderingFrame = false;
    }
  }

  void _bindAudioChannelListener() {
    final audio = _findActiveAudioChannel();
    if (_boundAudioChannel != audio) {
      _boundAudioChannel?.removeListener(_onAudioDataUpdated);
      _boundAudioChannel = audio;
      _boundAudioChannel?.addListener(_onAudioDataUpdated);
    }
  }

  Future<void> _initProjectChannels() async {
    final project = _project;
    // A channel takes a while to load, and by then the controller may have
    // been disposed, or given another project whose channels are loading.
    bool stale() => _isDisposed || !identical(project, _project);

    for (final pass in project.passes) {
      for (int i = 0; i < pass.channels.length; i++) {
        final ch = pass.channels[i];
        if (ch is SoLoudAudioChannel) {
          if (ch.src != null && ch.src!.isNotEmpty) {
            try {
              // Started paused, the track is not heard before the pause.
              await ch.initAudio(src: ch.src, paused: !isPlaying);
              if (stale()) return;
              if (!isPlaying) {
                await ch.pause();
              }
            } catch (e) {
              flutter_foundation.debugPrint(
                'Failed to init SoLoudAudioChannel: $e',
              );
            }
          }
        } else if (ch is MicAudioChannel) {
          try {
            await ch.startListening();
          } catch (e) {
            flutter_foundation.debugPrint(
              'Failed to start MicAudioChannel: $e',
            );
          }
        } else if (ch is TextureChannel) {
          try {
            await _uploadTextureChannel(i, ch);
          } catch (e) {
            flutter_foundation.debugPrint(
              'Failed to load TextureChannel image: $e',
            );
          }
        }
        if (stale()) return;
      }
    }
    _bindAudioChannelListener();
  }

  /// Updates sampler filter, wrap, or vflip settings of [channelIndex] in the active pass.
  Future<void> updateChannelSettings(
    int channelIndex, {
    ChannelFilter? filter,
    ChannelWrap? wrap,
    bool? vflip,
  }) async {
    final ch = activePass?.getChannel(channelIndex);
    if (ch == null) return;

    bool needsReupload = false;
    if (filter != null) ch.filter = filter;
    if (wrap != null) ch.wrap = wrap;
    if (vflip != null && ch is TextureChannel && ch.vflip != vflip) {
      ch.vflip = vflip;
      needsReupload = true;
    }

    if (needsReupload && ch is TextureChannel) {
      await _uploadTextureChannel(channelIndex, ch);
    }

    renderSingleFrame();
    notifyListeners();
  }

  Future<void> _uploadTextureChannel(
    int channelIndex,
    TextureChannel channel,
  ) async {
    final img = await channel.loadImage();
    var rawRgba = channel.rawRgbaBytes;
    int? w = channel.imageWidth;
    int? h = channel.imageHeight;

    if (rawRgba == null && img != null) {
      final byteData = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (byteData != null) {
        rawRgba = byteData.buffer.asUint8List();
        w = img.width;
        h = img.height;
      }
    }

    if (rawRgba != null && w != null && h != null) {
      // The GPU may still be starting up: WebGPU acquires its device
      // asynchronously, and a texture uploaded before that would be dropped.
      if (!await _renderer.gpuRenderer.ensureInitialized()) return;
      if (_isDisposed || channel.isDisposed) return;

      // In shaders, vflip = true (the default) displays textures right-side up,
      // while vflip = false inverts the texture vertically. Because st_texture
      // inverts sampling Y (1.0 - uv.y) to match Impeller/Metal/Vulkan top-left
      // origins, uploading rawRgba as-is corresponds to right-side up (vflip = true).
      // When vflip = false, we invert the vertical rows to display it upside down.
      final bytesToUpload = channel.vflip ? rawRgba : flipY(rawRgba, w, h);
      // Stored per channel, so two passes can hold different images in the
      // same iChannel slot.
      final texture = _renderer.gpuRenderer.uploadTextureChannel(
        channelIndex,
        bytesToUpload,
        w,
        h,
        channel: channel,
      );
      if (texture != null) _textureUploadCount++;
    }
  }

  /// Inverts the vertical rows of a 32-bit RGBA pixel buffer.
  static Uint8List flipY(Uint8List src, int width, int height) {
    final dst = Uint8List(src.length);
    final rowBytes = width * 4;
    for (int y = 0; y < height; y++) {
      final srcOffset = y * rowBytes;
      final dstOffset = (height - 1 - y) * rowBytes;
      dst.setRange(dstOffset, dstOffset + rowBytes, src, srcOffset);
    }
    return dst;
  }

  void _onAudioDataUpdated() {
    // While the ticker runs, its next tick draws the new audio data. Drawing
    // here as well would add frames between ticks: wasted GPU work, and
    // feedback buffers stepped more than once per displayed frame.
    if (_ticker?.isActive ?? false) return;
    if (isPlaying && !_isRendering && !_isDisposed) {
      renderSingleFrame();
    }
  }

  bool _projectUsesKeyboard() {
    for (final pass in _project.passes) {
      for (final channel in pass.channels) {
        if (channel is KeyboardChannel) return true;
      }
    }
    return false;
  }

  /// The audio channel that fills the audio texture and follows play and
  /// pause: the first one of the active pass, or else of any pass. A music
  /// channel without a track gives way to the one that holds the track,
  /// since only one track plays at a time: showing another pass with a
  /// music input of its own, or one that has no file, would otherwise
  /// silence the texture and leave the track playing through a pause.
  AudioChannel? _findActiveAudioChannel() {
    final first = _firstAudioChannel();
    if (first is SoLoudAudioChannel && !first.hasTrack) {
      for (final pass in _project.passes) {
        for (final ch in pass.channels) {
          if (ch is SoLoudAudioChannel && ch.hasTrack) return ch;
        }
      }
    }
    return first;
  }

  AudioChannel? _firstAudioChannel() {
    final active = activePass;
    if (active != null) {
      for (final ch in active.channels) {
        if (ch is AudioChannel) return ch;
      }
    }
    for (final pass in _project.passes) {
      for (final ch in pass.channels) {
        if (ch is AudioChannel) return ch;
      }
    }
    return null;
  }

  /// Renders a single frame and updates the current image output.
  /// When [force] is `true` and a frame render is already in flight, waits for
  /// it to finish and then renders a fresh frame so upstream buffer state is guaranteed
  /// up to date.
  Future<void> renderSingleFrame({bool force = false}) async {
    if (_isDisposed) return;
    while (_activeRenderFuture != null) {
      if (!force) return;
      await _activeRenderFuture;
      if (_isDisposed) return;
    }
    final future = _doRenderSingleFrame();
    _activeRenderFuture = future;
    await future;
  }

  Future<void> _doRenderSingleFrame() async {
    if (_isDisposed) return;
    _isRendering = true;
    try {
      final audio = _findActiveAudioChannel();
      if (audio == null) {
        _renderer.clearAudio();
      }
      final hasKeyboard = _projectUsesKeyboard();
      if (!hasKeyboard) {
        _renderer.clearKeyboard();
      }
      final img = await _renderer.renderFrame(
        uniforms: _uniforms,
        passes: _project.passes,
        activePass: activePass,
        activeAudioChannel: audio,
        keyboardData: hasKeyboard ? _keyboard.pixelData : null,
        keyboardRevision: hasKeyboard ? _keyboard.revision : null,
      );
      _keyboard.endFrame();
      // A frame that was in flight when the Image pass was turned off is not
      // shown.
      if (_isDisposed || _project.imagePass?.enabled == false) {
        img?.dispose();
        return;
      }
      if (img != null) {
        currentImageNotifier.value?.dispose();
        currentImageNotifier.value = img;
        notifyListeners();
      }
    } catch (e) {
      flutter_foundation.debugPrint('Render error: $e');
    } finally {
      _isRendering = false;
      _activeRenderFuture = null;
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    _boundAudioChannel?.removeListener(_onAudioDataUpdated);
    _boundAudioChannel = null;
    _stopTicker();
    _ticker?.dispose();
    _ticker = null;
    _vsync = null;
    _attachedVsync = null;
    currentImageNotifier.value?.dispose();
    currentImageNotifier.value = null;
    isPlayingNotifier.dispose();
    isCompilingNotifier.dispose();
    lastErrorNotifier.dispose();
    activePassIndexNotifier.dispose();
    currentImageNotifier.dispose();
    _soundPassEngine?.dispose();
    _soundPassEngine = null;
    _renderer.dispose();
    for (final pass in _project.passes) {
      pass.dispose();
    }
    super.dispose();
  }
}

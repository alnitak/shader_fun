import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

import '../channels/audio_texture_provider.dart';
import '../channels/shader_channel.dart';
import '../compiler/impeller_compiler.dart';
import '../core/shader_pass.dart';
import '../core/common_uniforms.dart';
import '../gpu/gpu.dart' as gpu;
import 'byte_format_helper.dart';

/// Low-level multi-pass renderer powered by flutter_scene's cross-platform GPU pipeline.
/// Executes compiled shader bundles on full-screen quad geometry and renders to swapchain [gpu.Texture]s.
///
/// The backend is Impeller on native, and WebGL2 or WebGPU on the web (WebGPU
/// with `--dart-define=flutter_scene.webgpu=true`). WebGPU acquires its device
/// asynchronously, so [isGpuAvailable] turns true there once
/// [ensureInitialized] completes; every loading entry point awaits it.
class FlutterGpuRenderer {
  FlutterGpuRenderer({this.width = 800, this.height = 450}) {
    if (kIsWeb && gpu.useWebGpuBackend) {
      unawaited(ensureInitialized());
    } else {
      _initGpuResources();
    }
  }

  int width;
  int height;

  bool _isGpuAvailable = false;
  bool _isDisposed = false;
  Future<bool>? _initializing;
  String? _lastInitError;
  String? _lastRenderError;
  String? _lastSoundError;

  /// Pool of presentable color textures. It never hands out a texture that
  /// Flutter still draws or the GPU still writes, and it frees the textures
  /// of an old size when the viewport is resized.
  gpu.GpuImageSurface? _imageSurface;

  /// Bump allocator for the per-pass `FrameInfo` uniforms. Rotates through
  /// its frames on [gpu.HostBuffer.reset], so a frame's uniforms reuse the
  /// same device buffers instead of allocating one per pass per frame.
  gpu.HostBuffer? _uniformHostBuffer;

  /// The same for sound chunks, which are rendered between frames and so
  /// must not advance the frame allocator's rotation.
  gpu.HostBuffer? _soundUniformHostBuffer;

  /// Room for every pass of a frame (4 buffers + image) at the largest
  /// uniform alignment a backend asks for.
  static const int _uniformBlockLengthInBytes = 8192;

  /// Room for the one `FrameInfo` block a sound chunk needs.
  static const int _soundUniformBlockLengthInBytes = 1024;

  /// The WebGL2 backend keeps linked programs in a cache it empties once it
  /// holds 512 of them, deleting the programs of pipelines still in use. A
  /// live editor gets there, so on WebGL2 each draw asks the context for its
  /// pipeline again: a lookup while the program is cached, a relink after the
  /// cache was emptied.
  static const bool _resolvesPipelinePerDraw = kIsWeb && !gpu.useWebGpuBackend;

  static const List<PassType> _bufferOrder = [
    PassType.bufferA,
    PassType.bufferB,
    PassType.bufferC,
    PassType.bufferD,
  ];

  static const List<String> _channelNames = [
    'iChannel0',
    'iChannel1',
    'iChannel2',
    'iChannel3',
  ];

  /// Marks a pass that renders none of the buffers (Image and Sound).
  static const int _noBuffer = -1;

  final Map<PassType, _PassPipeline> _passPipelines = {};
  final Map<PassType, _PingPongBuffer> _bufferPingPongs = {};

  gpu.ShaderLibrary? get shaderLibrary =>
      _passPipelines[PassType.image]?.library;
  gpu.Shader? get vertexShader => _passPipelines[PassType.image]?.vertex.shader;
  gpu.Shader? get fragmentShader =>
      _passPipelines[PassType.image]?.fragment.shader;

  gpu.DeviceBuffer? _quadVertexBuffer;
  gpu.BufferView? _quadVertexView;
  final Map<PassType, _PassVertexBuffer> _passVertexBuffers = {};

  /// Cache of uploaded audio texture (512x2 RGBA)
  gpu.Texture? _audioTexture;
  bool _audioTextureActive = false;
  AudioChannel? _audioTextureSource;
  int _audioTextureVersion = -1;
  final Uint8List _audioRows = Uint8List(
    kAudioTextureWidth * kAudioTextureHeight * 4,
  );
  late final ByteData _audioRowsView = ByteData.sublistView(_audioRows);

  /// Cache of uploaded keyboard texture (256x3 RGBA)
  gpu.Texture? _keyboardTexture;
  bool _keyboardTextureActive = false;
  int? _keyboardRevision;

  /// Default fallback texture to satisfy samplers when no channel texture is bound.
  gpu.Texture? _defaultTexture;

  /// Uploaded 2D image textures, by the channel they were uploaded for.
  final Map<TextureChannel, gpu.Texture> _channelTextures = Map.identity();

  /// Uploaded 2D image textures that name no channel, by channel index.
  final Map<int, gpu.Texture> _textureChannels = {};
  final Map<int, ui.Size> _textureChannelResolutions = {};

  gpu.Texture? _soundTexture;
  gpu.PixelFormat? _bufferFormat;
  gpu.PixelFormat? _soundFormat;

  /// One render target per color texture, made on first use and gone with
  /// its texture.
  final Expando<gpu.RenderTarget> _renderTargets = Expando<gpu.RenderTarget>(
    'shader_fun.renderTarget',
  );

  final gpu.Viewport _frameViewport = gpu.Viewport();
  final gpu.Viewport _soundViewport = gpu.Viewport();

  /// The sampler states a channel can ask for: linear or nearest filtering,
  /// clamped or repeated. Indexed by [_samplerFor].
  final List<gpu.SamplerOptions> _samplers = [
    for (final repeat in [false, true])
      for (final nearest in [false, true])
        gpu.SamplerOptions(
          minFilter: nearest
              ? gpu.MinMagFilter.nearest
              : gpu.MinMagFilter.linear,
          magFilter: nearest
              ? gpu.MinMagFilter.nearest
              : gpu.MinMagFilter.linear,
          mipFilter: nearest ? gpu.MipFilter.nearest : gpu.MipFilter.linear,
          widthAddressMode: repeat
              ? gpu.SamplerAddressMode.repeat
              : gpu.SamplerAddressMode.clampToEdge,
          heightAddressMode: repeat
              ? gpu.SamplerAddressMode.repeat
              : gpu.SamplerAddressMode.clampToEdge,
        ),
  ];

  final _UniformScratch _frameUniforms = _UniformScratch();
  final _UniformScratch _soundUniforms = _UniformScratch();

  // Scratch for the pass being recorded, so a frame allocates nothing for it.
  final List<ShaderPass?> _frameBufferPasses = List<ShaderPass?>.filled(
    4,
    null,
  );
  final List<bool> _bufferExecuted = List<bool>.filled(4, false);
  final List<gpu.Texture?> _channelTexturesScratch = List<gpu.Texture?>.filled(
    4,
    null,
  );

  static final ShaderPass _emptyImagePass = ShaderPass(
    type: PassType.image,
    name: 'Image',
    code: '',
  );

  bool get isGpuAvailable => _isGpuAvailable;

  /// Whether the GPU backend is still starting up. True on WebGPU until its
  /// device is acquired; frames rendered meanwhile come back empty.
  bool get isInitializing =>
      !_isGpuAvailable && !_isDisposed && _initializing != null;

  bool get hasPipeline => _passPipelines.isNotEmpty;
  bool hasPassPipeline(PassType type) => _passPipelines.containsKey(type);

  /// Readies the GPU backend and this renderer's base resources, and tells
  /// whether the GPU is usable.
  ///
  /// Completes immediately on Impeller and WebGL2, which the constructor
  /// already set up. On WebGPU it waits for the device.
  Future<bool> ensureInitialized() {
    if (_isGpuAvailable) return Future<bool>.value(true);
    if (_isDisposed) return Future<bool>.value(false);
    return _initializing ??= _initialize();
  }

  Future<bool> _initialize() async {
    try {
      gpu.ensureGpuHostInstalled();
      await gpu.initializeGpuBackend();
    } catch (e) {
      _reportUnavailable(e);
      _initializing = null;
      return false;
    }
    if (_isDisposed) return false;
    _initGpuResources();
    // A failed attempt may be repeated by the next caller.
    if (!_isGpuAvailable) _initializing = null;
    return _isGpuAvailable;
  }

  void _initGpuResources() {
    if (_isGpuAvailable) return;
    try {
      gpu.ensureGpuHostInstalled();
      final context = gpu.gpuContext;
      // The full-screen quad: two triangles, 6 vertices of 2 floats each.
      final vertices = Float32List.fromList(const [
        -1.0, -1.0, 1.0, -1.0, -1.0, 1.0, //
        -1.0, 1.0, 1.0, -1.0, 1.0, 1.0,
      ]);
      final buffer = context.createDeviceBufferWithCopy(
        ByteData.sublistView(vertices),
      );
      _quadVertexBuffer = buffer;
      _quadVertexView = gpu.BufferView(
        buffer,
        offsetInBytes: 0,
        lengthInBytes: buffer.sizeInBytes,
      );
      _isGpuAvailable = true;
      _lastInitError = null;
      debugPrint('GPU initialized successfully (${width}x$height).');
    } catch (e) {
      _isGpuAvailable = false;
      _reportUnavailable(e);
    }
  }

  void _reportUnavailable(Object error) {
    final message = 'GPU initialization: $error';
    if (message == _lastInitError) return;
    _lastInitError = message;
    debugPrint(message);
  }

  /// Stops binding the audio texture, so other shaders don't sample stale
  /// audio data. The texture itself is kept for the next upload.
  void clearAudioTexture() {
    _audioTextureActive = false;
    _audioTextureSource = null;
  }

  /// Stops binding the keyboard texture.
  void clearKeyboardTexture() {
    _keyboardTextureActive = false;
    _keyboardRevision = null;
  }

  /// Frees [texture]'s GPU memory now. On the web a texture otherwise lives
  /// until its wrapper is garbage collected; on native this is a no-op until
  /// Flutter GPU has an explicit release. [texture] must not be used again.
  void _releaseTexture(gpu.Texture? texture) {
    if (texture == null) return;
    try {
      gpu.gpuHost.releaseTexture(texture);
    } catch (_) {}
  }

  void _releaseBuffer(gpu.DeviceBuffer? buffer) {
    if (buffer == null) return;
    try {
      gpu.gpuHost.releaseBuffer(buffer);
    } catch (_) {}
  }

  void _clearPingPongBuffers() {
    for (final buffer in _bufferPingPongs.values) {
      _releaseTexture(buffer.readTexture);
      _releaseTexture(buffer.writeTexture);
    }
    _bufferPingPongs.clear();
  }

  void clearPingPongBuffers() {
    _clearPingPongBuffers();
  }

  /// Clears all compiled shader pipelines so stale passes are not rendered
  /// while a project is recompiling.
  void clearPassPipelines() {
    _passPipelines.clear();
  }

  gpu.RenderTarget _targetFor(gpu.Texture texture) =>
      _renderTargets[texture] ??= gpu.RenderTarget.singleColor(
        gpu.ColorAttachment(
          texture: texture,
          loadAction: gpu.LoadAction.clear,
          storeAction: gpu.StoreAction.store,
        ),
      );

  void _clearTexture(gpu.Texture texture) {
    try {
      final cmd = gpu.gpuContext.createCommandBuffer();
      cmd.createRenderPass(_targetFor(texture));
      cmd.submit();
    } catch (e) {
      debugPrint('Failed to clear texture: $e');
    }
  }

  /// The most precise format the device renders the buffer passes into,
  /// probed once.
  gpu.PixelFormat _resolveBufferFormat() {
    final cached = _bufferFormat;
    if (cached != null) return cached;
    final context = gpu.gpuContext;
    for (final format in const [
      gpu.PixelFormat.r32g32b32a32Float,
      gpu.PixelFormat.r16g16b16a16Float,
    ]) {
      if (context.supportsTextureFormat(format)) {
        return _bufferFormat = format;
      }
    }
    return _bufferFormat = gpu.PixelFormat.r8g8b8a8UNormInt;
  }

  gpu.PixelFormat _resolveSoundFormat() {
    final cached = _soundFormat;
    if (cached != null) return cached;
    final supportsFloat32 = gpu.gpuContext.supportsTextureFormat(
      gpu.PixelFormat.r32g32b32a32Float,
    );
    return _soundFormat = supportsFloat32
        ? gpu.PixelFormat.r32g32b32a32Float
        : gpu.PixelFormat.r8g8b8a8UNormInt;
  }

  gpu.Texture? _createRenderTargetTexture(int w, int h) {
    if (!_isGpuAvailable) return null;
    try {
      return gpu.gpuContext.createTexture(
        gpu.StorageMode.devicePrivate,
        w,
        h,
        format: _resolveBufferFormat(),
        enableRenderTargetUsage: true,
        enableShaderReadUsage: true,
      );
    } catch (e) {
      debugPrint('Failed to allocate offscreen render target texture: $e');
      return null;
    }
  }

  /// The pair of textures the buffer pass [type] alternates between, with a
  /// write target of [w] x [h]. Null when the textures cannot be allocated.
  ///
  /// Must run before the frame's command buffer starts recording: a new read
  /// texture is cleared here with a command buffer of its own.
  _PingPongBuffer? _preparePingPong(PassType type, int w, int h) {
    final existing = _bufferPingPongs[type];
    if (existing == null) {
      final readTex = _createRenderTargetTexture(w, h);
      final writeTex = _createRenderTargetTexture(w, h);
      if (readTex == null || writeTex == null) {
        _releaseTexture(readTex);
        _releaseTexture(writeTex);
        return null;
      }
      // The pass samples its read texture before anything was drawn into it.
      // The write texture needs no clear: its pass clears it on load, and
      // nothing samples it before that pass ran.
      _clearTexture(readTex);
      return _bufferPingPongs[type] = _PingPongBuffer(readTex, writeTex);
    }
    if (existing.writeTexture.width != w || existing.writeTexture.height != h) {
      // Allocate a new writeTexture with the new dimensions.
      // Retain readTexture (even with its old dimensions) so ping-pong buffers that
      // accumulate state (such as Buffer A) can bilinearly resample their previous
      // content into the new resolution on this frame without losing their data or centering.
      final writeTex = _createRenderTargetTexture(w, h);
      if (writeTex == null) return null;
      // The outgoing write target has the old size and nothing samples it
      // any more (the retained read texture is a different one).
      _releaseTexture(existing.writeTexture);
      existing.writeTexture = writeTex;
    }
    return existing;
  }

  static const int _kDefaultTextureSize = 256;

  gpu.Texture? _getDefaultTexture() {
    if (!_isGpuAvailable) return null;
    final existing = _defaultTexture;
    if (existing != null) return existing;
    try {
      final texture = gpu.gpuContext.createTexture(
        gpu.StorageMode.hostVisible,
        _kDefaultTextureSize,
        _kDefaultTextureSize,
        format: gpu.PixelFormat.r8g8b8a8UNormInt,
        enableRenderTargetUsage: false,
        enableShaderReadUsage: true,
      );
      final dummyBytes = Uint8List(
        _kDefaultTextureSize * _kDefaultTextureSize * 4,
      );
      for (int i = 3; i < dummyBytes.length; i += 4) {
        dummyBytes[i] = 255; // Opaque black
      }
      texture.overwrite(ByteData.sublistView(dummyBytes));
      return _defaultTexture = texture;
    } catch (e) {
      debugPrint(
        'Failed to create default ${_kDefaultTextureSize}x$_kDefaultTextureSize texture: $e',
      );
      return null;
    }
  }

  /// Leases the next presentation target at [w] x [h]. The caller must end
  /// the lease with `present` or `discard`.
  gpu.GpuImageSurfaceFrame _acquirePresentationFrame(int w, int h) {
    var surface = _imageSurface;
    if (surface == null) {
      surface = _imageSurface = gpu.gpuContext.createImageSurface(
        w,
        h,
        format: gpu.PixelFormat.r8g8b8a8UNormInt,
      );
    } else if (surface.width != w || surface.height != h) {
      surface.resize(w, h);
    }
    return surface.acquireNextFrame();
  }

  /// The vertices [pass] draws: its own when it brings some, the full-screen
  /// quad otherwise. Custom vertices are uploaded once per list.
  gpu.BufferView? _vertexViewFor(ShaderPass pass) {
    final custom = pass.customVertices;
    if (custom != null && custom.isNotEmpty) {
      final cached = _passVertexBuffers[pass.type];
      if (cached != null && identical(cached.source, custom)) {
        return cached.view;
      }
      try {
        final buffer = gpu.gpuContext.createDeviceBufferWithCopy(
          ByteData.sublistView(custom),
        );
        _releaseBuffer(cached?.buffer);
        final entry = _PassVertexBuffer(custom, buffer);
        _passVertexBuffers[pass.type] = entry;
        return entry.view;
      } catch (e) {
        debugPrint('Failed to allocate custom vertex buffer: $e');
      }
    }
    return _quadVertexView;
  }

  /// Installs the shaders a successful compile produced as the pipeline of
  /// [passType]: the library the compiler already built on this GPU when it
  /// handed one over, the bundle bytes, or the pre-built bundle asset.
  Future<bool> loadCompiledShader(
    CompileResult result, {
    PassType passType = PassType.image,
    String? activeCode,
  }) async {
    if (!result.isSuccess) return false;
    final library = result.shaderLibrary;
    if (library is gpu.ShaderLibrary) {
      if (!await ensureInitialized()) {
        debugPrint('GPU context is not available.');
        return false;
      }
      return _installLibrary(library, passType, activeCode);
    }
    final bytes = result.bundleBytes;
    if (bytes != null) {
      return loadShaderBundle(
        bytes,
        passType: passType,
        activeCode: activeCode,
      );
    }
    final assetKey = result.bundleAssetKey;
    if (assetKey != null) {
      return loadPrebuiltShaderBundle(
        assetKey,
        passType: passType,
        activeCode: activeCode,
      );
    }
    return false;
  }

  /// Loads a compiled `.shaderbundle` and builds the GPU render pipeline for [passType].
  ///
  /// The WebGPU backend cannot read a bundle given as bytes; there, load the
  /// pre-built bundle by asset key with [loadPrebuiltShaderBundle].
  Future<bool> loadShaderBundle(
    Uint8List bundleBytes, {
    PassType passType = PassType.image,
    String? activeCode,
  }) async {
    if (!await ensureInitialized()) {
      debugPrint('GPU context is not available.');
      return false;
    }
    try {
      final byteData = ByteData.sublistView(bundleBytes);
      final lib = await gpu.loadShaderLibraryFromBytesAsync(byteData);
      if (lib == null) return false;
      return _installLibrary(lib, passType, activeCode);
    } catch (e) {
      debugPrint('Failed to load shader bundle into GPU: $e');
      return false;
    }
  }

  /// Loads the pre-built `.shaderbundle` asset at [assetKey] (the app's own,
  /// or the one shader_fun ships) and builds the GPU render pipeline for
  /// [passType]. On WebGPU this reads the WGSL the build generated next to
  /// the bundle.
  Future<bool> loadPrebuiltShaderBundle(
    String assetKey, {
    PassType passType = PassType.image,
    String? activeCode,
  }) async {
    if (!await ensureInitialized()) {
      debugPrint('GPU context is not available.');
      return false;
    }
    try {
      final lib = await gpu.loadPrebuiltShaderLibrary(assetKey);
      if (lib == null) return false;
      return _installLibrary(lib, passType, activeCode);
    } catch (e) {
      debugPrint('Failed to load shader bundle "$assetKey" into GPU: $e');
      return false;
    }
  }

  bool _installLibrary(
    gpu.ShaderLibrary lib,
    PassType passType,
    String? activeCode,
  ) {
    if (_isDisposed) return false;
    try {
      final vert = lib['QuadVertex'];
      final frag = lib['ShaderFragment'];
      if (vert == null || frag == null) {
        debugPrint('Shader bundle missing QuadVertex or ShaderFragment');
        return false;
      }
      _passPipelines[passType] = _PassPipeline(
        library: lib,
        pipeline: gpu.gpuContext.createRenderPipeline(vert, frag),
        fragmentShader: frag,
        vertexShader: vert,
        code: activeCode,
      );
      return true;
    } catch (e) {
      debugPrint('Failed to load shader bundle into GPU: $e');
      return false;
    }
  }

  void resize(int newWidth, int newHeight) {
    if (newWidth <= 0 || newHeight <= 0) return;
    if (width == newWidth && height == newHeight) return;

    width = newWidth;
    height = newHeight;
  }

  /// Uploads audio spectrum (FFT) and waveform data to a 512x2 GPU texture.
  ///
  /// The upload is skipped while [audioChannel] holds the data it held at the
  /// previous call.
  gpu.Texture? uploadAudioTexture(AudioChannel audioChannel) {
    if (!_isGpuAvailable) return null;
    try {
      final texture = _audioTexture ??= gpu.gpuContext.createTexture(
        gpu.StorageMode.hostVisible,
        kAudioTextureWidth,
        kAudioTextureHeight,
        format: gpu.PixelFormat.r8g8b8a8UNormInt,
        enableRenderTargetUsage: false,
        enableShaderReadUsage: true,
      );

      final version = audioChannel.dataVersion;
      if (!_audioTextureActive ||
          !identical(_audioTextureSource, audioChannel) ||
          _audioTextureVersion != version) {
        final rawBytes = audioChannel.pixelData;
        const rowBytes = kAudioTextureWidth * 4;
        // Row 0 in Metal gets waveform (raw Row 1), Row 1 gets FFT (raw Row 0)
        // so sampling at y = 0.25 (OpenGL bottom row) samples FFT with st_texture.
        _audioRows.setRange(0, rowBytes, rawBytes, rowBytes);
        _audioRows.setRange(rowBytes, rowBytes * 2, rawBytes, 0);
        texture.overwrite(_audioRowsView);
        _audioTextureSource = audioChannel;
        _audioTextureVersion = version;
      }
      _audioTextureActive = true;
      return texture;
    } catch (e) {
      return null;
    }
  }

  /// Uploads keyboard state to a 256x3 GPU texture.
  ///
  /// Pass the [revision] of [keyboardBytes] to skip the upload while it has
  /// not changed since the previous call.
  gpu.Texture? uploadKeyboardTexture(Uint8List keyboardBytes, {int? revision}) {
    if (!_isGpuAvailable) return null;
    try {
      final texture = _keyboardTexture ??= gpu.gpuContext.createTexture(
        gpu.StorageMode.hostVisible,
        256,
        3,
        format: gpu.PixelFormat.r8g8b8a8UNormInt,
        enableRenderTargetUsage: false,
        enableShaderReadUsage: true,
      );

      if (!_keyboardTextureActive ||
          revision == null ||
          revision != _keyboardRevision) {
        texture.overwrite(ByteData.sublistView(keyboardBytes));
        _keyboardRevision = revision;
      }
      _keyboardTextureActive = true;
      return texture;
    } catch (e) {
      debugPrint('Failed to upload keyboard texture: $e');
      return null;
    }
  }

  /// Uploads raw RGBA pixel data as a 2D GPU texture for a specific channel,
  /// generating a complete mipmap pyramid for textureLod and trilinear filtering.
  ///
  /// With [channel], the texture belongs to that channel alone, so two passes
  /// can have different images in the same slot. Without it, the texture
  /// serves every [TextureChannel] at [channelIndex] that has none of its own.
  gpu.Texture? uploadTextureChannel(
    int channelIndex,
    Uint8List rgbaBytes,
    int texWidth,
    int texHeight, {
    TextureChannel? channel,
  }) {
    if (!_isGpuAvailable || texWidth <= 0 || texHeight <= 0) return null;
    try {
      final maxMipLevels = gpu.Texture.fullMipCount(texWidth, texHeight);
      final texture = gpu.gpuContext.createTexture(
        gpu.StorageMode.hostVisible,
        texWidth,
        texHeight,
        format: gpu.PixelFormat.r8g8b8a8UNormInt,
        enableRenderTargetUsage: false,
        enableShaderReadUsage: true,
        mipLevelCount: maxMipLevels,
      );
      texture.overwrite(ByteData.sublistView(rgbaBytes), mipLevel: 0);

      // Generate and upload mipmap pyramid for textureLod and trilinear filtering
      var currentBytes = rgbaBytes;
      var currentW = texWidth;
      var currentH = texHeight;

      for (int level = 1; level < maxMipLevels; level++) {
        final nextW = texture.getMipLevelWidth(level);
        final nextH = texture.getMipLevelHeight(level);
        final nextBytes = _downsampleRgba(
          currentBytes,
          currentW,
          currentH,
          nextW,
          nextH,
        );
        texture.overwrite(ByteData.sublistView(nextBytes), mipLevel: level);
        currentBytes = nextBytes;
        currentW = nextW;
        currentH = nextH;
      }

      _pruneChannelTextures();
      if (channel != null) {
        _releaseTexture(_channelTextures[channel]);
        _channelTextures[channel] = texture;
      } else {
        _releaseTexture(_textureChannels[channelIndex]);
        _textureChannels[channelIndex] = texture;
        _textureChannelResolutions[channelIndex] = ui.Size(
          texWidth.toDouble(),
          texHeight.toDouble(),
        );
      }
      return texture;
    } catch (e) {
      debugPrint('Failed to upload texture channel $channelIndex: $e');
      return null;
    }
  }

  /// Fast 2x2 box-filter downsampling for RGBA mipmap generation.
  static Uint8List _downsampleRgba(
    Uint8List src,
    int srcW,
    int srcH,
    int dstW,
    int dstH,
  ) {
    final dst = Uint8List(dstW * dstH * 4);
    for (int y = 0; y < dstH; y++) {
      final srcY0 = y * 2;
      final srcY1 = (srcY0 + 1 < srcH) ? srcY0 + 1 : srcY0;
      final row0Offset = srcY0 * srcW * 4;
      final row1Offset = srcY1 * srcW * 4;
      final dstRowOffset = y * dstW * 4;

      for (int x = 0; x < dstW; x++) {
        final srcX0 = x * 2;
        final srcX1 = (srcX0 + 1 < srcW) ? srcX0 + 1 : srcX0;

        final p00 = row0Offset + (srcX0 * 4);
        final p10 = row0Offset + (srcX1 * 4);
        final p01 = row1Offset + (srcX0 * 4);
        final p11 = row1Offset + (srcX1 * 4);

        final dstOffset = dstRowOffset + (x * 4);
        dst[dstOffset] = (src[p00] + src[p10] + src[p01] + src[p11] + 2) >> 2;
        dst[dstOffset + 1] =
            (src[p00 + 1] + src[p10 + 1] + src[p01 + 1] + src[p11 + 1] + 2) >>
            2;
        dst[dstOffset + 2] =
            (src[p00 + 2] + src[p10 + 2] + src[p01 + 2] + src[p11 + 2] + 2) >>
            2;
        dst[dstOffset + 3] =
            (src[p00 + 3] + src[p10 + 3] + src[p01 + 3] + src[p11 + 3] + 2) >>
            2;
      }
    }
    return dst;
  }

  /// Frees the textures of channels that were disposed, which is how a
  /// project replaces or removes one.
  void _pruneChannelTextures() {
    if (_channelTextures.isEmpty) return;
    _channelTextures.removeWhere((channel, texture) {
      if (!channel.isDisposed) return false;
      _releaseTexture(texture);
      return true;
    });
  }

  void removeTextureChannel(int channelIndex) {
    _releaseTexture(_textureChannels.remove(channelIndex));
    _textureChannelResolutions.remove(channelIndex);
    _pruneChannelTextures();
  }

  /// Clears all bound texture channels and their cached resolutions.
  void clearTextureChannels() {
    for (final texture in _textureChannels.values) {
      _releaseTexture(texture);
    }
    for (final texture in _channelTextures.values) {
      _releaseTexture(texture);
    }
    _textureChannels.clear();
    _channelTextures.clear();
    _textureChannelResolutions.clear();
  }

  static int _bufferIndexOf(PassType type) => switch (type) {
    PassType.bufferA => 0,
    PassType.bufferB => 1,
    PassType.bufferC => 2,
    PassType.bufferD => 3,
    _ => _noBuffer,
  };

  gpu.SamplerOptions _samplerFor(ShaderChannel? channel) {
    final nearest = channel?.filter == ChannelFilter.nearest ? 1 : 0;
    final repeat = channel?.wrap == ChannelWrap.repeat ? 2 : 0;
    return _samplers[nearest | repeat];
  }

  /// The texture a pass samples for the buffer at [bufferIndex], or null
  /// before that buffer has one.
  ///
  /// A buffer reading itself gets last frame's output. Another reader gets
  /// this frame's output once the buffer has rendered in the frame being
  /// recorded, and last frame's until then.
  gpu.Texture? _bufferTextureFor(int bufferIndex, int selfBufferIndex) {
    if (bufferIndex < 0 || bufferIndex > 3) bufferIndex = 0;
    final pingPong = _bufferPingPongs[_bufferOrder[bufferIndex]];
    if (pingPong == null) return null;
    if (bufferIndex != selfBufferIndex && _bufferExecuted[bufferIndex]) {
      return pingPong.writeTexture;
    }
    return pingPong.readTexture;
  }

  /// Finds the texture each channel of [pass] samples (null where the
  /// fallback texture stands in) and writes `iChannelResolution` into
  /// [scratch].
  void _resolveChannels(
    ShaderPass pass,
    int selfBufferIndex,
    _UniformScratch scratch,
    List<ui.Size>? defaultResolutions,
  ) {
    final channels = pass.channels;
    final floats = scratch.floats;
    for (int i = 0; i < 4; i++) {
      final channel = i < channels.length ? channels[i] : null;
      gpu.Texture? texture;
      double resWidth = 0.0;
      double resHeight = 0.0;

      if (channel is BufferChannel) {
        texture = _bufferTextureFor(channel.bufferIndex, selfBufferIndex);
        if (texture != null) {
          resWidth = texture.width.toDouble();
          resHeight = texture.height.toDouble();
        } else {
          resWidth = width.toDouble();
          resHeight = height.toDouble();
        }
      } else if (channel is AudioChannel) {
        if (_audioTextureActive) texture = _audioTexture;
        resWidth = kAudioTextureWidth.toDouble();
        resHeight = kAudioTextureHeight.toDouble();
      } else if (channel is KeyboardChannel) {
        if (_keyboardTextureActive) texture = _keyboardTexture;
        resWidth = 256.0;
        resHeight = 3.0;
      } else if (channel is TextureChannel) {
        texture = _channelTextures[channel] ?? _textureChannels[i];
        if (texture != null) {
          resWidth = texture.width.toDouble();
          resHeight = texture.height.toDouble();
        } else {
          final resolution = channel.resolution;
          resWidth = resolution.width;
          resHeight = resolution.height;
        }
      } else if (channel != null) {
        if (channel is WidgetChannel) {
          texture = channel.textureController.texture;
        }
        final resolution = channel.resolution;
        resWidth = resolution.width;
        resHeight = resolution.height;
      } else {
        final resolution =
            _textureChannelResolutions[i] ??
            (defaultResolutions != null && i < defaultResolutions.length
                ? defaultResolutions[i]
                : null);
        if (resolution != null) {
          resWidth = resolution.width;
          resHeight = resolution.height;
        }
      }

      _channelTexturesScratch[i] = texture;
      // vec3 iChannelResolution[4] with a 16-byte std140 stride: width,
      // height and the pixel aspect ratio, which is 1.0 for every 2D input.
      final offset = _UniformScratch.channelResolutionIndex + i * 4;
      floats[offset] = resWidth;
      floats[offset + 1] = resHeight;
      floats[offset + 2] = 1.0;
      floats[offset + 3] = 0.0;
    }
  }

  void _bindFrameInfo(
    gpu.RenderPass renderPass,
    _StageBindings stage,
    gpu.BufferView uniformView,
  ) {
    if (!stage.bindsFrameInfo) return;
    try {
      renderPass.bindUniform(
        stage.frameInfoSlot ??= stage.shader.getUniformSlot('FrameInfo'),
        uniformView,
      );
    } catch (_) {
      // The stage has no such block: the quad vertex shader never does, and
      // a compiler drops one that nothing reads. Not worth asking again.
      stage.bindsFrameInfo = false;
    }
  }

  /// Binds [texture] to the sampler [name] of [stage], and tells whether the
  /// stage has one. A sampler the stage turned out not to declare is
  /// remembered, so it costs one failed bind per pipeline, not one per frame.
  bool _bindSampler(
    gpu.RenderPass renderPass,
    _StageBindings stage,
    String name,
    gpu.Texture texture,
    gpu.SamplerOptions sampler,
  ) {
    if (stage.missingSamplers.contains(name)) return false;
    try {
      renderPass.bindTexture(
        stage.samplerSlots[name] ??= stage.shader.getUniformSlot(name),
        texture,
        sampler: sampler,
      );
      return true;
    } catch (_) {
      stage.missingSamplers.add(name);
      stage.samplerSlots.remove(name);
      return false;
    }
  }

  void _bindChannel(
    gpu.RenderPass renderPass,
    _StageBindings stage,
    int index,
    ShaderChannel? channel,
    gpu.Texture texture,
    gpu.SamplerOptions sampler,
  ) {
    if (_bindSampler(
      renderPass,
      stage,
      _channelNames[index],
      texture,
      sampler,
    )) {
      return;
    }
    // A custom shader may declare the sampler under the channel's own name.
    final name = channel?.name;
    if (name != null && name.isNotEmpty) {
      _bindSampler(renderPass, stage, name, texture, sampler);
    }
  }

  /// Records one pass into [commandBuffer]: [pass] drawn with [info] into
  /// [target], reading its `FrameInfo` from [scratch], whose frame-wide
  /// fields the caller has filled in.
  void _recordPass({
    required gpu.CommandBuffer commandBuffer,
    required gpu.Texture target,
    required gpu.Viewport viewport,
    required gpu.HostBuffer hostBuffer,
    required _UniformScratch scratch,
    required _PassPipeline info,
    required ShaderPass pass,
    required int selfBufferIndex,
    required gpu.Texture fallback,
    required String? commonCode,
    required List<ui.Size>? defaultResolutions,
    bool fullScreenQuad = false,
  }) {
    // Everything that uploads or allocates happens before the pass begins,
    // so the pass itself is binds and one draw.
    _resolveChannels(pass, selfBufferIndex, scratch, defaultResolutions);
    final uniformView = hostBuffer.emplace(scratch.bytes);
    final vertexView = fullScreenQuad ? _quadVertexView : _vertexViewFor(pass);
    info.analyze(pass, commonCode);

    var pipeline = info.pipeline;
    if (_resolvesPipelinePerDraw) {
      pipeline = info.pipeline = gpu.gpuContext.createRenderPipeline(
        info.vertex.shader,
        info.fragment.shader,
      );
    }

    final renderPass = commandBuffer.createRenderPass(_targetFor(target));
    renderPass.setViewport(viewport);
    renderPass.bindPipeline(pipeline);
    if (vertexView != null) {
      renderPass.bindVertexBuffer(vertexView);
    }

    _bindFrameInfo(renderPass, info.fragment, uniformView);
    _bindFrameInfo(renderPass, info.vertex, uniformView);

    final channels = pass.channels;
    final vertexChannels = info.vertex.channelMask;
    for (int i = 0; i < 4; i++) {
      final channel = i < channels.length ? channels[i] : null;
      final texture = _channelTexturesScratch[i] ?? fallback;
      final sampler = _samplerFor(channel);
      _bindChannel(renderPass, info.fragment, i, channel, texture, sampler);
      if (vertexChannels & (1 << i) != 0) {
        _bindChannel(renderPass, info.vertex, i, channel, texture, sampler);
      }
    }

    renderPass.setColorBlendEnable(false);
    renderPass.draw(fullScreenQuad ? 6 : pass.vertexCount);
    info.drawn = true;
  }

  /// Executes the multi-pass GPU pipeline:
  /// 1. Executes all enabled buffer passes (Buffer A -> Buffer B -> Buffer C -> Buffer D)
  ///    into offscreen ping-pong render targets.
  /// 2. Binds upstream and historical buffer textures to `iChannel0..3`.
  /// 3. Executes the presentation pass (Image) to the display surface. An
  ///    Image pass that is turned off is skipped, and the frame returns no
  ///    image.
  /// 4. Swaps ping-pong buffers for the next frame.
  ///
  /// The whole frame is recorded into one command buffer, and the future
  /// completes once the GPU has executed it.
  ///
  /// Waiting paces the caller to what the GPU can do. A caller that asked for
  /// a frame on every display refresh without waiting would queue frames
  /// faster than an expensive shader renders them, and everything submitted
  /// later, such as a sound chunk, would wait behind that queue: the audio
  /// buffer runs dry and the sound drops out. A backend that does not report
  /// completion within [_kFrameCompletionTimeout] is not waited on again.
  ///
  /// On Android, a frame asked for while the app has no surface (before its
  /// first frame, in the background or with the screen off) waits until it
  /// has one: drawing then can freeze the app on the OpenGL ES backend.
  ///
  /// On WebGPU, a frame that draws a pipeline for the first time waits while
  /// the browser builds it in the background (see [_defersPipelineBuilds]),
  /// and is then drawn as usual.
  Future<ui.Image?> renderFrame({
    required CommonUniforms uniforms,
    required List<ShaderPass> passes,
    ShaderPass? activePass,
    AudioChannel? activeAudioChannel,
  }) async {
    if (_isGpuAvailable && !gpu.gpuReadyOutsideFrame) {
      if (!await _awaitGpuReady()) return null;
    }
    ui.Image? image;
    final waitForBuilds = Stopwatch();
    while (true) {
      _frameCompletion = null;
      _framePipelinePending = false;
      // Past the deadline, the frame builds what it lacks inside its draws.
      final defer =
          _defersPipelineBuilds &&
          waitForBuilds.elapsed < _kPipelineBuildTimeout;
      if (defer) gpu.deferUnbuiltPipelines = true;
      try {
        image = _renderFrame(
          uniforms: uniforms,
          passes: passes,
          activePass: activePass,
          activeAudioChannel: activeAudioChannel,
        );
      } finally {
        if (defer) gpu.deferUnbuiltPipelines = false;
      }
      if (!_framePipelinePending) break;
      waitForBuilds.start();
      await _whenPipelinesBuilt();
      if (_isDisposed) return null;
    }
    final completion = _frameCompletion;
    _frameCompletion = null;
    if (completion != null && !_frameCompletionUnreliable) {
      final reported = await completion;
      if (!reported) _frameCompletionUnreliable = true;
    }
    return image;
  }

  /// Waits until the GPU can run work recorded outside a frame, and tells
  /// whether this renderer is still in use.
  ///
  /// Before Flutter 3.53, Android's OpenGL ES backend blocks the UI thread for
  /// good on a draw that builds a pipeline while the app has no surface:
  /// before its first frame, or with the screen off (flutter/flutter#193890).
  /// A compile, a forced frame and the sound engine's timer all draw outside
  /// the frames Flutter schedules. Callers skip the wait when
  /// [gpu.gpuReadyOutsideFrame] is true: always outside Android, and on
  /// Android once the GPU has been seen to run and while frames are running.
  ///
  /// A frame waits whenever the GPU may be unavailable: nobody sees it, and
  /// that backend holds its completion until the app is back, which would
  /// stop frames from being paced. A sound chunk waits only for a pipeline
  /// that has not drawn yet ([_PassPipeline.drawn]): once it is built, its
  /// draws do not block, and the sound goes on in the background.
  Future<bool> _awaitGpuReady() async {
    await gpu.awaitGpuReady();
    return !_isDisposed;
  }

  /// Whether frames let the backend build a pipeline in the background.
  ///
  /// WebGPU builds a pipeline at the first draw that uses it, for that draw's
  /// target and textures. Built inside the draw, it holds up the browser's GPU
  /// process while the driver compiles the shader: a large one froze the whole
  /// page, the app's own widgets too, for 300 ms or more at its first frame.
  /// Off the frame the build runs beside the page, and only that frame waits.
  ///
  /// Sound chunks still build inside the draw: a chunk cannot be put off.
  static const bool _defersPipelineBuilds = kIsWeb && gpu.useWebGpuBackend;

  /// Longest a frame waits for its pipelines to build off the frame, after
  /// which it builds them inside its draws.
  static const Duration _kPipelineBuildTimeout = Duration(seconds: 10);

  /// Set by [_renderFrame] when a draw was put off because its pipeline is
  /// still building ([gpu.PipelinePending]). Nothing of that frame was shown,
  /// and its buffers were not swapped.
  bool _framePipelinePending = false;

  /// Completes once no pipeline of this renderer is building off the frame,
  /// or after [_kPipelineBuildTimeout].
  Future<void> _whenPipelinesBuilt() async {
    final waited = Stopwatch()..start();
    while (!_isDisposed && waited.elapsed < _kPipelineBuildTimeout) {
      if (_passPipelines.values.every(
        (info) => gpu.isPipelineReady(info.pipeline),
      )) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 8));
    }
  }

  /// Longest wait for the GPU to report a frame done.
  static const Duration _kFrameCompletionTimeout = Duration(milliseconds: 500);

  /// Completes when the GPU has executed the frame [_renderFrame] just
  /// submitted: true when the backend reported it, false on timeout.
  Future<bool>? _frameCompletion;

  /// Set once a frame was not reported done in time: from then on frames are
  /// not waited on, so a backend without completion reports never makes every
  /// frame wait out the timeout.
  bool _frameCompletionUnreliable = false;

  /// Submits [commands] and sets [_frameCompletion] to its completion.
  void _submitFrame(gpu.CommandBuffer commands) {
    if (_frameCompletionUnreliable) {
      commands.submit();
      return;
    }
    final completer = Completer<bool>();
    Timer? giveUp;
    commands.submit(
      completionCallback: (_) {
        giveUp?.cancel();
        if (!completer.isCompleted) completer.complete(true);
      },
    );
    if (!completer.isCompleted) {
      // Real time, whatever clock the calling zone keeps (a widget test's fake
      // clock would otherwise never fire it).
      giveUp = Zone.root.createTimer(_kFrameCompletionTimeout, () {
        if (!completer.isCompleted) completer.complete(false);
      });
    }
    _frameCompletion = completer.future;
  }

  ui.Image? _renderFrame({
    required CommonUniforms uniforms,
    required List<ShaderPass> passes,
    ShaderPass? activePass,
    AudioChannel? activeAudioChannel,
  }) {
    final targetWidth = uniforms.resolution.width.toInt().clamp(1, 4096);
    final targetHeight = uniforms.resolution.height.toInt().clamp(1, 4096);
    if (width != targetWidth || height != targetHeight) {
      resize(targetWidth, targetHeight);
    }

    if (!_isGpuAvailable || _passPipelines.isEmpty || _quadVertexView == null) {
      return null;
    }

    gpu.GpuImageSurfaceFrame? presentationFrame;
    gpu.CommandBuffer? commandBuffer;
    try {
      final fallbackTex = _getDefaultTexture();
      if (fallbackTex == null) return null;

      // Update audio texture if active
      if (activeAudioChannel != null) {
        uploadAudioTexture(activeAudioChannel);
      }

      // 1. Pick the passes this frame draws. An Image pass that is turned
      // off draws no picture: only the Buffer passes run.
      ShaderPass? presentationPass;
      String? commonCode;
      var imageOff = false;
      for (int i = 0; i < 4; i++) {
        _frameBufferPasses[i] = null;
      }
      for (final pass in passes) {
        if (pass.type == PassType.common) {
          commonCode ??= pass.code;
          continue;
        }
        if (!pass.enabled) {
          if (pass.type == PassType.image) imageOff = true;
          continue;
        }
        if (pass.type == PassType.image) {
          presentationPass ??= pass;
          continue;
        }
        final bufferIndex = _bufferIndexOf(pass.type);
        if (bufferIndex != _noBuffer) {
          _frameBufferPasses[bufferIndex] ??= pass;
        }
      }
      if (!imageOff) {
        presentationPass ??=
            activePass ?? (passes.isNotEmpty ? passes.first : _emptyImagePass);
      }

      final presentationPipeline = presentationPass == null
          ? null
          : _passPipelines[presentationPass.type] ??
                _passPipelines[PassType.image];
      if (presentationPass != null && presentationPipeline == null) {
        return null;
      }

      // 2. Get every target ready before recording, so nothing else reaches
      // the GPU while a pass's command buffer is open.
      var lastBuffer = _noBuffer;
      for (int i = 0; i < 4; i++) {
        if (_frameBufferPasses[i] == null) continue;
        final type = _bufferOrder[i];
        if (!_passPipelines.containsKey(type) ||
            _preparePingPong(type, width, height) == null) {
          _frameBufferPasses[i] = null;
        } else {
          lastBuffer = i;
        }
      }
      if (presentationPass == null && lastBuffer == _noBuffer) return null;
      if (presentationPass != null) {
        presentationFrame = _acquirePresentationFrame(width, height);
      }

      final uniformHostBuffer = _uniformHostBuffer ??= gpu.gpuContext
          .createHostBuffer(blockLengthInBytes: _uniformBlockLengthInBytes);
      // Start this frame's uniforms on the next set of blocks; the ones the
      // previous frames wrote may still be read by the GPU.
      uniformHostBuffer.reset();

      final scratch = _frameUniforms;
      scratch.pack(
        width: targetWidth.toDouble(),
        height: targetHeight.toDouble(),
        time: uniforms.time,
        timeDelta: uniforms.timeDelta,
        frameRate: uniforms.frameRate,
        frame: uniforms.frame,
        mouse: uniforms.mouse,
        date: uniforms.date,
        sampleRate: uniforms.sampleRate,
        customData: uniforms.customData,
      );
      _frameViewport
        ..width = width
        ..height = height;

      // 3. Draw the offscreen Buffer passes, each in a command buffer of its
      // own: Flutter GPU keeps a pass open until its command buffer is
      // submitted, and Metal allows one open pass per command buffer.
      for (int i = 0; i < 4; i++) {
        final pass = _frameBufferPasses[i];
        if (pass == null) continue;
        final type = _bufferOrder[i];
        final bufferCommands = commandBuffer = gpu.gpuContext
            .createCommandBuffer();
        _recordPass(
          commandBuffer: bufferCommands,
          target: _bufferPingPongs[type]!.writeTexture,
          viewport: _frameViewport,
          hostBuffer: uniformHostBuffer,
          scratch: scratch,
          info: _passPipelines[type]!,
          pass: pass,
          selfBufferIndex: i,
          fallback: fallbackTex,
          commonCode: commonCode,
          defaultResolutions: uniforms.channelResolution,
        );
        // With no picture, the last buffer's commands pace the frame.
        if (presentationPass == null && i == lastBuffer) {
          _submitFrame(bufferCommands);
        } else {
          bufferCommands.submit();
        }
        commandBuffer = null;
        _bufferExecuted[i] = true;
      }

      if (presentationPass != null) {
        final frame = presentationFrame!;
        // 4. Record the presentation pass (Image) into the surface's texture.
        // Every buffer that ran this frame is sampled with its fresh output.
        final frameCommands = commandBuffer = gpu.gpuContext
            .createCommandBuffer();
        _recordPass(
          commandBuffer: frameCommands,
          target: frame.colorTexture,
          viewport: _frameViewport,
          hostBuffer: uniformHostBuffer,
          scratch: scratch,
          info: presentationPipeline!,
          pass: presentationPass,
          selfBufferIndex: _noBuffer,
          fallback: fallbackTex,
          commonCode: commonCode,
          defaultResolutions: uniforms.channelResolution,
        );

        // 5. Publish the frame and submit its command buffer. The surface
        // wants `present` before `submit`.
        frame.present(frameCommands);
        _submitFrame(frameCommands);
        commandBuffer = null;
      }

      // 6. Swap ping-pong buffers for executed buffer passes
      for (int i = 0; i < 4; i++) {
        if (_bufferExecuted[i]) {
          _bufferPingPongs[_bufferOrder[i]]?.swap();
        }
      }

      _lastRenderError = null;
      // 7. Hand the result to Flutter as a ui.Image (none without a picture).
      if (presentationPass == null) return null;
      return _imageSurface?.currentUiImage;
    } catch (e) {
      // A no-op once the frame was presented.
      presentationFrame?.discard();
      if (commandBuffer != null) {
        try {
          gpu.discardCommandBuffer(commandBuffer);
        } catch (_) {}
      }
      if (e is gpu.PipelinePending) {
        // A pipeline of this frame is building off the frame (WebGPU), and the
        // draw that needed it encoded nothing. The frame is dropped with its
        // buffers unswapped, so drawing it again repeats it exactly.
        _framePipelinePending = true;
        return null;
      }
      final message = 'GPU renderFrame error: $e';
      if (message != _lastRenderError) {
        _lastRenderError = message;
        debugPrint(message);
      }
      return null;
    } finally {
      for (int i = 0; i < 4; i++) {
        _bufferExecuted[i] = false;
        _frameBufferPasses[i] = null;
        _channelTexturesScratch[i] = null;
      }
    }
  }

  /// Renders a single sound chunk for [PassType.sound] at [blockOffset] (in seconds).
  /// Returns raw stereo 32-bit float PCM bytes suitable for SoLoud.addAudioDataStream,
  /// or null if rendering or readback is unavailable.
  ///
  /// [blockSample] is the index of the chunk's first sample. Pass it when the
  /// caller counts samples: [blockOffset] times [sampleRate], rounded, is used
  /// otherwise.
  ///
  /// On Android, the first chunk of a newly compiled sound waits, while the
  /// app has no surface, until it has one, as a frame does in [renderFrame].
  /// On WebGPU, it waits while the browser builds its pipeline in the
  /// background (see [_defersPipelineBuilds]). Later chunks do not wait.
  Future<Uint8List?> renderSoundPass({
    required ShaderPass soundPass,
    required double blockOffset,
    required double sampleRate,
    int? blockSample,
    int width = 256,
    int height = 256,
    CommonUniforms? uniforms,
    String? commonCode,
  }) async {
    if (!await ensureInitialized()) return null;
    // A pipeline that has drawn does not wait, so the sound goes on while the
    // app is in the background.
    final drawn = _passPipelines[PassType.sound]?.drawn ?? true;
    if (!drawn && !gpu.gpuReadyOutsideFrame && !await _awaitGpuReady()) {
      return null;
    }

    final pipelineInfo = _passPipelines[PassType.sound];
    final quadView = _quadVertexView;
    if (pipelineInfo == null || quadView == null) return null;

    gpu.Texture? soundTex;
    final waitForBuilds = Stopwatch();
    while (soundTex == null) {
      final defer =
          _defersPipelineBuilds &&
          !pipelineInfo.drawn &&
          waitForBuilds.elapsed < _kPipelineBuildTimeout;
      soundTex = _recordSoundChunk(
        soundPass: soundPass,
        pipelineInfo: pipelineInfo,
        blockOffset: blockOffset,
        sampleRate: sampleRate,
        blockSample: blockSample,
        width: width,
        height: height,
        uniforms: uniforms,
        commonCode: commonCode,
        deferBuild: defer,
      );
      if (soundTex != null) break;
      // Anything but a pipeline still building is an error, reported already.
      if (!_soundPipelinePending) return null;
      waitForBuilds.start();
      await _whenPipelinesBuilt();
      // A sound compiled meanwhile has a chunk of its own to render.
      if (_isDisposed ||
          !identical(_passPipelines[PassType.sound], pipelineInfo)) {
        return null;
      }
    }

    return extractSoundPassPcmBytes(soundTex, width, height);
  }

  /// Set by [_recordSoundChunk] when the draw was put off because the sound's
  /// pipeline is still building ([gpu.PipelinePending]).
  bool _soundPipelinePending = false;

  /// Records and submits one sound chunk into the sound texture, and returns
  /// it, or null when the chunk could not be drawn.
  ///
  /// With [deferBuild], an unbuilt pipeline is built off the frame: the chunk
  /// is not drawn, and [_soundPipelinePending] is set.
  gpu.Texture? _recordSoundChunk({
    required ShaderPass soundPass,
    required _PassPipeline pipelineInfo,
    required double blockOffset,
    required double sampleRate,
    required int? blockSample,
    required int width,
    required int height,
    required CommonUniforms? uniforms,
    required String? commonCode,
    required bool deferBuild,
  }) {
    _soundPipelinePending = false;
    gpu.CommandBuffer? commandBuffer;
    try {
      var texture = _soundTexture;
      if (texture == null ||
          texture.width != width ||
          texture.height != height) {
        _releaseTexture(texture);
        texture = _soundTexture = gpu.gpuContext.createTexture(
          gpu.StorageMode.devicePrivate,
          width,
          height,
          format: _resolveSoundFormat(),
          enableRenderTargetUsage: true,
          enableShaderReadUsage: true,
        );
      }

      final fallbackTex = _getDefaultTexture();
      if (fallbackTex == null) return null;

      final hostBuffer = _soundUniformHostBuffer ??= gpu.gpuContext
          .createHostBuffer(
            blockLengthInBytes: _soundUniformBlockLengthInBytes,
          );
      hostBuffer.reset();

      // FrameInfo uniform buffer with time = blockOffset (#define iBlockOffset iTime)
      // and sampleRate = sampleRate
      final scratch = _soundUniforms;
      scratch.pack(
        width: width.toDouble(),
        height: height.toDouble(),
        time: blockOffset,
        timeDelta: uniforms?.timeDelta ?? 0.01666,
        frameRate: uniforms?.frameRate ?? 60.0,
        frame: uniforms?.frame ?? 0,
        mouse: uniforms?.mouse ?? const Offset4(0, 0, 0, 0),
        date: uniforms?.date ?? DateTime.now(),
        sampleRate: sampleRate,
        blockSample: blockSample ?? (blockOffset * sampleRate).round(),
        customData: uniforms?.customData,
      );
      _soundViewport
        ..width = width
        ..height = height;

      // The buffers are sampled as the last finished frame left them.
      final soundCommands = commandBuffer = gpu.gpuContext
          .createCommandBuffer();
      if (deferBuild) gpu.deferUnbuiltPipelines = true;
      try {
        _recordPass(
          commandBuffer: soundCommands,
          target: texture,
          viewport: _soundViewport,
          hostBuffer: hostBuffer,
          scratch: scratch,
          info: pipelineInfo,
          pass: soundPass,
          selfBufferIndex: _noBuffer,
          fallback: fallbackTex,
          commonCode: commonCode,
          defaultResolutions: uniforms?.channelResolution,
          fullScreenQuad: true,
        );
      } finally {
        if (deferBuild) gpu.deferUnbuiltPipelines = false;
      }
      soundCommands.submit();
      commandBuffer = null;
      _lastSoundError = null;
      return texture;
    } catch (e) {
      if (commandBuffer != null) {
        try {
          gpu.discardCommandBuffer(commandBuffer);
        } catch (_) {}
      }
      if (e is gpu.PipelinePending) {
        _soundPipelinePending = true;
        return null;
      }
      final message = 'Error rendering sound pass: $e';
      if (message != _lastSoundError) {
        _lastSoundError = message;
        debugPrint(message);
      }
      return null;
    } finally {
      for (int i = 0; i < 4; i++) {
        _channelTexturesScratch[i] = null;
      }
    }
  }

  void dispose() {
    _isDisposed = true;
    _isGpuAvailable = false;
    _clearPingPongBuffers();
    _imageSurface = null;
    clearTextureChannels();
    _passPipelines.clear();
    _releaseTexture(_soundTexture);
    _releaseTexture(_audioTexture);
    _releaseTexture(_keyboardTexture);
    _releaseTexture(_defaultTexture);
    _soundTexture = null;
    _audioTexture = null;
    _audioTextureSource = null;
    _audioTextureActive = false;
    _keyboardTexture = null;
    _keyboardTextureActive = false;
    _defaultTexture = null;
    for (final entry in _passVertexBuffers.values) {
      _releaseBuffer(entry.buffer);
    }
    _passVertexBuffers.clear();
    _releaseBuffer(_quadVertexBuffer);
    _quadVertexBuffer = null;
    _quadVertexView = null;
    _uniformHostBuffer = null;
    _soundUniformHostBuffer = null;
  }
}

/// The `FrameInfo` uniform block of one pass, laid out as std140 and written
/// through typed views, so packing it allocates nothing.
///
/// | bytes | member |
/// |---|---|
/// | 0 | `vec3 iResolution` |
/// | 12 | `float iTime` |
/// | 16 | `float iTimeDelta` |
/// | 20 | `float iFrameRate` |
/// | 24 | `int iFrame` |
/// | 32 | `vec4 iMouse` |
/// | 48 | `vec4 iDate` |
/// | 64 | `float iSampleRate` |
/// | 68 | `float iBlockSampleLo`, sound passes only |
/// | 72 | `float iBlockSampleHi`, sound passes only |
/// | 80 | `vec3 iChannelResolution[4]`, 16 bytes apart |
/// | 144 | `vec4 iCustom[]` |
class _UniformScratch {
  final ByteData bytes = ByteData(CommonUniforms.totalUniformBufferSize);
  late final Float32List floats = bytes.buffer.asFloat32List();
  late final Int32List ints = bytes.buffer.asInt32List();

  /// Index, in floats, of `iChannelResolution[0]`.
  static const int channelResolutionIndex = 20;

  /// Index, in floats, of `iCustom[0]`.
  static const int customIndex = CommonUniforms.standardUniformsSizeBytes ~/ 4;

  /// Writes every member but `iChannelResolution`, which differs per pass.
  void pack({
    required double width,
    required double height,
    required double time,
    required double timeDelta,
    required double frameRate,
    required int frame,
    required Offset4 mouse,
    required DateTime date,
    required double sampleRate,
    required Float32List? customData,
    int blockSample = 0,
  }) {
    final f = floats;
    f[0] = width;
    f[1] = height;
    f[2] = 1.0; // pixel aspect ratio
    f[3] = time;
    f[4] = timeDelta;
    f[5] = frameRate;
    ints[6] = frame;
    ints[7] = 0;
    f[8] = mouse.x;
    f[9] = mouse.y;
    f[10] = mouse.z;
    f[11] = mouse.w;
    f[12] = date.year.toDouble();
    f[13] = (date.month - 1).toDouble();
    f[14] = date.day.toDouble();
    f[15] =
        date.hour * 3600.0 +
        date.minute * 60.0 +
        date.second.toDouble() +
        date.millisecond / 1000.0;
    f[16] = sampleRate;
    // First sample of a sound chunk, as two 16-bit halves: each is exact in a
    // float, where the whole index is not beyond 2^24.
    final (lo, hi) = ImpellerCompiler.blockSampleHalves(blockSample);
    f[17] = lo;
    f[18] = hi;

    // vec4 iCustom[...], sized by [CommonUniforms.maxCustomUniformSlots].
    final capacity = f.length - customIndex;
    if (customData == null) {
      f.fillRange(customIndex, f.length, 0.0);
    } else {
      final count = customData.length < capacity ? customData.length : capacity;
      f.setRange(customIndex, customIndex + count, customData);
    }
  }
}

/// What one shader stage of a pipeline takes from a pass, with the uniform
/// slots it was looked up under.
class _StageBindings {
  _StageBindings(this.shader);

  final gpu.Shader shader;

  /// Whether the stage is handed the `FrameInfo` block.
  bool bindsFrameInfo = false;
  gpu.UniformSlot? frameInfoSlot;

  /// The `iChannelN` samplers the stage's source mentions, as bit N.
  int channelMask = 0;

  final Map<String, gpu.UniformSlot> samplerSlots = {};

  /// Sampler names the stage does not declare.
  final Set<String> missingSamplers = {};

  void reset({required bool bindsFrameInfo, required int channelMask}) {
    this.bindsFrameInfo = bindsFrameInfo;
    this.channelMask = channelMask;
    frameInfoSlot = null;
    samplerSlots.clear();
    missingSamplers.clear();
    for (int i = 0; i < 4; i++) {
      if (channelMask & (1 << i) == 0) {
        missingSamplers.add(FlutterGpuRenderer._channelNames[i]);
      }
    }
  }
}

class _PassPipeline {
  _PassPipeline({
    required this.library,
    required this.pipeline,
    required gpu.Shader fragmentShader,
    required gpu.Shader vertexShader,
    this.code,
  }) : fragment = _StageBindings(fragmentShader),
       vertex = _StageBindings(vertexShader);

  final gpu.ShaderLibrary library;
  gpu.RenderPipeline pipeline;
  final _StageBindings fragment;
  final _StageBindings vertex;

  /// The source the pipeline was compiled from (Common tab included), when
  /// the caller gave it.
  final String? code;

  /// Set once the pipeline has drawn: the GPU has built it, and later draws
  /// find it built. Building it is the step that can block on Android's
  /// OpenGL ES backend while the app has no surface.
  bool drawn = false;

  bool _analyzed = false;
  String? _fragmentSource;
  String? _commonSource;
  String? _vertexSource;
  ShaderPassMode? _mode;

  /// Works out which uniforms and samplers [pass] feeds this pipeline. The
  /// sources are scanned once and again only when they change, never per
  /// frame.
  void analyze(ShaderPass pass, String? commonCode) {
    final fragmentSource = code ?? pass.code;
    final commonSource = code == null ? commonCode : null;
    final vertexSource = pass.vertexCode;
    final mode = pass.mode;
    if (_analyzed &&
        identical(fragmentSource, _fragmentSource) &&
        identical(commonSource, _commonSource) &&
        identical(vertexSource, _vertexSource) &&
        mode == _mode) {
      return;
    }
    _analyzed = true;
    _fragmentSource = fragmentSource;
    _commonSource = commonSource;
    _vertexSource = vertexSource;
    _mode = mode;

    final isCustom = mode == ShaderPassMode.custom;
    var fragmentChannels = ImpellerCompiler.channelUsageMask(fragmentSource);
    if (commonSource != null && commonSource.isNotEmpty) {
      fragmentChannels |= ImpellerCompiler.channelUsageMask(commonSource);
    }
    fragment.reset(
      bindsFrameInfo:
          !isCustom || ImpellerCompiler.shaderUsesFrameInfo(fragmentSource),
      channelMask: fragmentChannels,
    );
    vertex.reset(
      bindsFrameInfo:
          vertexSource == null ||
          !isCustom ||
          ImpellerCompiler.shaderUsesFrameInfo(vertexSource),
      channelMask: vertexSource == null
          ? 0
          : ImpellerCompiler.channelUsageMask(vertexSource),
    );
  }
}

class _PassVertexBuffer {
  _PassVertexBuffer(this.source, this.buffer)
    : view = gpu.BufferView(
        buffer,
        offsetInBytes: 0,
        lengthInBytes: buffer.sizeInBytes,
      );

  /// The list the buffer was filled from.
  final Float32List source;
  final gpu.DeviceBuffer buffer;
  final gpu.BufferView view;
}

/// The two textures a buffer pass alternates between: it reads last frame's
/// output from one while drawing this frame's into the other.
class _PingPongBuffer {
  _PingPongBuffer(this.readTexture, this.writeTexture);

  gpu.Texture readTexture;
  gpu.Texture writeTexture;

  void swap() {
    final previous = readTexture;
    readTexture = writeTexture;
    writeTexture = previous;
  }
}

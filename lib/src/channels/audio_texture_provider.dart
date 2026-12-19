import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    hide ChangeNotifier, Listenable, ValueListenable, ValueNotifier;
import 'package:flutter_recorder/flutter_recorder.dart' as rec;
import 'package:flutter_soloud/flutter_soloud.dart' as sl;
import 'package:listen/listen.dart' as listen;

import '../core/shader_types.dart';
import 'shader_channel.dart';

/// ShaderToy standard audio texture size: 512 columns x 2 rows.
/// Row 0 (y = 0 / 0.25): FFT frequency spectrum (512 bins, 0.0 to 1.0)
/// Row 1 (y = 1 / 0.75): Waveform amplitude (512 samples, 0.0 to 1.0)
const int kAudioTextureWidth = 512;
const int kAudioTextureHeight = 2;

/// Abstract base class for audio channels.
/// Implements [listen.ChangeNotifier] to dispatch updates when audio data changes.
abstract class AudioChannel extends ShaderChannel with listen.ChangeNotifier {
  AudioChannel({
    super.filter = ChannelFilter.linear,
    super.wrap = ChannelWrap.clamp,
    super.vflip = false,
  }) {
    // Initialize buffers with quiet defaults
    _initBuffers();
  }

  final Float32List _fftData = Float32List(kAudioTextureWidth);
  final Float32List _waveData = Float32List(kAudioTextureWidth);
  final Uint8List _pixelData = Uint8List(
    kAudioTextureWidth * kAudioTextureHeight * 4,
  );

  ui.Image? _cachedTextureImage;
  bool _textureDirty = true;
  int _dataVersion = 0;

  Float32List get fftData => _fftData;
  Float32List get waveData => _waveData;
  Uint8List get pixelData => _pixelData;

  /// Changes every time [pixelData] is rewritten, so a consumer can tell
  /// whether the texture it uploaded is still current.
  int get dataVersion => _dataVersion;

  @override
  ui.Size get resolution =>
      const ui.Size(kAudioTextureWidth + 0.0, kAudioTextureHeight + 0.0);

  bool get isPlaying;

  bool _audioDisposed = false;

  @override
  bool get isDisposed => _audioDisposed || super.isDisposed;

  ui.VoidCallback? _onAudioDataUpdated;

  /// Optional legacy callback for backwards compatibility; prefer [addListener].
  ui.VoidCallback? get onAudioDataUpdated => _onAudioDataUpdated;
  set onAudioDataUpdated(ui.VoidCallback? callback) {
    if (_onAudioDataUpdated != null) {
      removeListener(_onAudioDataUpdated!);
    }
    _onAudioDataUpdated = callback;
    if (_onAudioDataUpdated != null) {
      addListener(_onAudioDataUpdated!);
    }
  }

  void _initBuffers() {
    // Center waveform at 0.5 (silence)
    for (int i = 0; i < kAudioTextureWidth; i++) {
      _fftData[i] = 0.0;
      _waveData[i] = 0.5;
    }
    _updatePixelBytes();
  }

  /// Updates the 512x2 RGBA pixel byte buffer from FFT and Wave data.
  void _updatePixelBytes() {
    // Row 0: FFT frequency values
    for (int x = 0; x < kAudioTextureWidth; x++) {
      final val = (_fftData[x].clamp(0.0, 1.0) * 255.0).round();
      final idx = x * 4;
      _pixelData[idx] = val; // R
      _pixelData[idx + 1] = val; // G
      _pixelData[idx + 2] = val; // B
      _pixelData[idx + 3] = 255; // A
    }

    // Row 1: Waveform amplitude values
    final row1Offset = kAudioTextureWidth * 4;
    for (int x = 0; x < kAudioTextureWidth; x++) {
      final val = (_waveData[x].clamp(0.0, 1.0) * 255.0).round();
      final idx = row1Offset + x * 4;
      _pixelData[idx] = val; // R
      _pixelData[idx + 1] = val; // G
      _pixelData[idx + 2] = val; // B
      _pixelData[idx + 3] = 255; // A
    }

    _textureDirty = true;
    _dataVersion++;
  }

  /// Updates the FFT and Waveform data from incoming audio samples.
  void updateAudioData({Float32List? newFft, Float32List? newWave}) {
    if (newFft != null && newFft.isNotEmpty) {
      final step = newFft.length / kAudioTextureWidth;
      for (int i = 0; i < kAudioTextureWidth; i++) {
        final idx = (i * step).toInt().clamp(0, newFft.length - 1);
        _fftData[i] = newFft[idx].clamp(0.0, 1.0);
      }
    }

    if (newWave != null && newWave.isNotEmpty) {
      final step = newWave.length / kAudioTextureWidth;
      for (int i = 0; i < kAudioTextureWidth; i++) {
        final idx = (i * step).toInt().clamp(0, newWave.length - 1);
        final s = newWave[idx];
        // miniaudio / flutter_recorder wave samples are [-1.0, 1.0].
        // Audio texture stores waveform amplitude normalized to [0.0, 1.0], centered at 0.5.
        _waveData[i] = ((s + 1.0) * 0.5).clamp(0.0, 1.0);
      }
    }

    _updatePixelBytes();
    if (!isDisposed) {
      notifyListeners();
    }
  }

  /// Converts the 512x2 pixel buffer to a ui.Image for sampling.
  Future<ui.Image> toUiImage() async {
    if (_cachedTextureImage != null && !_textureDirty) {
      return _cachedTextureImage!;
    }

    final completer = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      _pixelData,
      kAudioTextureWidth,
      kAudioTextureHeight,
      ui.PixelFormat.rgba8888,
      (image) {
        _cachedTextureImage?.dispose();
        _cachedTextureImage = image;
        _textureDirty = false;
        completer.complete(image);
      },
    );
    return completer.future;
  }

  @override
  void dispose() {
    if (_audioDisposed) return;
    _audioDisposed = true;
    _cachedTextureImage?.dispose();
    _cachedTextureImage = null;
    super.dispose();
  }
}

/// Audio channel backed by `flutter_soloud` for playing music files and generating FFT/Waveform textures.
///
/// The track plays through a mixing bus of its own, and the FFT and waveform
/// are read from that bus. The texture therefore shows this track only, not
/// whatever else the app or a Sound pass plays through SoLoud, and the
/// engine's own visualization settings are left alone.
///
/// One track plays at a time: loading the audio of a channel releases the
/// audio of the channels loaded before it. Nothing else of the app's SoLoud
/// engine is touched (its other sounds, its global filters).
class SoLoudAudioChannel extends AudioChannel {
  SoLoudAudioChannel({
    String? src,
    String? audioPath,
    this.audioName = 'Music Track',
    this.loadMode = sl.LoadMode.memory,
    this.fftSmoothing = 0.4,
    this.fftAttack,
    super.filter = ChannelFilter.linear,
    super.wrap = ChannelWrap.clamp,
    super.vflip = false,
  }) : src = src ?? audioPath;

  /// Source URI, file path, or Flutter asset path.
  final String? src;

  /// Backwards compatibility getter.
  String? get audioPath => src;
  final String audioName;

  /// How the track is loaded. [sl.LoadMode.memory] decodes it whole up
  /// front. [sl.LoadMode.disk] keeps the compressed bytes and decodes while
  /// playing, which starts sooner and takes far less memory for a long track,
  /// on the web as well since flutter_soloud 5.5.1.
  final sl.LoadMode loadMode;

  /// How much a falling FFT bin is smoothed over time: 0.0 follows the audio
  /// at once, 1.0 never moves.
  final double fftSmoothing;

  /// How much a rising FFT bin is smoothed. Left null it equals
  /// [fftSmoothing], the symmetric smoothing of the Web Audio `AnalyserNode`
  /// that ShaderToy shaders are written against. `0.0` makes a beat show the
  /// moment it sounds and sink back at [fftSmoothing].
  ///
  /// The smoothing is a setting of the SoLoud engine, shared by everything
  /// that visualizes through it.
  final double? fftAttack;

  /// The channels whose audio is loaded. See the class comment.
  static final Set<SoLoudAudioChannel> _loadedChannels = {};

  sl.SoundHandle? _soundHandle;
  sl.AudioSource? _audioSource;
  sl.Bus? _bus;
  StreamSubscription<sl.AudioVisualizationData>? _vizSubscription;
  bool _isPlaying = false;
  double _playbackTime = 0.0;
  int _initGeneration = 0;

  @override
  ChannelType get type => ChannelType.audio;

  @override
  bool get isPlaying => _isPlaying;

  /// Whether the channel holds a track, playing or paused. One track plays
  /// at a time, so a channel whose track another channel has taken over
  /// holds none.
  bool get hasTrack => _audioSource != null;

  @override
  double get time => _playbackTime;

  void _onVisualizationData(sl.AudioVisualizationData data) {
    final newFft =
        data.fftData ?? (data.fft.isNotEmpty ? data.fft.first : null);
    final newWave =
        data.waveData ?? (data.wave.isNotEmpty ? data.wave.first : null);
    updateAudioData(newFft: newFft, newWave: newWave);
  }

  /// Starts feeding the texture: from a bus of this channel's own when it
  /// has a track to play through it ([ownBus]), from the engine output
  /// otherwise, which is everything SoLoud plays.
  void _startVisualization(sl.SoLoud soloud, {required bool ownBus}) {
    _vizSubscription?.cancel();
    _vizSubscription = null;
    if (ownBus) {
      try {
        final bus = soloud.createMixingBus(name: 'shader_fun.audio');
        _bus = bus;
        bus.playOnEngine();
        bus.setVisualizationEnabled(
          true,
          windowSize: kAudioTextureWidth,
          kind: sl.VisualizationKind.waveAndFft,
          channel: sl.VisualizationChannel.merged,
        );
        _vizSubscription = bus.audioVisualizationEvents.listen(
          _onVisualizationData,
        );
      } catch (e) {
        debugPrint(
          '[SoLoudAudioChannel] No mixing bus ($e); visualizing the engine '
          'output instead.',
        );
        _disposeBus();
      }
    }
    if (_bus == null) {
      soloud.setVisualizationEnabled(
        true,
        windowSize: kAudioTextureWidth,
        kind: sl.VisualizationKind.waveAndFft,
        channel: sl.VisualizationChannel.merged,
      );
      _vizSubscription = soloud.audioVisualizationEvents.listen(
        _onVisualizationData,
      );
    }
    soloud.setFftSmoothing(fftSmoothing, attack: fftAttack ?? fftSmoothing);
  }

  void _disposeBus() {
    final bus = _bus;
    _bus = null;
    if (bus == null) return;
    try {
      bus.dispose().ignore();
    } catch (_) {}
  }

  /// Stops this channel's track and frees its source and bus. A playing
  /// track fades out over [kSoLoudFade] first. The channel stays usable:
  /// [initAudio] or [resume] load the track again.
  Future<void> releaseAudio() async {
    _initGeneration++;
    _loadedChannels.remove(this);
    await _vizSubscription?.cancel();
    _vizSubscription = null;
    final soloud = sl.SoLoud.instance;
    final handle = _soundHandle;
    final source = _audioSource;
    _soundHandle = null;
    _audioSource = null;
    _isPlaying = false;
    if (soloud.isInitialized) {
      if (handle != null) {
        try {
          await soloud.stop(handle, fadeOut: kSoLoudFade);
        } catch (_) {}
      }
      if (source != null) {
        try {
          await soloud.disposeSource(source);
        } catch (_) {}
      }
    }
    _disposeBus();
  }

  /// Releases the audio of every channel that has some loaded. Called when a
  /// project is replaced, whose channels are not disposed with it.
  static Future<void> releaseAllAudio() async {
    for (final channel in _loadedChannels.toList()) {
      await channel.releaseAudio();
    }
  }

  /// Initializes flutter_soloud visualization and audio playback.
  /// Supports network URLs (`http://`, `https://`), local files (`file://`, `/`), and assets.
  ///
  /// The track fades in over [kSoLoudFade] as it starts. With [paused] it
  /// waits paused, and fades in when it is resumed.
  Future<void> initAudio({
    String? assetPath,
    String? src,
    bool paused = false,
  }) async {
    final generation = ++_initGeneration;
    try {
      final soloud = sl.SoLoud.instance;
      if (!soloud.isInitialized) {
        await soloud.init(renderAheadFrames: kSoLoudRenderAheadFrames);
      }

      final targetPath = src ?? assetPath ?? this.src;
      if (targetPath == null || targetPath.isEmpty) {
        // No track of its own: the channel shows what the app plays.
        if (generation == _initGeneration && _vizSubscription == null) {
          _startVisualization(soloud, ownBus: false);
        }
        return;
      }

      // One track at a time: the channels loaded so far give theirs up, and
      // so does this one before loading again.
      for (final channel in _loadedChannels.toList()) {
        await channel.releaseAudio();
      }
      await releaseAudio();
      final loadGeneration = ++_initGeneration;
      if (isDisposed) return;

      final sl.AudioSource source;
      if (targetPath.startsWith('http://') ||
          targetPath.startsWith('https://')) {
        source = await soloud.loadUrl(targetPath, mode: loadMode);
      } else if (targetPath.startsWith('file://') ||
          targetPath.startsWith('/') ||
          RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(targetPath)) {
        final clean = targetPath.startsWith('file://')
            ? Uri.parse(targetPath).toFilePath()
            : targetPath;
        source = await soloud.loadFile(clean, mode: loadMode);
      } else {
        var assetToLoad = targetPath;
        if (!assetToLoad.startsWith('assets/') &&
            !assetToLoad.startsWith('packages/') &&
            !assetToLoad.contains('/')) {
          assetToLoad = 'assets/audio/$assetToLoad';
        }
        source = await soloud.loadAsset(assetToLoad, mode: loadMode);
      }

      // Superseded while loading: another load, a release or a dispose.
      if (loadGeneration != _initGeneration || isDisposed) {
        try {
          await soloud.disposeSource(source);
        } catch (_) {}
        return;
      }

      _audioSource = source;
      _loadedChannels.add(this);
      _startVisualization(soloud, ownBus: true);
      final bus = _bus;
      _soundHandle = bus != null
          ? bus.play(source, looping: true, paused: paused, fadeIn: kSoLoudFade)
          : soloud.play(
              source,
              looping: true,
              paused: paused,
              fadeIn: kSoLoudFade,
            );
      _isPlaying = !paused;
    } catch (e) {
      // Fallback to synthetic waves if audio device is unavailable
      debugPrint('[SoLoudAudioChannel] initAudio failed: $e');
      _isPlaying = false;
    }
  }

  void updatePlaybackTime(double dt) {
    if (_isPlaying) {
      _playbackTime += dt;
    }
  }

  /// Pauses the track. It fades out over [kSoLoudFade].
  Future<void> pause() async {
    if (_soundHandle != null && _isPlaying) {
      try {
        sl.SoLoud.instance.setPause(_soundHandle!, true, fade: kSoLoudFade);
      } catch (_) {}
      _isPlaying = false;
    }
  }

  /// Resumes the track, or loads it again after [releaseAudio]. It fades in
  /// over [kSoLoudFade].
  Future<void> resume() async {
    if (_soundHandle != null && !_isPlaying) {
      try {
        sl.SoLoud.instance.setPause(_soundHandle!, false, fade: kSoLoudFade);
      } catch (_) {}
      _isPlaying = true;
    } else if (_soundHandle == null && src != null && src!.isNotEmpty) {
      await initAudio(src: src);
    }
  }

  /// Moves the track to [position]. A playing track fades out, moves and
  /// fades in again, each fade over [kSoLoudFade]; the future completes once
  /// it has moved.
  Future<void> seek(Duration position) async {
    final handle = _soundHandle;
    if (handle != null) {
      _playbackTime = position.inMilliseconds / 1000.0;
      try {
        await sl.SoLoud.instance.seek(handle, position, fade: kSoLoudFade);
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    if (isDisposed) return;
    // The engine's own visualization, when this channel fell back to it, is
    // left enabled: it may be the app's.
    unawaited(releaseAudio());
    super.dispose();
  }
}

/// Audio channel backed by `flutter_recorder` for live microphone FFT/Waveform textures.
class MicAudioChannel extends AudioChannel {
  MicAudioChannel({
    this.name = 'Microphone',
    this.micGain = 2.5,
    this.fftSmoothing = 0.4,
    this.fftAttack,
    super.filter = ChannelFilter.linear,
    super.wrap = ChannelWrap.clamp,
    super.vflip = false,
  });

  @override
  final String name;
  final double micGain;

  /// How much a falling FFT bin is smoothed over time: 0.0 follows the audio
  /// at once, 1.0 never moves.
  final double fftSmoothing;

  /// How much a rising FFT bin is smoothed. Left null it equals
  /// [fftSmoothing], the symmetric smoothing of the Web Audio `AnalyserNode`
  /// that ShaderToy shaders are written against. `0.0` makes a sound show
  /// the moment it is captured and sink back at [fftSmoothing].
  ///
  /// The smoothing is a setting of the recorder, shared by everything that
  /// visualizes through it.
  final double? fftAttack;
  StreamSubscription<rec.AudioVisualizationData>? _vizSubscription;
  bool _isRecording = false;

  // Scratch for the gain applied to each visualization packet.
  Float32List _boostedFft = Float32List(0);
  Float32List _boostedWave = Float32List(0);

  @override
  ChannelType get type => ChannelType.mic;

  @override
  bool get isPlaying => _isRecording;

  /// Initializes microphone capture.
  Future<void> initMicrophone() => startListening();

  /// Initializes flutter_recorder and starts microphone capture for visualization.
  Future<void> startListening() async {
    try {
      final recorder = rec.Recorder.instance;
      if (!recorder.isInitialized) {
        await recorder.init(
          format: rec.PCMFormat.f32le,
          sampleRate: 44100,
          channels: rec.RecorderChannels.mono,
        );
      }

      if (!recorder.isStarted) {
        recorder.start();
      }

      recorder.setVisualizationEnabled(
        true,
        windowSize: kAudioTextureWidth,
        kind: rec.VisualizationKind.waveAndFft,
        channel: rec.VisualizationChannel.merged,
      );
      recorder.setFftSmoothing(fftSmoothing, attack: fftAttack ?? fftSmoothing);

      _vizSubscription?.cancel();
      _vizSubscription = recorder.audioVisualizationEvents.listen(
        (data) {
          final rawFft =
              data.fftData ?? (data.fft.isNotEmpty ? data.fft.first : null);
          final rawWave =
              data.waveData ?? (data.wave.isNotEmpty ? data.wave.first : null);

          Float32List? boostedFft;
          if (rawFft != null) {
            if (_boostedFft.length != rawFft.length) {
              _boostedFft = Float32List(rawFft.length);
            }
            boostedFft = _boostedFft;
            for (int i = 0; i < rawFft.length; i++) {
              boostedFft[i] = (rawFft[i] * micGain).clamp(0.0, 1.0);
            }
          }

          Float32List? boostedWave;
          if (rawWave != null) {
            if (_boostedWave.length != rawWave.length) {
              _boostedWave = Float32List(rawWave.length);
            }
            boostedWave = _boostedWave;
            for (int i = 0; i < rawWave.length; i++) {
              boostedWave[i] = (rawWave[i] * micGain).clamp(-1.0, 1.0);
            }
          }

          updateAudioData(newFft: boostedFft, newWave: boostedWave);
        },
        onError: (e) {
          debugPrint('[MicAudioChannel] Error in visualization stream: $e');
        },
      );
      _isRecording = true;
      debugPrint(
        '[MicAudioChannel] Live microphone capture started successfully',
      );
    } catch (e, st) {
      debugPrint('[MicAudioChannel] startListening failed: $e\n$st');
      _isRecording = false;
    }
  }

  Future<void> stopListening() async {
    _vizSubscription?.cancel();
    _vizSubscription = null;
    try {
      final recorder = rec.Recorder.instance;
      if (_isRecording || recorder.isStarted) {
        recorder.stop();
      }
    } catch (e) {
      debugPrint('[MicAudioChannel] stopListening error: $e');
    } finally {
      _isRecording = false;
    }
  }

  @override
  void dispose() {
    if (isDisposed) return;
    stopListening();
    super.dispose();
  }
}

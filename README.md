# Shader Fun

A high-performance Flutter package for running, writing, and experimenting with **Shadertoy GLSL** shaders across mobile, desktop, and web.

`shader_fun` brings the rich ecosystem of [Shadertoy](https://www.shadertoy.com) to Flutter: full-screen quad rendering, all classic Shadertoy uniform variables, multi-pass ping-pong buffers, and rich channel inputs including 2D textures, audio playback, microphone frequency visualizers, buffer loops, and keyboard interaction.

This package is an evolution of [shader_buffers](https://pub.dev/packages/shader_buffers) and makes use of [flutter_gpu](https://api.flutter.dev/flutter/flutter_gpu/), [flutter_scene](https://pub.dev/packages/flutter_scene), [flutter_soloud](https://pub.dev/packages/flutter_soloud), and [flutter_recorder](https://pub.dev/packages/flutter_recorder).

---
<img width="406" height="720" alt="Clip 3" src="https://github.com/user-attachments/assets/bfee07b5-c837-400e-a166-cecccc6d6998" />
<img width="406" height="720" alt="Clip 4" src="https://github.com/user-attachments/assets/c7b259e9-43fb-467b-9679-22ce7f951a86" />
<img width="690" height="720" alt="widgets" src="https://github.com/user-attachments/assets/1eb20bb8-b2bb-42e6-b54d-4cc26061b465" />

---

## Features

- **Interactive Viewport (`ShaderViewport`)**:
  - Embedded Flutter widget that renders shaders with GPU acceleration.
  - Interactive pointer/touch input handling for `iMouse` (drag, click, hold).
  - Built-in on-screen playback control toolbar (Play, Pause, Stop, Rewind, Step forward, FPS monitor, Resolution scaling, and Fullscreen toggle).
  - Clean error surfacing: compiler syntax errors are displayed directly in the viewport.
- **Cross-Platform Support**:
  - **macOS** (Metal)
  - **iOS** (Metal)
  - **Android** (Vulkan)
  - **Linux** (Vulkan)
  - **Windows** (Vulkan)
  - **Web** (WebGL2 via JavaScript & WebAssembly / WASM)
- **All Standard Shadertoy Uniforms Supported**:
  - `vec3 iResolution`: Viewport resolution in pixels (width, height, aspect ratio).
  - `float iTime`: Playback time in seconds.
  - `float iTimeDelta`: Render time between consecutive frames in seconds.
  - `float iFrameRate`: Moving average of frames per second.
  - `int iFrame`: Current animation frame count.
  - `vec4 iMouse`: Mouse coordinates: `xy` = current drag position, `zw` = click position and button state.
  - `vec4 iDate`: Current system date and time (`year`, `month`, `day`, `seconds_of_day`).
  - `float iSampleRate`: Audio playback sample rate (typically 44100 Hz).
  - `vec3 iChannelResolution[4]`: Resolution of each bound input channel.
- **Multi-Pass Pipelines & Ping-Pong Buffers**:
  - Full support for multi-stage rendering: `Common`, `Buffer A`, `Buffer B`, `Buffer C`, `Buffer D`, `Image`, and `Sound` (`PassType.sound`) passes.
  - Automatic double-buffering (ping-pong) enabling self-referential feedback loops (e.g. fluid simulations, game of life, physics simulations, iterative raymarching, smoke & erosion).
  - Upstream buffer passes can be piped into any downstream pass channel, including real-time procedural & reactive **GPU Sound passes** driven via `flutter_soloud`.
- **Dynamic Channel Types (`iChannel0` .. `iChannel3`)**:
  - **Live Interactive Widgets (`WidgetChannel`)**: Rasterize any Flutter widget subtree into a live GPU texture (`sampler2D`) on every frame with zero frame delay. Supports full bidirectional gestures (taps, drags, mouse scrolls, keyboard typing in `TextField`s). Offers `autoRender = true` (automatic placement via horizontal and vertical percentiles) and `autoRender = false` (raw sampling for custom GLSL effects, distortions, and page transitions).
  - **2D Textures**: Load PNG/JPEG images from assets or files with configurable filter options (nearest, linear, mipmap), address modes (clamp, repeat, mirror), and vertical flip (`vflip`).
  - **Audio Files**: Stream local audio files or assets via `flutter_soloud`, providing real-time 512x2 audio textures (row 0: FFT frequency spectrum, row 1: time-domain waveform).
  - **Microphone Audio**: Capture live microphone input via `flutter_recorder` and feed real-time voice/music spectrum and waveform data into the shader.
  - **Buffer Channels**: Connect another pass's output as an input texture.
  - **Keyboard**: 256-key ASCII state texture (row 0: is-down, row 1: toggle state, row 2: key-press pulse).
- **Shader Compilation**:
  - **Desktop (macOS, Linux, Windows)**: Compiles GLSL on the fly using Flutter's offline `impellerc` compiler.
  - **Mobile (iOS, Android)**: Pre-compiles shaders on the host at build time via a mobile-only Dart build hook (`package:shader_fun/build_hooks.dart`) into `flutter_scene_generated/*.shaderbundle` and loads them from assets at runtime without requiring `impellerc` on the device.
  - **Web**: Uses an in-memory FlatBuffer bundle builder and compiles GLSL ES 3.00 directly in the browser via WebGL2, returning syntax errors with accurate user line numbers.
- **Custom Vertex & Fragment Shaders (`ShaderPassMode.custom`)**:
  - Direct control over the vertex stage (`vertexCode`) and fragment stage (`code`) with standard `void main()`.
  - Custom vertex geometries via `customVertices` (`Float32List`) and `vertexCount` (e.g. triangles, polygons, or meshes).
  - Layer custom animated geometry over ShaderToy passes, texture-map ShaderToy procedural animations onto custom meshes, or deform live interactive `WidgetChannel`s.
- **JSON Import / Export**:
  - Directly load/save projects in `.json` format, preserving passes, channel bindings, and metadata.

---

## Getting Started

Add `shader_fun` to your `pubspec.yaml`:

```yaml
dependencies:
  shader_fun: ^0.1.0
```

### Mobile Setup (iOS & Android Build Hook)

On iOS and Android devices, `impellerc` cannot be invoked at runtime. To pre-compile your app's shaders at build time on the host machine (only executed when building for `ios` or `android`):

1. Add `hooks: ^2.0.0` under `dev_dependencies` and register `flutter_scene_generated/` under `flutter: assets:` in your `pubspec.yaml`:

```yaml
dev_dependencies:
  hooks: ^2.0.0

flutter:
  assets:
    - flutter_scene_generated/
```

2. Add `hook/build.dart` to your app:

```dart
import 'package:hooks/hooks.dart';
import 'package:shader_fun/build_hooks.dart';

void main(List<String> args) async {
  await build(args, (input, output) async {
    await buildShaderFunBundles(buildInput: input, buildOutput: output);
  });
}
```

At build time for mobile targets, `buildShaderFunBundles` discovers shaders in `shaders/`, `assets/`, default starter passes, and inline shaders in `lib/**/*.dart`, compiles them into `flutter_scene_generated/sf_<hash>.shaderbundle`, and lets `shader_fun` load them directly via `rootBundle` at runtime.

### Web Setup

`shader_fun` uses **WebAssembly** and WebGL2 on the web (or WebGPU, see below). Audio playback and microphone capture require helper scripts in your `web/index.html`.

In your `web/index.html`, add the following scripts before `flutter_bootstrap.js`:

```html
<!DOCTYPE html>
<html>
<head>
  ...
</head>
<body>
  <!-- Helper loaders for flutter_soloud and flutter_recorder WebAssembly modules -->
  <script src="assets/packages/flutter_soloud/web/init_soloud.js" defer></script>
  <script src="assets/packages/flutter_recorder/web/init_recorder_module.dart.js" defer></script>

  <script src="flutter_bootstrap.js" async></script>
</body>
</html>
```

> [!NOTE]
> If your web app uses multi-threaded WebAssembly (e.g., advanced SoLoud filters or background audio processing), make sure your web server sends the following Cross-Origin Isolation headers:
> ```http
> Cross-Origin-Opener-Policy: same-origin
> Cross-Origin-Embedder-Policy: require-corp
> ```

#### WebGPU (opt-in)

With flutter_scene 0.25 the web build can draw through **WebGPU** instead of WebGL2:

```sh
flutter run -d chrome --dart-define=flutter_scene.webgpu=true
```

WebGPU runs WGSL, and the browser has no GLSL compiler to produce it, so on this backend a shader has to be known when the app is built. The build hook translates every shader it finds (the same ones it pre-compiles for mobile: JSON projects under `shaders/` and `assets/`, the starter passes, and `ShaderPass` sources in `lib/**/*.dart`) once the app's `pubspec.yaml` asks for it:

```yaml
hooks:
  user_defines:
    my_app: # your app's package name
      flutter_scene_webgpu: true
```

This needs the `hook/build.dart` and the `flutter_scene_generated/` asset entry of the mobile setup above. Each shader gets a `flutter_scene_generated/sf_<hash>.shaderbundle.wgsl.json`; the first such build downloads flutter_scene's pinned `flutter_scene_tint` translator into `.dart_tool/`.

What follows from that:

- GLSL written or edited while the app runs (a live editor) cannot compile on WebGPU: `compile` reports it as an error. Such apps belong on the WebGL2 build, which stays the default.
- A shader that the translator cannot take does not fail the build. The reason is reported in place of the image when that shader is loaded.
- Without the `--dart-define` nothing changes: the app draws through WebGL2 and compiles GLSL in the browser.

### Microphone Permissions (for Live Audio Inputs)

If you use microphone channels (`MicAudioChannel`) to drive audio-reactive visualizers, configure platform permissions:

- **macOS**:
  - Add `NSMicrophoneUsageDescription` to `macos/Runner/Info.plist`.
  - Enable audio recording in `macos/Runner/DebugProfile.entitlements` and `Release.entitlements`:
    ```xml
    <key>com.apple.security.device.audio-input</key>
    <true/>
    ```
- **iOS**:
  - Add `NSMicrophoneUsageDescription` to `ios/Runner/Info.plist`.
- **Android**:
  - Add `<uses-permission android:name="android.permission.RECORD_AUDIO" />` to `android/app/src/main/AndroidManifest.xml`.

---

## Usage

### 1. Minimal Example

Below is a complete, minimal Flutter app rendering a classic Shadertoy rainbow plasma shader:

```dart
import 'package:material_ui/material_ui.dart';
import 'package:shader_fun/shader_fun.dart';

void main() {
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return const MaterialApp(
      home: ShaderScreen(),
    );
  }
}

class ShaderScreen extends StatefulWidget {
  const ShaderScreen({super.key});

  @override
  State<ShaderScreen> createState() => _ShaderScreenState();
}

class _ShaderScreenState extends State<ShaderScreen> {
  late final ShaderController _controller;

  @override
  void initState() {
    super.initState();
    _controller = ShaderController();

    // Compile and run a basic Shadertoy GLSL fragment shader:
    _controller.compilePass(
      null, // null targets the default 'Image' presentation pass
      codeOverride: '''
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    // Normalized coordinates from 0.0 to 1.0
    vec2 uv = fragCoord / iResolution.xy;

    // Time-varying rainbow colors
    vec3 col = 0.5 + 0.5 * cos(iTime + uv.xyx + vec3(0.0, 2.0, 4.0));

    fragColor = vec4(col, 1.0);
}
''',
    ).then((_) => _controller.play());
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Center(
        child: AspectRatio(
          aspectRatio: 16 / 9,
          child: ShaderViewport(
            controller: _controller,
            showControls: true, // Shows play/pause toolbar overlay
          ),
        ),
      ),
    );
  }
}
```

### 2. Loading a Project from JSON

You can save any shader project to a `.json` file and load it directly:

```dart
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:shader_fun/shader_fun.dart';

Future<void> loadShaderJson(ShaderController controller, String assetPath) async {
  final jsonString = await rootBundle.loadString(assetPath);
  final project = ShaderProject.fromJson(jsonDecode(jsonString));

  await controller.loadProject(project);
  controller.play();
}
```

### 3. Binding Channels (`iChannel0` .. `iChannel3`)

Each pass supports up to 4 input channels:

```dart
final pass = project.imagePass!;

// 1. Static 2D Texture Image
pass.setChannel(0, TextureChannel(
  src: 'assets/textures/wood.png',
  vflip: true, // Flips vertically to match texture coordinate conventions
  filter: ChannelFilter.linear,
  wrap: ChannelWrap.repeat,
));

// 2. Audio File (Frequency & Waveform Spectrum)
pass.setChannel(1, SoLoudAudioChannel(
  src: 'assets/audio/synth.mp3',
));

// 3. Live Microphone Input
pass.setChannel(2, MicAudioChannel());

// 4. Ping-Pong Buffer Loop (reads previous frame of Buffer A)
pass.setChannel(3, BufferChannel(
  bufferIndex: 0, // 0 = Buffer A, 1 = Buffer B, ...
));

// 5. Live Interactive Flutter Widget
pass.setChannel(0, WidgetChannel(
  width: 500,
  height: 380,
  pixelRatio: 2.0,
  autoRender: true, // Automatically bounds widget within percentiles
  horizontalPercentile: (0.1, 0.9), // Normalized coordinates [0.0, 1.0]
  verticalPercentile: (0.05, 0.95),
  interactive: true, // Forwards taps, drags, mouse wheel, and keyboard
  child: MyInteractiveWidget(),
));

await controller.loadProject(project);
```

In your GLSL code:

```glsl
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    vec2 uv = fragCoord / iResolution.xy;

    // Sample 2D image texture or live Flutter widget from iChannel0:
    vec4 imageColor = texture(iChannel0, uv);

    // Sample audio spectrum from iChannel1 (x: frequency, y: 0.25 = FFT, 0.75 = Waveform):
    float frequency = texture(iChannel1, vec2(uv.x, 0.25)).r;
    float waveform  = texture(iChannel1, vec2(uv.x, 0.75)).r;

    fragColor = imageColor * (frequency + waveform);
}
```

### 4. Custom Uniforms (`setUniform`)

You can declare custom GLSL uniforms in your shaders and update them dynamically from Dart with **zero recompilation overhead**—perfect for 60/120 FPS animations, page transitions, sliders, and interactive UI state:

1. **Declare uniforms in your shader** using standard GLSL syntax:
```glsl
uniform float progress;
uniform vec2 focusPoint;
uniform vec4 glowColor;

void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    vec2 uv = fragCoord / iResolution.xy;
    vec4 scene = texture(iChannel0, uv);
    fragColor = mix(scene, glowColor, progress);
}
```

2. **Set uniform values dynamically via `ShaderController`**:
```dart
// Supports double/num (float/int), Offset/Size (vec2), Color (vec4), and List<num>:
controller.setUniform('progress', animation.value);
controller.setUniform('focusPoint', const Offset(0.5, 0.5));
controller.setUniform('glowColor', Colors.cyanAccent);
```

- **Zero recompilation**: Updates the GPU uniform buffer directly every frame without recompiling the shader bundle.
- **Auto-repaint**: If playback is paused, calling `controller.setUniform(...)` automatically renders a single frame so changes are reflected on screen immediately.
- **Cross-platform**: Supported seamlessly across native Impeller (macOS, iOS, Android) and WebGL2 (Web).

#### Capacity & GPU Memory Pagination

- **Default Capacity**: By default, `CommonUniforms.maxCustomUniformSlots = 16` generic `vec4` registers (64 floats = 256 bytes) are reserved for custom uniforms.
- **Hardware Alignment & Pagination**: Sizing the custom uniform space to 256 bytes aligns with standard GPU driver suballocation pagination (for example, `minUniformBufferOffsetAlignment` on Vulkan and Metal is typically 256 bytes). Even allocating a single 4-byte float still consumes a 256B/4KB physical page in GPU VRAM.
- **Single-Step Scaling**: If your project requires more custom uniforms, updating `CommonUniforms.maxCustomUniformSlots` (e.g. to `32` or `64`) is the **only step required**. All GLSL wrappers, native Impeller buffers, WebGL reflection structs, and `CommonUniforms.totalUniformBufferSize` dynamically scale together automatically without any code changes across renderers or compilers.

### 5. Custom Vertex & Fragment Shaders (`ShaderPassMode.custom`)

By default, every pass operates in `ShaderPassMode.shaderToy`, running a standard full-screen quad vertex shader and expecting a `mainImage(out vec4 fragColor, in vec2 fragCoord)` entry point.

When you need direct vertex-stage control, custom 2D/3D geometry, or raw fragment shaders without Shadertoy boilerplate, set `mode: ShaderPassMode.custom`:

```dart
final customPass = ShaderPass(
  name: 'Custom Triangle Pass',
  type: PassType.image,
  mode: ShaderPassMode.custom,
  vertexCode: '''
#version 460 core
layout(location = 0) in vec2 position;
out vec2 v_uv;
void main() {
    v_uv = position * 0.5 + 0.5;
    gl_Position = vec4(position, 0.0, 1.0);
}
''',
  code: '''
#version 460 core
precision highp float;
in vec2 v_uv;
layout(location = 0) out vec4 fragColor;
void main() {
    fragColor = vec4(v_uv, 0.5, 1.0);
}
''',
  vertexCount: 3,
  customVertices: Float32List.fromList(<double>[
    0.0, 0.6,
    -0.6, -0.4,
    0.6, -0.4,
  ]),
);
```

#### Layering & Channel Flexibility
- **Layering Over ShaderToy**: Render a ShaderToy procedural background in `Buffer A`, and layer a custom moving mesh in the `Image` pass with `BufferChannel(bufferIndex: 0)`.
- **Texture-Mapping ShaderToy**: Project any procedural ShaderToy animation directly onto custom geometry faces with UV mapping (`texture(iChannel0, v_uv)`).
- **Deforming Live Widgets**: Pass a `WidgetChannel` into a custom vertex/fragment pass to bend or wave live interactive Flutter UI via GPU vertex displacement.

---

### 6. Sound Only (`setImagePassEnabled`)

A shader with a Sound pass can play without drawing its picture. Turn the Image pass off and the frames cost almost no GPU time, while the sound keeps playing:

```dart
await controller.setImagePassEnabled(false); // sound only
await controller.setImagePassEnabled(true);  // picture back
```

- Keep the `ShaderViewport` on screen: it supplies the frame ticks the controller runs on. While the picture is off it shows nothing, not even its loading placeholder.
- `Buffer A`..`D` passes still run every frame, since the sound may read them.
- To start without the picture, set `project.imagePass!.enabled = false` before the first compile. The Image pass is then compiled only when it is turned on, and `setImagePassEnabled(true)` returns `false` if that compile fails.
- The switch is not saved with the project.

### 7. Sound Latency (`soundBuffering`)

A Sound pass that reads custom uniforms or channels is *reactive*: it is computed in short blocks while it plays, so a change of a uniform is heard after the blocks already queued. `soundBuffering` sets the size of those blocks and how many stay queued:

```dart
final controller = ShaderController(
  initialProject: project,
  soundBuffering: SoundBuffering.lowLatency, // footsteps, one-shot effects
);
controller.soundBuffering = SoundBuffering.smooth; // a steady ambience
controller.soundBuffering = const SoundBuffering(blockRows: 4, minBlocks: 2);
```

| Preset | Block | Queued at least | Latency added at 44.1 kHz |
|---|---|---|---|
| `lowLatency` | 512 samples | 2 blocks | 23 ms |
| `balanced` (default) | 2,048 samples | 2 blocks | 93 ms |
| `smooth` | 4,096 samples | 3 blocks | 279 ms |

- `blockRows` is 1 to 32 rows of 256 samples, `minBlocks` 1 to 8. A change applies from the next block, while the sound plays.
- The output device adds its own buffer on top, and the queue grows on its own while visual frames are slow, so a slow frame does not starve the sound.
- Smaller blocks cost more GPU submissions and readbacks per second. On WebGPU each readback takes about a frame, so very small blocks may not keep up there.
- To start a one-shot sound in the first block that can still hear it, set its start time to `soundPassEngine.currentBlockOffset + soundPassEngine.blockSamples / soundPassEngine.sampleRate`.

## Example Applications

The package includes three runnable example suites in the `example` folder:

### 1. Shader Studio (`example/lib/studio_example/main.dart`)

An in-depth interactive GLSL workstation and IDE:

- **Live Code Editor**: Write and edit GLSL shaders in real time with immediate compilation and hot reloading.
- **Diagnostics Panel**: Compiler syntax errors with exact source lines are surfaced whenever compilation fails.
- **Pass Tabs**: Switch between `Common`, `Buffer A`, `Buffer B`, `Buffer C`, `Buffer D`, `Image`, and `Sound` passes.
- **Channel Setup Dialog**: Configure channels interactively (select textures, audio files, mic inputs, buffers, or keyboard).
- **Bundled Showcase**: Includes complex multi-pass, physics, and audio-reactive shaders stored in `example/shaders`:
  - *Colliding Balls* (`colliding_balls.json` — multi-pass 2D elastic collision physics with mouse-controlled blue ball, configurable `Common` parameters, and reactive GPU collision sound)
  - *Heartfelt* (procedural rainy window with texture channels and depth blur)
  - *Mouse Paint Eroded Mountains* (multi-pass ping-pong terrain simulation)
  - *Dancing Flutter* (`Dancing_Flutter.json` — the Flutter logo dances to the music. `Buffer A` listens to the bass, mids and highs, picks out kicks, snares and hats and keeps a beat clock in time with the kicks; the `Image` pass hops on the beat, steps and twists with the mids and waves the top bar with the highs, on a disco floor lit by the spectrum. Pick another song on the `Image` pass's `iChannel0`; drag to look from another side)
  - *Math Sounds (20 Formulas)* (`Math_Sounds_20_Formulas.json` — twenty functions y = f(x) drawn on the axes and played in real time: a dot runs along each curve and the `Sound` pass follows it. Fourier series, beats, a bouncing ball, the Shepard-Risset glissando, Euclidean rhythms, the Weierstrass curve, the logistic map, Collatz, Cantor, a heartbeat, 1/f music, a passing siren, the digits of pi and the heart curve, plus four favourites from *Math Sounds (10 Formulas)*. Each one shows its name and formula; `SEG` in `Common` repeats one of them)

To run the studio app:

```bash
cd example
flutter run -t lib/studio_example/main.dart
```

On iOS and Android, the studio code editor switches to read-only mode and runs pre-compiled `.shaderbundle` assets generated by the build hook. For a streamlined full-screen mobile viewer with only the shader viewport and a floating shader selector dropdown, run:

```bash
cd example
flutter run -t lib/studio_example/main_mobile.dart
```

### 2. Interactive Widget Showcase (`example/lib/widget_example/main.dart`)

A dedicated showcase demonstrating live `WidgetChannel` rasterization and gesture forwarding across 4 interactive scenarios:

- **Exploding Button**: Demonstrates `autoRender = true` bounded to `[0.3, 0.7]` x `[0.45, 0.55]`. Clicking the Flutter button triggers a cellular fragment shatter explosion, shockwave blast, and sparks.
- **Liquid ListView**: Demonstrates interactive scrolling, counters, and switches rendered into a live GPU texture under refractive water caustics and mouse-following ripple waves.
- **Retro CRT Terminal**: Demonstrates live keyboard typing and focus inside Flutter `TextField`s through CRT barrel curvature distortion, phosphor bloom, and scanlines.
- **Digital Glitch Transition**: Demonstrates `autoRender = false` for seamless widget-to-widget page transitions driven by manual arrow navigation between Page A and Page B with glowing digital glitch wipe distortion.

To run the widget showcase:

```bash
cd example
flutter run -t lib/widget_example/main.dart
```

### 3. Custom Vertex & Fragment Shader Examples (`example/lib/examples/main.dart`)

Focused, minimalist examples with full-screen `ShaderViewport`s and inlined vertex and fragment GLSL:

- **Moving Triangle Over ShaderToy Background** (`example/lib/examples/custom_moving_triangle_example.dart`): Moving geometry orbiting above an animated ShaderToy plasma background.
- **Custom Mesh Wavy Flutter Widget** (`example/lib/examples/custom_mesh_widget_example.dart`): Deforming a live interactive Flutter widget via custom sinusoidal vertex displacement.
- **ShaderToy Inside Custom Triangle Mesh** (`example/lib/examples/shadertoy_inside_custom_triangle_example.dart`): Texture-mapping a procedural ShaderToy kaleidoscope animation onto a rotating triangle mesh.

To run the custom shader examples launcher:

```bash
cd example
flutter run -t lib/examples/main.dart
```

---

## Additional Information

`shader_fun` is built upon specialized low-level packages:

- [**flutter_scene**](https://pub.dev/packages/flutter_scene): Powers the GPU pipeline, vertex layout, render pipelines, uniform buffer objects (std140), and WebGL2 shims on the web.
- [**flutter_soloud**](https://pub.dev/packages/flutter_soloud): High-performance, low-latency C++ audio engine based on SoLoud, used to play audio files and compute live FFT spectrums and waveforms.
- [**flutter_recorder**](https://pub.dev/packages/flutter_recorder): Low-latency microphone capture engine with SpeexDSP/PFFFT support used for live mic audio visualizers.
- [**image**](https://pub.dev/packages/image): Pure-Dart image decoder used to load texture PNGs and JPEGs without premultiplied alpha artifacts.

### Contributing & Issues

Contributions, bug reports, and feature requests are welcome! Please open an issue or pull request on the repository.

---

## License

This project is licensed under the [MIT License](LICENSE).

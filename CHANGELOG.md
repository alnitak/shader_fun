## Unreleased
- feat: `ShaderController.soundBuffering` sets the latency of a sound pass that reacts to uniforms or channels: small blocks for one-shot effects, larger ones for steady ambiences. It can change while the sound plays. The default is unchanged
- fix: a custom `uniform` declared after a blank line failed to compile

## 1.1.1 (20 Dec 2026)
- fix(build hook): an app with no `assets/` or `shaders/` folder failed to build with "Flutter failed to list directory"

## 1.1.0 (20 Dec 2026)
- feat: draws through the GPU layer of flutter_scene 0.25.1 (`scene_core`), on Impeller, WebGL2 and now WebGPU
- requires Flutter 3.47.6 or newer, and flutter_soloud 5.6.1, which shader_fun re-exports: see its changelog for the changes to `seek`, `Bus.dispose` and `StreamSoundEvent`
- feat(web): opt-in WebGPU backend (`--dart-define=flutter_scene.webgpu=true`). The build hook translates the app's shaders to WGSL when `flutter_scene_webgpu: true` is set under `hooks: user_defines:`; GLSL edited at runtime still needs WebGL2
- feat: `SoLoudAudioChannel` plays and visualizes through a SoLoud mixing bus of its own, so the audio texture shows its track alone and loading a track no longer stops the app's other sounds or resets its global filters. New `loadMode`, `fftSmoothing` and `fftAttack` options (flutter_soloud 5.5.1)
- feat: `MicAudioChannel` has the `fftSmoothing` and `fftAttack` options of `SoLoudAudioChannel`. Its default look is unchanged
- feat: `ShaderController.setImagePassEnabled` turns a shader's picture off, so only its sound plays and frames cost almost no GPU time
- fix(web): a GLSL error is reported by `compile` / `compileAllPasses` again. WebGL2 compiles and links in the background since flutter_scene 0.24.5, and the error only reached the console at the first draw
- fix(web): the hash that names a pre-built shader came out different under dart2js than in the build hook
- fix: `iDate` stood still while playing; `iChannelResolution[n].z` is 1.0 as on ShaderToy; two passes with a texture in the same channel slot no longer share one; GPU textures and buffers are released when replaced
- fix: a `compileAllPasses` call made while another is running takes over from it, and the controller's own first compile no longer runs beside one the app asks for right after constructing it
- perf: the passes of a project compile side by side; a frame binds from cached slots with no per-frame scan of the shader source and far fewer allocations; audio and keyboard textures are uploaded only when they change; on the web a frame's image is taken synchronously, as on native
- build hook: files left by shaders that are gone from the package are deleted from `flutter_scene_generated/`
- fix(build hook): a shader file added to `shaders/`, `assets/` or `lib/` is built by the next build. Before, it needed a `flutter clean`, or it had no WebGPU version and no pre-built bundle on iOS and Android
- perf(web): on WebGPU, a shader's first frame no longer freezes the whole page while the browser compiles it, which took 300 ms or more for a large shader. The shader appears once it is compiled, and the app keeps running meanwhile
- fix: in a shader with a music input on more than one pass, showing another pass no longer freezes the audio texture, and play and pause still reach the track that plays. New `SoLoudAudioChannel.hasTrack`
- fix: a shader's sound and an audio channel's track no longer click when they start, pause, resume, restart, move or stop: they fade in and out over 20 ms (`kSoLoudFade`). `SoLoudAudioChannel.initAudio` takes `paused`, to load a track without playing it
- fix(android): on devices that draw with OpenGL ES, compiling or drawing a shader while the app is in the background, has the screen off or has not shown its first frame no longer risks freezing the app. The picture waits until the app is on screen again; a sound that is already playing goes on
- fix: a sound pass that reacts to uniforms or channels no longer drops out when the picture is expensive to draw (a flash of lightning in a large window, for example). Frames now wait for the GPU instead of queueing up ahead of the sound, and the sound is buffered further ahead while frames are slow
- fix: `samp` in a sound shader stays exact for 13 hours of playback at 44.1 kHz (12 hours at 48 kHz). It used to lose precision after six minutes, which turned noise dull and gritty. `time` is still a 32-bit float: compute long-running phases and noise from `samp`
- example: *Dancing Flutter* really dances. It finds the beat of the track and lands its hops on it; the bass sets how big it moves, the mids drive its steps and twists, the highs wave its arms, and the disco floor lights up with the spectrum. It also draws far faster: 60 fps where it used to run at 10 to 30. To dance to another song, pick it on the `Image` pass's `iChannel0`
- example: *GPU Sound 2: Il volo del calabrone* plays the real Flight of the Bumblebee: the whole piece, 101 bars read from a public-domain piano score, with its chords and dynamics. The bee on screen follows the melody. It now runs at full frame rate with WebGPU too
- example: new *Math Sounds (20 Formulas)*: twenty functions drawn on the axes that you hear as the dot runs along each curve, from Fourier series, beats and a bouncing ball to the endlessly rising Shepard-Risset glissando, Euclidean rhythms, the logistic map, a heartbeat, a passing siren and the digits of pi. Every curve shows its name and formula

## 1.0.3 (24 Nov 2026)
- Feed reactive sound passes through a flutter_soloud realtime stream
- fix GPU sound pass failing to compile on JavaScript web builds
- update dependencies and improve GPU resource management for the new 0.24.5 flutter_scene

## 1.0.2
- feat: added mobile build hook (`package:shader_fun/build_hooks.dart`) to pre-compile `.shaderbundle` assets via `impellerc` on iOS and Android builds and load them at runtime without requiring `impellerc` on device
- feat: made the studio example code editor read-only on mobile and added a full-screen mobile shader viewer example (`example/lib/studio_example/main_mobile.dart`)
- updated Android Gradle Plugin, Kotlin, and Gradle versions in the example app

## 1.0.0
- feat: added reactive GPU Sound pass support (`SoundPassEngine.detectReactivePass`) with low-latency `256x8` frame-synced chunks aligned to `iTime` / `currentBlockOffset`
- feat: added `example/shaders/colliding_balls.json` multi-pass 2D elastic collision physics and reactive stereo GPU collision sound example
- fix: fixed initial `Buffer A` Frame 0 rendering, ping-pong buffer zero-initialization, single-pass pipeline assignment, SoLoud stream play order, Web `samp` rounding, and native `ui.Image` disposal in audio readback
- chore: updated dependencies of `flutter_soloud` and `flutter_recorder`

## 0.2.2
- feat: added math sound shaders
- update flutter_scene to 0.24.3 and fixed WebGL texture casting
- updated flutter_soloud dep

## 0.2.1
- fix: regression of float32 render target support

## 0.2.0
- added custom shader pass to use vertex and fragment shaders
- added `lib/custom_shader` examples
- added SoundPassEngine for real-time GPU procedural audio synthesis
- added 3 GPU sound examples

## 0.1.0
- Initial release!

/// Build-hook helpers for `shader_fun`.
///
/// Call [buildShaderFunBundles] from your app's `hook/build.dart` so shaders
/// are prepared on the host for the targets that cannot compile them when the
/// app runs:
///
/// - mobile (`ios` or `android`), where `impellerc` cannot run on the device,
///   so each shader is pre-compiled into a `.shaderbundle`;
/// - the web with the WebGPU backend, which runs WGSL and has no GLSL
///   compiler to call, so each shader is translated into a `.wgsl.json` when
///   `flutter_scene_webgpu: true` is set under `hooks: user_defines:` for the
///   app's package.
library;

export 'src/compiler/build_hook.dart'
    if (dart.library.js_interop) 'src/compiler/build_hook_unsupported.dart'
    show buildShaderFunBundles;

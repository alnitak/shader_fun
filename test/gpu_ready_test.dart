import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shader_fun/src/gpu/gpu.dart' as gpu;

// GPU work recorded outside a frame waits for the GPU on Android, where a
// draw that builds a pipeline while the app has no surface freezes it on the
// OpenGL ES backend. These tests share the GPU's state and run in order: the
// GPU is seen to run, and the binding initialized, only in the second.
void main() {
  setUpAll(gpu.ensureGpuHostInstalled);

  test('only Android waits', () {
    // `flutter test` reports Android as the platform.
    expect(defaultTargetPlatform, TargetPlatform.android);
    expect(gpu.gpuReadyOutsideFrame, isFalse);

    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    expect(gpu.gpuReadyOutsideFrame, isTrue);
  });

  test('Android waits for the GPU to run, and while frames are off', () async {
    expect(gpu.gpuReadyOutsideFrame, isFalse);

    // The test runner has no Impeller, so there is no GPU to wait for.
    await gpu.awaitGpuReady();

    // Without a scheduler binding there are no frames to tell from: the
    // answer is to wait, not an error.
    expect(gpu.gpuReadyOutsideFrame, isFalse);

    // Frames run once the app has a root widget, as `runApp` gives it.
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    expect(gpu.gpuReadyOutsideFrame, isFalse);
    binding.attachRootWidget(binding.wrapWithDefaultView(const SizedBox()));
    expect(gpu.gpuReadyOutsideFrame, isTrue);

    // In the background, or with the screen off.
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    expect(gpu.gpuReadyOutsideFrame, isFalse);

    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(gpu.gpuReadyOutsideFrame, isTrue);
  });
}

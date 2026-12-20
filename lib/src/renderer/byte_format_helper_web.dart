import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;

import '../gpu/gpu.dart' as gpu;

/// Extracts sound pass PCM bytes from a rendered [soundTexture] on Web platforms.
///
/// `dart:ui` has no `rawExtendedRgba128` on the web, so the texels come from
/// the GPU backend's own readback, which both web backends implement:
/// `gl.readPixels` on WebGL2 and a mapped staging buffer on WebGPU. The rows
/// arrive in the order the sound shader numbers them (`gl_FragCoord.y`), so
/// the samples are already in playback order on either backend.
///
/// If [soundTexture] was created with [gpu.PixelFormat.r32g32b32a32Float],
/// this reads full 32-bit floating-point audio with zero quantization loss.
Future<Uint8List?> extractSoundPassPcmBytes(
  gpu.Texture soundTexture,
  int width,
  int height,
) async {
  try {
    final bytes = await gpu.readTextureAsync(soundTexture);
    final stereoFloats = Float32List(width * height * 2);

    if (soundTexture.format == gpu.PixelFormat.r32g32b32a32Float) {
      final floatData = bytes.buffer.asFloat32List(
        bytes.offsetInBytes,
        bytes.lengthInBytes ~/ 4,
      );
      for (
        int p = 0, s = 0;
        p + 1 < floatData.length && s < stereoFloats.length;
        p += 4, s += 2
      ) {
        stereoFloats[s] = floatData[p];
        stereoFloats[s + 1] = floatData[p + 1];
      }
    } else {
      // Fallback for an 8-bit unorm texture.
      for (
        int p = 0, s = 0;
        p + 1 < bytes.length && s < stereoFloats.length;
        p += 4, s += 2
      ) {
        stereoFloats[s] = (bytes[p] / 255.0) * 2.0 - 1.0;
        stereoFloats[s + 1] = (bytes[p + 1] / 255.0) * 2.0 - 1.0;
      }
    }
    return stereoFloats.buffer.asUint8List();
  } catch (e, st) {
    debugPrint('extractSoundPassPcmBytes web error: $e\n$st');
    return null;
  }
}

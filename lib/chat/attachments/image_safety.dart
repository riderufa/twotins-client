import 'dart:ui' as ui;

/// Result of inspecting an image's header dimensions prior to decoding.
class ImageDimensionCheck {
  const ImageDimensionCheck.safe({
    required this.width,
    required this.height,
    required this.cacheWidth,
    required this.cacheHeight,
  }) : safe = true;

  const ImageDimensionCheck.unsafe({this.width, this.height})
      : safe = false,
        cacheWidth = null,
        cacheHeight = null;

  final bool safe;
  final int? width;
  final int? height;
  final int? cacheWidth;
  final int? cacheHeight;
}

/// Guards against image decompression bombs (e.g. a small 2048×60000 PNG that
/// expands to ~490 MB of RGBA pixels) by inspecting header dimensions via
/// [ui.ImageDescriptor] BEFORE decoding pixels and computing bounded
/// aspect-ratio-preserving `cacheWidth` and `cacheHeight`.
abstract final class ImageSafety {
  /// Maximum total decoded pixels allowed for inline viewing (50 MP).
  static const int maxPixels = 50 * 1000 * 1000;

  /// Maximum single-axis dimension allowed for inline viewing.
  static const int maxDimension = 16384;

  /// Maximum target decode dimension (longest side) passed to `Image.file`.
  static const int maxDecodeDimension = 2048;

  /// Inspects the image header at [filePath] without decoding pixels.
  static Future<ImageDimensionCheck> inspect(String filePath) async {
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    try {
      buffer = await ui.ImmutableBuffer.fromFilePath(filePath);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final w = descriptor.width;
      final h = descriptor.height;
      return checkDimensions(w, h);
    } on Object {
      return const ImageDimensionCheck.unsafe();
    } finally {
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  /// Evaluates [width] × [height] against [maxDimension] and [maxPixels] and
  /// computes aspect-ratio-preserving [cacheWidth] / [cacheHeight].
  static ImageDimensionCheck checkDimensions(int width, int height) {
    if (width <= 0 ||
        height <= 0 ||
        width > maxDimension ||
        height > maxDimension ||
        width * height > maxPixels) {
      return ImageDimensionCheck.unsafe(width: width, height: height);
    }
    var cw = width;
    var ch = height;
    if (cw > maxDecodeDimension || ch > maxDecodeDimension) {
      if (cw >= ch) {
        ch = (ch * maxDecodeDimension / cw).round().clamp(1, maxDecodeDimension);
        cw = maxDecodeDimension;
      } else {
        cw = (cw * maxDecodeDimension / ch).round().clamp(1, maxDecodeDimension);
        ch = maxDecodeDimension;
      }
    }
    return ImageDimensionCheck.safe(
      width: width,
      height: height,
      cacheWidth: cw,
      cacheHeight: ch,
    );
  }
}

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

/// Perceptual photo hashing (dHash) for duplicate-photo detection.
///
/// Pure Dart, no new dependency: each photo is decoded with
/// `dart:ui` at 9x8 pixels, converted to grayscale, and reduced to
/// 64 bits by comparing each pixel with its right neighbour
/// (8 comparisons per row, 8 rows). The result is written to
/// Firestore as a 16-char hex string in `photoHashes`; the server
/// compares hashes across sellers with a Hamming distance check, so
/// the same photo re-uploaded with light edits still matches.
///
/// Decoding at 9x8 directly is deliberate: the codec does the
/// downscale, so a full-resolution camera photo never lands in
/// memory at full size for hashing.
abstract final class PhotoHash {
  static const int _width = 9;
  static const int _height = 8;

  /// Computes the dHash of one photo file. Returns null when the
  /// file cannot be decoded (corrupt or unsupported), so the
  /// caller can skip that photo instead of failing the publish.
  static Future<String?> hashFile(String path) async {
    try {
      final bytes = await File(path).readAsBytes();
      return await hashBytes(bytes);
    } catch (_) {
      return null;
    }
  }

  /// Computes the dHash of encoded image bytes (JPEG or PNG).
  static Future<String?> hashBytes(Uint8List bytes) async {
    ui.Image? image;
    try {
      final codec = await ui.instantiateImageCodec(
        bytes,
        targetWidth: _width,
        targetHeight: _height,
      );
      final frame = await codec.getNextFrame();
      image = frame.image;
      final data = await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      if (data == null) return null;
      return _dHashFromRgba(data.buffer.asUint8List(), image.width, image.height);
    } catch (_) {
      return null;
    } finally {
      image?.dispose();
    }
  }

  /// Hashes a list of photo paths in order. Photos that fail to
  /// decode are skipped, so the result can be shorter than the
  /// input; order of the survivors matches the input order.
  static Future<List<String>> hashFiles(List<String> paths) async {
    final hashes = <String>[];
    for (final path in paths) {
      final hash = await hashFile(path);
      if (hash != null) hashes.add(hash);
    }
    return hashes;
  }

  /// Builds the 64-bit hash from raw RGBA pixels.
  ///
  /// The codec may return a slightly different size than requested
  /// on some platforms, so pixels are sampled by nearest neighbour
  /// onto the fixed 9x8 grid instead of assuming exact dimensions.
  static String _dHashFromRgba(Uint8List rgba, int srcW, int srcH) {
    double grayAt(int x, int y) {
      final sx = (x * srcW / _width).floor().clamp(0, srcW - 1);
      final sy = (y * srcH / _height).floor().clamp(0, srcH - 1);
      final i = (sy * srcW + sx) * 4;
      final r = rgba[i];
      final g = rgba[i + 1];
      final b = rgba[i + 2];
      // ITU-R BT.601 luma, the standard grayscale mix for dHash.
      return 0.299 * r + 0.587 * g + 0.114 * b;
    }

    var hash = 0;
    for (var y = 0; y < _height; y++) {
      for (var x = 0; x < _width - 1; x++) {
        hash <<= 1;
        if (grayAt(x, y) > grayAt(x + 1, y)) {
          hash |= 1;
        }
      }
    }
    // Dart ints are 64-bit signed, so a hash with the top bit set is
    // negative and would hex-encode with a minus sign. Encode the
    // two 32-bit halves separately: always 16 lowercase hex chars.
    final hi = (hash >> 32) & 0xFFFFFFFF;
    final lo = hash & 0xFFFFFFFF;
    return hi.toRadixString(16).padLeft(8, '0') +
        lo.toRadixString(16).padLeft(8, '0');
  }
}

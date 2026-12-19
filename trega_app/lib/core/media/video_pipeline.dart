import 'dart:io';

import 'package:video_compress/video_compress.dart';
import 'package:video_player/video_player.dart';

/// A product video ready to upload: compressed MP4, poster frame,
/// and the facts the publish step writes to Firestore.
class ProcessedVideo {
  final File file;
  final File? posterFile;
  final int durationSec;
  final int sizeBytes;

  const ProcessedVideo({
    required this.file,
    required this.posterFile,
    required this.durationSec,
    required this.sizeBytes,
  });
}

/// A video problem the seller can fix by recording again. [message]
/// is written for the seller and rendered in the sell flow as-is.
class VideoProcessingException implements Exception {
  final String message;

  const VideoProcessingException(this.message);

  @override
  String toString() => message;
}

/// Sell-flow product video pipeline: validate, compress to 720p,
/// extract a poster frame.
///
/// Why compression is not optional: `image_picker` `pickVideo` has
/// no resolution cap (verified against image_picker 1.2.3), phones
/// record 1080p or 4K by default, and iPhones record `.mov`. A raw
/// 45-second clip would blow the size cap and upload slowly on
/// mobile data. `video_compress` transcodes with the platform
/// hardware encoder to H.264 MP4 at 1280x720, which also
/// normalizes every upload to `.mp4`.
///
/// Faststart note: mobile encoders write the MP4 `moov` atom at
/// the end of the file. Without ffmpeg we cannot remux cheaply on
/// device. Firebase Storage serves range requests and the players
/// (ExoPlayer, AVPlayer) fetch the tail first, so playback starts
/// acceptably, and the poster-first detail UI hides the wait.
abstract final class VideoPipeline {
  static const int maxDurationSec = 45;
  static const int maxSizeBytes = 25 * 1024 * 1024;

  /// Validates and prepares the recorded video at [sourcePath].
  ///
  /// [onProgress] receives compression progress from 0 to 1 when a
  /// transcode runs. Throws [VideoProcessingException] with a
  /// seller-facing message when the clip is too long, too large,
  /// or cannot be processed.
  static Future<ProcessedVideo> process(
    String sourcePath, {
    void Function(double progress)? onProgress,
  }) async {
    final source = File(sourcePath);
    if (!await source.exists()) {
      throw const VideoProcessingException(
        'That video could not be found. Please record it again.',
      );
    }

    MediaInfo info;
    try {
      info = await VideoCompress.getMediaInfo(sourcePath);
    } catch (_) {
      throw const VideoProcessingException(
        'That video could not be read. Please record it again.',
      );
    }

    final durationSec = await _durationSec(sourcePath, info);
    if (durationSec <= 0) {
      throw const VideoProcessingException(
        'That video looks empty. Please record it again.',
      );
    }
    if (durationSec > maxDurationSec) {
      throw VideoProcessingException(
        'Videos can be up to $maxDurationSec seconds. '
        'This one is $durationSec seconds, please record a shorter clip.',
      );
    }

    var uploadFile = source;
    var sizeBytes = info.filesize ?? await source.length();
    if (!_isUploadReady(sourcePath, info, sizeBytes)) {
      final compressed = await _compress(sourcePath, onProgress);
      uploadFile = compressed;
      sizeBytes = await compressed.length();
    }
    if (sizeBytes > maxSizeBytes) {
      throw const VideoProcessingException(
        'This video is too large to upload. '
        'Please record a shorter clip and try again.',
      );
    }

    final poster = await _poster(uploadFile.path);
    return ProcessedVideo(
      file: uploadFile,
      posterFile: poster,
      durationSec: durationSec,
      sizeBytes: sizeBytes,
    );
  }

  /// Duration in whole seconds. `getMediaInfo` is the fast path;
  /// when a device reports no duration, the player reads it.
  static Future<int> _durationSec(String path, MediaInfo info) async {
    final ms = info.duration;
    if (ms != null && ms > 0) return (ms / 1000).round();
    VideoPlayerController? controller;
    try {
      controller = VideoPlayerController.file(File(path));
      await controller.initialize();
      return controller.value.duration.inSeconds;
    } catch (_) {
      return 0;
    } finally {
      await controller?.dispose();
    }
  }

  /// True when the recording can upload as-is: already MP4, within
  /// 720p, within the size cap. Skipping the transcode keeps
  /// publish fast on phones that record small files.
  static bool _isUploadReady(String path, MediaInfo info, int sizeBytes) {
    if (!path.toLowerCase().endsWith('.mp4')) return false;
    if (sizeBytes > maxSizeBytes) return false;
    final width = info.width ?? 0;
    final height = info.height ?? 0;
    // Portrait video swaps the axes; the long side is what matters.
    final longSide = width > height ? width : height;
    final shortSide = width > height ? height : width;
    return longSide <= 1280 && shortSide <= 720;
  }

  static Future<File> _compress(
    String path,
    void Function(double progress)? onProgress,
  ) async {
    Subscription? subscription;
    if (onProgress != null) {
      subscription = VideoCompress.compressProgress$.subscribe((value) {
        // The plugin reports 0..100 on some platforms and 0..1 on
        // others; normalize defensively.
        final normalized = value > 1 ? value / 100 : value;
        onProgress(normalized.clamp(0.0, 1.0));
      });
    }
    try {
      final result = await VideoCompress.compressVideo(
        path,
        quality: VideoQuality.Res1280x720Quality,
        deleteOrigin: false,
        includeAudio: true,
      );
      final outPath = result?.path;
      if (outPath == null || outPath.isEmpty) {
        throw const VideoProcessingException(
          'The video could not be prepared. Please record it again.',
        );
      }
      final file = File(outPath);
      if (!await file.exists()) {
        throw const VideoProcessingException(
          'The video could not be prepared. Please record it again.',
        );
      }
      return file;
    } on VideoProcessingException {
      rethrow;
    } catch (_) {
      throw const VideoProcessingException(
        'The video could not be prepared. Please record it again.',
      );
    } finally {
      subscription?.unsubscribe();
    }
  }

  /// Poster frame at half a second in, so the first black frame of
  /// a recording never becomes the poster. Falls back to the first
  /// frame, then to no poster: a missing poster must not block a
  /// publish, the detail screen shows a placeholder instead.
  static Future<File?> _poster(String path) async {
    for (final position in const [500, -1]) {
      try {
        final file = await VideoCompress.getFileThumbnail(
          path,
          quality: 80,
          position: position,
        );
        if (await file.exists() && await file.length() > 0) {
          return file;
        }
      } catch (_) {
        // Try the next position, then give up quietly.
      }
    }
    return null;
  }
}

import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:flutter/material.dart';

/// Error signatures already logged this session, so a feed of failing
/// cards reports each distinct failure once, not once per card.
final Set<String> _loggedPhotoErrors = <String>{};

/// Logs a photo load failure to Crashlytics as a non-fatal.
///
/// The download token is stripped before logging: a Storage download
/// URL is a capability, and it must never reach crash reports. Only
/// the failure kind and message are kept, which is what separates a
/// network failure from an HTTP status from a decode failure.
void logPhotoLoadError(Object error, StackTrace? stack) {
  final text = error
      .toString()
      .replaceAll(RegExp(r'token=[^&\s]+'), 'token=redacted');
  final signature = text.length <= 120 ? text : text.substring(0, 120);
  if (!_loggedPhotoErrors.add(signature)) return;
  unawaited(_sendPhotoError(signature, stack));
}

Future<void> _sendPhotoError(String signature, StackTrace? stack) async {
  try {
    await FirebaseCrashlytics.instance.recordError(
      'Photo load failed: $signature',
      stack,
      reason: 'photo_load',
      fatal: false,
    );
  } catch (_) {
    // Logging must never break photo rendering.
  }
}

/// Network photo with a plain-network fallback.
///
/// Every photo surface in the app loads through the disk cache
/// (cached_network_image over flutter_cache_manager). On the iOS
/// +10 build every listing photo failed while Firestore text loaded
/// fine, and the same Storage URLs load in a browser, so the cache
/// path is the suspect layer. This widget keeps the cache as the
/// first try, and on any cache error falls back to [Image.network],
/// which bypasses the cache manager and its database entirely. If
/// the fallback also fails, the caller's error widget shows and the
/// failure is logged, so the next build reports its own cause
/// instead of failing silently behind an icon.
class TregaNetworkImage extends StatelessWidget {
  const TregaNetworkImage({
    super.key,
    required this.imageUrl,
    this.fit,
    this.width,
    this.height,
    this.memCacheWidth,
    this.memCacheHeight,
    this.placeholder,
    this.errorWidget,
    this.imageBuilder,
    this.semanticLabel,
  });

  final String imageUrl;
  final BoxFit? fit;
  final double? width;
  final double? height;
  final int? memCacheWidth;
  final int? memCacheHeight;
  final Widget Function(BuildContext, String)? placeholder;
  final Widget Function(BuildContext, String, Object)? errorWidget;
  final Widget Function(BuildContext, ImageProvider)? imageBuilder;

  /// Spoken description for screen readers. Null leaves the
  /// image unlabelled, right for decorative images whose
  /// meaning the surrounding text already carries.
  final String? semanticLabel;

  Widget _error(BuildContext context, Object error) {
    return errorWidget?.call(context, imageUrl, error) ??
        Container(
          width: width,
          height: height,
          color: const Color(0xFFF3E8DF),
          child: const Icon(Icons.image_not_supported_outlined),
        );
  }

  Widget _fallback(BuildContext context, Object cacheError) {
    logPhotoLoadError(cacheError, null);
    return Image.network(
      imageUrl,
      fit: fit,
      width: width,
      height: height,
      // Keep the previous frame on screen while a rebuilt image
      // resolves again, instead of flashing the placeholder.
      gaplessPlayback: true,
      cacheWidth: memCacheWidth,
      cacheHeight: memCacheHeight,
      loadingBuilder: (context, child, loadingProgress) {
        if (loadingProgress == null) return child;
        return placeholder?.call(context, imageUrl) ?? child;
      },
      frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
        if (frame == null) {
          return placeholder?.call(context, imageUrl) ?? child;
        }
        final builder = imageBuilder;
        if (builder != null) {
          return builder(context, NetworkImage(imageUrl));
        }
        return child;
      },
      errorBuilder: (context, error, stackTrace) {
        logPhotoLoadError(error, stackTrace);
        return _error(context, error);
      },
    );
  }

  Widget _cachedImage(BuildContext context, {int? decodeWidth}) {
    return CachedNetworkImage(
      imageUrl: imageUrl,
      fit: fit,
      width: width,
      height: height,
      // Decode at display size when the caller did not pick one:
      // full camera resolution decodes jank the scroll and can
      // flash while the oversized bitmap lands.
      memCacheWidth: memCacheWidth ?? decodeWidth,
      memCacheHeight: memCacheHeight,
      // No fade replay. The package default fades every mount in
      // over 500ms from the placeholder, so a cached photo
      // rebuilt by a scroll view flashes shimmer, then fades,
      // every time it re-enters. Cached photos render settled;
      // first loads still show the placeholder until ready.
      fadeInDuration: Duration.zero,
      fadeOutDuration: Duration.zero,
      useOldImageOnUrlChange: true,
      imageBuilder: imageBuilder,
      placeholder: placeholder,
      errorWidget: (context, url, error) => _fallback(context, error),
    );
  }

  @override
  Widget build(BuildContext context) {
    final needsDecodeSize = memCacheWidth == null && memCacheHeight == null;
    final Widget image;
    if (!needsDecodeSize) {
      image = _cachedImage(context);
    } else if (width != null && width!.isFinite) {
      final dpr = MediaQuery.devicePixelRatioOf(context);
      image = _cachedImage(
        context,
        decodeWidth: (width! * dpr).round().clamp(100, 1600),
      );
    } else {
      // No explicit width: decode for the space the parent
      // actually gives this image, measured once per layout.
      image = LayoutBuilder(
        builder: (context, constraints) {
          int? decodeWidth;
          if (constraints.maxWidth.isFinite) {
            final dpr = MediaQuery.devicePixelRatioOf(context);
            decodeWidth =
                (constraints.maxWidth * dpr).round().clamp(100, 1600);
          }
          return _cachedImage(context, decodeWidth: decodeWidth);
        },
      );
    }
    final label = semanticLabel;
    if (label == null) return image;
    return Semantics(
      image: true,
      label: label,
      child: ExcludeSemantics(child: image),
    );
  }
}

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:photo_view/photo_view.dart';
import 'package:photo_view/photo_view_gallery.dart';
import 'package:smooth_page_indicator/smooth_page_indicator.dart';

import '../../../core/theme/app_colors.dart';
import '../../../core/widgets/trega_network_image.dart';
import 'listing_video_card.dart';

/// Full-screen media viewer for listing galleries: pinch-to-zoom
/// photos, swipe between them, animated page indicator, and the
/// listing video as the first slide when one exists.
///
/// Opened by tapping any photo (or the video badge) on the listing
/// detail screen with a soft fade, no Hero involved (the
/// feed-to-detail Hero already owns the shared photo tag while
/// both routes are alive).
///
/// Page indices count the video slide: with a video, page 0 is the
/// video and photo i sits at page i + 1. Callers pass
/// [initialIndex] in the same page space.
class GalleryViewer extends StatefulWidget {
  final List<String> imageUrls;
  final int initialIndex;

  /// Listing video, shown as the first slide when present.
  final String? videoUrl;
  final String? videoPosterUrl;
  final int? videoDurationSec;

  const GalleryViewer({
    super.key,
    required this.imageUrls,
    this.initialIndex = 0,
    this.videoUrl,
    this.videoPosterUrl,
    this.videoDurationSec,
  });

  bool get hasVideo => videoUrl != null && videoUrl!.isNotEmpty;

  int get pageCount => imageUrls.length + (hasVideo ? 1 : 0);

  @override
  State<GalleryViewer> createState() => _GalleryViewerState();
}

class _GalleryViewerState extends State<GalleryViewer> {
  late final PageController _controller;
  late int _index;

  @override
  void initState() {
    super.initState();
    final maxIndex = widget.pageCount == 0 ? 0 : widget.pageCount - 1;
    _index = widget.initialIndex.clamp(0, maxIndex);
    _controller = PageController(initialPage: _index);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  PhotoViewGalleryPageOptions _pageOptions(BuildContext context, int i) {
    if (widget.hasVideo && i == 0) {
      return PhotoViewGalleryPageOptions.customChild(
        // The video keeps its own tap handling (play, pause, scrub),
        // so gallery zoom gestures stay off this slide.
        disableGestures: true,
        // The child claims the full viewport and centers the
        // card itself. The old childSize guessed the video box
        // alone (width by 9/16), but the card also carries a
        // heading and a caption, so PhotoView centered the
        // wrong box: the card sat low, the heading clipped at
        // the top in dark text on the espresso backdrop, and
        // the caption landed on the page dots.
        childSize: MediaQuery.sizeOf(context),
        child: SafeArea(
          child: Padding(
            // Top clears the app bar; bottom clears the page
            // dots and the home indicator.
            padding: const EdgeInsets.fromLTRB(16, 56, 16, 64),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                ListingVideoCard(
                  videoUrl: widget.videoUrl!,
                  posterUrl: widget.videoPosterUrl,
                  fallbackImageUrl: widget.imageUrls.isEmpty
                      ? null
                      : widget.imageUrls.first,
                  durationSec: widget.videoDurationSec,
                  onDarkBackground: true,
                ),
              ],
            ),
          ),
        ),
      );
    }
    final photoIndex = widget.hasVideo ? i - 1 : i;
    return PhotoViewGalleryPageOptions(
      // Reuses the feed's image cache, no re-download.
      imageProvider:
          CachedNetworkImageProvider(widget.imageUrls[photoIndex]),
      // If the disk-cache path fails, fall back to a plain network
      // image so the photo still shows, and log the failure. Zoom is
      // lost only in that fallback case.
      errorBuilder: (context, error, stackTrace) {
        logPhotoLoadError(error, stackTrace);
        return Image.network(
          widget.imageUrls[photoIndex],
          fit: BoxFit.contain,
          errorBuilder: (context, error, stackTrace) {
            logPhotoLoadError(error, stackTrace);
            return const Center(
              child: Icon(
                Icons.broken_image_outlined,
                color: Colors.white54,
                size: 64,
              ),
            );
          },
        );
      },
      minScale: PhotoViewComputedScale.contained,
      maxScale: PhotoViewComputedScale.covered * 3.0,
      initialScale: PhotoViewComputedScale.contained,
    );
  }

  @override
  Widget build(BuildContext context) {
    final count = widget.pageCount;
    return Scaffold(
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        iconTheme: const IconThemeData(color: Colors.white),
        // Espresso backing chips: bare white controls vanish
        // on light photos.
        leading: Container(
          width: 44,
          height: 44,
          margin: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: AppColors.espresso.withValues(alpha: 0.55),
            shape: BoxShape.circle,
          ),
          child: IconButton(
            icon: const Icon(Icons.arrow_back_ios_new),
            tooltip: 'Back',
            onPressed: () => Navigator.of(context).maybePop(),
          ),
        ),
        title: Semantics(
          label: count == 0
              ? ''
              : 'Item ${_index + 1} of $count',
          child: Container(
            padding:
                const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: AppColors.espresso.withValues(alpha: 0.55),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              count == 0 ? '' : '${_index + 1} / $count',
              style: const TextStyle(color: Colors.white, fontSize: 14),
            ),
          ),
        ),
        centerTitle: true,
      ),
      body: count == 0
          ? const SizedBox.shrink()
          : Stack(
              children: [
                PhotoViewGallery.builder(
                  itemCount: count,
                  builder: _pageOptions,
                  pageController: _controller,
                  onPageChanged: (i) => setState(() => _index = i),
                  backgroundDecoration:
                      const BoxDecoration(color: AppColors.espresso),
                ),
                if (count > 1)
                  Positioned(
                    bottom: 36,
                    left: 0,
                    right: 0,
                    // Row, not Center: Center expands to the Stack's full
                    // height here and would float the dots mid-screen.
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        AnimatedSmoothIndicator(
                          activeIndex: _index,
                          count: count,
                          effect: ExpandingDotsEffect(
                            dotWidth: 6,
                            dotHeight: 6,
                            spacing: 6,
                            expansionFactor: 2.4,
                            activeDotColor: AppColors.accent,
                            dotColor: AppColors.onEspressoSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
    );
  }
}

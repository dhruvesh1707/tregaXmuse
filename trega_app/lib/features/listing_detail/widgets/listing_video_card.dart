import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:video_player/video_player.dart';

import '../../../core/theme/app_colors.dart';
import '../../../core/widgets/trega_button.dart';
import '../../../core/widgets/trega_network_image.dart';

/// Poster-first player for a listing video.
///
/// Nothing loads until the buyer taps play: the poster frame (or the
/// first listing photo as a stand-in) shows with a play button and
/// the duration, so slow networks never see a blank spinner. On tap
/// the network controller initializes behind the poster, then plays.
/// Mobile recorders write the MP4 index at the end of the file;
/// Firebase Storage serves range requests and the platform players
/// fetch the tail first, so startup is acceptable and the poster
/// covers the wait. No autoplay, ever: a marketplace feed must not
/// start talking on its own.
class ListingVideoCard extends StatefulWidget {
  final String videoUrl;

  /// Poster frame uploaded with the video. Falls back to
  /// [fallbackImageUrl] (the first listing photo) when missing.
  final String? posterUrl;
  final String? fallbackImageUrl;

  /// Stored duration, shown before the player loads.
  final int? durationSec;

  /// True when the card sits on the espresso gallery backdrop
  /// instead of the cream detail sheet. Heading and caption
  /// switch to light colors so they stay readable on dark.
  final bool onDarkBackground;

  const ListingVideoCard({
    super.key,
    required this.videoUrl,
    this.posterUrl,
    this.fallbackImageUrl,
    this.durationSec,
    this.onDarkBackground = false,
  });

  @override
  State<ListingVideoCard> createState() => _ListingVideoCardState();
}

class _ListingVideoCardState extends State<ListingVideoCard> {
  VideoPlayerController? _controller;
  bool _starting = false;
  bool _muted = false;
  String? _error;

  @override
  void dispose() {
    _controller?.removeListener(_onTick);
    _controller?.dispose();
    super.dispose();
  }

  void _onTick() {
    if (mounted) setState(() {});
  }

  Future<void> _play() async {
    if (_starting) return;
    final existing = _controller;
    if (existing != null && existing.value.isInitialized) {
      if (existing.value.isPlaying) {
        await existing.pause();
      } else {
        await existing.play();
      }
      return;
    }
    setState(() {
      _starting = true;
      _error = null;
    });
    final controller = VideoPlayerController.networkUrl(
      Uri.parse(widget.videoUrl),
    );
    _controller = controller;
    controller.addListener(_onTick);
    try {
      await controller.initialize();
      if (!mounted) return;
      await controller.setVolume(_muted ? 0 : 1);
      await controller.play();
      if (!mounted) return;
      setState(() => _starting = false);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _starting = false;
        _error = 'Could not load the video. Check your connection '
            'and tap to retry.';
      });
    }
  }

  Future<void> _toggleMute() async {
    final controller = _controller;
    setState(() => _muted = !_muted);
    if (controller != null && controller.value.isInitialized) {
      await controller.setVolume(_muted ? 0 : 1);
    }
  }

  String _durationLabel(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final ready = controller != null && controller.value.isInitialized;
    final playing = ready && controller.value.isPlaying;
    final poster = (widget.posterUrl?.isNotEmpty ?? false)
        ? widget.posterUrl
        : widget.fallbackImageUrl;
    final storedDuration = widget.durationSec;

    final onDark = widget.onDarkBackground;
    // Cap the video height so a portrait recording cannot push
    // the heading and caption off the gallery viewport. The
    // aspect ratio is preserved; width shrinks to fit the cap.
    final maxVideoHeight = MediaQuery.sizeOf(context).height * 0.62;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Watch the item video',
          style: Theme.of(context).textTheme.titleMedium?.copyWith(
                color: onDark ? Colors.white : null,
              ),
        ),
        const SizedBox(height: 8),
        // Row centering, not Center/Align: the Column gives
        // unbounded height, and the row keeps a height-capped
        // portrait video centered in the card width.
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Flexible(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxVideoHeight),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(24),
                  child: AspectRatio(
                    aspectRatio:
                        ready ? controller.value.aspectRatio : 16 / 9,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (ready)
                  VideoPlayer(controller)
                else if (poster != null && poster.isNotEmpty)
                  // Decorative: the play button label carries
                  // the meaning.
                  ExcludeSemantics(
                    child: TregaNetworkImage(
                    imageUrl: poster,
                    fit: BoxFit.cover,
                    placeholder: (context, url) =>
                        Container(color: AppColors.tileBackground),
                    errorWidget: (context, url, error) =>
                        Container(color: AppColors.tileBackground),
                    ),
                  )
                else
                  Container(color: AppColors.espresso),
                // Tap anywhere toggles play and pause. The
                // whole surface is the button for screen
                // readers, labelled by state.
                Positioned.fill(
                  child: Semantics(
                    button: true,
                    label: playing
                        ? 'Pause video'
                        : (_starting ? 'Loading video' : 'Play video'),
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: _play,
                      child: const SizedBox.expand(),
                    ),
                  ),
                ),
                if (!playing)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Container(
                            width: 64,
                            height: 64,
                            decoration: BoxDecoration(
                              color: AppColors.accent,
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: Colors.white,
                                width: 2,
                              ),
                            ),
                            child: const Icon(
                              PhosphorIconsRegular.play,
                              size: 28,
                              color: AppColors.espresso,
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            _starting
                                ? 'Loading video...'
                                : (storedDuration != null &&
                                        storedDuration > 0
                                    ? 'Play, ${_durationLabel(Duration(seconds: storedDuration))}'
                                    : 'Play video'),
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w700,
                              fontSize: 13,
                              shadows: [
                                Shadow(
                                  color: Colors.black54,
                                  blurRadius: 6,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                if (ready)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 0, 4, 0),
                          child: Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 10, vertical: 5),
                                decoration: BoxDecoration(
                                  color: Colors.black
                                      .withValues(alpha: 0.35),
                                  borderRadius:
                                      BorderRadius.circular(999),
                                ),
                                child: Text(
                                  '${_durationLabel(controller.value.position)} / '
                                  '${_durationLabel(controller.value.duration)}',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              const Spacer(),
                              // The vendored Phosphor set has no speaker
                              // glyph, so mute is a labeled pill.
                              Semantics(
                                button: true,
                                label: _muted
                                    ? 'Unmute video'
                                    : 'Mute video',
                                child: TextButton(
                                onPressed: _toggleMute,
                                style: TextButton.styleFrom(
                                  backgroundColor:
                                      Colors.black.withValues(alpha: 0.35),
                                  foregroundColor: Colors.white,
                                  shape: RoundedRectangleBorder(
                                    borderRadius:
                                        BorderRadius.circular(999),
                                  ),
                                ),
                                child: Text(_muted ? 'Unmute' : 'Mute'),
                                ),
                              ),
                            ],
                          ),
                        ),
                        // Inset from the rounded corners and the
                        // bottom edge so the scrub bar never
                        // touches the card edge or the home
                        // indicator zone in the gallery.
                        Padding(
                          padding:
                              const EdgeInsets.fromLTRB(12, 2, 12, 8),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(999),
                            child: VideoProgressIndicator(
                              controller,
                              allowScrubbing: true,
                              colors: const VideoProgressColors(
                                playedColor: AppColors.accent,
                                bufferedColor: Colors.white38,
                                backgroundColor: Colors.white24,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          ],
        ),
        if (_error != null) ...[
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: AppColors.error.withValues(alpha: 0.35),
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _error!,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: AppColors.error,
                        ),
                  ),
                ),
                const SizedBox(width: 8),
                TregaButton(
                  label: 'Retry',
                  secondary: true,
                  expanded: false,
                  onPressed: _play,
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 6),
        Text(
          'Shot by the seller. Check the item matches this video '
          'when it arrives.',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: onDark ? AppColors.onEspressoSecondary : null,
              ),
        ),
      ],
    );
  }
}

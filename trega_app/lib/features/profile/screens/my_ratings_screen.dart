import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/firebase/firebase_providers.dart';
import '../../../core/models/rating.dart';
import '../../../core/models/user.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_shadows.dart';
import '../../../core/utils/format.dart';
import '../../../core/widgets/empty_state.dart';
import '../../../core/widgets/motion.dart';
import '../../../core/widgets/no_internet_state.dart';
import '../../../core/widgets/rating_stars.dart';
import '../../../core/widgets/safety_actions.dart';
import '../../../core/widgets/trega_app_bar.dart';
import '../../../core/widgets/trega_network_image.dart';
import '../../../core/widgets/trega_scaffold.dart';

/// Who left a rating, from the receiver point of view.
extension UserRatingDisplay on UserRating {
  String get fromLabel =>
      raterRole == 'buyer' ? 'From a buyer' : 'From a seller';
}

/// Ratings received by [uid], newest first.
///
/// Two equality filters (rateeUid, hidden == false): Firestore
/// serves multiple equality filters by merging single-field
/// indexes, so no composite index is needed, and the hidden filter
/// keeps the query provable against the ratings read rule. Sorting
/// happens in code.
Stream<List<UserRating>> watchReceivedRatings(
  WidgetRef ref,
  String uid,
) {
  // read, not watch: callers create this stream outside build
  // (initState, retry), and firestoreProvider is a stable
  // singleton, so no rebuild dependency is needed.
  return ref
      .read(firestoreProvider)
      .collection('ratings')
      .where('rateeUid', isEqualTo: uid)
      .where('hidden', isEqualTo: false)
      .snapshots()
      .map((snap) {
    final items = snap.docs
        .map((d) => UserRating.fromFirestore(d.data(), d.id))
        .toList();
    items.sort((a, b) {
      final at = a.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      final bt = b.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
      return bt.compareTo(at);
    });
    return items;
  });
}

/// Ratings list with its own loading, error and empty states.
/// [limit] trims it for the profile preview.
class ReceivedRatingsList extends ConsumerStatefulWidget {
  final String uid;
  final int? limit;

  const ReceivedRatingsList({super.key, required this.uid, this.limit});

  @override
  ConsumerState<ReceivedRatingsList> createState() =>
      _ReceivedRatingsListState();
}

class _ReceivedRatingsListState extends ConsumerState<ReceivedRatingsList>
    with AutomaticKeepAliveClientMixin {
  int _streamNonce = 0;

  // Kept alive in the profile list so scrolling away and back
  // never remounts the list into its waiting skeleton.
  @override
  bool get wantKeepAlive => true;

  // The stream is created once per uid and retry nonce, never in
  // build. A fresh stream instance on every parent rebuild makes
  // StreamBuilder resubscribe, flip to waiting, and flash the
  // skeleton over settled content, which reads as flicker in the
  // ratings section whenever anything above it rebuilds.
  late Stream<List<UserRating>> _ratingsStream;

  @override
  void initState() {
    super.initState();
    _ratingsStream = watchReceivedRatings(ref, widget.uid);
  }

  @override
  void didUpdateWidget(ReceivedRatingsList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.uid != widget.uid) {
      _ratingsStream = watchReceivedRatings(ref, widget.uid);
    }
  }

  void _retry() {
    setState(() {
      _streamNonce++;
      _ratingsStream = watchReceivedRatings(ref, widget.uid);
    });
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    // AnimatedSize smooths the one legitimate height change (first
    // load: skeleton to content) so the sections below glide
    // instead of jumping.
    return AnimatedSize(
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: StreamBuilder<List<UserRating>>(
      key: ValueKey(_streamNonce),
      stream: _ratingsStream,
      builder: (context, snap) {
        // Skeleton only before the first data lands. A waiting
        // snapshot that still carries data (resubscribe, metadata
        // tick) keeps rendering the settled list instead of
        // swapping heights under the user's finger.
        if (snap.connectionState == ConnectionState.waiting &&
            !snap.hasData) {
          return const RowSkeleton();
        }
        if (snap.hasError && !snap.hasData) {
          return errorStateFor(
            snap.error!,
            title: 'Couldn\'t load ratings',
            onRetry: _retry,
          );
        }
        final all = snap.data ?? const <UserRating>[];
        if (all.isEmpty) {
          return const EmptyState(
            icon: PhosphorIconsRegular.star,
            title: 'No ratings yet',
            subtitle:
                'Ratings appear here after a completed order, when the other side rates the experience.',
          );
        }
        final items =
            widget.limit == null ? all : all.take(widget.limit!).toList();
        return Column(
          children: [
            for (var i = 0; i < items.length; i++)
              Entrance(
                key: ValueKey('rating-${items[i].id}'),
                index: i % 8,
                child: _RatingTile(rating: items[i]),
              ),
          ],
        );
      },
      ),
    );
  }
}

/// One rating row: stars, words, date, and the listing it came
/// from (title and photo fetched by id, best-effort).
class _RatingTile extends ConsumerWidget {
  final UserRating rating;

  const _RatingTile({required this.rating});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final textTheme = Theme.of(context).textTheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        // NOTE: not const, Border.all has no const constructor.
        borderRadius: BorderRadius.circular(24),
        color: AppColors.surface,
        border: Border.all(color: AppColors.divider),
        boxShadow: AppShadows.soft,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              RatingStars(
                ratingAvg: rating.stars.toDouble(),
                ratingCount: 1,
                size: 15,
                showLabel: false,
              ),
              const SizedBox(width: 8),
              Text(
                rating.fromLabel,
                style: textTheme.bodySmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Spacer(),
              if (rating.createdAt != null)
                Text(
                  timeAgo(rating.createdAt!),
                  style: textTheme.bodySmall,
                ),
              // Safety menu (Guideline 1.2): report this rating,
              // or block the user who left it. Hidden on ratings
              // the viewer wrote themselves.
              _RatingSafetyMenu(rating: rating),
            ],
          ),
          if (rating.text.trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(rating.text.trim(), style: textTheme.bodyMedium),
          ],
          if (rating.listingId.isNotEmpty) ...[
            const SizedBox(height: 8),
            _RatingListingLine(listingId: rating.listingId),
          ],
        ],
      ),
    );
  }
}

/// Overflow menu on a rating row: report the rating, or block
/// the user who left it.
class _RatingSafetyMenu extends ConsumerWidget {
  final UserRating rating;

  const _RatingSafetyMenu({required this.rating});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final uid = ref.watch(currentUidProvider);
    if (uid == null || uid == rating.raterUid) {
      return const SizedBox.shrink();
    }
    return PopupMenuButton<String>(
      icon: const Icon(
        PhosphorIconsRegular.dotsThree,
        color: AppColors.textSecondary,
        size: 20,
      ),
      tooltip: 'Rating options',
      padding: EdgeInsets.zero,
      onSelected: (value) async {
        if (value == 'report') {
          await reportRatingFlow(context, ref, ratingId: rating.id);
        } else if (value == 'block') {
          await confirmAndBlockUser(
            context,
            ref,
            targetUid: rating.raterUid,
          );
        }
      },
      itemBuilder: (context) => const [
        PopupMenuItem<String>(
          value: 'report',
          child: Row(
            children: [
              Icon(PhosphorIconsRegular.flag, size: 18),
              SizedBox(width: 10),
              Text('Report rating'),
            ],
          ),
        ),
        PopupMenuItem<String>(
          value: 'block',
          child: Row(
            children: [
              Icon(PhosphorIconsRegular.prohibit, size: 18),
              SizedBox(width: 10),
              Text('Block user'),
            ],
          ),
        ),
      ],
    );
  }
}

/// Listing title and thumbnail for a rating row. A missing listing
/// (deleted after the sale) simply omits the line.
class _RatingListingLine extends ConsumerStatefulWidget {
  final String listingId;

  const _RatingListingLine({required this.listingId});

  @override
  ConsumerState<_RatingListingLine> createState() =>
      _RatingListingLineState();
}

class _RatingListingLineState extends ConsumerState<_RatingListingLine> {
  // The fetch future is created once per listing id, never in
  // build. A future created in build refires on every rebuild,
  // and the waiting snapshot collapses the line to zero height
  // before the data returns, so the tile flickers and shifts.
  late Future<Map<String, dynamic>?> _listingFuture;

  Future<Map<String, dynamic>?> _fetch() {
    return ref
        .read(firestoreProvider)
        .collection('listings')
        .doc(widget.listingId)
        .get()
        .then((doc) => doc.data())
        .catchError((_) => null);
  }

  @override
  void initState() {
    super.initState();
    _listingFuture = _fetch();
  }

  @override
  void didUpdateWidget(_RatingListingLine oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.listingId != widget.listingId) {
      _listingFuture = _fetch();
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Map<String, dynamic>?>(
      future: _listingFuture,
      builder: (context, snap) {
        // Reserve the line height while the first fetch runs so
        // the tile does not grow under the scroll. A listing
        // that is truly gone still omits the line after load.
        if (snap.connectionState == ConnectionState.waiting &&
            !snap.hasData) {
          return const SizedBox(height: 36);
        }
        final data = snap.data;
        if (data == null) return const SizedBox.shrink();
        final title = (data['title'] as String?)?.trim() ?? '';
        if (title.isEmpty) return const SizedBox.shrink();
        final photos = (data['photos'] as List?)?.whereType<String>();
        final photo =
            (photos != null && photos.isNotEmpty) ? photos.first : null;
        return Row(
          children: [
            if (photo != null)
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: TregaNetworkImage(
                  imageUrl: photo,
                  width: 36,
                  height: 36,
                  fit: BoxFit.cover,
                  errorWidget: (_, __, ___) => const SizedBox.shrink(),
                ),
              ),
            if (photo != null) const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Full ratings screen: summary header plus every rating received.
class MyRatingsScreen extends ConsumerWidget {
  const MyRatingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final uid = ref.watch(currentUidProvider);
    return TregaScaffold(
      appBar: TregaAppBar(title: const Text('My ratings')),
      body: uid == null
          ? const EmptyState(
              icon: PhosphorIconsRegular.star,
              title: 'Not signed in',
              subtitle: 'Sign in to see your ratings.',
            )
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                _RatingsSummary(uid: uid),
                const SizedBox(height: 16),
                ReceivedRatingsList(uid: uid),
              ],
            ),
    );
  }
}

/// Average, count and completed sales from the user doc aggregates
/// (server-written by the rating and settlement paths).
class _RatingsSummary extends ConsumerStatefulWidget {
  final String uid;

  const _RatingsSummary({required this.uid});

  @override
  ConsumerState<_RatingsSummary> createState() => _RatingsSummaryState();
}

class _RatingsSummaryState extends ConsumerState<_RatingsSummary>
    with AutomaticKeepAliveClientMixin {
  // One stream per uid, created outside build so rebuilds do not
  // resubscribe and re-render the summary from a waiting snapshot.
  late Stream<AppUser?> _userStream;

  // Kept alive in the See all list so scrolling down through the
  // ratings and back never remounts the summary into a waiting
  // snapshot. Without this, the remount rendered hollow stars
  // and the two-line fallback text for a frame, then shrank a
  // line when the real user doc landed.
  @override
  bool get wantKeepAlive => true;

  // Last settled user doc. A waiting snapshot that arrives after
  // real data (resubscribe, metadata tick) keeps rendering this
  // instead of flashing the zero state, matching
  // ReceivedRatingsList above.
  AppUser? _lastUser;
  bool _settledOnce = false;

  @override
  void initState() {
    super.initState();
    _userStream = ref.read(firestoreServiceProvider).watchUser(widget.uid);
  }

  @override
  void didUpdateWidget(_RatingsSummary oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.uid != widget.uid) {
      _lastUser = null;
      _settledOnce = false;
      _userStream =
          ref.read(firestoreServiceProvider).watchUser(widget.uid);
    }
  }

  void _retry() {
    setState(() {
      _settledOnce = false;
      _userStream = ref.read(firestoreServiceProvider).watchUser(widget.uid);
    });
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    // AnimatedSize smooths the one legitimate height change
    // (first load: skeleton to content), same as the ratings
    // list, so the section below glides instead of jumping.
    return AnimatedSize(
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: StreamBuilder<AppUser?>(
        stream: _userStream,
        builder: (context, snap) {
          if (snap.connectionState != ConnectionState.waiting) {
            _settledOnce = true;
            if (snap.hasData) _lastUser = snap.data;
          }
          final user = snap.hasData ? snap.data : _lastUser;
          final textTheme = Theme.of(context).textTheme;
          return Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              // NOTE: not const, Border.all has no const constructor.
              borderRadius: BorderRadius.circular(24),
              color: AppColors.surface,
              border: Border.all(color: AppColors.divider),
              boxShadow: AppShadows.soft,
            ),
            child: _summaryContent(context, snap, user, textTheme),
          );
        },
      ),
    );
  }

  Widget _summaryContent(
    BuildContext context,
    AsyncSnapshot<AppUser?> snap,
    AppUser? user,
    TextTheme textTheme,
  ) {
    // Skeleton only before the first data lands, sized to the
    // settled card (stars row, gap, one text line) so the card
    // does not grow or shrink under the scroll.
    if (!_settledOnce) {
      return const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ShimmerBox(width: 180, height: 22),
          SizedBox(height: 8),
          ShimmerBox(width: 220, height: 16),
        ],
      );
    }
    if (snap.hasError && user == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Couldn\'t load your rating summary.',
            style: textTheme.bodyMedium,
          ),
          TextButton(
            onPressed: _retry,
            child: const Text('Retry'),
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        RatingStars(
          ratingAvg: user?.ratingAvg ?? 0,
          ratingCount: user?.ratingCount ?? 0,
          size: 22,
        ),
        const SizedBox(height: 8),
        Text(
          (user?.completedSales ?? 0) > 0
              ? '${user!.completedSales} completed '
                  '${user.completedSales == 1 ? 'sale' : 'sales'} on Trega'
              : 'Completed sales will show here after your first order settles.',
          style: textTheme.bodyMedium,
        ),
      ],
    );
  }
}

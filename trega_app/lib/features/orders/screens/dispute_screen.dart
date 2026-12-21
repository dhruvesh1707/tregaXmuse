import 'dart:async';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart' hide Order;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';

import '../../../core/firebase/firebase_providers.dart';
import '../../../core/network/connectivity_service.dart';
import '../../../core/widgets/error_state.dart';
import '../../../core/widgets/motion.dart';
import '../../../core/widgets/offline_saved_banner.dart';
import '../../../core/firebase/functions_service.dart';
import '../../../core/models/order.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_gradients.dart';
import '../../../core/theme/app_shadows.dart';
import '../../../core/utils/format.dart';
import '../../../core/widgets/glass_sheet.dart';
import '../../../core/widgets/no_internet_state.dart';
import '../../../core/widgets/trega_button.dart';
import '../../../core/widgets/trega_scaffold.dart';
import '../../../core/widgets/trega_toast.dart';
import '../../home/providers/listing_providers.dart';

DateTime? _rawDate(dynamic value) {
  if (value is Timestamp) return value.toDate();
  if (value is DateTime) return value;
  if (value is String) return DateTime.tryParse(value);
  if (value is int) return DateTime.fromMillisecondsSinceEpoch(value);
  return null;
}

/// Short time-left text for the support deadline.
String _timeLeftText(DateTime deadline, DateTime now) {
  final diff = deadline.difference(now);
  if (diff.isNegative) return 'ended';
  if (diff.inDays > 0) return '${diff.inDays}d ${diff.inHours % 24}h';
  if (diff.inHours > 0) return '${diff.inHours}h ${diff.inMinutes % 60}m';
  if (diff.inMinutes > 0) return '${diff.inMinutes}m';
  return 'under a minute';
}

/// Espresso header zone: the solid espresso gradient behind a plain
/// [AppBar], so the automatic back button and title keep working
/// exactly as on the tracking screen. Rounded bottom corners let the
/// cream body show through at the edges.
class _EspressoHeader extends StatelessWidget implements PreferredSizeWidget {
  final Widget title;

  const _EspressoHeader({required this.title});

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) {
    return AppBar(
      title: title,
      centerTitle: true,
      backgroundColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      surfaceTintColor: Colors.transparent,
      foregroundColor: Colors.white,
      systemOverlayStyle: SystemUiOverlayStyle.light,
      titleTextStyle: Theme.of(context).textTheme.titleLarge?.copyWith(
            color: Colors.white,
          ),
      flexibleSpace: Container(
        decoration: BoxDecoration(
          gradient: AppGradients.headerEspresso,
          borderRadius: const BorderRadius.vertical(
            bottom: Radius.circular(24),
          ),
        ),
      ),
    );
  }
}

/// Report a problem with a delivered order, inside the 72-hour support
/// window. One report per order, enforced server-side; filing freezes
/// the seller's payout until the Trega team resolves the report.
///
/// Streams `orders/{orderId}` from Firestore for the item summary and
/// the delivery time the window runs from.
class DisputeScreen extends ConsumerStatefulWidget {
  static const String routeName = '/orders/dispute';

  final String? orderId;

  const DisputeScreen({super.key, this.orderId});

  @override
  ConsumerState<DisputeScreen> createState() => _DisputeScreenState();
}

class _DisputeScreenState extends ConsumerState<DisputeScreen> {
  /// Bumped on retry so the [StreamBuilder] below gets a new key and
  /// resubscribes to a fresh order stream.
  int _nonce = 0;

  @override
  Widget build(BuildContext context) {
    final id = widget.orderId;
    if (id == null) {
      return TregaScaffold(
        appBar: const _EspressoHeader(title: Text('Report a problem')),
        body: TregaErrorState(
          title: 'Order not found',
          subtitle:
              'This report link is missing its order number. Go back to tracking and try again.',
          retryLabel: 'Go back',
          onRetry: () => Navigator.of(context).pop(),
        ),
      );
    }
    // Raw document stream: the support window math needs
    // courierDeliveredAt alongside deliveredAt. Firestore persistence
    // serves the cached document offline.
    final stream = ref
        .watch(firestoreProvider)
        .collection('orders')
        .doc(id)
        .snapshots();
    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      key: ValueKey(_nonce),
      stream: stream,
      builder: (context, snap) {
        if (snap.hasError) {
          return TregaScaffold(
            appBar: const _EspressoHeader(title: Text('Report a problem')),
            body: errorStateFor(
              snap.error!,
              title: 'Couldn\'t load this order',
              onRetry: () => setState(() => _nonce++),
            ),
          );
        }
        if (snap.connectionState == ConnectionState.waiting &&
            !snap.hasData) {
          return const TregaScaffold(
            appBar: _EspressoHeader(title: Text('Report a problem')),
            body: _DisputeSkeleton(),
          );
        }
        final data = snap.data?.data();
        if (data == null) {
          return TregaScaffold(
            appBar: const _EspressoHeader(title: Text('Report a problem')),
            body: TregaErrorState(
              title: 'Order not found',
              subtitle:
                  'This order could not be found. Go back to tracking and try again.',
              retryLabel: 'Try again',
              onRetry: () => setState(() => _nonce++),
            ),
          );
        }
        final order = OrderFirestore.fromFirestore(data, id);
        return _DisputeForm(order: order, data: data);
      },
    );
  }
}

/// Skeleton of the report form while the order loads.
class _DisputeSkeleton extends StatelessWidget {
  const _DisputeSkeleton();

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        const OfflineSavedBanner(
          message: 'You are offline, showing saved order details',
        ),
        Expanded(
          child: ListView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: const EdgeInsets.all(16),
            children: const [
              ShimmerBox(width: double.infinity, height: 90),
              SizedBox(height: 16),
              ShimmerBox(width: 180, height: 18),
              SizedBox(height: 12),
              ShimmerBox(width: double.infinity, height: 52),
              SizedBox(height: 8),
              ShimmerBox(width: double.infinity, height: 52),
              SizedBox(height: 16),
              ShimmerBox(width: double.infinity, height: 120),
            ],
          ),
        ),
      ],
    );
  }
}

class _DisputeForm extends ConsumerStatefulWidget {
  final Order order;
  final Map<String, dynamic> data;

  const _DisputeForm({required this.order, required this.data});

  @override
  ConsumerState<_DisputeForm> createState() => _DisputeFormState();
}

class _DisputeFormState extends ConsumerState<_DisputeForm> {
  static const _reasons = <(String, String)>[
    ('not_as_described', 'Item not as described'),
    ('damaged', 'Damaged or defective'),
    ('wrong_item', 'Wrong item received'),
    ('other', 'Something else'),
  ];

  static const _maxPhotos = 4;

  String _reason = 'not_as_described';
  final _descriptionController = TextEditingController();
  final _photos = <XFile>[];
  bool _submitting = false;
  String? _error;
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    // The support countdown stays honest while the form is open.
    _ticker = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _descriptionController.dispose();
    super.dispose();
  }

  DateTime? get _courierDeliveredAt =>
      _rawDate(widget.data['courierDeliveredAt']);

  /// Support window start: buyer confirm time when set, else the
  /// auto-confirm moment 48 hours after courier delivery.
  DateTime? get _windowStart =>
      widget.order.deliveredAt ??
      _courierDeliveredAt?.add(const Duration(hours: 48));

  DateTime? get _deadline => _windowStart?.add(const Duration(hours: 72));

  /// The window runs 72 hours from the window start (buyer confirm,
  /// or courier delivery plus 48 hours when unconfirmed), so a buyer
  /// can report a problem as soon as the courier marks delivered.
  /// The tracking screen gates the entry point, but this screen
  /// re-checks: it can be reached from a stale state, and the server
  /// enforces the same rule.
  bool get _windowOpen {
    final deadline = _deadline;
    if (deadline == null) return false;
    if (_courierDeliveredAt == null && widget.order.deliveredAt == null) {
      return false;
    }
    if (widget.order.status != OrderStatus.delivered) return false;
    if (widget.order.disputeStatus == 'open' ||
        widget.order.disputeStatus == 'resolved') {
      return false;
    }
    return DateTime.now().isBefore(deadline);
  }

  String get _closedMessage {
    if (widget.order.disputeStatus == 'open') {
      return 'A report already exists for this order and is under review. '
          'We will update you here.';
    }
    if (widget.order.disputeStatus == 'resolved') {
      return 'The report for this order was already resolved.';
    }
    if (_deadline == null) {
      return 'This order has no delivery record yet. Once the courier '
          'marks it delivered, you can report a problem here.';
    }
    return 'The 72 hour support window for this order has closed. '
        'Write to contact@trega.in and we will still help.';
  }

  Future<void> _addPhoto() async {
    if (_photos.length >= _maxPhotos) return;
    final source = await showGlassSheet<ImageSource>(
      context: context,
      builder: (sheetContext) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(PhosphorIconsRegular.camera),
            title: const Text('Take a photo'),
            onTap: () => Navigator.of(sheetContext).pop(ImageSource.camera),
          ),
          ListTile(
            leading: const Icon(PhosphorIconsRegular.images),
            title: const Text('Choose from gallery'),
            onTap: () => Navigator.of(sheetContext).pop(ImageSource.gallery),
          ),
        ],
      ),
    );
    if (source == null || !mounted) return;
    // 2048px, same as listing photos: damage detail must stay sharp
    // under zoom, and the evidence is read by a human, not a feed.
    final image = await ImagePicker().pickImage(
      source: source,
      maxWidth: 2048,
      maxHeight: 2048,
      imageQuality: 85,
    );
    if (image == null || !mounted) return;
    setState(() => _photos.add(image));
  }

  Future<void> _submit() async {
    if (_submitting) return;
    if (isDeviceOffline) {
      setState(() {
        _error =
            'You are offline. Connect to the internet and tap Send report again. Your text and photos stay on this screen.';
      });
      return;
    }
    final description = _descriptionController.text.trim();
    if (description.length < 10) {
      setState(() {
        _error = 'Please describe what happened in at least 10 characters.';
      });
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      var photoUrls = const <String>[];
      if (_photos.isNotEmpty) {
        photoUrls = await ref
            .read(storageServiceProvider)
            .uploadDisputeEvidence(widget.order.id, _photos);
      }
      await ref.read(functionsServiceProvider).fileDispute(
            orderId: widget.order.id,
            reason: _reason,
            description: description,
            photoUrls: photoUrls,
          );
      if (!mounted) return;
      await showTregaToast(
        context,
        'Your report is with the Trega team. We will update you here.',
        title: 'Report sent',
        kind: TregaToastKind.success,
      );
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = isNetworkError(e)
            ? 'You are offline. Connect to the internet and tap Send report again. Your text and photos stay on this screen.'
            : functionsErrorMessage(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    // Same title resolution as the tracking screen: live listing
    // first, purchase-time snapshot when the listing is gone.
    final listingAsync =
        ref.watch(listingDetailProvider(widget.order.listing.id));
    final title = listingAsync.valueOrNull?.product.title ??
        widget.order.listingTitle ??
        'Listing unavailable';
    final now = DateTime.now();
    final deadline = _deadline;
    final courierDeliveredAt = _courierDeliveredAt;

    return TregaScaffold(
      appBar: const _EspressoHeader(title: Text('Report a problem')),
      body: Column(
        children: [
          const OfflineSavedBanner(
            message: 'You are offline, showing saved order details',
          ),
          Expanded(
            child: ListView(
              keyboardDismissBehavior:
                  ScrollViewKeyboardDismissBehavior.onDrag,
              padding: const EdgeInsets.all(16),
              children: [
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: BorderRadius.circular(24),
              border: Border.all(color: AppColors.divider),
              boxShadow: AppShadows.card,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: textTheme.titleMedium,
                ),
                const SizedBox(height: 4),
                Text(
                  'Order ${widget.order.id.toUpperCase()} · '
                  '${formatINR(widget.order.amount)}',
                  style: textTheme.bodySmall,
                ),
                if (courierDeliveredAt != null &&
                    widget.order.deliveredAt == null) ...[
                  const SizedBox(height: 8),
                  Text(
                    'The courier marked this delivered on '
                    '${formatDayTime(courierDeliveredAt)}. You can report a problem now, even before confirming delivery.',
                    style: textTheme.bodySmall?.copyWith(
                      color: AppColors.textSecondary,
                    ),
                  ),
                ],
                if (deadline != null && _windowOpen) ...[
                  const SizedBox(height: 8),
                  Text(
                    'You can report a problem until '
                    '${formatDayTime(deadline)} '
                    '(${_timeLeftText(deadline, now)} left).',
                    style: textTheme.bodySmall?.copyWith(
                      color: AppColors.textSecondary,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 16),
          if (!_windowOpen) ...[
            Container(
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: AppColors.tileBackground,
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: AppColors.divider),
              ),
              child: Text(
                _closedMessage,
                style: textTheme.bodyMedium,
              ),
            ),
            const SizedBox(height: 16),
            TregaButton(
              label: 'Back to tracking',
              secondary: true,
              onPressed: () => Navigator.of(context).pop(),
            ),
          ] else ...[
            Text('What went wrong?', style: textTheme.titleMedium),
            const SizedBox(height: 12),
            for (final (value, label) in _reasons) ...[
              _ReasonOption(
                label: label,
                selected: _reason == value,
                onTap: () => setState(() => _reason = value),
              ),
              const SizedBox(height: 8),
            ],
            const SizedBox(height: 8),
            Text('Tell us what happened', style: textTheme.titleMedium),
            const SizedBox(height: 12),
            TextField(
              controller: _descriptionController,
              maxLines: 5,
              maxLength: 1000,
              textCapitalization: TextCapitalization.sentences,
              decoration: const InputDecoration(
                labelText: 'What happened?',
                hintText: 'Describe the problem with the item you received.',
                alignLabelWithHint: true,
              ),
            ),
            const SizedBox(height: 16),
            Text('Photos (optional)', style: textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(
              'Photos help us resolve this faster, especially for damage '
              'or wrong-item reports. Up to $_maxPhotos.',
              style: textTheme.bodySmall?.copyWith(
                color: AppColors.textSecondary,
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (var i = 0; i < _photos.length; i++)
                  _PhotoThumb(
                    file: _photos[i],
                    onRemove: () => setState(() => _photos.removeAt(i)),
                  ),
                if (_photos.length < _maxPhotos)
                  _AddPhotoButton(onTap: _addPhoto),
              ],
            ),
            if (_error != null) ...[
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: AppColors.tileBackground,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: AppColors.divider),
                ),
                child: Text(
                  _error!,
                  style: textTheme.bodyMedium?.copyWith(
                    color: AppColors.primary,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 24),
            TregaButton(
              label: _submitting ? 'Sending report…' : 'Send report',
              onPressed: _submitting ? null : _submit,
            ),
            const SizedBox(height: 12),
            Text(
              'Filing this report pauses the seller\'s payout until the '
              'Trega team reviews it. Change of mind after a delivery '
              'that matches the listing does not qualify for a refund.',
              style: textTheme.bodySmall?.copyWith(
                color: AppColors.textSecondary,
              ),
              textAlign: TextAlign.center,
            ),
          ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ReasonOption extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _ReasonOption({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(16),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          color: selected ? AppColors.tileBackground : AppColors.surface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: selected ? AppColors.primary : AppColors.divider,
            width: selected ? 1.5 : 1,
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      fontWeight:
                          selected ? FontWeight.w700 : FontWeight.w500,
                    ),
              ),
            ),
            if (selected)
              const Icon(
                PhosphorIconsRegular.checkCircle,
                color: AppColors.primary,
              ),
          ],
        ),
      ),
    );
  }
}

class _PhotoThumb extends StatelessWidget {
  final XFile file;
  final VoidCallback onRemove;

  const _PhotoThumb({required this.file, required this.onRemove});

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Image.file(
            File(file.path),
            width: 72,
            height: 72,
            fit: BoxFit.cover,
          ),
        ),
        Positioned(
          top: 2,
          right: 2,
          child: InkWell(
            onTap: onRemove,
            borderRadius: BorderRadius.circular(999),
            child: Container(
              padding: const EdgeInsets.all(2),
              decoration: const BoxDecoration(
                color: Colors.black54,
                shape: BoxShape.circle,
              ),
              child: const Icon(
                PhosphorIconsRegular.x,
                size: 14,
                color: Colors.white,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _AddPhotoButton extends StatelessWidget {
  final VoidCallback onTap;

  const _AddPhotoButton({required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        width: 72,
        height: 72,
        decoration: BoxDecoration(
          color: AppColors.tileBackground,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: AppColors.divider),
        ),
        child: const Icon(
          PhosphorIconsRegular.plus,
          color: AppColors.primary,
        ),
      ),
    );
  }
}

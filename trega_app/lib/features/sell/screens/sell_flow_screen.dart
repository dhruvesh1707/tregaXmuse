import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';

import '../../../core/widgets/trega_scaffold.dart';
import '../../../core/widgets/trega_app_bar.dart';
import '../../../core/analytics/analytics_service.dart';
import '../../../core/config/app_config.dart';
import '../../../core/firebase/firebase_providers.dart';
import '../../../core/location/location_capture.dart';
import '../../../core/location/pickup_location_section.dart';
import '../../../core/media/photo_hash.dart';
import '../../../core/media/video_pipeline.dart';
import '../../../core/marketplace/fee_config.dart';
import '../../../core/listings/listing_questions.dart';
import '../../../core/models/category.dart';
import '../../../core/models/product.dart';
import '../../../core/models/saved_address.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_gradients.dart';
import '../../../core/theme/app_shadows.dart';
import '../../../core/widgets/glass_dialog.dart';
import '../../../core/utils/format.dart';
import '../../../core/utils/pincode_lookup.dart';
import '../../../core/widgets/motion.dart';
import '../../../core/widgets/trega_button.dart';
import '../../../core/widgets/trega_toast.dart';
import '../../home/providers/listing_providers.dart';
import '../../profile/screens/kyc_screen.dart';

/// Multi-step "Sell in 30 seconds" flow (OLX-style, category-first).
///
/// Steps: 1) Category  2) Photos & video  3) Details  4) Price
/// 5) Pickup address  6) Review & publish.
///
/// Media is captured with the camera only, gallery uploads are disabled by
/// policy (trust & safety). A short product video is required for new
/// listings (the `videoRequired` feature flag can roll that back). Media
/// uploads to Firebase Storage (`listingMedia/{listingId}/…`), then one
/// final update attaches photos, photo hashes, video and location to the
/// listing document; the server runs its safety checks on that update
/// and flips the listing to `live` or `pending` for review.
///
/// The pickup address is captured as structured fields (street, landmark,
/// city, state, PIN) and stored under `listings/{id}/private/details`
/// (seller + admin eyes only, never public).
class SellFlowScreen extends ConsumerStatefulWidget {
  static const String routeName = '/sell';

  const SellFlowScreen({super.key});

  @override
  ConsumerState<SellFlowScreen> createState() => _SellFlowScreenState();
}

/// Formats a price field with Indian digit grouping (1,38,000) as you type.
class _IndianGroupingFormatter extends TextInputFormatter {
  static String group(String digits) {
    if (digits.length <= 3) return digits;
    final tail = digits.substring(digits.length - 3);
    var head = digits.substring(0, digits.length - 3);
    final parts = <String>[];
    while (head.length > 2) {
      parts.insert(0, head.substring(head.length - 2));
      head = head.substring(0, head.length - 2);
    }
    if (head.isNotEmpty) parts.insert(0, head);
    return '${parts.join(',')},$tail';
  }

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    final digits = newValue.text.replaceAll(RegExp(r'[^0-9]'), '');
    if (digits.isEmpty) return newValue.copyWith(text: '');
    final formatted = group(digits);
    return TextEditingValue(
      text: formatted,
      selection: TextSelection.collapsed(offset: formatted.length),
    );
  }
}

class _SellFlowScreenState extends ConsumerState<SellFlowScreen> {
  static const _lastStep = 5;

  static const _stepTitles = [
    'Category',
    'Photos & video',
    'Details',
    'Price',
    'Pickup address',
    'Review',
  ];

  /// Local draft (SharedPreferences), restored when the seller returns
  /// mid-flow, cleared on publish or discard. Photos survive only while
  /// their camera files still exist on disk.
  static const _draftKey = 'sell_draft_v1';
  bool _draftRestored = false;

  /// PIN autofill: last PIN successfully looked up, and whether a lookup
  /// is in flight (shows the 'Looking up…' hint).
  String _lastFetchedPin = '';
  bool _fetchingPin = false;

  int _step = 0;
  /// Slide direction of the last step change (+1 forward, -1 back) and a
  /// counter bumped on every navigation so the entering step's transition
  /// replays even when revisiting a step.
  int _direction = 1;
  int _navCount = 0;

  /// One key per step body, so the active step can be scrolled
  /// into view after navigation. The Material Stepper only
  /// auto-scrolls on header taps, never on Continue, which left
  /// the Price fields below the fold behind the collapsing
  /// Details body.
  final List<GlobalKey> _stepKeys =
      List.generate(6, (_) => GlobalKey());

  /// Scrolls the active step body to the top of the Stepper
  /// viewport. Runs after the frame that changes the step, and
  /// again after the Stepper size animation settles, so layout
  /// drift during the collapse cannot strand the fields.
  void _scrollToActiveStep() {
    void reveal(Duration duration) {
      if (!mounted) return;
      final stepContext = _stepKeys[_step].currentContext;
      if (stepContext == null) return;
      Scrollable.ensureVisible(
        stepContext,
        // 0.14 leaves room for the step header row above the
        // body, so the title stays in view with the fields.
        alignment: 0.14,
        duration: duration,
        curve: Curves.easeOutCubic,
      );
    }

    WidgetsBinding.instance.addPostFrameCallback(
      (_) => reveal(const Duration(milliseconds: 280)),
    );
    Future.delayed(
      const Duration(milliseconds: 340),
      () => reveal(const Duration(milliseconds: 200)),
    );
  }

  final _titleController = TextEditingController();
  final _descriptionController = TextEditingController();
  final _priceController = TextEditingController();
  // Structured pickup address (India): house/street, landmark, city,
  // state, PIN, separate fields like other marketplace apps, so the
  // team can actually route a pickup from it.
  final _addrLine1Controller = TextEditingController();
  final _addrLine2Controller = TextEditingController();
  final _addrCityController = TextEditingController();
  final _addrStateController = TextEditingController();
  final _addrPinController = TextEditingController();
  // Payout UPI ID, prefilled from the seller's saved value, saved back
  // on publish. Owner-only, like the pickup address.
  final _upiController = TextEditingController();
  // Serial number or IMEI for categories that capture one
  // (mobiles, laptops, cameras, gaming). Full value goes to
  // private/details; only the masked form is public.
  final _serialController = TextEditingController();
  String? _serialError;
  String? _selectedSavedAddressId;

  /// The prepared product video (compressed, with poster), once
  /// the seller records one. Null until then.
  ProcessedVideo? _processedVideo;
  bool _videoProcessing = false;
  double? _videoCompressProgress;
  String? _videoError;

  /// The chosen pickup location: GPS point or explicit manual
  /// fallback. Null until the seller picks one.
  PickupLocationData? _pickupLocation;

  /// New-seller limit state, loaded on entry and refreshed at
  /// publish. Null while loading or when the read failed; the
  /// server enforces the same cap either way.
  int? _completedSales;
  int? _activeListings;

  /// Publish resume state. A failed publish keeps the draft id and
  /// every finished upload, so Retry continues where it stopped
  /// instead of creating a second draft. Changing media, serial,
  /// location or address clears the finished steps.
  String? _publishListingId;
  List<String>? _uploadedPhotoUrls;
  String? _uploadedVideoUrl;
  String? _uploadedPosterUrl;
  bool _posterDone = false;
  String? _publishStageLabel;
  double? _publishProgress;
  bool _publishFailed = false;

  String? _categoryId;
  /// Guided description answers, keyed by question id, plus the
  /// optional questions the seller chose to skip. Cleared whenever
  /// the category changes, since each category has its own set. The
  /// purchase date also keeps its raw year and month picks under
  /// sub-keys; the combined string lives under the question id.
  final Map<String, String> _specAnswers = {};
  final Set<String> _skippedQuestions = {};
  final Map<String, TextEditingController> _specTextControllers = {};
  Condition _condition = Condition.likeNew;
  bool _negotiable = true;
  bool _publishing = false;
  String? _error;

  final List<XFile> _pickedMedia = [];

  /// Most photos a listing can carry. Caps upload time and feed weight;
  /// the photo step shows the cap next to the Add tile.
  static const _maxPhotos = 8;

  @override
  void dispose() {
    for (final c in _specTextControllers.values) {
      c.dispose();
    }
    _titleController.dispose();
    _descriptionController.dispose();
    _priceController.dispose();
    _addrLine1Controller.dispose();
    _addrLine2Controller.dispose();
    _addrCityController.dispose();
    _addrStateController.dispose();
    _addrPinController.dispose();
    _upiController.dispose();
    _serialController.dispose();
    super.dispose();
  }

  /// Camera-only capture (policy: no gallery uploads). One photo per tap,
  /// tapping "Add" again captures another, up to [_maxPhotos].
  ///
  /// Photos are capped at 2048px on the long side at capture: a phone
  /// screen shows ~1080px, so 2048 stays sharp even under deep zoom,
  /// while full camera resolution (4000px+) only made uploads and the
  /// feed slow. Quality stays 85.
  Future<void> _pickMedia() async {
    if (_pickedMedia.length >= _maxPhotos) {
      setState(() => _error = 'You can add up to $_maxPhotos photos.');
      return;
    }
    final file = await ImagePicker().pickImage(
      source: ImageSource.camera,
      imageQuality: 85,
      maxWidth: 2048,
      maxHeight: 2048,
    );
    if (file == null) return;
    setState(() => _pickedMedia.add(file));
    _resetPublishUploads();
    _saveDraft();
  }

  /// Camera-only product video, capped at 45 seconds by the
  /// recorder, then validated and compressed to 720p by
  /// [VideoPipeline]. Every failure renders in [_videoError] next
  /// to the video section, never silently.
  Future<void> _pickVideo() async {
    if (_videoProcessing) return;
    setState(() => _videoError = null);
    final file = await ImagePicker().pickVideo(
      source: ImageSource.camera,
      maxDuration: const Duration(seconds: VideoPipeline.maxDurationSec),
    );
    if (file == null) return;
    setState(() {
      _videoProcessing = true;
      _videoCompressProgress = 0;
    });
    try {
      final processed = await VideoPipeline.process(
        file.path,
        onProgress: (progress) {
          if (mounted) {
            setState(() => _videoCompressProgress = progress);
          }
        },
      );
      if (!mounted) return;
      setState(() {
        _processedVideo = processed;
        _videoProcessing = false;
        _videoCompressProgress = null;
        _error = null;
      });
      _resetPublishUploads();
      _saveDraft();
    } on VideoProcessingException catch (e) {
      if (!mounted) return;
      setState(() {
        _videoProcessing = false;
        _videoCompressProgress = null;
        _videoError = e.message;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _videoProcessing = false;
        _videoCompressProgress = null;
        _videoError =
            'The video could not be prepared. Please record it again.';
      });
    }
  }

  void _removeVideo() {
    setState(() {
      _processedVideo = null;
      _videoError = null;
    });
    _resetPublishUploads();
    _saveDraft();
  }

  /// Clears finished publish steps after the seller changes
  /// anything that feeds them. The draft listing id is kept, so a
  /// retry reuses the same draft instead of orphaning a new one.
  void _resetPublishUploads() {
    _uploadedPhotoUrls = null;
    _uploadedVideoUrl = null;
    _uploadedPosterUrl = null;
    _posterDone = false;
    _publishFailed = false;
  }

  /// Loads the seller's completed-sales count and active listing
  /// count for the new-seller limit banner. Best-effort: publish
  /// re-checks before creating anything.
  Future<void> _loadSellerLimits() async {
    final uid = ref.read(currentUidProvider);
    if (uid == null) return;
    try {
      final firestore = ref.read(firestoreServiceProvider);
      final me = await firestore.getUser(uid);
      final count = await firestore.countSellerActiveListings(uid);
      if (!mounted) return;
      setState(() {
        _completedSales = me?.completedSales;
        _activeListings = count;
      });
    } catch (_) {
      // The banner simply stays hidden; publish still enforces.
    }
  }

  bool get _isNewSeller => _completedSales != null && _completedSales == 0;

  FeatureFlags get _flags =>
      ref.read(featureFlagsProvider).valueOrNull ?? FeatureFlags.defaults;

  double? get _parsedPrice {
    final digits = _priceController.text.replaceAll(RegExp(r'[^0-9]'), '');
    if (digits.isEmpty) return null;
    return double.tryParse(digits);
  }

  Category? _selectedCategory(List<Category> categories) {
    for (final c in categories) {
      if (c.id == _categoryId) return c;
    }
    return null;
  }

  /// Median asking price of live listings in the chosen category, when
  /// there are enough to be meaningful.
  String? _similarPriceHint(List<Category> categories) {
    if (_categoryId == null) return null;
    final feed = ref.watch(liveListingsProvider).valueOrNull?.listings;
    if (feed == null) return null;
    final prices = feed
        .where((l) => l.product.categoryId == _categoryId)
        .map((l) => l.price)
        .toList()
      ..sort();
    if (prices.length < 3) return null;
    final median = prices[prices.length ~/ 2];
    final name = _selectedCategory(categories)?.name ?? 'this category';
    return 'Similar $name items are listed around ${formatINR(median)}';
  }

  /// Per-step validation when tapping Continue.
  bool _validateStep(int step) {
    switch (step) {
      case 0:
        if (_categoryId == null) {
          setState(() => _error = 'Pick a category to continue.');
          return false;
        }
        return true;
      case 1:
        if (_pickedMedia.isEmpty) {
          setState(() => _error = 'Add at least one photo of your item.');
          return false;
        }
        if (_videoProcessing) {
          setState(
              () => _error = 'Wait for the video to finish preparing.',);
          return false;
        }
        if (_flags.videoRequired && _processedVideo == null) {
          setState(() => _error =
              'Record a short video of your item working. Buyers trust listings with video.',);
          return false;
        }
        return true;
      case 2:
        if (_titleController.text.trim().isEmpty) {
          setState(() => _error = 'Give your item a title.');
          return false;
        }
        if (categoryNeedsSerial(_categoryId)) {
          final serialError =
              validateSerial(_categoryId, _serialController.text);
          if (serialError != null) {
            setState(() {
              _serialError = serialError;
              _error = serialError;
            });
            return false;
          }
        }
        if (_categoryId != null) {
          final missing = questionsForCategory(_categoryId!)
              .where((q) => q.required && !_isQuestionAnswered(q))
              .toList();
          if (missing.isNotEmpty) {
            final names = missing.map((q) => q.label).join(' and ');
            setState(() => _error = 'Answer $names to continue.');
            return false;
          }
        }
        return true;
      case 3:
        final price = _parsedPrice;
        if (price == null || price <= 0) {
          setState(() => _error = 'Enter a valid price to continue.');
          return false;
        }
        final minPrice = (ref.read(feeConfigProvider).valueOrNull ??
                FeeConfig.defaults)
            .minListPrice;
        if (price < minPrice) {
          setState(() => _error =
              'Minimum listing price is ${formatINR(minPrice)}. The shared delivery fee needs covering.',);
          return false;
        }
        return true;
      case 4:
        if (_pickupLocation == null) {
          setState(() => _error =
              'Confirm your pickup location: use GPS, or choose manual entry.',);
          return false;
        }
        if (_addrLine1Controller.text.trim().length < 6) {
          setState(() => _error =
              'Add your house/flat and street so we can pick up the item.',);
          return false;
        }
        if (_addrCityController.text.trim().isEmpty) {
          setState(() => _error = 'Add your city.');
          return false;
        }
        if (!RegExp(r'^[1-9][0-9]{5}$')
            .hasMatch(_addrPinController.text.trim())) {
          setState(() => _error = 'Enter a valid 6-digit PIN code.');
          return false;
        }
        if (_addrStateController.text.trim().isEmpty) {
          setState(() => _error = 'Add your state.');
          return false;
        }
        return true;
      default:
        return true; // review (5) publishes.
    }
  }

  @override
  void initState() {
    super.initState();
    for (final c in [
      _titleController,
      _descriptionController,
      _priceController,
      _addrLine1Controller,
      _addrLine2Controller,
      _addrCityController,
      _addrStateController,
      _addrPinController,
      _upiController,
      _serialController,
    ]) {
      c.addListener(_saveDraft);
    }
    _addrPinController
        .addListener(() => _onSellPinChanged(_addrPinController.text));
    _restoreDraft();
    _prefillSavedPayout();
    _loadSellerLimits();
  }

  /// Prefills the payout UPI field from the seller's saved value, if any.
  Future<void> _prefillSavedPayout() async {
    final uid = ref.read(currentUidProvider);
    if (uid == null) return;
    try {
      final upi =
          await ref.read(firestoreServiceProvider).getPayoutUpi(uid);
      if (!mounted || upi == null || upi.isEmpty) return;
      // A restored draft's UPI wins over the saved default.
      if (_upiController.text.isEmpty) _upiController.text = upi;
    } catch (_) {
      // Best-effort prefill; the seller can type it manually.
    }
  }

  /// Persists the in-progress form so leaving the app mid-flow never
  /// loses it. Called on every field edit and navigation; cheap
  /// (one prefs write) and failure-proof by design.
  Future<void> _saveDraft() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _draftKey,
        jsonEncode(<String, dynamic>{
          'step': _step,
          'categoryId': _categoryId,
          'condition': _condition.wireValue,
          'negotiable': _negotiable,
          'title': _titleController.text,
          'description': _descriptionController.text,
          'price': _priceController.text,
          'line1': _addrLine1Controller.text,
          'line2': _addrLine2Controller.text,
          'city': _addrCityController.text,
          'state': _addrStateController.text,
          'pin': _addrPinController.text,
          'upi': _upiController.text,
          'serial': _serialController.text,
          'answers': _specAnswers,
          'skipped': _skippedQuestions.toList(),
          'photos': _pickedMedia.map((m) => m.path).toList(),
          'video': _processedVideo == null
              ? null
              : {
                  'path': _processedVideo!.file.path,
                  'posterPath': _processedVideo!.posterFile?.path,
                  'durationSec': _processedVideo!.durationSec,
                  'sizeBytes': _processedVideo!.sizeBytes,
                },
          'location': _pickupLocation?.toJson(),
        }),
      );
    } catch (_) {}
  }

  /// Restores a saved draft, if it holds anything worth restoring.
  /// Draft values win only when non-empty, so a saved payout UPI
  /// prefilled meanwhile is never wiped by an empty draft field.
  Future<void> _restoreDraft() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_draftKey);
      if (raw == null || raw.isEmpty) return;
      final data = jsonDecode(raw) as Map<String, dynamic>;
      bool nonEmpty(Object? v) => v is String && v.isNotEmpty;
      final photos = (data['photos'] as List?)?.cast<String>() ?? const [];
      final videoData = data['video'] as Map<String, dynamic>?;
      final videoPath = videoData?['path'] as String?;
      final hasVideo = videoPath != null && File(videoPath).existsSync();
      final hasContent = nonEmpty(data['title']) ||
          nonEmpty(data['description']) ||
          nonEmpty(data['price']) ||
          nonEmpty(data['categoryId']) ||
          photos.isNotEmpty ||
          hasVideo;
      if (!hasContent || !mounted) return;
      void fill(TextEditingController c, Object? v) {
        if (nonEmpty(v)) c.text = v as String;
      }

      setState(() {
        _step = (data['step'] as int? ?? 0).clamp(0, _lastStep);
        _categoryId = data['categoryId'] as String?;
        // Restore only answers whose question ids exist for the
        // restored category, so a stale draft never shows answers
        // from a different question set.
        if (_categoryId != null) {
          final validIds = questionsForCategory(_categoryId!)
              .map((q) => q.id)
              .toSet();
          final rawAnswers =
              data['answers'] as Map<String, dynamic>? ?? const {};
          for (final e in rawAnswers.entries) {
            final v = e.value;
            // The purchase date stores its raw year and month picks
            // under sub-keys; restore them with the combined answer.
            final isPurchaseSubKey = (e.key == purchaseDateYearKey ||
                    e.key == purchaseDateMonthKey) &&
                validIds.contains(purchaseDateId);
            if ((validIds.contains(e.key) || isPurchaseSubKey) &&
                v is String &&
                v.trim().isNotEmpty) {
              _specAnswers[e.key] = v;
            }
          }
          final rawSkipped =
              (data['skipped'] as List?)?.cast<String>() ?? const [];
          _skippedQuestions.addAll(
            rawSkipped.where((id) => validIds.contains(id)),
          );
        }
        _condition = Condition.values.firstWhere(
          (c) => c.wireValue == data['condition'],
          orElse: () => Condition.likeNew,
        );
        _negotiable = data['negotiable'] as bool? ?? true;
        fill(_titleController, data['title']);
        fill(_descriptionController, data['description']);
        fill(_priceController, data['price']);
        fill(_addrLine1Controller, data['line1']);
        fill(_addrLine2Controller, data['line2']);
        fill(_addrCityController, data['city']);
        fill(_addrStateController, data['state']);
        fill(_addrPinController, data['pin']);
        fill(_upiController, data['upi']);
        fill(_serialController, data['serial']);
        if (hasVideo) {
          final posterPath = videoData?['posterPath'] as String?;
          _processedVideo = ProcessedVideo(
            file: File(videoPath),
            posterFile: posterPath != null && File(posterPath).existsSync()
                ? File(posterPath)
                : null,
            durationSec: (videoData?['durationSec'] as num?)?.toInt() ?? 0,
            sizeBytes: (videoData?['sizeBytes'] as num?)?.toInt() ?? 0,
          );
        }
        final locationData = data['location'] as Map<String, dynamic>?;
        if (locationData != null) {
          _pickupLocation = PickupLocationData.fromJson(locationData);
        }
        _pickedMedia
          ..clear()
          ..addAll(
            photos
                .where((path) => File(path).existsSync())
                .map((path) => XFile(path)),
          );
        _draftRestored = true;
      });
      _scrollToActiveStep();
    } catch (_) {}
  }

  Future<void> _clearDraft() async {
    _resetSpecAnswers();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_draftKey);
    } catch (_) {}
  }

  /// Clears answers, skipped marks and cached text controllers. Used
  /// when the category changes and when the draft is cleared.
  void _resetSpecAnswers() {
    for (final c in _specTextControllers.values) {
      c.dispose();
    }
    _specTextControllers.clear();
    _specAnswers.clear();
    _skippedQuestions.clear();
  }

  /// Cached controller for a text question, seeded from its answer.
  /// Controllers live in State so the step transition remount loses
  /// nothing. Disposed by [_resetSpecAnswers] and [dispose].
  TextEditingController _specTextController(ListingQuestion q) {
    return _specTextControllers.putIfAbsent(
      q.id,
      () => TextEditingController(text: _specAnswers[q.id] ?? ''),
    );
  }

  /// Whether a question counts as answered. Normally that means a
  /// non-empty answer, but the purchase date counts as answered when
  /// a year is picked, even "Don't remember", because its stored
  /// combined string is empty in that case.
  bool _isQuestionAnswered(ListingQuestion q) {
    if (q.id == purchaseDateId) {
      return (_specAnswers[purchaseDateYearKey]?.trim().isNotEmpty ??
          false);
    }
    return (_specAnswers[q.id]?.trim().isNotEmpty ?? false);
  }

  /// Answered, non-skipped specs keyed by question label, in question
  /// order. The detail screen shows the key as-is in its
  /// Specifications table.
  Map<String, String> _answeredSpecs() {
    if (_categoryId == null) return const {};
    final result = <String, String>{};
    for (final q in questionsForCategory(_categoryId!)) {
      if (_skippedQuestions.contains(q.id)) continue;
      final value = _specAnswers[q.id]?.trim();
      if (value != null && value.isNotEmpty) result[q.label] = value;
    }
    return result;
  }

  /// Discards the draft and resets the form to a clean start.
  Future<void> _discardDraft() async {
    await _clearDraft();
    if (!mounted) return;
    setState(() {
      _draftRestored = false;
      _step = 0;
      _categoryId = null;
      _condition = Condition.likeNew;
      _negotiable = true;
      _titleController.clear();
      _descriptionController.clear();
      _priceController.clear();
      _addrLine1Controller.clear();
      _addrLine2Controller.clear();
      _addrCityController.clear();
      _addrStateController.clear();
      _addrPinController.clear();
      _upiController.clear();
      _serialController.clear();
      _serialError = null;
      _pickedMedia.clear();
      _processedVideo = null;
      _videoError = null;
      _pickupLocation = null;
      _publishListingId = null;
      _resetPublishUploads();
      _selectedSavedAddressId = null;
      _error = null;
    });
    _scrollToActiveStep();
    _prefillSavedPayout();
  }

  /// PIN → city/state autofill (India Post). Fires only when the PIN
  /// changes to a new valid 6-digit code, so manual edits to city/state
  /// after a lookup stick until the PIN itself changes. A failed lookup
  /// leaves both fields editable, it never blocks the form.
  Future<void> _onSellPinChanged(String value) async {
    final pin = value.trim();
    if (pin == _lastFetchedPin ||
        !RegExp(r'^[1-9][0-9]{5}$').hasMatch(pin)) {
      return;
    }
    setState(() => _fetchingPin = true);
    final result = await lookupCityState(pin);
    if (!mounted) return;
    setState(() => _fetchingPin = false);
    if (result == null) return;
    _lastFetchedPin = pin;
    setState(() {
      _addrCityController.text = result.city;
      _addrStateController.text = result.state;
    });
    _saveDraft();
  }

    /// One-tap picker for a previously saved pickup address.
  Widget _buildSavedAddressPicker() {
    final uid = ref.read(currentUidProvider);
    if (uid == null) return const SizedBox.shrink();
    return StreamBuilder<List<SavedAddress>>(
      stream:
          ref.watch(firestoreServiceProvider).watchSavedAddresses(uid),
      builder: (context, snap) {
        final addresses = snap.data ?? const <SavedAddress>[];
        if (addresses.isEmpty) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: DropdownButtonFormField<String>(
            initialValue: _selectedSavedAddressId,
            decoration: const InputDecoration(
              labelText: 'Use a saved address',
            ),
            items: addresses
                .map(
                  (a) => DropdownMenuItem(
                    value: a.id,
                    child: Text(
                      a.displayLabel,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                )
                .toList(),
            onChanged: (id) {
              if (id == null) return;
              final a = addresses.firstWhere((x) => x.id == id);
              setState(() {
                _selectedSavedAddressId = id;
                _addrLine1Controller.text = a.line1;
                _addrLine2Controller.text = a.line2;
                _addrCityController.text = a.city;
                _addrStateController.text = a.state;
                _addrPinController.text = a.pincode;
                // A saved address with a GPS point brings it along;
                // without one, the address counts as manual entry
                // and the seller can still upgrade with GPS.
                _pickupLocation = a.hasLocation
                    ? PickupLocationData(
                        lat: a.lat,
                        lng: a.lng,
                        accuracyM: a.accuracyM,
                        capturedAt: a.locationCapturedAt,
                        verified: a.locationVerified,
                      )
                    : const PickupLocationData.manual();
              });
              _resetPublishUploads();
              _saveDraft();
            },
          ),
        );
      },
    );
  }

static bool _isValidUpi(String upi) =>
      RegExp(r'^[\w.\-]{2,64}@[a-zA-Z]{2,64}$').hasMatch(upi);

  /// Remembers the pickup address (deduped) and payout UPI for next
  /// time. Runs alongside the uploads during publish.
  Future<void> _rememberAddressAndUpi(
      String uid, SavedAddress address, String upi,) async {
    final firestore = ref.read(firestoreServiceProvider);
    final existing = await firestore.getSavedAddresses(uid);
    if (!existing.any((a) => a.sameAs(address))) {
      await firestore.saveAddress(uid, address);
    }
    await firestore.savePayoutUpi(uid, upi);
  }

  Future<void> _publish() async {
    final title = _titleController.text.trim();
    final price = _parsedPrice;
    final line1 = _addrLine1Controller.text.trim();
    final line2 = _addrLine2Controller.text.trim();
    final city = _addrCityController.text.trim();
    final state = _addrStateController.text.trim();
    final pin = _addrPinController.text.trim();
    final uid = ref.read(currentUidProvider);
    if (title.isEmpty || price == null || price <= 0) {
      setState(() => _error = 'Add a title and a valid price to continue.');
      return;
    }
    final minPrice =
        (ref.read(feeConfigProvider).valueOrNull ?? FeeConfig.defaults)
            .minListPrice;
    if (price < minPrice) {
      setState(() => _error =
          'Minimum listing price is ${formatINR(minPrice)}. The shared delivery fee needs covering.',);
      return;
    }
    if (_descriptionController.text.trim().length < 40) {
      setState(() => _error =
          'Add a few lines about the item so buyers can trust it. At least 40 characters.',);
      return;
    }
    if (_categoryId == null) {
      setState(() => _error = 'Pick a category for your listing.');
      return;
    }
    if (_pickedMedia.isEmpty) {
      setState(() => _error = 'Add at least one photo of your item.');
      return;
    }
    if (_videoProcessing) {
      setState(() => _error = 'Wait for the video to finish preparing.');
      return;
    }
    if (_flags.videoRequired && _processedVideo == null) {
      setState(() => _error =
          'Record a short video of your item working. Buyers trust listings with video.',);
      return;
    }
    String? serialNumber;
    if (categoryNeedsSerial(_categoryId)) {
      final serialError = validateSerial(_categoryId, _serialController.text);
      if (serialError != null) {
        setState(() {
          _serialError = serialError;
          _error = serialError;
        });
        return;
      }
      serialNumber = normalizeSerial(_serialController.text);
    }
    if (_pickupLocation == null) {
      setState(() => _error =
          'Confirm your pickup location: use GPS, or choose manual entry.',);
      return;
    }
    if (line1.length < 6) {
      setState(() => _error =
          'Add your house/flat and street so we can pick up the item.',);
      return;
    }
    if (city.isEmpty) {
      setState(() => _error = 'Add your city.');
      return;
    }
    if (state.isEmpty) {
      setState(() => _error = 'Add your state.');
      return;
    }
    if (!RegExp(r'^[1-9][0-9]{5}$').hasMatch(pin)) {
      setState(
          () => _error = 'Enter a valid 6-digit PIN code.',);
      return;
    }
    final upi = _upiController.text.trim();
    if (!_isValidUpi(upi)) {
      setState(() => _error =
          'Enter a valid UPI ID for your payout (e.g. name@okhdfcbank).',);
      return;
    }
    if (uid == null) {
      setState(() => _error = 'You need to be signed in to sell.');
      return;
    }
    // Aadhaar gate: only verified users may sell. The server enforces this
    // too (firestore.rules blocks unverified listing creates), this is the
    // friendly early prompt.
    final me = await ref.read(firestoreServiceProvider).getUser(uid);
    if (me == null || !me.isKycVerified) {
      if (!mounted) return;
      setState(
        () => _error =
            'Verify your Aadhaar to sell on Trega. It takes a minute.',
      );
      await showTregaToast(
        context,
        'Only Aadhaar-verified sellers can publish listings.',
        title: 'Verification needed',
        kind: TregaToastKind.info,
      );
      if (!mounted) return;
      Navigator.of(context).pushNamed(KycScreen.routeName);
      return;
    }
    // New-seller cap, re-checked at publish so the banner count can
    // never be stale. The server enforces the same cap; this check
    // exists so the seller hears it from us, with a reason, instead
    // of watching a publish fail.
    if (me.isNewSeller) {
      final active = await ref
          .read(firestoreServiceProvider)
          .countSellerActiveListings(uid);
      if (!mounted) return;
      setState(() {
        _completedSales = me.completedSales;
        _activeListings = active;
      });
      if (active >= 3) {
        setState(() => _error =
            'New sellers can have up to 3 live listings. '
            'Complete a sale or remove a listing to add another.',);
        return;
      }
    }
    setState(() {
      _publishing = true;
      _publishFailed = false;
      _error = null;
      _publishStageLabel = 'Starting';
      _publishProgress = null;
    });
    try {
      final firestore = ref.read(firestoreServiceProvider);
      final storage = ref.read(storageServiceProvider);
      final location = _pickupLocation!;

      // 1) Create the listing doc (status = draft) once. A retry
      //    after a failed upload reuses the same draft and
      //    refreshes its fields, so edits made since the failure
      //    are what actually publishes.
      final isRetry = _publishListingId != null;
      final listingId = _publishListingId ??=
          await firestore.createListingDraft(
        sellerId: uid,
        title: title,
        description: _descriptionController.text.trim(),
        categoryId: _categoryId!,
        price: price,
        condition: _condition.wireValue,
        negotiable: _negotiable,
        city: city,
        specs: _answeredSpecs(),
      );
      if (isRetry) {
        await firestore.updateListingDraftFields(
          listingId: listingId,
          title: title,
          description: _descriptionController.text.trim(),
          categoryId: _categoryId!,
          price: price,
          condition: _condition.wireValue,
          negotiable: _negotiable,
          city: city,
          specs: _answeredSpecs(),
        );
      }

      // 2) Photo hashes, computed on-device. Pure Dart dHash; the
      //    server compares them across sellers.
      _setPublishStage('Preparing photos', null);
      final photoHashes = await PhotoHash.hashFiles(
        _pickedMedia.map((m) => m.path).toList(),
      );

      // 3) Uploads. Each finished step is remembered, so Retry
      //    after a network drop continues instead of restarting.
      if (_uploadedPhotoUrls == null) {
        _setPublishStage('Uploading photos', 0);
        _uploadedPhotoUrls = await storage.uploadListingImages(
          listingId,
          _pickedMedia,
          onProgress: (progress) =>
              _setPublishStage('Uploading photos', progress),
        );
      }
      final video = _processedVideo;
      if (video != null && _uploadedVideoUrl == null) {
        _setPublishStage('Uploading video', 0);
        _uploadedVideoUrl = await storage.uploadListingVideo(
          listingId,
          video.file,
          onProgress: (progress) =>
              _setPublishStage('Uploading video', progress),
        );
        TregaAnalytics.videoUploaded(
          durationSec: video.durationSec,
          sizeBytes: video.sizeBytes,
        );
      }
      if (video != null && !_posterDone) {
        // A failed poster upload must not fail the publish; the
        // detail screen shows a placeholder until a poster exists.
        try {
          if (video.posterFile != null) {
            _uploadedPosterUrl = await storage.uploadListingVideoPoster(
              listingId,
              video.posterFile!,
            );
          }
        } catch (_) {
          _uploadedPosterUrl = null;
        }
        _posterDone = true;
      }

      // 4) Owner-only details: pickup address, full serial and the
      //    precise pickup point, never on the public listing doc.
      //    The payout UPI rides along so the team can release this
      //    sale's payout even if the seller changes it later. The
      //    address and UPI are also remembered for next time.
      _setPublishStage('Saving pickup details', null);
      final address = SavedAddress(
        id: '',
        line1: line1,
        line2: line2,
        city: city,
        state: state,
        pincode: pin,
        createdAt: DateTime.now(),
        lat: location.lat,
        lng: location.lng,
        accuracyM: location.accuracyM,
        locationVerified: location.verified,
        locationCapturedAt: location.capturedAt,
      );
      await Future.wait<void>([
        firestore.saveListingPrivateDetails(
          listingId,
          pickupAddress: {
            'line1': line1,
            'line2': line2,
            'city': city,
            'state': state,
            'pincode': pin,
            'payoutUpi': upi,
          },
          serialNumber: serialNumber,
          pickupLat: location.lat,
          pickupLng: location.lng,
          pickupAccuracyM: location.accuracyM,
          pickupCapturedAt: location.capturedAt,
          locationSource: location.source,
        ),
        _rememberAddressAndUpi(uid, address, upi),
      ]);

      // 5) One final update attaches everything together. The
      //    server runs its safety checks on this update and flips
      //    the listing to live, or to pending when a check flags
      //    it for review.
      _setPublishStage('Publishing', null);
      await firestore.publishListingMedia(
        listingId: listingId,
        photoUrls: _uploadedPhotoUrls!,
        photoHashes: photoHashes,
        videoUrl: _uploadedVideoUrl,
        videoPosterUrl: _uploadedPosterUrl,
        videoDurationSec: video?.durationSec,
        serialMasked: serialNumber == null ? null : maskSerial(serialNumber),
        city: city,
        pickupLatApprox: location.latApprox,
        pickupLngApprox: location.lngApprox,
        locationVerified: location.verified,
      );
      TregaAnalytics.listingCreated(
        categoryId: _categoryId!,
        price: price,
        hasVideo: video != null,
        locationVerified: location.verified,
      );

      if (!mounted) return;
      setState(() {
        _publishing = false;
        _publishStageLabel = null;
        _publishProgress = null;
      });
      // Celebration beats a snackbar: the listing is published.
      await showGlassDialog(
        context: context,
        barrierDismissible: false,
        builder: (_) => const _PublishedCelebration(),
      );
      await _clearDraft();
      if (!mounted) return;
      Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      // The draft and every finished upload survive in the resume
      // state above, so Retry publish continues where this stopped.
      setState(() {
        _publishing = false;
        _publishFailed = true;
        _publishStageLabel = null;
        _publishProgress = null;
        _error =
            'Publishing stopped partway. Check your connection and tap Retry publish. Your details are saved.';
      });
    }
  }

  void _setPublishStage(String label, double? progress) {
    if (!mounted) return;
    setState(() {
      _publishStageLabel = label;
      _publishProgress = progress;
    });
  }

  /// Product video block on the media step: guided prompts, the
  /// record button, compression progress, and the finished clip
  /// with Retake and Remove. Every failure renders here.
  Widget _buildVideoSection() {
    final textTheme = Theme.of(context).textTheme;
    final video = _processedVideo;
    final required =
        (ref.watch(featureFlagsProvider).valueOrNull ??
                FeatureFlags.defaults)
            .videoRequired;
    Widget promptRow(String text) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Row(
          children: [
            const Icon(
              PhosphorIconsRegular.checkCircle,
              size: 16,
              color: AppColors.primary,
            ),
            const SizedBox(width: 8),
            Expanded(child: Text(text, style: textTheme.bodyMedium)),
          ],
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        // NOTE: not const, Border.all has no const constructor.
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: AppColors.divider),
        boxShadow: AppShadows.soft,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Product video',
                  style: textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (required)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.accentSoft,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    'Required',
                    style: textTheme.labelSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: AppColors.textPrimary,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'Record up to ${VideoPipeline.maxDurationSec} seconds with your camera:',
            style: textTheme.bodySmall?.copyWith(
              color: AppColors.textSecondary,
            ),
          ),
          const SizedBox(height: 8),
          promptRow('Show all sides'),
          promptRow('Show it working'),
          promptRow('Show any defects'),
          const SizedBox(height: 8),
          if (_videoProcessing) ...[
            Text(
              _videoCompressProgress == null
                  ? 'Preparing your video...'
                  : 'Preparing your video... ${(_videoCompressProgress! * 100).round()}%',
              style: textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: LinearProgressIndicator(
                value: _videoCompressProgress,
                minHeight: 6,
                backgroundColor: AppColors.divider,
                valueColor: const AlwaysStoppedAnimation<Color>(
                  AppColors.accent,
                ),
              ),
            ),
          ] else if (video != null) ...[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: video.posterFile != null
                      ? Image.file(
                          video.posterFile!,
                          width: 96,
                          height: 96,
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => Container(
                            width: 96,
                            height: 96,
                            color: AppColors.primarySoft,
                            child: const Icon(
                              PhosphorIconsRegular.play,
                              color: AppColors.primary,
                            ),
                          ),
                        )
                      : Container(
                          width: 96,
                          height: 96,
                          color: AppColors.primarySoft,
                          child: const Icon(
                            PhosphorIconsRegular.play,
                            color: AppColors.primary,
                          ),
                        ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(
                            PhosphorIconsRegular.checkCircle,
                            size: 18,
                            color: AppColors.success,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            'Video ready',
                            style: textTheme.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '${video.durationSec} seconds · ${(video.sizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB',
                        style: textTheme.bodySmall?.copyWith(
                          color: AppColors.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          OutlinedButton(
                            onPressed: _pickVideo,
                            child: const Text('Retake'),
                          ),
                          TextButton(
                            onPressed: _removeVideo,
                            child: const Text('Remove'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ] else ...[
            TregaButton(
              label: 'Record video',
              icon: PhosphorIconsRegular.camera,
              onPressed: _pickVideo,
            ),
            const SizedBox(height: 8),
            Text(
              'A real video of your item working builds buyer trust and sells faster.',
              style: textTheme.bodySmall?.copyWith(
                color: AppColors.textSecondary,
              ),
            ),
          ],
          if (_videoError != null) ...[
            const SizedBox(height: 10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(
                  PhosphorIconsRegular.warningCircle,
                  color: AppColors.error,
                  size: 18,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _videoError!,
                    style: textTheme.bodySmall?.copyWith(
                      color: AppColors.error,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  /// Guided questions for the selected category, with a live preview
  /// of the description they compose. Unknown categories (admin-added)
  /// get no section, the description field works as before.
  Widget _buildQuestionSection() {
    if (_categoryId == null) return const SizedBox.shrink();
    final questions = questionsForCategory(_categoryId!);
    if (questions.isEmpty) return const SizedBox.shrink();
    final answered = questions.where(_isQuestionAnswered).length;
    final composed = composeDescription(_categoryId!, _specAnswers);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 4),
        Text(
          'Help buyers trust your listing',
          style: Theme.of(context).textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
        ),
        const SizedBox(height: 4),
        Text(
          'Takes about 30 seconds',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: AppColors.textSecondary,
              ),
        ),
        const SizedBox(height: 12),
        Text(
          'Answered $answered of ${questions.length}',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                fontWeight: FontWeight.w600,
              ),
        ),
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: LinearProgressIndicator(
            value: answered / questions.length,
            minHeight: 6,
            backgroundColor: AppColors.divider,
            valueColor: const AlwaysStoppedAnimation<Color>(
              AppColors.accent,
            ),
          ),
        ),
        const SizedBox(height: 12),
        for (final q in questions) ...[
          _buildQuestionCard(q),
          const SizedBox(height: 12),
        ],
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.circular(24),
            border: Border.all(color: AppColors.divider),
            boxShadow: AppShadows.soft,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Your description',
                style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
              ),
              const SizedBox(height: 8),
              Text(
                composed.isEmpty
                    ? 'Answer a question to see your description build itself.'
                    : composed,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: composed.isEmpty
                          ? AppColors.textSecondary
                          : AppColors.textPrimary,
                    ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        TregaButton(
          label: 'Use my answers',
          onPressed: composed.isEmpty
              ? null
              : () {
                  setState(() {
                    _descriptionController.text = composed;
                    _error = null;
                  });
                  _saveDraft();
                },
        ),
      ],
    );
  }

  /// One question card: label plus a Required tag, chips for choice
  /// questions (tap again to deselect), a short field for text
  /// questions, two chip rows for the purchase date, and a Skip link
  /// on optional ones. A skipped question is excluded from the preview
  /// and from specs, and can be undone.
  Widget _buildQuestionCard(ListingQuestion q) {
    final skipped = _skippedQuestions.contains(q.id);
    final selected = _specAnswers[q.id];
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: AppColors.divider),
        boxShadow: AppShadows.soft,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  q.label,
                  style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                ),
              ),
              if (q.required)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.accentSoft,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    'Required',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: AppColors.textPrimary,
                        ),
                  ),
                ),
            ],
          ),
          if (skipped) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Text(
                  'Skipped',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: AppColors.textSecondary,
                      ),
                ),
                const SizedBox(width: 8),
                TextButton(
                  onPressed: () {
                    setState(() => _skippedQuestions.remove(q.id));
                    _saveDraft();
                  },
                  child: const Text('Undo'),
                ),
              ],
            ),
          ] else ...[
            const SizedBox(height: 12),
            if (q.type == QuestionType.purchaseDate)
              _buildPurchaseDateRows(q)
            else if (q.type == QuestionType.choice)
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final option in q.options)
                    _specChoiceChip(
                      label: option,
                      selected: selected == option,
                      onTap: () {
                        setState(() {
                          if (_specAnswers[q.id] == option) {
                            _specAnswers.remove(q.id);
                          } else {
                            _specAnswers[q.id] = option;
                            _skippedQuestions.remove(q.id);
                          }
                        });
                        _saveDraft();
                      },
                    ),
                ],
              )
            else
              TextField(
                controller: _specTextController(q),
                textCapitalization: TextCapitalization.sentences,
                decoration: InputDecoration(
                  hintText: q.placeholder ?? '',
                ),
                onChanged: (value) {
                  setState(() {
                    if (value.trim().isEmpty) {
                      _specAnswers.remove(q.id);
                    } else {
                      _specAnswers[q.id] = value;
                      _skippedQuestions.remove(q.id);
                    }
                  });
                  _saveDraft();
                },
              ),
            if (!q.required) ...[
              const SizedBox(height: 4),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () {
                    setState(() {
                      _skippedQuestions.add(q.id);
                      _specAnswers.remove(q.id);
                      _specTextControllers[q.id]?.clear();
                    });
                    _saveDraft();
                  },
                  child: const Text('Skip'),
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  /// A single-select chip with the question card styling. Tapping a
  /// selected chip calls onTap again, so callers can deselect. A null
  /// onTap renders the chip disabled.
  Widget _specChoiceChip({
    required String label,
    required bool selected,
    required VoidCallback? onTap,
  }) {
    return ChoiceChip(
      label: Text(label),
      selected: selected,
      onSelected: onTap == null ? null : (_) => onTap(),
      selectedColor: AppColors.primary,
      backgroundColor: AppColors.tileBackground,
      labelStyle: TextStyle(
        color: selected ? Colors.white : AppColors.textPrimary,
        fontWeight: FontWeight.w600,
      ),
      side: BorderSide(
        color: selected ? AppColors.primary : AppColors.divider,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(999),
      ),
      padding: const EdgeInsets.symmetric(
        horizontal: 12,
        vertical: 10,
      ),
      materialTapTargetSize: MaterialTapTargetSize.padded,
    );
  }

  /// Two chip rows for the purchase date card: year, then month. The
  /// month row is only tappable once a real year is picked, because a
  /// month without a year means nothing. Picking a non-year ("Don't
  /// remember", "Before 2022") or clearing the year also clears the
  /// month.
  Widget _buildPurchaseDateRows(ListingQuestion q) {
    final year = _specAnswers[purchaseDateYearKey];
    final month = _specAnswers[purchaseDateMonthKey];
    final yearIsReal = year != null && RegExp(r'^\d{4}$').hasMatch(year);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Year',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                fontWeight: FontWeight.w600,
              ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final option in q.options)
              _specChoiceChip(
                label: option,
                selected: year == option,
                onTap: () => _onPurchaseYearPicked(option),
              ),
          ],
        ),
        const SizedBox(height: 12),
        Text(
          'Month',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                fontWeight: FontWeight.w600,
              ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final option in q.monthOptions)
              _specChoiceChip(
                label: option,
                selected: month == option,
                onTap: yearIsReal
                    ? () => _onPurchaseMonthPicked(option)
                    : null,
              ),
          ],
        ),
      ],
    );
  }

  void _onPurchaseYearPicked(String option) {
    setState(() {
      if (_specAnswers[purchaseDateYearKey] == option) {
        _specAnswers.remove(purchaseDateYearKey);
        _specAnswers.remove(purchaseDateMonthKey);
      } else {
        _specAnswers[purchaseDateYearKey] = option;
        if (!RegExp(r'^\d{4}$').hasMatch(option)) {
          _specAnswers.remove(purchaseDateMonthKey);
        }
      }
      _syncPurchaseDateAnswer();
    });
    _saveDraft();
  }

  void _onPurchaseMonthPicked(String option) {
    setState(() {
      if (_specAnswers[purchaseDateMonthKey] == option) {
        _specAnswers.remove(purchaseDateMonthKey);
      } else {
        _specAnswers[purchaseDateMonthKey] = option;
      }
      _syncPurchaseDateAnswer();
    });
    _saveDraft();
  }

  /// Recomputes the combined purchase date string from the year and
  /// month picks and stores it under the purchase date question id.
  /// Empty when no usable year is picked.
  void _syncPurchaseDateAnswer() {
    final combined = combinePurchaseDate(
      _specAnswers[purchaseDateYearKey],
      _specAnswers[purchaseDateMonthKey],
    );
    if (combined.isEmpty) {
      _specAnswers.remove(purchaseDateId);
    } else {
      _specAnswers[purchaseDateId] = combined;
    }
  }

  @override
  Widget build(BuildContext context) {
    // Firestore categories; falls back to bundled defaults when the
    // collection is empty.
    final categories =
        ref.watch(categoriesProvider).valueOrNull ?? const <Category>[];
    final selectedCategory = _selectedCategory(categories);
    final priceHint = _similarPriceHint(categories);
    // Live price floor: with the flat delivery fee split 50-50, a listing
    // below this can never be checked out (the seller would lose money).
    final feeCfg =
        ref.watch(feeConfigProvider).valueOrNull ?? FeeConfig.defaults;
    final minPrice = feeCfg.minListPrice;

    return TregaScaffold(
      appBar: TregaAppBar(title: const Text('Sell an item')),
      body: Column(
        children: [
          Container(
            width: double.infinity,
            decoration: BoxDecoration(
              gradient: AppGradients.headerEspresso,
              borderRadius: const BorderRadius.only(
                bottomLeft: Radius.circular(24),
                bottomRight: Radius.circular(24),
              ),
            ),
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      'Step ${_step + 1} of 6',
                      style: Theme.of(context)
                          .textTheme
                          .titleSmall
                          ?.copyWith(
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                          ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _stepTitles[_step],
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: AppColors.onEspressoSecondary,
                            ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: LinearProgressIndicator(
                    value: (_step + 1) / 6,
                    minHeight: 6,
                    backgroundColor: Colors.white.withValues(alpha: 0.25),
                    valueColor: const AlwaysStoppedAnimation<Color>(
                      AppColors.accent,
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                decoration: BoxDecoration(
                  color: AppColors.surface,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(
                    color: AppColors.error.withValues(alpha: 0.35),
                  ),
                  boxShadow: AppShadows.soft,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(PhosphorIconsRegular.warningCircle,
                        color: AppColors.error, size: 20,),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _error!,
                        style: Theme.of(context)
                            .textTheme
                            .bodyMedium
                            ?.copyWith(color: AppColors.error),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (_draftRestored)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                decoration: BoxDecoration(
                  color: AppColors.surface,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: AppColors.divider),
                  boxShadow: AppShadows.soft,
                ),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Draft restored, pick up where you left off.',
                      ),
                    ),
                    TextButton(
                      onPressed: _discardDraft,
                      child: const Text('Discard'),
                    ),
                  ],
                ),
              ),
            ),
          if (_isNewSeller)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 12,
                ),
                decoration: BoxDecoration(
                  color: AppColors.accentSoft,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: AppColors.divider),
                  boxShadow: AppShadows.soft,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(PhosphorIconsRegular.info,
                        color: AppColors.primary, size: 20,),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'New seller: you can have up to 3 live listings'
                        '${_activeListings != null ? ' ($_activeListings of 3 used)' : ''}. '
                        'Items over ${formatINR(20000)} get a quick team review before going live.',
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (_publishing && _publishStageLabel != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _publishProgress == null
                        ? '$_publishStageLabel...'
                        : '$_publishStageLabel ${(_publishProgress! * 100).round()}%',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                  ),
                  const SizedBox(height: 6),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: LinearProgressIndicator(
                      value: _publishProgress,
                      minHeight: 6,
                      backgroundColor: AppColors.divider,
                      valueColor: const AlwaysStoppedAnimation<Color>(
                        AppColors.accent,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (_publishFailed && !_publishing)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: TregaButton(
                label: 'Retry publish',
                onPressed: _publish,
              ),
            ),
          Expanded(
            child: Stepper(
              currentStep: _step,
              onStepTapped: (i) {
                if (_publishing) return;
                setState(() {
                  _direction = i > _step ? 1 : -1;
                  _navCount++;
                  _step = i;
                  _error = null;
                });
                _scrollToActiveStep();
              },
              onStepContinue: () {
                if (_publishing) return;
                if (_step < _lastStep) {
                  if (!_validateStep(_step)) return;
                  setState(() {
                    _direction = 1;
                    _navCount++;
                    _step += 1;
                    _error = null;
                  });
                  _scrollToActiveStep();
                } else {
                  _publish();
                }
              },
              onStepCancel: () {
                if (_publishing) return;
                if (_step > 0) {
                  setState(() {
                    _direction = -1;
                    _navCount++;
                    _step -= 1;
                    _error = null;
                  });
                  _scrollToActiveStep();
                }
              },
              controlsBuilder: (context, details) {
                return Padding(
                  padding: const EdgeInsets.only(top: 16),
                  child: Row(
                    children: [
                      Expanded(
                        child: TregaButton(
                          label: _publishing
                              ? 'Publishing…'
                              : (_step == _lastStep
                                  ? 'Publish listing'
                                  : 'Continue'),
                          onPressed:
                              _publishing ? null : details.onStepContinue,
                        ),
                      ),
                      if (_step > 0) ...[
                        const SizedBox(width: 12),
                        TextButton(
                          onPressed: details.onStepCancel,
                          child: const Text('Back'),
                        ),
                      ],
                    ],
                  ),
                );
              },
              steps: [
                Step(
                  title: const Text('Category'),
                  subtitle: const Text('What are you selling?'),
                  isActive: _step >= 0,
                  state:
                      _step > 0 ? StepState.complete : StepState.indexed,
                  content: _StepTransition(
                    key: _stepKeys[0],
                    step: _step,
                    index: 0,
                    direction: _direction,
                    nav: _navCount,
                    child: categories.isEmpty
                        ? Text(
                            'Loading categories…',
                            style: Theme.of(context).textTheme.bodySmall,
                          )
                        : GridView.count(
                            crossAxisCount: 2,
                            shrinkWrap: true,
                            physics: const NeverScrollableScrollPhysics(),
                            mainAxisSpacing: 10,
                            crossAxisSpacing: 10,
                            childAspectRatio: 1.9,
                            children: [
                              for (final c in categories)
                                _CategoryGridTile(
                                  name: c.name,
                                  icon: c.icon,
                                  selected: c.id == _categoryId,
                                  // One tap picks AND advances, with 13
                                  // categories the list used to push the
                                  // Continue button below the fold.
                                  onTap: () {
                                    setState(() {
                                      // A new category means a new
                                      // question set, drop old answers.
                                      if (_categoryId != c.id) {
                                        _resetSpecAnswers();
                                        _serialController.clear();
                                        _serialError = null;
                                      }
                                      _categoryId = c.id;
                                      _error = null;
                                      _direction = 1;
                                      _navCount++;
                                      _step = 1;
                                    });
                                    _scrollToActiveStep();
                                    _saveDraft();
                                  },
                                ),
                            ],
                          ),
                  ),
                ),
                Step(
                  title: const Text('Photos & video'),
                  subtitle: const Text('Show the real product working'),
                  isActive: _step >= 1,
                  state:
                      _step > 1 ? StepState.complete : StepState.indexed,
                  content: _StepTransition(
                    key: _stepKeys[1],
                    step: _step,
                    index: 1,
                    direction: _direction,
                    nav: _navCount,
                    child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          ..._pickedMedia.asMap().entries.map(
                                (e) => Stack(
                                  children: [
                                    ClipRRect(
                                      borderRadius:
                                          BorderRadius.circular(24),
                                      child: Image.file(
                                        // ignore: avoid-unnecessary-type-casts
                                        File(e.value.path),
                                        width: 96,
                                        height: 96,
                                        fit: BoxFit.cover,
                                        errorBuilder: (_, __, ___) =>
                                            Container(
                                          width: 96,
                                          height: 96,
                                          color: AppColors.primarySoft,
                                          child: const Icon(PhosphorIconsRegular.image,
                                              color: AppColors.primary,),
                                        ),
                                      ),
                                    ),
                                    Positioned(
                                      top: 0,
                                      right: 0,
                                      child: Semantics(
                                        button: true,
                                        label: 'Remove photo '
                                            '${e.key + 1}',
                                        child: GestureDetector(
                                          behavior:
                                              HitTestBehavior.opaque,
                                          onTap: () {
                                            setState(() => _pickedMedia
                                                .removeAt(e.key));
                                            _resetPublishUploads();
                                            _saveDraft();
                                          },
                                          child: Container(
                                            // 44dp target; the
                                            // visible circle stays
                                            // small inside it.
                                            width: 44,
                                            height: 44,
                                            alignment: Alignment.topRight,
                                            padding:
                                                const EdgeInsets.all(4),
                                            child: Container(
                                              padding:
                                                  const EdgeInsets.all(4),
                                              decoration:
                                                  const BoxDecoration(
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
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                          InkWell(
                            onTap: _pickMedia,
                            borderRadius: BorderRadius.circular(24),
                            child: Container(
                              width: 96,
                              height: 96,
                              decoration: BoxDecoration(
                                // NOTE: not const, Border.all has no const constructor.
                                borderRadius: BorderRadius.circular(24),
                                color: AppColors.tileBackground,
                                border: Border.all(
                                  color: AppColors.primary,
                                  style: BorderStyle.solid,
                                  width: 1.5,
                                ),
                                boxShadow: AppShadows.soft,
                              ),
                              child: const Column(
                                mainAxisAlignment:
                                    MainAxisAlignment.center,
                                children: [
                                  Icon(PhosphorIconsRegular.cameraPlus,
                                      color: AppColors.primary,),
                                  SizedBox(height: 4),
                                  Text('Add',
                                      style: TextStyle(
                                          color: AppColors.primary,
                                          fontWeight:
                                              FontWeight.w600,),),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Text(
                        'Use your camera to capture the real product: clear, well-lit photos sell faster. Gallery uploads are disabled for trust & safety. Up to $_maxPhotos photos.',
                        style:
                            Theme.of(context).textTheme.bodySmall,
                      ),
                      const SizedBox(height: 20),
                      _buildVideoSection(),
                    ],
                    ),
                  ),
                ),
                Step(
                  title: const Text('Details'),
                  subtitle: const Text('Describe your item'),
                  isActive: _step >= 2,
                  state:
                      _step > 2 ? StepState.complete : StepState.indexed,
                  content: _StepTransition(
                    key: _stepKeys[2],
                    step: _step,
                    index: 2,
                    direction: _direction,
                    nav: _navCount,
                    child: Column(
                    children: [
                      // Headroom so the floating labels are never clipped
                      // against the step header.
                      const SizedBox(height: 8),
                      TextField(
                        controller: _titleController,
                        textCapitalization:
                            TextCapitalization.sentences,
                        decoration: const InputDecoration(
                          labelText: 'Title',
                          hintText: 'e.g. Sony PS5 Disc Edition',
                        ),
                      ),
                      const SizedBox(height: 12),
                      DropdownButtonFormField<Condition>(
                        initialValue: _condition,
                        decoration: const InputDecoration(
                            labelText: 'Condition',),
                        items: Condition.values
                            .map((c) => DropdownMenuItem(
                                  value: c,
                                  child: Text(c.label),
                                ),)
                            .toList(),
                        onChanged: (v) {
                          if (v != null) {
                            setState(() => _condition = v);
                          }
                        },
                      ),
                      const SizedBox(height: 12),
                      _buildQuestionSection(),
                      if (categoryNeedsSerial(_categoryId)) ...[
                        const SizedBox(height: 16),
                        TextField(
                          controller: _serialController,
                          autocorrect: false,
                          keyboardType: _categoryId == 'mobiles'
                              ? TextInputType.number
                              : TextInputType.text,
                          inputFormatters: _categoryId == 'mobiles'
                              ? [
                                  FilteringTextInputFormatter.digitsOnly,
                                  LengthLimitingTextInputFormatter(15),
                                ]
                              : [LengthLimitingTextInputFormatter(30)],
                          decoration: InputDecoration(
                            labelText: serialFieldLabel(_categoryId),
                            hintText: serialFieldHint(_categoryId),
                            errorText: _serialError,
                          ),
                          onChanged: (value) {
                            setState(() {
                              _serialError = value.trim().isEmpty
                                  ? null
                                  : validateSerial(_categoryId, value);
                            });
                            _resetPublishUploads();
                          },
                        ),
                        const SizedBox(height: 6),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Icon(PhosphorIconsRegular.lock,
                                size: 14,
                                color: AppColors.textSecondary,),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                'Only the last 4 characters are shown to buyers. The full number stays private and helps us stop the same device being listed twice.',
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall,
                              ),
                            ),
                          ],
                        ),
                      ],
                      const SizedBox(height: 12),
                      TextField(
                        controller: _descriptionController,
                        maxLines: 4,
                        textCapitalization:
                            TextCapitalization.sentences,
                        decoration: const InputDecoration(
                          labelText: 'Description',
                          hintText:
                              'Usage, age, defects, what’s included…',
                          alignLabelWithHint: true,
                          // The server content filter holds listings
                          // with contact details or payment bait for
                          // review. Say so here, before publish,
                          // instead of surprising the seller after.
                          helperText:
                              'Do not add phone numbers, payment IDs, '
                              'or links. Listings with them are held '
                              'for review.',
                          helperMaxLines: 2,
                        ),
                      ),
                    ],
                    ),
                  ),
                ),
                Step(
                  title: const Text('Price'),
                  subtitle: const Text('Set your asking price'),
                  isActive: _step >= 3,
                  state:
                      _step > 3 ? StepState.complete : StepState.indexed,
                  content: _StepTransition(
                    key: _stepKeys[3],
                    step: _step,
                    index: 3,
                    direction: _direction,
                    nav: _navCount,
                    child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SizedBox(height: 8),
                      TextField(
                        controller: _priceController,
                        keyboardType: TextInputType.number,
                        inputFormatters: [_IndianGroupingFormatter()],
                        decoration: const InputDecoration(
                          labelText: 'Price',
                          prefixText: '₹ ',
                          hintText: '35,000',
                        ),
                        onChanged: (_) => setState(() {}),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Minimum ${formatINR(minPrice)}, the ${formatINR(feeCfg.deliveryFlat)} delivery fee is split with the buyer, so your price must cover your half.',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: AppColors.textSecondary,
                            ),
                      ),
                      if (priceHint != null) ...[
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            const Icon(PhosphorIconsRegular.chartBar,
                                size: 16,
                                color: AppColors.textSecondary,),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                priceHint,
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall,
                              ),
                            ),
                          ],
                        ),
                      ],
                      if (_isNewSeller &&
                          (_parsedPrice ?? 0) > 20000) ...[
                        const SizedBox(height: 8),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Icon(PhosphorIconsRegular.shieldCheck,
                                size: 16,
                                color: AppColors.primary,),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                'New seller review: our team reviews listings over ${formatINR(20000)} before they go live. Your listing will show as In review until then.',
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall,
                              ),
                            ),
                          ],
                        ),
                      ],
                      SwitchListTile(
                        title: const Text('Negotiable'),
                        subtitle: const Text(
                            'Let buyers send you offers on this price',),
                        value: _negotiable,
                        activeThumbColor: AppColors.primary,
                        contentPadding: EdgeInsets.zero,
                        onChanged: (v) =>
                            setState(() => _negotiable = v),
                      ),
                    ],
                    ),
                  ),
                ),
                Step(
                  title: const Text('Pickup address'),
                  subtitle: const Text('Where do we collect it?'),
                  isActive: _step >= 4,
                  state:
                      _step > 4 ? StepState.complete : StepState.indexed,
                  content: _StepTransition(
                    key: _stepKeys[4],
                    step: _step,
                    index: 4,
                    direction: _direction,
                    nav: _navCount,
                    child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SizedBox(height: 8),
                      Text(
                        'Where should we collect the item once it sells?',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      const SizedBox(height: 12),
                      PickupLocationSection(
                        value: _pickupLocation,
                        onChanged: (value) {
                          setState(() {
                            _pickupLocation = value;
                            _error = null;
                          });
                          _resetPublishUploads();
                          _saveDraft();
                        },
                        cityController: _addrCityController,
                        stateController: _addrStateController,
                        pinController: _addrPinController,
                        onAddressEdited: () {
                          _resetPublishUploads();
                          _saveDraft();
                        },
                      ),
                      const SizedBox(height: 12),
                      _buildSavedAddressPicker(),
                      TextField(
                        controller: _addrLine1Controller,
                        textCapitalization:
                            TextCapitalization.sentences,
                        decoration: const InputDecoration(
                          labelText: 'House / Flat, Street',
                          hintText: 'B-402, Green Acres, MG Road',
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _addrLine2Controller,
                        textCapitalization:
                            TextCapitalization.sentences,
                        decoration: const InputDecoration(
                          labelText: 'Landmark (optional)',
                          hintText: 'Near City Mall',
                        ),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            flex: 3,
                            child: TextField(
                              controller: _addrCityController,
                              textCapitalization:
                                  TextCapitalization.words,
                              decoration: const InputDecoration(
                                labelText: 'City',
                                hintText: 'Pune',
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            flex: 2,
                            child: TextField(
                              controller: _addrPinController,
                              keyboardType: TextInputType.number,
                              decoration: const InputDecoration(
                                labelText: 'PIN code',
                                hintText: '411001',
                              ),
                            ),
                          ),
                        ],
                      ),
                      if (_fetchingPin) ...[
                        const SizedBox(height: 6),
                        Text(
                          'Looking up city and state for this PIN…',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                      const SizedBox(height: 12),
                      TextField(
                        controller: _addrStateController,
                        textCapitalization:
                            TextCapitalization.words,
                        decoration: const InputDecoration(
                          labelText: 'State',
                          hintText: 'Maharashtra',
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        'Payout UPI ID',
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      const SizedBox(height: 8),
                      TextField(
                        controller: _upiController,
                        autocorrect: false,
                        decoration: const InputDecoration(
                          labelText: 'UPI ID',
                          hintText: 'yourname@okhdfcbank',
                        ),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        crossAxisAlignment:
                            CrossAxisAlignment.start,
                        children: [
                          const Icon(PhosphorIconsRegular.lock,
                              size: 14,
                              color: AppColors.textSecondary,),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              'Only you and the Trega team can see this, buyers never see your address.',
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Row(
                        crossAxisAlignment:
                            CrossAxisAlignment.start,
                        children: [
                          const Icon(PhosphorIconsRegular.lock,
                              size: 14,
                              color: AppColors.textSecondary,),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              'Your sale payout is sent to this UPI ID after a successful transaction.',
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall,
                            ),
                          ),
                        ],
                      ),
                    ],
                    ),
                  ),
                ),
                Step(
                  title: const Text('Review'),
                  subtitle: const Text('Check before you publish'),
                  isActive: _step >= 5,
                  state: StepState.indexed,
                  content: _StepTransition(
                    key: _stepKeys[5],
                    step: _step,
                    index: 5,
                    direction: _direction,
                    nav: _navCount,
                    child: _ReviewSummary(
                    title: _titleController.text.trim(),
                    categoryName:
                        selectedCategory?.name ?? 'Not selected',
                    conditionLabel: _condition.label,
                    price: _parsedPrice,
                    negotiable: _negotiable,
                    description: _descriptionController.text.trim(),
                    photoCount: _pickedMedia.length,
                    videoLabel: _processedVideo == null
                        ? 'Not added'
                        : '${_processedVideo!.durationSec} seconds',
                    serialLabel: categoryNeedsSerial(_categoryId)
                        ? maskSerial(_serialController.text)
                        : null,
                    locationLabel: _pickupLocation == null
                        ? 'Not confirmed'
                        : _pickupLocation!.verified
                            ? 'GPS verified${_pickupLocation!.areaLabel != null ? ', ${_pickupLocation!.areaLabel}' : ''}'
                            : 'Manual address',
                    addressLine:
                        '${_addrLine1Controller.text.trim()}, ${_addrCityController.text.trim()} ${_addrPinController.text.trim()}'
                            .trim(),
                    ),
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

/// Compact icon tile in the category grid (2 columns, no scroll hunt).
class _CategoryGridTile extends StatelessWidget {
  final String name;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  const _CategoryGridTile({
    required this.name,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      label: 'Category $name',
      child: InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(24),
      child: Container(
        decoration: BoxDecoration(
          // NOTE: not const, Border.all has no const constructor.
          borderRadius: BorderRadius.circular(24),
          color: selected ? AppColors.primarySoft : AppColors.tileBackground,
          border: Border.all(
            color: selected ? AppColors.primary : AppColors.divider,
            width: selected ? 1.5 : 1,
          ),
          boxShadow: AppShadows.soft,
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, color: AppColors.primary, size: 26),
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Text(
                name,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      fontWeight:
                          selected ? FontWeight.w700 : FontWeight.w500,
                    ),
              ),
            ),
          ],
        ),
      ),
      ),
    );
  }
}

/// Read-only summary shown on the final step before publishing.
class _ReviewSummary extends StatelessWidget {
  final String title;
  final String categoryName;
  final String conditionLabel;
  final double? price;
  final bool negotiable;
  final String description;
  final int photoCount;
  final String videoLabel;
  final String? serialLabel;
  final String locationLabel;
  final String addressLine;

  const _ReviewSummary({
    required this.title,
    required this.categoryName,
    required this.conditionLabel,
    required this.price,
    required this.negotiable,
    required this.description,
    required this.photoCount,
    required this.videoLabel,
    required this.serialLabel,
    required this.locationLabel,
    required this.addressLine,
  });

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    Widget row(String label, String value, {bool highlight = false}) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 96,
              child: Text(
                label,
                style: textTheme.bodySmall
                    ?.copyWith(color: AppColors.textSecondary),
              ),
            ),
            Expanded(
              child: Text(
                value.isEmpty ? '-' : value,
                style: (highlight
                        ? textTheme.titleMedium
                        : textTheme.bodyLarge)
                    ?.copyWith(
                  fontWeight:
                      highlight ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.circular(24),
            border: Border.all(color: AppColors.divider),
            boxShadow: AppShadows.soft,
          ),
          child: Column(
            children: [
              row('Photos', '$photoCount captured'),
              const Divider(height: 1),
              row('Video', videoLabel),
              const Divider(height: 1),
              row('Title', title),
              const Divider(height: 1),
              row('Category', categoryName),
              const Divider(height: 1),
              row('Condition', conditionLabel),
              const Divider(height: 1),
              row(
                'Price',
                price == null
                    ? ''
                    : '${formatINR(price!)}${negotiable ? ' · Negotiable' : ''}',
                highlight: true,
              ),
              if (description.isNotEmpty) ...[
                const Divider(height: 1),
                row(
                  'Description',
                  description.length > 120
                      ? '${description.substring(0, 120)}…'
                      : description,
                ),
              ],
              if (serialLabel != null) ...[
                const Divider(height: 1),
                row('Serial', serialLabel!),
              ],
              const Divider(height: 1),
              row('Pickup', addressLine),
              const Divider(height: 1),
              row('Location', locationLabel),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Icon(PhosphorIconsRegular.lightning,
                size: 16, color: AppColors.primary,),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                'Most listings go live as soon as you publish. If our safety checks flag anything, your listing goes to a quick team review first and we notify you.',
                style: textTheme.bodySmall,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Directional slide for the sell-flow step content.
///
/// Inactive steps render nothing. The Material Stepper keeps
/// every step body in its crossfade, and a tall inactive body
/// (the Details question cards) left the viewport sitting over
/// a blank collapsing region with the connector line stretched
/// through it, Price fields below the fold. Rendering shrink
/// for inactive steps makes every collapse deterministic: a
/// completed step is its summary header row and nothing else.
///
/// The moment a step becomes active its content remounts under
/// a fresh animation key (bumped on every navigation via `nav`)
/// and slides in from the travel direction, fully opaque from
/// the first frame so fields are visible immediately. All step
/// state (controllers, photos, selections) lives in the
/// screen's State, so the remount loses nothing.
class _StepTransition extends StatelessWidget {
  final int step;
  final int index;
  final int direction;
  final int nav;
  final Widget child;

  const _StepTransition({
    super.key,
    required this.step,
    required this.index,
    required this.direction,
    required this.nav,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    if (step != index) return const SizedBox.shrink();
    return child
        .animate(key: ValueKey('sell-step-$index-$nav'))
        .slideX(
          begin: direction >= 0 ? 0.06 : -0.06,
          end: 0,
          duration: const Duration(milliseconds: 320),
          curve: Curves.easeOutCubic,
        );
  }
}

/// "Listing published" celebration shown after a successful publish.
///
/// Auto-dismisses after the check draws itself; the screen pops the flow
/// once it closes. Pure presentation, the listing is already live.
class _PublishedCelebration extends StatefulWidget {
  const _PublishedCelebration();

  @override
  State<_PublishedCelebration> createState() => _PublishedCelebrationState();
}

class _PublishedCelebrationState extends State<_PublishedCelebration> {
  @override
  void initState() {
    super.initState();
    Future.delayed(const Duration(milliseconds: 1700), () {
      if (mounted) Navigator.of(context).pop();
    });
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return GlassDialog(
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SuccessCheck(size: 96),
          const SizedBox(height: 20),
          Text(
            'Listing published!',
            style: textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.w700,
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 8),
          Text(
            'Most listings go live right away. If yours needs a quick review, it will show as In review in My Listings. We will notify you the moment an offer lands.',
            style: textTheme.bodyMedium?.copyWith(
              color: AppColors.textSecondary,
            ),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }
}

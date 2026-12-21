import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/widgets/trega_scaffold.dart';
import '../../../core/delivery/express_delivery.dart';
import '../../../core/marketplace/fee_config.dart';
import '../../../core/firebase/firebase_providers.dart';
import '../../../core/firebase/functions_service.dart';
import '../../../core/models/bid.dart';
import '../../../core/models/saved_address.dart';
import '../../../core/utils/pincode_lookup.dart';
import '../../../core/models/listing.dart';
import '../../../core/payments/cashfree_service.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_gradients.dart';
import '../../../core/theme/app_shadows.dart';
import '../../../core/widgets/glass_dialog.dart';
import '../../../core/widgets/motion.dart';
import '../../../core/utils/format.dart';
import '../../../core/widgets/trega_button.dart';
import '../../listing_detail/widgets/listing_distance.dart';
import '../../../core/widgets/trega_network_image.dart';
import '../../orders/screens/orders_screen.dart';

/// Arguments for [CheckoutScreen].
class CheckoutArgs {
  final String bidId;

  const CheckoutArgs({required this.bidId});
}

/// Checkout for a seller-accepted offer.
///
/// The winner, and only the winner, lands here from the listing page's
/// "Buy Now at ₹X" button. The screen shows the order summary (accepted
/// price), collects the buyer's delivery address, then creates the Cashfree
/// order server-side (`createCashfreeOrder` with `bidId` + `deliveryAddress`)
/// and opens the Cashfree drop checkout.
///
/// The delivery address is validated again server-side and stored on the
/// order document so the seller knows where to ship.
class CheckoutScreen extends ConsumerStatefulWidget {
  static const String routeName = '/checkout';

  final String bidId;

  const CheckoutScreen({super.key, required this.bidId});

  @override
  ConsumerState<CheckoutScreen> createState() => _CheckoutScreenState();
}

class _CheckoutScreenState extends ConsumerState<CheckoutScreen> {
  final _name = TextEditingController();
  final _phone = TextEditingController();
  final _line1 = TextEditingController();
  final _line2 = TextEditingController();
  final _city = TextEditingController();
  final _state = TextEditingController();
  final _pincode = TextEditingController();

  String? _error;
  String? _selectedSavedAddressId;
  String _lastFetchedPin = '';
  bool _fetchingPin = false;
  bool _placing = false;
  bool _confirmingPayment = false;
  bool _prefilled = false;
  bool _expressSelected = true;

  // Express distance check (opt-in, tap only): the buyer's current
  // location against the listing's rounded pickup coordinates.
  // Null until the buyer asks; city matching stays the default.
  double? _buyerLat;
  double? _buyerLng;
  bool _locating = false;
  String? _locationError;

  @override
  void dispose() {
    _name.dispose();
    _phone.dispose();
    _line1.dispose();
    _line2.dispose();
    _city.dispose();
    _state.dispose();
    _pincode.dispose();
    super.dispose();
  }

  /// Prefill name/phone from the user's profile once.
  Future<void> _prefill(String? uid) async {
    if (_prefilled || uid == null) return;
    _prefilled = true;
    final me = await ref.read(firestoreServiceProvider).getUser(uid);
    if (!mounted) return;
    if (me != null) {
      if (_name.text.isEmpty) _name.text = me.name;
      if (_phone.text.isEmpty) {
        // The account phone is stored in full E.164 form; the
        // delivery field needs a 10-digit Indian mobile. Prefill
        // only when the stored number reduces to one, otherwise
        // leave the field for manual entry (for example a
        // non-Indian review test number).
        final digits = me.phone.replaceAll(RegExp(r'[^0-9]'), '');
        final ten = digits.length == 12 && digits.startsWith('91')
            ? digits.substring(2)
            : digits.length == 10
                ? digits
                : '';
        if (RegExp(r'^[6-9]\d{9}$').hasMatch(ten)) {
          _phone.text = ten;
        }
      }
    }
  }

  Map<String, String>? _validate() {
    final name = _name.text.trim();
    final phone = _phone.text.trim();
    final line1 = _line1.text.trim();
    final line2 = _line2.text.trim();
    final city = _city.text.trim();
    final state = _state.text.trim();
    final pincode = _pincode.text.trim();

    String? error;
    if (name.length < 2) {
      error = "Enter the receiver's name.";
    } else if (!RegExp(r'^[6-9]\d{9}$').hasMatch(phone)) {
      error = 'Enter a valid 10-digit mobile number.';
    } else if (line1.length < 6) {
      error = 'Enter your house/flat and street.';
    } else if (city.isEmpty) {
      error = 'Enter your city.';
    } else if (state.isEmpty) {
      error = 'Enter your state.';
    } else if (!RegExp(r'^[1-9][0-9]{5}$').hasMatch(pincode)) {
      error = 'Enter a valid 6-digit PIN code.';
    }
    setState(() => _error = error);
    if (error != null) return null;
    return {
      'name': name,
      'phone': phone,
      'line1': line1,
      if (line2.isNotEmpty) 'line2': line2,
      'city': city,
      'state': state,
      'pincode': pincode,
    };
  }

  Future<void> _pay(Bid bid) async {
    if (_placing) return;
    final address = _validate();
    if (address == null) return;
    // Re-check express eligibility server-side inputs: the listing's city
    // against the buyer's typed delivery city. The callable validates again
    // before honoring 'express', the client can never force it.
    final listing = await ref
        .read(firestoreServiceProvider)
        .watchListing(bid.listingId)
        .first;
    final expressConfig = ref.read(expressConfigProvider).valueOrNull ??
        ExpressDeliveryConfig.defaults;
    // Express eligibility: city match as before, or within 50 km
    // when the buyer shared a location and the listing carries
    // pickup coordinates. The server re-validates before honoring
    // express, so the client can never force it.
    final distanceKm = listing == null ? null : _distanceKm(listing);
    final express = listing != null &&
        _expressSelected &&
        (expressConfig.isOrderEligible(
              listingCity: listing.city,
              buyerCity: address['city']!,
            ) ||
            (expressConfig.isCityEligible(listing.city) &&
                distanceKm != null &&
                distanceKm <= 50));
    setState(() {
      _placing = true;
      _error = null;
    });
    try {
      final result =
          await ref.read(functionsServiceProvider).createCashfreeOrder(
                bidId: bid.id,
                customerPhone: address['phone']!,
                deliveryAddress: address,
                deliveryType: express ? 'express' : 'standard',
                buyerLat: _buyerLat,
                buyerLng: _buyerLng,
              );
      if (!mounted) return;
      final sessionId = result['paymentSessionId'] as String?;
      final orderId = result['orderId'] as String?;
      if (sessionId == null || orderId == null) {
        throw StateError('no session');
      }
      // Remember this delivery address for next time (deduped), the
      // buyer never has to type it again, but can still edit or enter
      // a new one at every checkout.
      try {
        final buyerUid = ref.read(currentUidProvider);
        if (buyerUid != null) {
          final saved = SavedAddress(
            id: '',
            line1: address['line1']!,
            line2: address['line2'] ?? '',
            city: address['city']!,
            state: address['state']!,
            pincode: address['pincode']!,
            createdAt: DateTime.now(),
          );
          final existing =
              await ref.read(firestoreServiceProvider).getSavedAddresses(buyerUid);
          if (!existing.any((a) => a.sameAs(saved))) {
            await ref.read(firestoreServiceProvider).saveAddress(buyerUid, saved);
          }
        }
      } catch (_) {
        // Best-effort: a failed address save must never block payment.
      }
      final cfOrderId =
          (result['cfOrderRef'] as String?) ?? 'trega_$orderId';
      CashfreeService().pay(
        cfOrderId: cfOrderId,
        paymentSessionId: sessionId,
        onVerified: (_) async {
          if (!mounted) return;
          // The SDK callback only means the sheet reported success on this
          // device, NOT that money moved. Verify with the server (which
          // asks Cashfree directly) before celebrating or navigating.
          // A failed payment or a back-press surfaces through onError and
          // never reaches here.
          setState(() => _confirmingPayment = true);
          try {
            final verification = await ref
                .read(functionsServiceProvider)
                .verifyPayment(orderId: orderId);
            if (!mounted) return;
            final status = verification['paymentStatus'] as String?;
            if (status == 'SUCCESS') {
              setState(() => _confirmingPayment = false);
              await showGlassDialog(
                context: context,
                barrierDismissible: false,
                builder: (_) => const _PaymentCelebration(),
              );
              if (!mounted) return;
              Navigator.of(context)
                  .pushReplacementNamed(OrdersScreen.routeName);
            } else {
              setState(() {
                _placing = false;
                _confirmingPayment = false;
                _error = status == 'FAILED'
                    ? 'The payment did not go through. No money was debited. Please try again.'
                    : 'We could not confirm your payment yet. If money was debited it will reflect shortly, please check Orders before paying again.';
              });
            }
          } catch (e) {
            if (!mounted) return;
            setState(() {
              _placing = false;
              _confirmingPayment = false;
              _error = functionsErrorMessage(e,
                  fallback:
                      'Could not confirm your payment. Please check Orders before paying again.',);
            });
          }
        },
        onError: (message, _) {
          if (!mounted) return;
          setState(() {
            _placing = false;
            _error = 'Payment failed: $message';
          });
        },
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _placing = false;
        _error = functionsErrorMessage(e,
            fallback: 'Could not start checkout. Try again.',);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final uid = ref.watch(currentUidProvider);
    // Live marketplace pricing (Zero Fee Launch → standard fees), the
    // server recomputes authoritatively; this is for display only.
    final feeCfg =
        ref.watch(feeConfigProvider).valueOrNull ?? FeeConfig.defaults;
    _prefill(uid);

    return TregaScaffold(
      // Espresso header zone: dark gradient bar over the cream body.
      appBar: AppBar(
        title: const Text('Checkout'),
        centerTitle: true,
        foregroundColor: Colors.white,
        backgroundColor: AppColors.espresso,
        elevation: 0,
        scrolledUnderElevation: 0,
        surfaceTintColor: Colors.transparent,
        systemOverlayStyle: SystemUiOverlayStyle.light,
        titleTextStyle: const TextStyle(
          color: Colors.white,
          fontSize: 18,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.2,
          height: 1.3,
        ),
        flexibleSpace: Container(
          decoration: BoxDecoration(
            gradient: AppGradients.headerEspresso,
          ),
        ),
      ),
      body: StreamBuilder<Bid?>(
        stream: ref.read(firestoreServiceProvider).watchBid(widget.bidId),
        builder: (context, bidSnap) {
          if (bidSnap.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          final bid = bidSnap.data;
          if (bid == null) {
            return const Center(child: Text('Offer not found.'));
          }
          if (uid != null && bid.buyerId != uid) {
            return const Center(
              child: Text('This checkout is not for you.'),
            );
          }
          if (bid.status != BidStatus.accepted) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  'This offer is no longer accepted '
                  '(${bid.status.label}).',
                  textAlign: TextAlign.center,
                ),
              ),
            );
          }
          // Nested scaffold so the Pay bar stays pinned while the form
          // scrolls; it re-streams the bid, so a seller cancellation
          // disables Pay immediately.
          // Up-front guard mirroring the server: with the flat delivery fee
          // split 50-50, an item priced below the seller's delivery share
          // can never be placed, disable Pay instead of letting the tap
          // fail server-side with a cryptic error.
          final quote = feeCfg.quote(bid.amount);
          final placeable = quote.sellerPayout > 0;
          return TregaScaffold(
            body: _buildForm(context, bid),
            bottomSheet: Container(
              margin: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
              decoration: BoxDecoration(
                color: AppColors.surface,
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: AppColors.divider),
                boxShadow: AppShadows.soft,
              ),
              child: SafeArea(
                top: false,
                child: TregaButton(
                  label: _confirmingPayment
                      ? 'Confirming payment...'
                      : _placing
                          ? 'Processing...'
                          : placeable
                              ? 'Pay ${formatINR(quote.buyerTotal)}'
                              : 'Not available',
                  onPressed: (_placing || _confirmingPayment || !placeable)
                      ? null
                      : () => _pay(bid),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildForm(BuildContext context, Bid bid) {
    final textTheme = Theme.of(context).textTheme;
    return StreamBuilder<Listing?>(
      stream: ref.read(firestoreServiceProvider).watchListing(bid.listingId),
      builder: (context, listingSnap) {
        final listing = listingSnap.data;
        return ListView(
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 140),
          children: [
            // ── Order summary ──────────────────────────────────────
            Text('Order summary', style: textTheme.titleMedium),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: AppColors.surface,
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: AppColors.divider),
                boxShadow: AppShadows.soft,
              ),
              child: Row(
                children: [
                  if (listing != null &&
                      listing.product.imageUrls.isNotEmpty)
                    ClipRRect(
                      borderRadius: BorderRadius.circular(16),
                      child: TregaNetworkImage(
                        imageUrl: listing.product.imageUrls.first,
                        width: 72,
                        height: 72,
                        fit: BoxFit.cover,
                        errorWidget: (_, __, ___) => Container(
                          width: 72,
                          height: 72,
                          color: AppColors.tileBackground,
                          child: const Icon(PhosphorIconsRegular.prohibit),
                        ),
                      ),
                    ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          listing?.product.title ?? 'Item',
                          style: textTheme.titleSmall,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Accepted offer price',
                          style: textTheme.bodySmall?.copyWith(
                            color: AppColors.textSecondary,
                          ),
                        ),
                        Text(
                          formatINR(bid.amount),
                          style: textTheme.titleMedium?.copyWith(
                            color: AppColors.primary,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 24),

            // ── Delivery address ───────────────────────────────────
            _buildPriceBreakdown(context, bid),
            Text('Delivery address', style: textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(
              'The seller ships the item to this address.',
              style: textTheme.bodySmall?.copyWith(
                color: AppColors.textSecondary,
              ),
            ),
            const SizedBox(height: 12),
            _buildSavedAddressPicker(ref.read(currentUidProvider)),
            _field(_name, 'Receiver name', TextInputType.name),
            const SizedBox(height: 12),
            _field(
              _phone,
              'Mobile number',
              TextInputType.phone,
              formatters: [
                FilteringTextInputFormatter.digitsOnly,
                LengthLimitingTextInputFormatter(10),
              ],
            ),
            const SizedBox(height: 12),
            _field(
              _line1,
              'Flat / House no, Street',
              TextInputType.streetAddress,
            ),
            const SizedBox(height: 12),
            _field(
              _line2,
              'Landmark (optional)',
              TextInputType.streetAddress,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(child: _field(_city, 'City', TextInputType.text)),
                const SizedBox(width: 12),
                Expanded(child: _field(_state, 'State', TextInputType.text)),
              ],
            ),
            const SizedBox(height: 12),
            _field(
              _pincode,
              'PIN code',
              TextInputType.number,
              formatters: [
                FilteringTextInputFormatter.digitsOnly,
                LengthLimitingTextInputFormatter(6),
              ],
              onChanged: _onCheckoutPinChanged,
            ),
            if (_fetchingPin) ...[
              const SizedBox(height: 6),
              Text(
                'Looking up city and state for this PIN…',
                style: textTheme.bodySmall,
              ),
            ],
            const SizedBox(height: 24),
            // Rebuilds as the buyer types their city, so the express
            // option unlocks live.
            ValueListenableBuilder<TextEditingValue>(
              valueListenable: _city,
              builder: (context, value, _) => _buildDeliveryOptions(
                context,
                listing: listing,
                buyerCity: value.text,
                config: ref.watch(expressConfigProvider).valueOrNull ??
                    ExpressDeliveryConfig.defaults,
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: AppColors.surface,
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(
                    color: AppColors.error.withValues(alpha: 0.35),
                  ),
                  boxShadow: AppShadows.soft,
                ),
                child: Text(
                  _error!,
                  style: textTheme.bodyMedium?.copyWith(
                    color: AppColors.error,
                  ),
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _field(
    TextEditingController controller,
    String label,
    TextInputType keyboardType, {
    List<TextInputFormatter>? formatters,
    ValueChanged<String>? onChanged,
  }) {
    return TextField(
      controller: controller,
      keyboardType: keyboardType,
      inputFormatters: formatters,
      onChanged: onChanged,
      decoration: InputDecoration(labelText: label),
    );
  }

  /// Saved delivery addresses, same pattern as the sell flow: one tap
  /// fills the form; fields stay editable, and 'Enter a new address'
  /// clears them for manual entry.
  Widget _buildSavedAddressPicker(String? uid) {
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
            items: [
              const DropdownMenuItem(
                value: '',
                child: Text('Enter a new address'),
              ),
              ...addresses.map(
                (a) => DropdownMenuItem(
                  value: a.id,
                  child: Text(
                    a.displayLabel,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ],
            onChanged: (id) {
              if (id == null) return;
              if (id.isEmpty) {
                setState(() {
                  _selectedSavedAddressId = null;
                  _line1.clear();
                  _line2.clear();
                  _city.clear();
                  _state.clear();
                  _pincode.clear();
                });
                return;
              }
              final a = addresses.firstWhere((x) => x.id == id);
              setState(() {
                _selectedSavedAddressId = id;
                _line1.text = a.line1;
                _line2.text = a.line2;
                _city.text = a.city;
                _state.text = a.state;
                _pincode.text = a.pincode;
              });
            },
          ),
        );
      },
    );
  }

  /// PIN → city/state autofill (India Post). Same rule as the sell
  /// flow: only on a new valid PIN, manual edits stick until then.
  Future<void> _onCheckoutPinChanged(String value) async {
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
      _city.text = result.city;
      _state.text = result.state;
    });
  }
  /// Buyer-side price breakdown: item price, protection fee (+GST),
  /// delivery split, and the all-in total. Display only, the server
  /// computes the authoritative numbers inside `createCashfreeOrder`.
  Widget _buildPriceBreakdown(BuildContext context, Bid bid) {
    final textTheme = Theme.of(context).textTheme;
    final feeCfg =
        ref.watch(feeConfigProvider).valueOrNull ?? FeeConfig.defaults;
    final q = feeCfg.quote(bid.amount);

    String pct(double v) =>
        v.toStringAsFixed(v.truncateToDouble() == v ? 0 : 1);

    Widget row(String label, String value,
        {bool total = false, Color? valueColor,}) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              label,
              style: total
                  ? textTheme.titleSmall
                      ?.copyWith(fontWeight: FontWeight.bold)
                  : textTheme.bodyMedium,
            ),
            Text(
              value,
              style: (total ? textTheme.titleMedium : textTheme.bodyMedium)
                  ?.copyWith(
                fontWeight: total ? FontWeight.bold : null,
                color: valueColor ?? (total ? AppColors.primary : null),
              ),
            ),
          ],
        ),
      );
    }

    final cardChildren = <Widget>[
      row('Item price', formatINR(q.price)),
      row(
        feeCfg.buyerPct > 0
            ? 'Buyer protection (${pct(feeCfg.buyerPct)}%)'
            : 'Buyer protection',
        q.buyerFee > 0 ? formatINR(q.buyerFee) : 'FREE',
        valueColor: q.buyerFee > 0 ? null : AppColors.success,
      ),
      if (q.buyerFeeGst > 0)
        row('GST on protection fee', formatINR(q.buyerFeeGst)),
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Delivery', style: textTheme.bodyMedium),
                Text(
                  '${formatINR(q.deliveryFlat)} fixed, split 50-50 with seller',
                  style: textTheme.bodySmall
                      ?.copyWith(color: AppColors.textSecondary),
                ),
              ],
            ),
            Text(
              formatINRPaise(q.deliveryBuyerShare),
              style: textTheme.bodyMedium,
            ),
          ],
        ),
      ),
      const Divider(height: 20),
      row('Total', formatINR(q.buyerTotal), total: true),
    ];

    final children = <Widget>[
      if (q.sellerPayout <= 0) ...[
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.circular(24),
            border: Border.all(
              color: AppColors.error.withValues(alpha: 0.35),
            ),
            boxShadow: AppShadows.soft,
          ),
          child: Text(
            "This order can't be placed: at ${formatINR(q.price)} the seller's ${formatINRPaise(q.deliverySellerShare)} delivery share is more than the sale price, so the seller would lose money on it.",
            style: textTheme.bodySmall?.copyWith(color: AppColors.error),
          ),
        ),
        const SizedBox(height: 12),
      ],
      Text('Price breakdown', style: textTheme.titleMedium),
      const SizedBox(height: 12),
      Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(24),
          border: Border.all(color: AppColors.divider),
          boxShadow: AppShadows.soft,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: cardChildren,
        ),
      ),
    ];
    if (feeCfg.promoActive && feeCfg.buyerPct == 0 && q.buyerFee == 0) {
      // What the buyer would have paid in protection fee at standard
      // pricing, the launch saving, shown as a nudge. Gated on the
      // live config actually charging no buyer fee, so the saving
      // claim can never outlive the offer it describes.
      final stdFee = (q.price * 5 / 100).roundToDouble();
      final stdGst = (stdFee * feeCfg.gstPct / 100).roundToDouble();
      children.addAll([
        const SizedBox(height: 8),
        Container(
          padding:
              const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            color: AppColors.accentSoft,
            borderRadius: BorderRadius.circular(24),
            border: Border.all(color: AppColors.divider),
            boxShadow: AppShadows.soft,
          ),
          child: Text(
            'Zero Fee Launch: you save ${formatINR(stdFee + stdGst)} in fees.',
            style: textTheme.bodySmall?.copyWith(
              color: AppColors.primary,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ]);
    }
    children.add(const SizedBox(height: 24));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }

  /// Distance from the buyer fix to the listing pickup point, in
  /// km, or null when either side has no coordinates.
  double? _distanceKm(Listing listing) {
    final lat = _buyerLat;
    final lng = _buyerLng;
    final pLat = listing.pickupLatApprox;
    final pLng = listing.pickupLngApprox;
    if (lat == null || lng == null || pLat == null || pLng == null) {
      return null;
    }
    return distanceKmBetween(lat, lng, pLat, pLng);
  }

  /// Opt-in location capture for the Express distance check.
  /// Failures render inline; checkout itself never blocks on this.
  Future<void> _checkDistance() async {
    if (_locating) return;
    setState(() {
      _locating = true;
      _locationError = null;
    });
    final result = await captureBestFix();
    if (!mounted) return;
    if (!result.ok) {
      setState(() {
        _locating = false;
        _locationError = result.error;
      });
      return;
    }
    setState(() {
      _locating = false;
      _buyerLat = result.lat;
      _buyerLng = result.lng;
    });
  }

  /// Delivery-speed selector. Express is offered when the listing's
  /// city is express-eligible AND either the buyer's typed city
  /// matches it (the original rule) or the buyer is within 50 km
  /// by shared location. Anything else would be a promise we
  /// can't keep; the server confirms eligibility at payment.
  Widget _buildDeliveryOptions(
    BuildContext context, {
    required Listing? listing,
    required String buyerCity,
    required ExpressDeliveryConfig config,
  }) {
    if (listing == null) return const SizedBox.shrink();
    final textTheme = Theme.of(context).textTheme;
    final listingEligible = config.isCityEligible(listing.city);
    final cityEligible = listingEligible &&
        config.isOrderEligible(
          listingCity: listing.city,
          buyerCity: buyerCity,
        );
    final distanceKm = _distanceKm(listing);
    final distanceEligible =
        listingEligible && distanceKm != null && distanceKm <= 50;
    final orderEligible = cityEligible || distanceEligible;
    final hasPickupCoords = listing.pickupLatApprox != null &&
        listing.pickupLngApprox != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Delivery speed', style: textTheme.titleMedium),
        const SizedBox(height: 12),
        if (listingEligible) ...[
          _DeliveryOptionTile(
            selected: orderEligible && _expressSelected,
            enabled: orderEligible,
            icon: PhosphorIconsRegular.truck,
            title: 'Express delivery',
            subtitle: orderEligible
                ? (distanceEligible && !cityEligible
                    ? 'Arrives ${config.deliveryDayLabel(DateTime.now())}. '
                        'You are ${distanceBucketLabel(distanceKm).toLowerCase()} '
                        'from the seller.'
                    : 'Arrives ${config.deliveryDayLabel(DateTime.now())}')
                : buyerCity.trim().isEmpty
                    ? 'Enter your city above to check eligibility'
                    : 'Only available for deliveries within ${listing.city}',
            onTap: orderEligible
                ? () => setState(() => _expressSelected = true)
                : null,
          ),
          const SizedBox(height: 8),
          if (hasPickupCoords && !cityEligible) ...[
            if (distanceKm == null) ...[
              TregaButton(
                label: _locating
                    ? 'Checking your distance...'
                    : 'Use my location to check Express distance',
                icon: PhosphorIconsRegular.mapPin,
                secondary: true,
                onPressed: _locating ? null : _checkDistance,
              ),
              const SizedBox(height: 6),
              Text(
                'Your location is used only to check Express eligibility '
                'for this order. Your exact point is not stored.',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: AppColors.textSecondary,
                    ),
              ),
            ]
            else
              Text(
                distanceEligible
                    ? 'Express range confirmed by distance. Final '
                        'eligibility is confirmed at payment.'
                    : 'You are ${distanceBucketLabel(distanceKm).toLowerCase()} '
                        'from the seller, outside the 50 km Express range.',
                style: textTheme.bodySmall?.copyWith(
                  color: distanceEligible
                      ? AppColors.success
                      : AppColors.textSecondary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            if (_locationError != null) ...[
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
                child: Text(
                  _locationError!,
                  style: textTheme.bodySmall?.copyWith(
                    color: AppColors.error,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 8),
          ],
        ],
        _DeliveryOptionTile(
          selected: !orderEligible || !_expressSelected,
          enabled: true,
          icon: PhosphorIconsRegular.package,
          title: 'Standard delivery',
          subtitle: 'The seller ships the item in 2-4 days',
          onTap: () => setState(() => _expressSelected = false),
        ),
        if (!listingEligible)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              'Trega Express is coming to more cities soon.',
              style: textTheme.bodySmall?.copyWith(
                color: AppColors.textSecondary,
              ),
            ),
          ),
      ],
    );
  }
}


/// "Payment successful" celebration shown after Cashfree verifies payment.
///
/// Auto-dismisses once the check draws itself; the screen then replaces
/// itself with Orders. Pure presentation, the order is already placed.
class _PaymentCelebration extends StatefulWidget {
  const _PaymentCelebration();

  @override
  State<_PaymentCelebration> createState() => _PaymentCelebrationState();
}

class _PaymentCelebrationState extends State<_PaymentCelebration> {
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
            'Payment successful!',
            style: textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.w700,
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 8),
          Text(
            'Your order is confirmed. The seller has been notified to hand over the item for pickup.',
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

/// One selectable delivery-speed row on the checkout screen.
class _DeliveryOptionTile extends StatelessWidget {
  final bool selected;
  final bool enabled;
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback? onTap;

  const _DeliveryOptionTile({
    required this.selected,
    required this.enabled,
    required this.icon,
    required this.title,
    required this.subtitle,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Opacity(
      opacity: enabled ? 1 : 0.55,
      child: InkWell(
        onTap: enabled ? onTap : null,
        borderRadius: BorderRadius.circular(24),
        child: Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            // NOTE: not const, Border.all has no const constructor.
            borderRadius: BorderRadius.circular(24),
            color: selected ? AppColors.espresso : AppColors.surface,
            border: Border.all(
              color: selected ? AppColors.espresso : AppColors.divider,
              width: selected ? 1.6 : 1,
            ),
            boxShadow: AppShadows.soft,
          ),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: selected
                      ? AppColors.accent
                      : AppColors.tileBackground,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Icon(
                  icon,
                  color: selected
                      ? AppColors.espresso
                      : AppColors.textSecondary,
                  size: 22,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: selected
                            ? Colors.white
                            : AppColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: textTheme.bodySmall?.copyWith(
                        color: selected
                            ? AppColors.onEspressoSecondary
                            : AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              if (selected)
                // Decorative: the tile text and selected state
                // carry the meaning. Accent on the espresso
                // tile passes contrast as an icon.
                const ExcludeSemantics(
                  child: Icon(
                    PhosphorIconsRegular.checkCircle,
                    color: AppColors.accent,
                  ),
                )
              else
                Container(
                  width: 22,
                  height: 22,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: AppColors.textSecondary,
                      width: 1.6,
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


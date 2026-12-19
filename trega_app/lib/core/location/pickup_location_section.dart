import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:trega/core/icons/phosphor_icons.dart';

import '../analytics/analytics_service.dart';
import '../theme/app_colors.dart';
import '../theme/app_shadows.dart';
import '../widgets/trega_button.dart';
import 'location_capture.dart';
import 'map_pin_page.dart';

/// Pickup location capture block shared by the sell flow and the
/// saved-address form.
///
/// The seller either captures a precise GPS point (best fix, with
/// the accuracy shown and a map pin to fine-tune) or explicitly
/// chooses manual address entry. The parent owns the chosen value
/// through [value] and [onChanged]; this widget owns the capture
/// state and every error it can produce, and renders all of them.
///
/// Address interplay: the widget reads the parent's city, state and
/// PIN controllers. Reverse-geocoded values fill empty fields. When
/// the GPS pincode disagrees with a valid typed pincode, both are
/// shown and the seller picks; nothing is ever overwritten
/// silently. [onAddressEdited] fires after the widget writes a
/// controller so the parent can rebuild and persist its draft.
class PickupLocationSection extends StatefulWidget {
  final PickupLocationData? value;
  final ValueChanged<PickupLocationData?> onChanged;
  final TextEditingController cityController;
  final TextEditingController stateController;
  final TextEditingController pinController;
  final VoidCallback? onAddressEdited;

  const PickupLocationSection({
    super.key,
    required this.value,
    required this.onChanged,
    required this.cityController,
    required this.stateController,
    required this.pinController,
    this.onAddressEdited,
  });

  @override
  State<PickupLocationSection> createState() => _PickupLocationSectionState();
}

class _PickupLocationSectionState extends State<PickupLocationSection> {
  bool _capturing = false;
  double? _liveAccuracyM;
  String? _error;
  PickupFixError? _errorKind;

  /// A GPS pincode waiting for the seller's decision.
  String? _conflictGpsPin;
  String? _conflictGpsCity;
  String? _conflictGpsState;

  bool get _hasConflict => _conflictGpsPin != null;

  Future<void> _capture() async {
    if (_capturing) return;
    setState(() {
      _capturing = true;
      _error = null;
      _errorKind = null;
      _liveAccuracyM = null;
      _conflictGpsPin = null;
    });
    final result = await capturePickupFix(
      onProgress: (accuracyM) {
        if (mounted) setState(() => _liveAccuracyM = accuracyM);
      },
    );
    if (!mounted) return;
    if (!result.ok) {
      setState(() {
        _capturing = false;
        _error = result.errorMessage;
        _errorKind = result.errorKind;
      });
      return;
    }
    final data = result.data!;
    TregaAnalytics.locationCaptured(
      gpsVerified: true,
      accuracyM: data.accuracyM,
    );
    setState(() => _capturing = false);
    widget.onChanged(data);
    _reconcileAddress(data);
  }

  /// Fills empty address fields from the geocode and surfaces a
  /// pincode conflict when the typed PIN is valid but different.
  void _reconcileAddress(PickupLocationData data) {
    var edited = false;
    if (widget.cityController.text.trim().isEmpty &&
        (data.geocodedCity?.isNotEmpty ?? false)) {
      widget.cityController.text = data.geocodedCity!;
      edited = true;
    }
    if (widget.stateController.text.trim().isEmpty &&
        (data.geocodedState?.isNotEmpty ?? false)) {
      widget.stateController.text = data.geocodedState!;
      edited = true;
    }
    final typedPin = widget.pinController.text.trim();
    final gpsPin = data.geocodedPincode?.trim();
    final typedValid = RegExp(r'^[1-9][0-9]{5}$').hasMatch(typedPin);
    final gpsValid =
        gpsPin != null && RegExp(r'^[1-9][0-9]{5}$').hasMatch(gpsPin);
    if (gpsValid && !typedValid) {
      widget.pinController.text = gpsPin;
      edited = true;
    } else if (gpsValid && typedValid && gpsPin != typedPin) {
      setState(() {
        _conflictGpsPin = gpsPin;
        _conflictGpsCity = data.geocodedCity;
        _conflictGpsState = data.geocodedState;
      });
    }
    if (edited) widget.onAddressEdited?.call();
  }

  void _resolveConflict({required bool useGps}) {
    if (useGps && _conflictGpsPin != null) {
      widget.pinController.text = _conflictGpsPin!;
      if (_conflictGpsCity?.isNotEmpty ?? false) {
        widget.cityController.text = _conflictGpsCity!;
      }
      if (_conflictGpsState?.isNotEmpty ?? false) {
        widget.stateController.text = _conflictGpsState!;
      }
      widget.onAddressEdited?.call();
    }
    setState(() {
      _conflictGpsPin = null;
      _conflictGpsCity = null;
      _conflictGpsState = null;
    });
  }

  void _chooseManual() {
    TregaAnalytics.locationCaptured(gpsVerified: false);
    setState(() {
      _error = null;
      _errorKind = null;
      _conflictGpsPin = null;
    });
    widget.onChanged(const PickupLocationData.manual());
  }

  Future<void> _adjustPin() async {
    final current = widget.value;
    if (current == null || !current.hasPoint) return;
    final picked = await Navigator.of(context).push<LatLng>(
      MaterialPageRoute(
        builder: (_) => MapPinPage(
          initialPoint: LatLng(current.lat!, current.lng!),
          accuracyM: current.accuracyM,
        ),
      ),
    );
    if (!mounted || picked == null) return;
    final geo = await reverseGeocode(picked.latitude, picked.longitude);
    if (!mounted) return;
    final updated = current.copyWith(
      lat: picked.latitude,
      lng: picked.longitude,
      pinAdjusted: true,
      geocodedCity: geo?.city ?? current.geocodedCity,
      geocodedState: geo?.state ?? current.geocodedState,
      geocodedPincode: geo?.pincode ?? current.geocodedPincode,
      areaLabel: geo?.areaLabel ?? current.areaLabel,
    );
    widget.onChanged(updated);
    _reconcileAddress(updated);
  }

  Future<void> _openSettings() async {
    if (_errorKind == PickupFixError.servicesOff) {
      await Geolocator.openLocationSettings();
    } else {
      await Geolocator.openAppSettings();
    }
  }

  String _accuracyLabel(PickupLocationData data) {
    final accuracy = data.accuracyM;
    if (accuracy == null || accuracy <= 0) {
      return 'Location captured.';
    }
    return 'Accurate to about ${accuracy.round()} m.';
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final value = widget.value;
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
              const Icon(
                PhosphorIconsRegular.mapPin,
                color: AppColors.primary,
                size: 20,
              ),
              const SizedBox(width: 8),
              Text(
                'Pickup location',
                style: textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'An exact pickup point helps the courier reach you and '
            'cuts failed pickups. Buyers only see your city and a '
            'rough area, never your exact location.',
            style: textTheme.bodySmall?.copyWith(
              color: AppColors.textSecondary,
            ),
          ),
          const SizedBox(height: 12),
          if (_capturing) ...[
            Row(
              children: [
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _liveAccuracyM == null
                        ? 'Finding your location...'
                        : 'Finding your location... '
                            'accurate to about ${_liveAccuracyM!.round()} m so far',
                    style: textTheme.bodyMedium,
                  ),
                ),
              ],
            ),
          ] else if (value != null && value.verified && value.hasPoint) ...[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(
                  PhosphorIconsRegular.checkCircle,
                  color: AppColors.success,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${_accuracyLabel(value)}'
                    '${value.areaLabel != null ? ' ${value.areaLabel}.' : ''}'
                    '${value.pinAdjusted ? ' Pin adjusted by you.' : ''}',
                    style: textTheme.bodyMedium,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton(
                  onPressed: _adjustPin,
                  child: const Text('Adjust pin on map'),
                ),
                OutlinedButton(
                  onPressed: _capture,
                  child: const Text('Retake'),
                ),
                TextButton(
                  onPressed: _chooseManual,
                  child: const Text('Use manual instead'),
                ),
              ],
            ),
          ] else if (value != null && !value.verified) ...[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(
                  PhosphorIconsRegular.info,
                  color: AppColors.textSecondary,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Using your typed address. Adding GPS helps the '
                    'courier find you faster.',
                    style: textTheme.bodyMedium,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            TregaButton(
              label: 'Use my location',
              icon: PhosphorIconsRegular.mapPin,
              onPressed: _capture,
            ),
          ] else ...[
            TregaButton(
              label: 'Use my location',
              icon: PhosphorIconsRegular.mapPin,
              onPressed: _capture,
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                TextButton(
                  onPressed: _chooseManual,
                  child: const Text('Enter address manually instead'),
                ),
              ],
            ),
          ],
          if (_error != null) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                // NOTE: not const, Border.all has no const constructor.
                color: AppColors.tileBackground,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: AppColors.error.withValues(alpha: 0.35),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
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
                          _error!,
                          style: textTheme.bodySmall?.copyWith(
                            color: AppColors.error,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton(
                        onPressed: _capture,
                        child: const Text('Try again'),
                      ),
                      if (_errorKind == PickupFixError.servicesOff ||
                          _errorKind ==
                              PickupFixError.permissionDeniedForever)
                        OutlinedButton(
                          onPressed: _openSettings,
                          child: const Text('Open settings'),
                        ),
                      TextButton(
                        onPressed: _chooseManual,
                        child: const Text('Enter manually'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
          if (_hasConflict) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                // NOTE: not const, Border.all has no const constructor.
                color: AppColors.accentSoft,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: AppColors.divider),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Two PIN codes do not match',
                    style: textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'GPS puts you in PIN $_conflictGpsPin'
                    '${_conflictGpsCity != null ? ' ($_conflictGpsCity)' : ''}, '
                    'your typed address says PIN '
                    '${widget.pinController.text.trim()}. '
                    'Which PIN should the courier use?',
                    style: textTheme.bodySmall,
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton(
                        onPressed: () => _resolveConflict(useGps: true),
                        child: Text('Use GPS PIN $_conflictGpsPin'),
                      ),
                      OutlinedButton(
                        onPressed: () => _resolveConflict(useGps: false),
                        child: Text(
                          'Keep my PIN ${widget.pinController.text.trim()}',
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

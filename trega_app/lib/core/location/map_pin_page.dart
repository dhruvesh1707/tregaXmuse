import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:trega/core/icons/phosphor_icons.dart';

import '../theme/app_colors.dart';
import '../widgets/trega_app_bar.dart';
import '../widgets/trega_button.dart';
import '../widgets/trega_scaffold.dart';

/// Full-screen map for fine-tuning a pickup point.
///
/// The pin stays fixed at the centre of the screen and the map
/// moves under it, which is steadier than dragging a marker with a
/// fingertip: the stored point is always the map centre, shown
/// live at the bottom. The shaded circle is the GPS accuracy
/// radius, so the seller can see how much trust the fix deserves.
/// Tapping the map also moves the pin there.
///
/// Returns the chosen [LatLng] through [Navigator.pop], or null
/// when the seller backs out.
class MapPinPage extends StatefulWidget {
  final LatLng initialPoint;
  final double? accuracyM;

  const MapPinPage({
    super.key,
    required this.initialPoint,
    this.accuracyM,
  });

  @override
  State<MapPinPage> createState() => _MapPinPageState();
}

class _MapPinPageState extends State<MapPinPage> {
  final MapController _controller = MapController();
  late LatLng _point = widget.initialPoint;
  double _zoom = 17;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return TregaScaffold(
      appBar: TregaAppBar(title: const Text('Adjust pickup pin')),
      body: Column(
        children: [
          Expanded(
            child: Stack(
              children: [
                FlutterMap(
                  mapController: _controller,
                  options: MapOptions(
                    initialCenter: widget.initialPoint,
                    initialZoom: _zoom,
                    interactionOptions: InteractionOptions(
                      flags: InteractiveFlag.all & ~InteractiveFlag.rotate,
                    ),
                    onTap: (tapPosition, point) {
                      _controller.move(point, _zoom);
                    },
                    onPositionChanged: (camera, hasGesture) {
                      setState(() {
                        _point = camera.center;
                        _zoom = camera.zoom;
                      });
                    },
                  ),
                  children: [
                    TileLayer(
                      urlTemplate:
                          'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                      userAgentPackageName: 'trega',
                    ),
                    if (widget.accuracyM != null && widget.accuracyM! > 0)
                      CircleLayer(
                        circles: [
                          CircleMarker(
                            point: widget.initialPoint,
                            radius: widget.accuracyM!,
                            useRadiusInMeter: true,
                            color: AppColors.primary.withValues(alpha: 0.12),
                            borderColor:
                                AppColors.primary.withValues(alpha: 0.45),
                            borderStrokeWidth: 1.5,
                          ),
                        ],
                      ),
                    const SimpleAttributionWidget(
                      source: Text('OpenStreetMap contributors'),
                    ),
                  ],
                ),
                // Centre pin: the tip marks the stored point. The
                // icon is lifted by half its height so the tip, not
                // the icon centre, sits on the map centre.
                IgnorePointer(
                  child: Align(
                    alignment: Alignment.center,
                    child: Transform.translate(
                      offset: const Offset(0, -18),
                      child: const Icon(
                        PhosphorIconsRegular.mapPin,
                        size: 40,
                        color: AppColors.primary,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Container(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
            color: AppColors.background,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Drag the map so the pin sits on your building entrance.',
                  style: textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'Point: ${_point.latitude.toStringAsFixed(6)}, '
                  '${_point.longitude.toStringAsFixed(6)}'
                  '${widget.accuracyM != null ? ' · GPS accurate to about ${widget.accuracyM!.round()} m' : ''}',
                  style: textTheme.bodySmall?.copyWith(
                    color: AppColors.textSecondary,
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TregaButton(
                        label: 'Use this point',
                        onPressed: () => Navigator.of(context).pop(_point),
                      ),
                    ),
                    const SizedBox(width: 12),
                    TextButton(
                      onPressed: () {
                        _controller.move(widget.initialPoint, 17);
                      },
                      child: const Text('Back to GPS point'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

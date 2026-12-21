import 'dart:io';

import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';

import '../../../core/firebase/firebase_providers.dart';
import '../../../core/firebase/functions_service.dart';
import '../../../core/models/support_ticket.dart';
import '../../../core/network/connectivity_service.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_shadows.dart';
import '../../../core/widgets/offline_saved_banner.dart';
import '../../../core/widgets/trega_button.dart';
import '../../../core/widgets/trega_scaffold.dart';
import '../../../core/widgets/trega_app_bar.dart';
import '../widgets/support_widgets.dart';
import 'support_thread_screen.dart';

/// New support ticket form.
///
/// Flow: `createSupportTicket` opens the ticket with the first
/// message, then an optional photo uploads to
/// `supportMedia/{ticketId}/` and joins the thread through
/// `replySupportTicket`. If the photo step fails after the
/// ticket exists, the error renders with a retry that only
/// repeats the photo step, so the user never files twice.
///
/// Prefill: the order tracking screen passes [initialCategory]
/// `order` plus [orderId]; listing pages may pass [listingId].
class SupportNewTicketScreen extends ConsumerStatefulWidget {
  final String initialCategory;
  final String? orderId;
  final String? listingId;
  final String? initialSubject;

  const SupportNewTicketScreen({
    super.key,
    this.initialCategory = SupportCategories.other,
    this.orderId,
    this.listingId,
    this.initialSubject,
  });

  @override
  ConsumerState<SupportNewTicketScreen> createState() =>
      _SupportNewTicketScreenState();
}

class _SupportNewTicketScreenState
    extends ConsumerState<SupportNewTicketScreen> {
  late String _category;
  late final TextEditingController _subjectController;
  final _messageController = TextEditingController();
  XFile? _photo;

  bool _submitting = false;
  String? _error;
  String? _subjectError;
  String? _messageError;

  /// Set once the ticket exists but its photo has not landed
  /// yet; the retry button then repeats only the photo step.
  String? _pendingPhotoTicketId;

  @override
  void initState() {
    super.initState();
    _category = widget.initialCategory;
    _subjectController =
        TextEditingController(text: widget.initialSubject ?? '');
  }

  @override
  void dispose() {
    _subjectController.dispose();
    _messageController.dispose();
    super.dispose();
  }

  Future<void> _pickPhoto() async {
    final photo = await pickSupportPhoto(context);
    if (photo == null || !mounted) return;
    setState(() => _photo = photo);
  }

  Future<void> _submit() async {
    if (_submitting) return;
    // Photo retry path: the ticket already exists.
    final pendingId = _pendingPhotoTicketId;
    if (pendingId != null) {
      await _sendPhoto(pendingId);
      return;
    }
    final subject = _subjectController.text.trim();
    final message = _messageController.text.trim();
    setState(() {
      _subjectError =
          subject.length < 4 ? 'Add a short subject (4+ characters).' : null;
      _messageError = message.length < 10
          ? 'Describe the problem in at least 10 characters.'
          : null;
      _error = null;
    });
    if (_subjectError != null || _messageError != null) return;
    if (isDeviceOffline) {
      setState(() {
        _error = 'You are offline. Connect to the internet and tap '
            'Send again. Your text and photo stay on this screen.';
      });
      return;
    }
    setState(() => _submitting = true);
    try {
      final ticketId = await ref
          .read(functionsServiceProvider)
          .createSupportTicket(
            category: _category,
            subject: subject,
            message: message,
            orderId: widget.orderId,
            listingId: widget.listingId,
          );
      if (!mounted) return;
      if (_photo != null) {
        await _sendPhoto(ticketId);
        return;
      }
      _openThread(ticketId);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = isNetworkError(e)
            ? 'You are offline. Connect to the internet and tap '
                'Send again. Your text and photo stay on this screen.'
            : functionsErrorMessage(
                e,
                fallback: 'Could not send your message. Try again.',
              );
      });
    }
  }

  /// Uploads the picked photo and attaches it to [ticketId].
  Future<void> _sendPhoto(String ticketId) async {
    final photo = _photo;
    if (photo == null) {
      _openThread(ticketId);
      return;
    }
    if (isDeviceOffline) {
      setState(() {
        _submitting = false;
        _pendingPhotoTicketId = ticketId;
        _error = 'Your message was sent, but you are offline so the '
            'photo could not upload. Reconnect and tap Retry photo, '
            'or open the ticket and add the photo there.';
      });
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final url = await ref
          .read(storageServiceProvider)
          .uploadSupportPhoto(ticketId, photo);
      await ref.read(functionsServiceProvider).replySupportTicket(
            ticketId: ticketId,
            photoUrl: url,
          );
      if (!mounted) return;
      _openThread(ticketId);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _pendingPhotoTicketId = ticketId;
        _error = 'Your message was sent, but the photo did not '
            'upload. Tap Retry photo to try again, or open the '
            'ticket and add the photo there.';
      });
    }
  }

  void _openThread(String ticketId) {
    Navigator.of(context).pushReplacement(
      MaterialPageRoute<void>(
        builder: (_) => SupportThreadScreen(ticketId: ticketId),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return TregaScaffold(
      appBar: TregaAppBar(title: const Text('Contact support')),
      body: Column(
        children: [
          const OfflineSavedBanner(
            message: 'You are offline. Sending needs a connection.',
          ),
          Expanded(
            child: ListView(
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              padding: const EdgeInsets.all(16),
              children: [
                Text(
                  'Tell the Trega team what happened. We reply '
                  'inside this ticket, and you get a notification '
                  'when we answer.',
                  style: textTheme.bodyMedium?.copyWith(
                    color: AppColors.textSecondary,
                    height: 1.5,
                  ),
                ),
                if (widget.orderId != null) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: AppColors.tileBackground,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: AppColors.divider),
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          PhosphorIconsRegular.package,
                          color: AppColors.primary,
                          size: 20,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'About order ${widget.orderId!.toUpperCase()}. '
                            'The team sees the order details with your '
                            'message.',
                            style: textTheme.bodySmall,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 20),
                Text('What is this about?', style: textTheme.titleMedium),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final (value, label) in SupportCategories.all)
                      _CategoryChip(
                        label: label,
                        selected: _category == value,
                        onTap: () => setState(() => _category = value),
                      ),
                  ],
                ),
                const SizedBox(height: 20),
                TextField(
                  controller: _subjectController,
                  maxLength: 120,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: InputDecoration(
                    labelText: 'Subject',
                    hintText: 'Short summary of the problem',
                    errorText: _subjectError,
                  ),
                  onChanged: (_) {
                    if (_subjectError != null) {
                      setState(() => _subjectError = null);
                    }
                  },
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _messageController,
                  maxLines: 6,
                  maxLength: 2000,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: InputDecoration(
                    labelText: 'Message',
                    hintText: 'What happened, and what do you need?',
                    alignLabelWithHint: true,
                    errorText: _messageError,
                  ),
                  onChanged: (_) {
                    if (_messageError != null) {
                      setState(() => _messageError = null);
                    }
                  },
                ),
                const SizedBox(height: 16),
                Text('Photo (optional)', style: textTheme.titleMedium),
                const SizedBox(height: 4),
                Text(
                  'A photo or screenshot helps the team solve this '
                  'faster. Gallery photos are fine here.',
                  style: textTheme.bodySmall?.copyWith(
                    color: AppColors.textSecondary,
                  ),
                ),
                const SizedBox(height: 10),
                if (_photo == null)
                  Semantics(
                    button: true,
                    label: 'Add a photo',
                    child: InkWell(
                      onTap: _pickPhoto,
                      borderRadius: BorderRadius.circular(20),
                      child: Container(
                        constraints: const BoxConstraints(minHeight: 56),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 12,
                        ),
                        decoration: BoxDecoration(
                          color: AppColors.surface,
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(color: AppColors.divider),
                          boxShadow: AppShadows.soft,
                        ),
                        child: Row(
                          children: [
                            const Icon(
                              PhosphorIconsRegular.cameraPlus,
                              color: AppColors.primary,
                            ),
                            const SizedBox(width: 10),
                            Text('Add a photo', style: textTheme.titleSmall),
                          ],
                        ),
                      ),
                    ),
                  )
                else
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: AppColors.surface,
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: AppColors.divider),
                      boxShadow: AppShadows.soft,
                    ),
                    child: Row(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(12),
                          child: Image.file(
                            File(_photo!.path),
                            width: 56,
                            height: 56,
                            fit: BoxFit.cover,
                            semanticLabel: 'Photo to attach',
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            'Photo attached',
                            style: textTheme.titleSmall,
                          ),
                        ),
                        IconButton(
                          icon: const Icon(PhosphorIconsRegular.x),
                          tooltip: 'Remove photo',
                          onPressed: () => setState(() => _photo = null),
                        ),
                      ],
                    ),
                  ),
                if (_error != null) ...[
                  const SizedBox(height: 16),
                  SupportErrorBanner(message: _error!),
                ],
                const SizedBox(height: 20),
                TregaButton(
                  label: _submitting
                      ? 'Sending...'
                      : (_pendingPhotoTicketId != null
                          ? 'Retry photo'
                          : 'Send to support'),
                  onPressed: _submitting ? null : _submit,
                ),
                if (_pendingPhotoTicketId != null) ...[
                  const SizedBox(height: 10),
                  TregaButton(
                    label: 'Open the ticket',
                    secondary: true,
                    onPressed: _submitting
                        ? null
                        : () => _openThread(_pendingPhotoTicketId!),
                  ),
                ],
                const SizedBox(height: 12),
                Text(
                  'For a problem with a delivered item, reporting '
                  'it from the order screen within 72 hours keeps '
                  'your refund path open. Support tickets are for '
                  'everything else, and for help after that window.',
                  style: textTheme.bodySmall?.copyWith(
                    color: AppColors.textSecondary,
                    height: 1.5,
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

/// Category picker chip: 44dp minimum target, spoken selected
/// state, Row-centered label (never Center or Align).
class _CategoryChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _CategoryChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    const radius = BorderRadius.all(Radius.circular(999));
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
        child: Material(
          color: selected ? AppColors.primary : AppColors.surface,
          borderRadius: radius,
          child: InkWell(
            borderRadius: radius,
            onTap: onTap,
            child: Container(
              decoration: BoxDecoration(
                borderRadius: radius,
                border: Border.all(
                  color: selected ? AppColors.primary : AppColors.divider,
                ),
              ),
              padding:
                  const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      color:
                          selected ? Colors.white : AppColors.textPrimary,
                      fontWeight: FontWeight.w600,
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

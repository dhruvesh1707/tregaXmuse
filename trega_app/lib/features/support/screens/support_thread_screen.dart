import 'dart:io';

import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';

import '../../../core/firebase/firebase_providers.dart';
import '../../../core/firebase/firestore_service.dart';
import '../../../core/firebase/functions_service.dart';
import '../../../core/models/support_ticket.dart';
import '../../../core/network/connectivity_service.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_shadows.dart';
import '../../../core/utils/format.dart';
import '../../../core/widgets/glass_dialog.dart';
import '../../../core/widgets/no_internet_state.dart';
import '../../../core/widgets/offline_saved_banner.dart';
import '../../../core/widgets/photo_viewer.dart';
import '../../../core/widgets/trega_button.dart';
import '../../../core/widgets/trega_network_image.dart';
import '../../../core/widgets/trega_scaffold.dart';
import '../../../core/widgets/trega_app_bar.dart';
import '../../../core/widgets/trega_toast.dart';
import '../widgets/support_widgets.dart';

/// One support conversation: messages, a reply box with an
/// optional photo, and a close action.
///
/// Reached from My tickets, from the new-ticket flow, and from a
/// `support_reply` notification (named route in app.dart). The
/// unread dot clears server-side when the user replies or the
/// ticket closes; opening the thread alone does not write (all
/// ticket writes are callable-only).
class SupportThreadScreen extends ConsumerStatefulWidget {
  static const String routeName = '/support/thread';

  final String ticketId;

  const SupportThreadScreen({super.key, required this.ticketId});

  @override
  ConsumerState<SupportThreadScreen> createState() =>
      _SupportThreadScreenState();
}

class _SupportThreadScreenState extends ConsumerState<SupportThreadScreen> {
  final _replyController = TextEditingController();
  final _scrollController = ScrollController();
  XFile? _photo;

  bool _sending = false;
  bool _closing = false;
  String? _error;

  /// Bumped on retry so both streams resubscribe.
  int _nonce = 0;

  @override
  void initState() {
    super.initState();
    // Opening the thread marks it read so the unread dot clears.
    // Best effort: a failure leaves the dot until the next reply.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      ref
          .read(functionsServiceProvider)
          .markSupportTicketRead(ticketId: widget.ticketId)
          .catchError((_) {});
    });
  }

  @override
  void dispose() {
    _replyController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) return;
      _scrollController.animateTo(
        _scrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );
    });
  }

  Future<void> _pickPhoto() async {
    final photo = await pickSupportPhoto(context);
    if (photo == null || !mounted) return;
    setState(() => _photo = photo);
  }

  Future<void> _send() async {
    if (_sending) return;
    final text = _replyController.text.trim();
    if (text.isEmpty && _photo == null) {
      setState(() => _error = 'Write a message or add a photo first.');
      return;
    }
    if (text.length > 2000) {
      setState(() => _error = 'Keep the message under 2000 characters.');
      return;
    }
    if (isDeviceOffline) {
      setState(() {
        _error = 'You are offline. Connect to the internet and tap '
            'Send again. Your message stays in the box.';
      });
      return;
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      String? photoUrl;
      final photo = _photo;
      if (photo != null) {
        photoUrl = await ref
            .read(storageServiceProvider)
            .uploadSupportPhoto(widget.ticketId, photo);
      }
      await ref.read(functionsServiceProvider).replySupportTicket(
            ticketId: widget.ticketId,
            text: text.isEmpty ? null : text,
            photoUrl: photoUrl,
          );
      if (!mounted) return;
      setState(() {
        _sending = false;
        _photo = null;
      });
      _replyController.clear();
      _scrollToBottom();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _sending = false;
        _error = isNetworkError(e)
            ? 'You are offline. Connect to the internet and tap '
                'Send again. Your message stays in the box.'
            : functionsErrorMessage(
                e,
                fallback: 'Could not send your reply. Try again.',
              );
      });
    }
  }

  Future<void> _close() async {
    if (_closing) return;
    final confirmed = await showGlassDialog<bool>(
      context: context,
      builder: (dialogContext) => GlassDialog(
        title: const Text('Close this ticket?'),
        content: const Text(
          'The team will stop replying here. You can open a new '
          'ticket any time from Help and Support.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Keep open'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Close ticket'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    if (isDeviceOffline) {
      setState(() {
        _error = 'You are offline. Connect to the internet and '
            'close the ticket again.';
      });
      return;
    }
    setState(() {
      _closing = true;
      _error = null;
    });
    try {
      await ref
          .read(functionsServiceProvider)
          .closeSupportTicket(ticketId: widget.ticketId);
      if (!mounted) return;
      setState(() => _closing = false);
      await showTregaToast(
        context,
        'Ticket closed. Thanks for writing in.',
        title: 'Done',
        kind: TregaToastKind.success,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _closing = false;
        _error = functionsErrorMessage(
          e,
          fallback: 'Could not close the ticket. Try again.',
        );
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.ticketId.isEmpty) {
      return TregaScaffold(
        appBar: TregaAppBar(title: const Text('Support ticket')),
        body: errorStateFor(
          StateError('missing ticket id'),
          title: 'Ticket not found',
          onRetry: () => Navigator.of(context).pop(),
        ),
      );
    }
    final service = ref.watch(firestoreServiceProvider);
    return StreamBuilder<SupportTicket?>(
      key: ValueKey('ticket-$_nonce'),
      stream: service.watchSupportTicket(widget.ticketId),
      builder: (context, ticketSnap) {
        final ticket = ticketSnap.data;
        return TregaScaffold(
          appBar: TregaAppBar(
            title: Text(
              ticket?.subject.isNotEmpty == true
                  ? ticket!.subject
                  : 'Support ticket',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            actions: [
              if (ticket != null && !ticket.isClosed)
                TextButton(
                  onPressed: _closing ? null : _close,
                  child: Text(_closing ? 'Closing...' : 'Close'),
                ),
            ],
          ),
          body: _body(service, ticketSnap, ticket),
        );
      },
    );
  }

  Widget _body(
    FirestoreService service,
    AsyncSnapshot<SupportTicket?> ticketSnap,
    SupportTicket? ticket,
  ) {
    if (ticketSnap.hasError && ticket == null) {
      return errorStateFor(
        ticketSnap.error!,
        title: 'Could not load this ticket',
        onRetry: () => setState(() => _nonce++),
      );
    }
    if (ticketSnap.connectionState == ConnectionState.waiting &&
        ticket == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (ticket == null) {
      return errorStateFor(
        StateError('ticket missing'),
        title: 'Ticket not found',
        onRetry: () => setState(() => _nonce++),
      );
    }
    return Column(
      children: [
        const OfflineSavedBanner(
          message: 'You are offline, showing the saved conversation',
        ),
        _TicketHeader(ticket: ticket),
        Expanded(
          child: StreamBuilder<List<SupportMessage>>(
            key: ValueKey('messages-$_nonce'),
            stream: service.watchSupportMessages(widget.ticketId),
            builder: (context, snap) {
              if (snap.hasError && !snap.hasData) {
                return errorStateFor(
                  snap.error!,
                  title: 'Could not load messages',
                  onRetry: () => setState(() => _nonce++),
                );
              }
              if (snap.connectionState == ConnectionState.waiting &&
                  !snap.hasData) {
                return const Center(child: CircularProgressIndicator());
              }
              final messages = snap.data ?? const <SupportMessage>[];
              if (messages.isEmpty) {
                return ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    Text(
                      'No messages yet. The team replies here.',
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                            color: AppColors.textSecondary,
                          ),
                    ),
                  ],
                );
              }
              return ListView.builder(
                keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                controller: _scrollController,
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                itemCount: messages.length,
                itemBuilder: (context, i) =>
                    _MessageBubble(message: messages[i]),
              );
            },
          ),
        ),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: SupportErrorBanner(message: _error!),
          ),
        if (ticket.isClosed)
          Container(
            margin: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: AppColors.tileBackground,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: AppColors.divider),
            ),
            child: Text(
              'This ticket is closed. If you still need help, open '
              'a new ticket from Help and Support.',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          )
        else
          _ReplyBox(
            controller: _replyController,
            photo: _photo,
            sending: _sending,
            onPickPhoto: _pickPhoto,
            onRemovePhoto: () => setState(() => _photo = null),
            onSend: _send,
          ),
      ],
    );
  }
}

class _TicketHeader extends StatelessWidget {
  final SupportTicket ticket;

  const _TicketHeader({required this.ticket});

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        // NOTE: not const, Border.all has no const constructor.
        borderRadius: BorderRadius.circular(20),
        color: AppColors.surface,
        border: Border.all(color: AppColors.divider),
        boxShadow: AppShadows.soft,
      ),
      child: Row(
        children: [
          SupportStatusChip(status: ticket.status),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              [
                SupportCategories.labelFor(ticket.category),
                if (ticket.orderId != null)
                  'Order ${ticket.orderId!.toUpperCase()}',
              ].join(' · '),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: textTheme.bodySmall?.copyWith(
                color: AppColors.textSecondary,
              ),
            ),
          ),
          if (ticket.unreadForUser) const SupportUnreadDot(),
        ],
      ),
    );
  }
}

class _MessageBubble extends StatelessWidget {
  final SupportMessage message;

  const _MessageBubble({required this.message});

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final fromTeam = message.isFromTeam;
    final time = message.createdAt;
    final bubble = Container(
      constraints: BoxConstraints(
        maxWidth: MediaQuery.of(context).size.width * 0.78,
      ),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: fromTeam ? AppColors.surface : AppColors.primary,
        borderRadius: BorderRadius.circular(20),
        border: fromTeam ? Border.all(color: AppColors.divider) : null,
        boxShadow: AppShadows.soft,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            fromTeam ? 'Trega support' : 'You',
            style: textTheme.labelSmall?.copyWith(
              color: fromTeam
                  ? AppColors.primary
                  : AppColors.onEspressoSecondary,
              fontWeight: FontWeight.w700,
            ),
          ),
          if (message.text.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              message.text,
              style: textTheme.bodyMedium?.copyWith(
                color: fromTeam ? AppColors.textPrimary : Colors.white,
                height: 1.45,
              ),
            ),
          ],
          if (message.photoUrl != null &&
              message.photoUrl!.isNotEmpty) ...[
            const SizedBox(height: 10),
            Semantics(
              button: true,
              label: 'Open attached photo',
              child: InkWell(
                onTap: () =>
                    showFullScreenPhoto(context, message.photoUrl!),
                borderRadius: BorderRadius.circular(14),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(14),
                  child: TregaNetworkImage(
                    imageUrl: message.photoUrl!,
                    width: 220,
                    height: 160,
                    fit: BoxFit.cover,
                    memCacheWidth: 660,
                    placeholder: (context, url) => Container(
                      width: 220,
                      height: 160,
                      color: AppColors.tileBackground,
                    ),
                    errorWidget: (context, url, error) => Container(
                      width: 220,
                      height: 160,
                      color: AppColors.tileBackground,
                      child: const Icon(
                        PhosphorIconsRegular.image,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
          if (time != null) ...[
            const SizedBox(height: 6),
            Text(
              formatDayTime(time),
              style: textTheme.bodySmall?.copyWith(
                color: fromTeam
                    ? AppColors.textSecondary
                    : AppColors.onEspressoSecondary,
                fontSize: 11,
              ),
            ),
          ],
        ],
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        mainAxisAlignment:
            fromTeam ? MainAxisAlignment.start : MainAxisAlignment.end,
        children: [Flexible(child: bubble)],
      ),
    );
  }
}

class _ReplyBox extends StatelessWidget {
  final TextEditingController controller;
  final XFile? photo;
  final bool sending;
  final VoidCallback onPickPhoto;
  final VoidCallback onRemovePhoto;
  final VoidCallback onSend;

  const _ReplyBox({
    required this.controller,
    required this.photo,
    required this.sending,
    required this.onPickPhoto,
    required this.onRemovePhoto,
    required this.onSend,
  });

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
        decoration: const BoxDecoration(
          color: AppColors.surface,
          border: Border(top: BorderSide(color: AppColors.divider)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (photo != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: Image.file(
                        File(photo!.path),
                        width: 48,
                        height: 48,
                        fit: BoxFit.cover,
                        semanticLabel: 'Photo to attach',
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'Photo attached',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    IconButton(
                      icon: const Icon(PhosphorIconsRegular.x),
                      tooltip: 'Remove photo',
                      onPressed: sending ? null : onRemovePhoto,
                    ),
                  ],
                ),
              ),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                IconButton(
                  icon: const Icon(PhosphorIconsRegular.cameraPlus),
                  tooltip: 'Add a photo',
                  color: AppColors.primary,
                  onPressed: sending ? null : onPickPhoto,
                ),
                Expanded(
                  child: TextField(
                    controller: controller,
                    maxLines: 4,
                    minLines: 1,
                    maxLength: 2000,
                    textCapitalization: TextCapitalization.sentences,
                    decoration: const InputDecoration(
                      hintText: 'Write a reply...',
                      counterText: '',
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: TregaButton(
                    label: sending ? 'Sending...' : 'Send',
                    expanded: false,
                    onPressed: sending ? null : onSend,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

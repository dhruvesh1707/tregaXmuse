import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/firebase/firebase_providers.dart';
import '../../../core/models/support_ticket.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_shadows.dart';
import '../../../core/utils/format.dart';
import '../../../core/widgets/empty_state.dart';
import '../../../core/widgets/motion.dart';
import '../../../core/widgets/no_internet_state.dart';
import '../../../core/widgets/trega_scaffold.dart';
import '../../../core/widgets/trega_app_bar.dart';
import '../widgets/support_widgets.dart';
import 'support_new_ticket_screen.dart';
import 'support_thread_screen.dart';

/// The user's support tickets, newest activity first.
///
/// Status chips read open, answered, or closed; a dot marks
/// tickets with an unread team reply. Reached from Profile and
/// from the help centre.
class SupportTicketsScreen extends ConsumerStatefulWidget {
  const SupportTicketsScreen({super.key});

  @override
  ConsumerState<SupportTicketsScreen> createState() =>
      _SupportTicketsScreenState();
}

class _SupportTicketsScreenState extends ConsumerState<SupportTicketsScreen> {
  /// Bumped on retry so the stream resubscribes.
  int _nonce = 0;

  void _newTicket() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const SupportNewTicketScreen(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final uid = ref.watch(currentUidProvider);
    final service = ref.watch(firestoreServiceProvider);
    return TregaScaffold(
      appBar: TregaAppBar(
        title: const Text('My support tickets'),
        actions: [
          IconButton(
            icon: const Icon(PhosphorIconsRegular.plus),
            tooltip: 'New ticket',
            onPressed: uid == null ? null : _newTicket,
          ),
        ],
      ),
      body: uid == null
          ? const EmptyState(
              icon: PhosphorIconsRegular.headset,
              title: 'Not signed in',
              subtitle: 'Sign in to see your support tickets.',
            )
          : StreamBuilder<List<SupportTicket>>(
              key: ValueKey(_nonce),
              stream: service.watchMySupportTickets(uid),
              builder: (context, snap) {
                if (snap.connectionState == ConnectionState.waiting &&
                    !snap.hasData) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (snap.hasError && !snap.hasData) {
                  return errorStateFor(
                    snap.error!,
                    title: 'Could not load your tickets',
                    onRetry: () => setState(() => _nonce++),
                  );
                }
                final tickets = snap.data ?? const <SupportTicket>[];
                if (tickets.isEmpty) {
                  return EmptyState(
                    icon: PhosphorIconsRegular.headset,
                    title: 'No tickets yet',
                    subtitle:
                        'When you contact support, the conversation '
                        'shows up here.',
                    actionLabel: 'Contact support',
                    onAction: _newTicket,
                  );
                }
                return ListView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                  itemCount: tickets.length,
                  itemBuilder: (context, i) {
                    final ticket = tickets[i];
                    return Entrance(
                      key: ValueKey('support-ticket-${ticket.id}'),
                      index: i % 8,
                      child: _TicketTile(ticket: ticket),
                    );
                  },
                );
              },
            ),
    );
  }
}

class _TicketTile extends StatelessWidget {
  final SupportTicket ticket;

  const _TicketTile({required this.ticket});

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final activity = ticket.activityAt;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        // NOTE: not const, Border.all has no const constructor.
        borderRadius: BorderRadius.circular(24),
        color: AppColors.surface,
        border: Border.all(
          color: ticket.unreadForUser
              ? AppColors.primary
              : AppColors.divider,
          width: ticket.unreadForUser ? 1.5 : 1,
        ),
        boxShadow: AppShadows.soft,
      ),
      child: ListTile(
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        leading: Container(
          width: 44,
          height: 44,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: AppColors.primarySoft,
            borderRadius: BorderRadius.circular(16),
          ),
          child: const Icon(
            PhosphorIconsRegular.headset,
            color: AppColors.primary,
          ),
        ),
        title: Row(
          children: [
            Expanded(
              child: Text(
                ticket.subject.isEmpty ? 'Support ticket' : ticket.subject,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: textTheme.titleSmall?.copyWith(
                  fontWeight: ticket.unreadForUser
                      ? FontWeight.w800
                      : FontWeight.w600,
                ),
              ),
            ),
            if (ticket.unreadForUser) ...[
              const SizedBox(width: 8),
              const SupportUnreadDot(),
            ],
          ],
        ),
        subtitle: Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SupportStatusChip(status: ticket.status),
              Text(
                SupportCategories.labelFor(ticket.category),
                style: textTheme.bodySmall?.copyWith(
                  color: AppColors.textSecondary,
                ),
              ),
              if (activity != null)
                Text(
                  timeAgo(activity),
                  style: textTheme.bodySmall?.copyWith(
                    color: AppColors.textSecondary,
                  ),
                ),
            ],
          ),
        ),
        trailing: const Icon(
          PhosphorIconsRegular.caretRight,
          color: AppColors.textSecondary,
        ),
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => SupportThreadScreen(ticketId: ticket.id),
          ),
        ),
      ),
    );
  }
}

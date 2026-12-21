import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/firebase/firebase_providers.dart';
import '../../../core/models/blocked_user.dart';
import '../../../core/models/user.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_shadows.dart';
import '../../../core/utils/format.dart';
import '../../../core/widgets/empty_state.dart';
import '../../../core/widgets/motion.dart';
import '../../../core/widgets/no_internet_state.dart';
import '../../../core/widgets/safety_actions.dart';
import '../../../core/widgets/trega_app_bar.dart';
import '../../../core/widgets/trega_network_image.dart';
import '../../../core/widgets/trega_scaffold.dart';

/// Blocked users management (Guideline 1.2), reached from
/// Settings. Lists everyone the caller blocked, newest first,
/// with an unblock action per row. Blocked sellers' listings
/// stay hidden and offers between the pair stay stopped until
/// unblocked.
class BlockedUsersScreen extends ConsumerStatefulWidget {
  const BlockedUsersScreen({super.key});

  @override
  ConsumerState<BlockedUsersScreen> createState() =>
      _BlockedUsersScreenState();
}

class _BlockedUsersScreenState extends ConsumerState<BlockedUsersScreen> {
  // The stream is created once, never in build: a fresh stream
  // per rebuild resubscribes and flashes the loading state over
  // settled content (the ratings list flicker lesson).
  Stream<List<BlockedUser>>? _blockedStream;
  String? _streamUid;
  int _streamNonce = 0;

  Stream<List<BlockedUser>> _streamFor(String uid) {
    if (_blockedStream == null || _streamUid != uid) {
      _streamUid = uid;
      _blockedStream =
          ref.read(firestoreServiceProvider).watchBlockedUsers(uid);
    }
    return _blockedStream!;
  }

  void _retry(String uid) {
    setState(() {
      _streamNonce++;
      _blockedStream =
          ref.read(firestoreServiceProvider).watchBlockedUsers(uid);
    });
  }

  @override
  Widget build(BuildContext context) {
    final uid = ref.watch(currentUidProvider);
    return TregaScaffold(
      appBar: TregaAppBar(title: const Text('Blocked users')),
      body: uid == null
          ? const SafeArea(
              child: EmptyState(
                icon: PhosphorIconsRegular.signIn,
                title: 'Sign in required',
                subtitle: 'Sign in to manage your blocked users.',
              ),
            )
          : StreamBuilder<List<BlockedUser>>(
              key: ValueKey(_streamNonce),
              stream: _streamFor(uid),
              builder: (context, snap) {
                if (snap.connectionState == ConnectionState.waiting &&
                    !snap.hasData) {
                  return const Padding(
                    padding: EdgeInsets.all(16),
                    child: RowSkeleton(),
                  );
                }
                if (snap.hasError && !snap.hasData) {
                  return SafeArea(
                    child: errorStateFor(
                      snap.error!,
                      title: 'Could not load blocked users',
                      onRetry: () => _retry(uid),
                    ),
                  );
                }
                final items = snap.data ?? const <BlockedUser>[];
                if (items.isEmpty) {
                  return const SafeArea(
                    child: EmptyState(
                      icon: PhosphorIconsRegular.prohibit,
                      title: 'No blocked users',
                      subtitle:
                          'When you block someone, they appear here. '
                          'Their listings stay hidden and offers '
                          'between you stay stopped until you '
                          'unblock them.',
                    ),
                  );
                }
                return ListView(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
                  children: [
                    Text(
                      'Blocked users cannot make offers with you, '
                      'and their listings are hidden from you. '
                      'They are not told they were blocked.',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 16),
                    for (var i = 0; i < items.length; i++)
                      Entrance(
                        key: ValueKey('blocked-${items[i].uid}'),
                        index: i % 8,
                        child: _BlockedUserRow(blocked: items[i]),
                      ),
                  ],
                );
              },
            ),
    );
  }
}

/// One blocked user: live name and photo from their public
/// profile, the block date, and the unblock action.
class _BlockedUserRow extends ConsumerWidget {
  final BlockedUser blocked;

  const _BlockedUserRow({required this.blocked});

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
      child: StreamBuilder<AppUser?>(
        stream: ref.watch(firestoreServiceProvider).watchUser(blocked.uid),
        builder: (context, snap) {
          final user = snap.data;
          final name = (user?.name.isNotEmpty ?? false)
              ? user!.name
              : 'Trega user';
          return Row(
            children: [
              if (user?.avatarUrl?.isNotEmpty ?? false)
                TregaNetworkImage(
                  imageUrl: user!.avatarUrl!,
                  memCacheWidth: 200,
                  memCacheHeight: 200,
                  imageBuilder: (context, imageProvider) => CircleAvatar(
                    radius: 24,
                    backgroundColor: AppColors.primarySoft,
                    backgroundImage: imageProvider,
                  ),
                  placeholder: (context, url) => const CircleAvatar(
                    radius: 24,
                    backgroundColor: AppColors.primarySoft,
                    child: Icon(
                      PhosphorIconsRegular.user,
                      color: AppColors.primary,
                    ),
                  ),
                  errorWidget: (context, url, error) => const CircleAvatar(
                    radius: 24,
                    backgroundColor: AppColors.primarySoft,
                    child: Icon(
                      PhosphorIconsRegular.user,
                      color: AppColors.primary,
                    ),
                  ),
                )
              else
                const CircleAvatar(
                  radius: 24,
                  backgroundColor: AppColors.primarySoft,
                  child: Icon(
                    PhosphorIconsRegular.user,
                    color: AppColors.primary,
                  ),
                ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.titleSmall,
                    ),
                    if (blocked.blockedAt != null)
                      Text(
                        'Blocked ${timeAgo(blocked.blockedAt!)}',
                        style: textTheme.bodySmall,
                      ),
                  ],
                ),
              ),
              OutlinedButton(
                onPressed: () => confirmAndUnblockUser(
                  context,
                  ref,
                  targetUid: blocked.uid,
                  targetName: name,
                ),
                style: OutlinedButton.styleFrom(
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
                child: const Text('Unblock'),
              ),
            ],
          );
        },
      ),
    );
  }
}

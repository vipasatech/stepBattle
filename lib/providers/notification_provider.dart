import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../models/notification_model.dart';
import '../services/notification_service.dart';
import '../utils/app_logger.dart';
import '../utils/jwt_retry.dart';
import '../utils/realtime_retry.dart';
import 'auth_provider.dart';

final notificationServiceProvider =
    Provider<NotificationService>((ref) => NotificationService());

/// Whether push notification permission has been granted.
final notificationPermissionProvider = FutureProvider<bool>((ref) {
  return ref.read(notificationServiceProvider).requestPermission();
});

/// Stream of in-app notifications for the current user, newest first.
///
/// **Not `.autoDispose`** — the AppBar bell derives its unread count
/// from this stream and must survive across screens.
///
/// The earlier split-stream design (this + a lean `.eq('read', false)`
/// stream) was subtly wrong: Supabase realtime applies filters to the
/// NEW record of an UPDATE. When a row transitions from `read=false`
/// → `read=true`, the new record no longer matches the `read=false`
/// filter, so the client's realtime handler NEVER receives the
/// update. The cached row stays in local `_streamData` at
/// `read=false` forever, and the unread badge shows a phantom count.
/// Scoping only by `user_id` (which never changes) means every
/// state transition of every user-owned row is delivered.
///
/// Wrapped in [retryingRealtimeStream] because the SDK closes the stream
/// for good if its reload after a reconnect fails even once. Without the
/// wrapper the last list then stayed on screen until an app restart, so
/// "Mark all as read" saved correctly but never showed.
final notificationsProvider = StreamProvider<List<NotificationModel>>((ref) {
  final user = ref.watch(authStateProvider).valueOrNull;
  if (user == null) return Stream.value([]);

  return retryingRealtimeStream<List<NotificationModel>>(
    factory: () => Supabase.instance.client
        .from('notifications')
        .stream(primaryKey: ['id'])
        .eq('user_id', user.id)
        .order('created_at', ascending: false)
        .limit(50)
        .map((rows) =>
            rows.map(NotificationModel.fromSupabaseRow).toList()),
    debugLabel: 'notifications',
    category: LogCategory.notification,
  );
});

/// The save behind "Mark all as read". A provider so tests can replace it.
final markAllReadWriterProvider =
    Provider<Future<void> Function(String userId)>(
        (ref) => markAllNotificationsRead);

/// Ids the user has marked read that the live list may not show as read
/// yet. Lets the dots and the bell clear on tap instead of waiting for
/// the server to echo the change back.
///
/// Holds specific ids, not an "everything is read" flag, so a
/// notification that arrives just after the tap still shows as unread.
/// Ids are kept after a successful save: nothing ever sets a row back to
/// unread. Resets when the signed-in user changes.
final locallyReadNotificationsProvider =
    NotifierProvider<LocallyReadNotifications, Set<String>>(
        LocallyReadNotifications.new);

class LocallyReadNotifications extends Notifier<Set<String>> {
  @override
  Set<String> build() {
    ref.watch(authStateProvider.select((s) => s.valueOrNull?.id));
    return const {};
  }

  /// Clears every unread notification on screen, then saves. Returns
  /// false, with the dots restored, if the save did not go through.
  Future<bool> markAllRead() async {
    final uid = ref.read(authStateProvider).valueOrNull?.id;
    if (uid == null) return false;

    final ids = {
      for (final n
          in ref.read(notificationsProvider).valueOrNull ??
              const <NotificationModel>[])
        if (!n.read && !state.contains(n.id)) n.id,
    };
    state = {...state, ...ids};
    try {
      await ref
          .read(markAllReadWriterProvider)(uid)
          .timeout(const Duration(seconds: 12));
      return true;
    } catch (e) {
      AppLogger.notification
          .w('markAllRead:failed', fields: {'error': e.toString()});
      state = state.difference(ids);
      return false;
    }
  }
}

/// [notificationsProvider] with [locallyReadNotificationsProvider]
/// applied. For display only: the invite toasts and MainShell listen to
/// the raw list.
final visibleNotificationsProvider =
    Provider<List<NotificationModel>>((ref) {
  final list = ref.watch(notificationsProvider).valueOrNull ?? const [];
  final readIds = ref.watch(locallyReadNotificationsProvider);
  if (readIds.isEmpty) return list;
  return [
    for (final n in list)
      if (!n.read && readIds.contains(n.id)) n.asRead() else n,
  ];
});

/// Unread notification count (for bell badge). Derived from
/// [visibleNotificationsProvider] with a client-side `!n.read` filter — the
/// full-row watch guarantees read-state transitions are seen.
final unreadNotificationCountProvider = Provider<int>((ref) {
  return ref.watch(visibleNotificationsProvider).where((n) => !n.read).length;
});

/// Mark a single notification as read.
Future<void> markNotificationRead(String notificationId) async {
  await Supabase.instance.client
      .from('notifications')
      .update({'read': true}).eq('id', notificationId);
}

/// Mark all of a user's notifications as read. Safe to run twice, so an
/// expired login is refreshed and the save retried once.
Future<void> markAllNotificationsRead(String userId) async {
  await withJwtRetry(
    () async {
      await Supabase.instance.client
          .from('notifications')
          .update({'read': true})
          .eq('user_id', userId)
          .eq('read', false);
    },
    label: 'notifications.markAllRead',
  );
}

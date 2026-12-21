import 'package:florilegio/domain/bookmark_repository.dart';
import 'package:material_ui/material_ui.dart';

/// The size of the collection and how in sync it is.
class StatsDialog extends StatelessWidget {
  final int saved;
  final int read;

  /// ISO-8601, or null if this device never synced.
  final String? lastRefreshed;
  final int queuedAdds;
  final int queuedDeletes;
  final Future<void> Function() onReset;

  const StatsDialog({
    super.key,
    required this.saved,
    required this.read,
    required this.lastRefreshed,
    required this.queuedAdds,
    required this.queuedDeletes,
    required this.onReset,
  });

  static Future<StatsDialog> load(BookmarkRepository repository) async => StatsDialog(
    saved: (await repository.getAll()).length,
    read: await repository.getDeleteCount(),
    lastRefreshed: await repository.getLastRefreshed(),
    queuedAdds: await repository.getPendingCount(),
    queuedDeletes: await repository.getPendingDeleteCount(),
    onReset: repository.resetDeleteCount,
  );

  static const _months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];

  /// Format an ISO-8601 timestamp as human-readable local time.
  /// Falls back to the raw value.
  static String _formatTimestamp(String iso) {
    final dt = DateTime.tryParse(iso)?.toLocal();
    if (dt == null) return iso;
    final hour = dt.hour.toString().padLeft(2, '0');
    final minute = dt.minute.toString().padLeft(2, '0');
    final day = DateUtils.isSameDay(dt, DateTime.now())
        ? 'today'
        : '${_months[dt.month - 1]} ${dt.day}, ${dt.year}';
    return '$day at $hour:$minute';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final small = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final queued = [
      if (queuedAdds > 0) '$queuedAdds to add',
      if (queuedDeletes > 0) '$queuedDeletes to delete',
    ];
    return AlertDialog(
      title: const Text('Stats'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 4,
        children: [
          Text('$saved saved'),
          Text('$read read'),
          const SizedBox(height: 8),
          if (lastRefreshed case final iso?)
            Text('Last refreshed: ${_formatTimestamp(iso)}', style: small),
          if (queued.isNotEmpty) Text('Waiting to sync: ${queued.join(', ')}', style: small),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () async {
            await onReset();
            if (context.mounted) Navigator.pop(context);
          },
          child: const Text('Reset read count'),
        ),
        FilledButton(onPressed: () => Navigator.pop(context), child: const Text('OK')),
      ],
    );
  }
}

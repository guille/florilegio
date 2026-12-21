import 'package:florilegio/domain/bookmark.dart';
import 'package:florilegio/ui/stats_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../support/in_memory_repository.dart';

void main() {
  late InMemoryBookmarkRepository repo;

  setUp(() => repo = InMemoryBookmarkRepository());

  Future<void> pump(WidgetTester tester) async {
    final dialog = await StatsDialog.load(repo);
    await tester.pumpWidget(MaterialApp(home: dialog));
  }

  testWidgets('counts saved and read bookmarks', (tester) async {
    final now = DateTime(2024, 6, 1);
    await repo.replaceAll([
      for (var i = 0; i < 3; i++)
        Bookmark(id: '$i', url: 'https://example.com/$i', createdAt: now, updatedAt: now),
    ]);
    await repo.incrementDeleteCount(5);
    await pump(tester);

    expect(find.text('3 saved'), findsOneWidget);
    expect(find.text('5 read'), findsOneWidget);
  });

  testWidgets('hides sync lines with nothing to say', (tester) async {
    await pump(tester);

    expect(find.textContaining('Last refreshed'), findsNothing);
    expect(find.textContaining('Waiting to sync'), findsNothing);
  });

  testWidgets('shows when it last refreshed', (tester) async {
    await repo.setLastRefreshed(DateTime(2024, 6, 1, 9, 5).toUtc().toIso8601String());
    await pump(tester);

    expect(find.text('Last refreshed: Jun 1, 2024 at 09:05'), findsOneWidget);
  });

  for (final (adds, deletes, label) in [
    (1, 0, '1 to add'),
    (0, 2, '2 to delete'),
    (1, 2, '1 to add, 2 to delete'),
  ]) {
    testWidgets('shows the outbox: $label', (tester) async {
      for (var i = 0; i < adds; i++) {
        await repo.addPending('https://queued$i.com');
      }
      for (var i = 0; i < deletes; i++) {
        await repo.addPendingDelete('id-$i');
      }
      await pump(tester);

      expect(find.text('Waiting to sync: $label'), findsOneWidget);
    });
  }
}

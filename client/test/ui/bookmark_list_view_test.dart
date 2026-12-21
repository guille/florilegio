import 'dart:convert';

import 'package:florilegio/data/api_client.dart';
import 'package:florilegio/domain/bookmark.dart';
import 'package:florilegio/domain/bookmark_repository.dart';
import 'package:florilegio/main.dart' show buildTheme;
import 'package:florilegio/services/sync_service.dart';
import 'package:florilegio/ui/bookmark_list_view.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:material_ui/material_ui.dart';

import '../support/in_memory_repository.dart';
import '../support/throwing_delete_queue_repository.dart';

/// Reads take a few frames, as they do from disk.
class _SlowRepository extends InMemoryBookmarkRepository {
  @override
  Future<List<Bookmark>> getAll({
    String? query,
    String? tag,
    SortOrder order = SortOrder.newestFirst,
  }) async {
    await Future<void>.delayed(const Duration(milliseconds: 50));
    return super.getAll(query: query, tag: tag, order: order);
  }
}

void main() {
  late InMemoryBookmarkRepository repo;
  late SyncService syncService;
  late bool settingsTapped;

  final now = DateTime.utc(2024, 6, 1);

  final sampleBookmarks = [
    Bookmark(
      id: '1',
      url: 'https://flutter.dev',
      title: 'Flutter',
      tags: ['dev', 'mobile'],
      createdAt: DateTime(2024, 6, 1),
      updatedAt: now,
    ),
    Bookmark(
      id: '2',
      url: 'https://dart.dev',
      title: 'Dart Language',
      tags: ['dev'],
      createdAt: DateTime(2024, 5, 1),
      updatedAt: now,
    ),
    Bookmark(
      id: '3',
      url: 'https://example.com/article',
      title: 'Interesting Article',
      tags: ['read-later'],
      createdAt: DateTime(2024, 4, 1),
      updatedAt: now,
    ),
  ];

  /// Convert bookmarks to API-style JSON for mock responses.
  Map<String, dynamic> toApiJson(Bookmark b) => {
    'id': b.id,
    'url': b.url,
    'title': b.title,
    'tags': b.tags.join(','),
    'created_at': b.createdAt.toIso8601String(),
    'updated_at': b.updatedAt.toIso8601String(),
  };

  List<Map<String, dynamic>> sampleJson() => sampleBookmarks.map(toApiJson).toList();

  /// A library large enough to overflow the test viewport, so the list can be
  /// scrolled to its end.
  List<Map<String, dynamic>> manyJson() => [
    for (var i = 0; i < 20; i++)
      toApiJson(
        Bookmark(
          id: 'm$i',
          url: 'https://example.com/$i',
          title: 'Item $i',
          tags: const ['tag'],
          createdAt: DateTime(2024, 6, 1),
          updatedAt: now,
        ),
      ),
  ];

  SyncService makeSyncService(http.Client client) {
    final api = BookmarkApiClient(baseUrl: 'https://api.test', token: 'tok', client: client);
    return SyncService(repository: repo, apiClient: api);
  }

  setUp(() {
    repo = InMemoryBookmarkRepository();
    settingsTapped = false;
    final client = http_testing.MockClient((request) async {
      if (request.method == 'GET') {
        return http.Response(jsonEncode(sampleJson()), 200);
      }
      if (request.method == 'PATCH') {
        final id = request.url.pathSegments.last;
        final original = sampleBookmarks.firstWhere((b) => b.id == id);
        return http.Response(jsonEncode(toApiJson(original)), 200);
      }
      if (request.method == 'POST') {
        // Handle create
        return http.Response(
          jsonEncode({
            'id': '99',
            'url': 'https://new-bookmark.com',
            'title': 'New Bookmark',
            'tags': null,
            'created_at': DateTime.now().toIso8601String(),
            'updated_at': DateTime.now().toIso8601String(),
          }),
          201,
        );
      }
      if (request.method == 'DELETE') {
        return http.Response('', 204);
      }
      return http.Response('Not found', 404);
    });
    syncService = makeSyncService(client);
  });

  Widget buildWidget({SyncService? overrideSyncService}) => MaterialApp(
    theme: buildTheme(Brightness.light),
    home: BookmarkListView(
      repository: repo,
      syncService: overrideSyncService ?? syncService,
      onSettingsTap: () => settingsTapped = true,
    ),
  );

  Future<void> deleteFirstFromMenu(WidgetTester tester) async {
    await tester.tap(find.byType(PopupMenuButton<String>).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
  }

  Future<void> letUndoExpire(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 7));
    await tester.pumpAndSettle();
  }

  group('BookmarkListView', () {
    testWidgets('shows bookmarks after sync', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      expect(find.text('Flutter'), findsOneWidget);
      expect(find.text('Dart Language'), findsOneWidget);
      expect(find.text('Interesting Article'), findsOneWidget);
    });

    testWidgets('only a manual sync shows the success banner', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      expect(find.text('Flutter'), findsOneWidget);
      expect(find.byType(MaterialBanner), findsNothing);

      await tester.tap(find.byTooltip('Sync'));
      await tester.pumpAndSettle();

      expect(find.textContaining('Synced'), findsOneWidget);

      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets('refreshing keeps the scroll position', (tester) async {
      repo = _SlowRepository();
      final client = http_testing.MockClient(
        (_) async => http.Response(jsonEncode(manyJson()), 200),
      );
      await tester.pumpWidget(buildWidget(overrideSyncService: makeSyncService(client)));
      await tester.pumpAndSettle();

      final scrollable = find.byType(CustomScrollView);
      final controller = tester.widget<CustomScrollView>(scrollable).controller!..jumpTo(600);
      await tester.pump();

      await tester.tap(find.byTooltip('Sync'));
      await tester.pump();
      await tester.pumpAndSettle();

      expect(controller.offset, 600);

      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets('shows sync failure banner with retry', (tester) async {
      final failClient = http_testing.MockClient((request) async => http.Response('error', 500));
      final failSync = makeSyncService(failClient);

      await tester.pumpWidget(buildWidget(overrideSyncService: failSync));
      await tester.pumpAndSettle();

      expect(find.textContaining('Sync failed'), findsOneWidget);
      expect(find.text('RETRY'), findsOneWidget);

      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
    });

    testWidgets('settings button calls callback', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.settings));
      await tester.pumpAndSettle();

      expect(settingsTapped, true);
    });

    testWidgets('search toggles and filters', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.search));
      await tester.pump();

      await tester.enterText(find.byType(TextField).first, 'Dart');
      await tester.pumpAndSettle();

      expect(find.text('Dart Language'), findsOneWidget);
      expect(find.text('Flutter'), findsNothing);

      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();

      expect(find.text('Flutter'), findsOneWidget);
      expect(find.text('Dart Language'), findsOneWidget);
    });

    testWidgets('tag filter chips appear and filter', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      // Let the sync banner expire: it overlays the chip row and would
      // swallow the chip tap below.
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();

      expect(find.widgetWithText(FilterChip, 'dev'), findsOneWidget);
      expect(find.widgetWithText(FilterChip, 'read-later'), findsOneWidget);

      await tester.tap(find.widgetWithText(FilterChip, 'read-later'));
      await tester.pumpAndSettle();

      expect(find.text('Interesting Article'), findsOneWidget);
      expect(find.text('Flutter'), findsNothing);
    });

    testWidgets('empty state shows when no bookmarks', (tester) async {
      final emptyClient = http_testing.MockClient(
        (request) async => http.Response(jsonEncode([]), 200),
      );
      final emptySync = makeSyncService(emptyClient);

      await tester.pumpWidget(buildWidget(overrideSyncService: emptySync));
      await tester.pumpAndSettle();

      expect(find.text('No bookmarks yet'), findsOneWidget);
    });

    testWidgets('delete hides the row, and is final once Undo expires', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      await deleteFirstFromMenu(tester);

      expect(find.text('Deleted 1 bookmark'), findsOneWidget);
      expect(find.text('Flutter'), findsNothing);
      expect(await repo.getById('1'), isNotNull);

      await letUndoExpire(tester);
      await syncService.idle;

      expect(find.text('Undo'), findsNothing);
      expect(find.text('Flutter'), findsNothing);
      expect(find.widgetWithText(FilterChip, 'mobile'), findsNothing);
      expect(await repo.getById('1'), isNull);
      expect(await repo.getDeleteCount(), 1);
    });

    testWidgets('Undo leaves no trace of the delete', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      await deleteFirstFromMenu(tester);
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(find.text('Flutter'), findsOneWidget);

      await letUndoExpire(tester);
      expect(find.text('Flutter'), findsOneWidget);
      expect(await repo.getById('1'), isNotNull);
      expect(await repo.getPendingDeletes(), isEmpty);
      expect(await repo.getDeleteCount(), 0);
    });

    testWidgets('a sync does not bring back a row awaiting Undo', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      await deleteFirstFromMenu(tester);
      await tester.tap(find.byTooltip('Sync'));
      await tester.pumpAndSettle();
      expect(find.text('Flutter'), findsNothing);

      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(find.text('Flutter'), findsOneWidget);

      await letUndoExpire(tester);
    });

    testWidgets('a second delete makes the first final', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      await deleteFirstFromMenu(tester);
      await deleteFirstFromMenu(tester);
      expect(await repo.getById('1'), isNull);

      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(find.text('Flutter'), findsNothing);
      expect(find.text('Dart Language'), findsOneWidget);

      await letUndoExpire(tester);
      expect(await repo.getById('2'), isNotNull);
      expect(await repo.getDeleteCount(), 1);
    });

    testWidgets('leaving the app makes the delete final', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      await deleteFirstFromMenu(tester);
      tester.binding
        ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
        ..handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await tester.pump();
      expect(await repo.getById('1'), isNull);

      tester.binding
        ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
        ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.text('Undo'), findsNothing);
      expect(await repo.getDeleteCount(), 1);
    });

    testWidgets('closing the list makes the delete final', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      await deleteFirstFromMenu(tester);
      await tester.pumpWidget(const SizedBox());
      await syncService.idle;

      expect(await repo.getById('1'), isNull);
      expect(await repo.getDeleteCount(), 1);
    });

    testWidgets('offline delete removes the row and queues the delete', (tester) async {
      for (final b in sampleBookmarks) {
        await repo.upsert(b);
      }
      // Every request fails to reach the server: the sync leaves local data
      // alone and the delete gets queued.
      final offlineClient = http_testing.MockClient(
        (request) async => throw http.ClientException('Connection refused', request.url),
      );
      final offlineSync = makeSyncService(offlineClient);

      await tester.pumpWidget(buildWidget(overrideSyncService: offlineSync));
      await tester.pumpAndSettle();
      // Let the sync failure banner expire: it overlays the first card's menu.
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();

      await deleteFirstFromMenu(tester);
      await letUndoExpire(tester);
      await offlineSync.idle;

      expect(find.text('Flutter'), findsNothing);
      expect(await repo.getPendingDeletes(), ['1']);
    });

    testWidgets('failed delete brings the row back and shows the error', (tester) async {
      // Local storage fails to queue the delete, so nothing is left to sync
      // and the row must stay visible.
      repo = ThrowingDeleteQueueRepository();
      for (final b in sampleBookmarks) {
        await repo.upsert(b);
      }
      final offlineClient = http_testing.MockClient(
        (request) async => throw http.ClientException('Connection refused', request.url),
      );
      final offlineSync = makeSyncService(offlineClient);

      await tester.pumpWidget(buildWidget(overrideSyncService: offlineSync));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();

      await deleteFirstFromMenu(tester);
      await letUndoExpire(tester);

      expect(find.textContaining('Failed to delete'), findsOneWidget);
      expect(find.text('Flutter'), findsOneWidget);
    });

    testWidgets('undoing a swipe delete brings the row back', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      final restingX = tester.getTopLeft(find.text('Flutter')).dx;
      await tester.drag(find.byType(Dismissible).first, const Offset(500, 0));
      await tester.pumpAndSettle();
      expect(find.text('Flutter'), findsNothing);

      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text('Flutter')).dx, restingX);

      await letUndoExpire(tester);
    });

    testWidgets('a swipe survives the row above being removed', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      final second = find.widgetWithText(Dismissible, 'Dart Language');
      await tester.drag(find.widgetWithText(Dismissible, 'Flutter'), const Offset(500, 0));
      // One frame starts the first row's exit; the next is partway through it.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.drag(second, const Offset(500, 0));
      await tester.pumpAndSettle();

      expect(find.text('Flutter'), findsNothing);
      expect(find.text('Dart Language'), findsNothing);

      await letUndoExpire(tester);
      expect(await repo.getDeleteCount(), 2);
    });

    testWidgets('swiping reveals the delete icon on the uncovered side', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      final row = find.byType(Dismissible).first;
      final left = tester.getTopLeft(row).dx;
      final gesture = await tester.startGesture(tester.getCenter(row));
      await gesture.moveBy(const Offset(40, 0));
      await gesture.moveBy(const Offset(60, 0));
      await tester.pump();

      final icon = find.descendant(of: row, matching: find.byIcon(Icons.delete));
      expect(tester.getTopRight(icon).dx, lessThan(left + 100));

      await gesture.cancel();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets('popup menu shows Edit and Copy URL', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      final menuButtons = find.byType(PopupMenuButton<String>);
      await tester.tap(menuButtons.first);
      await tester.pumpAndSettle();

      expect(find.text('Edit'), findsOneWidget);
      expect(find.text('Copy URL'), findsOneWidget);
      expect(find.text('Delete'), findsOneWidget);
    });

    testWidgets('edit dialog appears', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      final menuButtons = find.byType(PopupMenuButton<String>);
      await tester.tap(menuButtons.first);
      await tester.pumpAndSettle();

      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();

      expect(find.text('Edit Bookmark'), findsOneWidget);
      expect(find.text('Title'), findsOneWidget);
      expect(find.text('Add tag'), findsOneWidget);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
    });

    testWidgets('bookmark with empty title displays URL as fallback', (tester) async {
      // Pre-seed a bookmark with empty-string title before sync
      await repo.upsert(
        Bookmark(
          id: '1',
          url: 'https://flutter.dev',
          title: '',
          tags: ['dev', 'mobile'],
          createdAt: DateTime(2024, 6, 1),
          updatedAt: DateTime.utc(2024, 6, 1),
        ),
      );

      // Use a failing sync so it doesn't overwrite our empty-title bookmark
      final failClient = http_testing.MockClient((request) async => http.Response('error', 500));
      final failSync = makeSyncService(failClient);

      await tester.pumpWidget(buildWidget(overrideSyncService: failSync));
      await tester.pumpAndSettle();

      // Should show the URL as display text, not empty string
      expect(find.text('https://flutter.dev'), findsOneWidget);
    });

    testWidgets('sort menu works', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.sort));
      await tester.pumpAndSettle();

      expect(find.text('Newest first'), findsOneWidget);
      expect(find.text('Oldest first'), findsOneWidget);

      await tester.tap(find.text('Oldest first'));
      await tester.pumpAndSettle();

      expect(find.text('Flutter'), findsOneWidget);
      expect(find.text('Interesting Article'), findsOneWidget);
    });

    testWidgets('FAB shows add bookmark dialog', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();

      expect(find.text('Add Bookmark'), findsOneWidget);
      expect(find.widgetWithText(TextField, 'URL'), findsOneWidget);
      expect(find.text('Save'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);
    });

    testWidgets('back button closes search instead of popping route', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      // Open search
      await tester.tap(find.byIcon(Icons.search));
      await tester.pump();

      // Verify search is open
      expect(find.byType(TextField), findsOneWidget);

      // Simulate system back button
      final WidgetsBinding widgetsBinding = tester.binding;
      // ignore: invalid_use_of_protected_member
      await widgetsBinding.handlePopRoute();
      await tester.pumpAndSettle();

      // Search should be closed, but the page should still be there
      expect(find.byType(TextField), findsNothing);
      expect(find.text('Florilegio'), findsOneWidget);
    });

    testWidgets('back button clears search query when closing search', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      // Open search and enter a query
      await tester.tap(find.byIcon(Icons.search));
      await tester.pump();
      await tester.enterText(find.byType(TextField).first, 'Dart');
      await tester.pumpAndSettle();

      // Only Dart Language should be visible
      expect(find.text('Flutter'), findsNothing);

      // Simulate back button
      final WidgetsBinding widgetsBinding = tester.binding;
      // ignore: invalid_use_of_protected_member
      await widgetsBinding.handlePopRoute();
      await tester.pumpAndSettle();

      // All bookmarks should be visible again (query cleared)
      expect(find.text('Flutter'), findsOneWidget);
      expect(find.text('Dart Language'), findsOneWidget);
    });

    // Scaffold floats the FAB clear of the system bars, so the list's trailing
    // padding has to cover that inset on top of the FAB's own height. A flat
    // constant leaves the last card underneath the FAB by exactly the inset.
    for (final inset in const [0.0, 24.0, 48.0]) {
      testWidgets('FAB does not obscure the last item, ${inset}dp inset', (tester) async {
        final client = http_testing.MockClient(
          (request) async => http.Response(jsonEncode(manyJson()), 200),
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  viewPadding: EdgeInsets.only(bottom: inset),
                  padding: EdgeInsets.only(bottom: inset),
                ),
                child: BookmarkListView(
                  repository: repo,
                  syncService: makeSyncService(client),
                  onSettingsTap: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final list = tester
            .stateList<ScrollableState>(find.byType(Scrollable))
            .firstWhere((s) => s.position.axis == Axis.vertical);
        list.position.jumpTo(list.position.maxScrollExtent);
        await tester.pumpAndSettle();

        expect(
          tester.getRect(find.byType(Card).last).bottom,
          lessThanOrEqualTo(tester.getRect(find.byType(FloatingActionButton)).top),
        );
      });
    }

    testWidgets('sort menu shows Random option and selects it', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.sort));
      await tester.pumpAndSettle();

      expect(find.text('Random'), findsOneWidget);

      await tester.tap(find.text('Random'));
      await tester.pumpAndSettle();

      // All bookmarks should still be visible (just reordered)
      expect(find.text('Flutter'), findsOneWidget);
      expect(find.text('Dart Language'), findsOneWidget);
      expect(find.text('Interesting Article'), findsOneWidget);
    });

    testWidgets('tapping logo shows stats dialog', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();

      // The total ignores the active filter.
      await tester.tap(find.widgetWithText(FilterChip, 'mobile'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Florilegio'));
      await tester.pumpAndSettle();

      expect(find.text('Stats'), findsOneWidget);
      expect(find.text('3 saved'), findsOneWidget);
      expect(find.text('0 read'), findsOneWidget);
    });

    testWidgets('stats dialog shows correct count after delete', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();

      // Delete a bookmark
      await deleteFirstFromMenu(tester);
      await letUndoExpire(tester);
      await syncService.idle;

      // Open stats
      await tester.tap(find.text('Florilegio'));
      await tester.pumpAndSettle();

      expect(find.text('1 read'), findsOneWidget);
    });

    testWidgets('stats dialog reset button resets counter', (tester) async {
      // Pre-increment the counter
      await repo.incrementDeleteCount(5);

      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Florilegio'));
      await tester.pumpAndSettle();

      expect(find.text('5 read'), findsOneWidget);

      await tester.tap(find.text('Reset read count'));
      await tester.pumpAndSettle();

      // Dialog should be closed
      expect(find.text('Stats'), findsNothing);

      // Reopen to verify reset
      await tester.tap(find.text('Florilegio'));
      await tester.pumpAndSettle();

      expect(find.text('0 read'), findsOneWidget);
    });

    testWidgets('logo is not tappable during search', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();

      // Open search
      await tester.tap(find.byIcon(Icons.search));
      await tester.pump();

      // Logo text should not be visible
      expect(find.text('Florilegio'), findsNothing);

      // Stats dialog should not appear
      expect(find.text('Stats'), findsNothing);
    });

    testWidgets('sort menu shows By host option', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.sort));
      await tester.pumpAndSettle();

      expect(find.text('By host'), findsOneWidget);

      await tester.tap(find.text('By host'));
      await tester.pumpAndSettle();

      // All bookmarks should still be visible
      expect(find.text('Flutter'), findsOneWidget);
      expect(find.text('Dart Language'), findsOneWidget);
      expect(find.text('Interesting Article'), findsOneWidget);
    });

    testWidgets('FAB add bookmark saves and refreshes list', (tester) async {
      final postClient = http_testing.MockClient((request) async {
        if (request.method == 'GET') {
          return http.Response(jsonEncode(sampleJson()), 200);
        }
        if (request.method == 'POST') {
          return http.Response(
            jsonEncode({
              'id': '99',
              'url': 'https://new-bookmark.com',
              'title': 'New Bookmark',
              'tags': null,
              'created_at': DateTime.now().toIso8601String(),
              'updated_at': DateTime.now().toIso8601String(),
              'is_read': 0,
            }),
            201,
          );
        }
        return http.Response('Not found', 404);
      });
      final postSyncService = makeSyncService(postClient);

      await tester.pumpWidget(buildWidget(overrideSyncService: postSyncService));
      await tester.pumpAndSettle();

      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();

      await tester.enterText(find.widgetWithText(TextField, 'URL'), 'https://new-bookmark.com');
      await tester.tap(find.text('Save'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump(const Duration(seconds: 4));

      expect(find.text('Bookmark saved'), findsOneWidget);
    });

    testWidgets('dragging the scrollbar thumb scrolls the list', (tester) async {
      final manyClient = http_testing.MockClient(
        (request) async => http.Response(jsonEncode(manyJson()), 200),
      );
      await tester.pumpWidget(buildWidget(overrideSyncService: makeSyncService(manyClient)));
      await tester.pumpAndSettle();

      // The sync banner overlays the top of the scrollbar track, where the
      // thumb rests at offset 0. Let it expire before reaching for the thumb.
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();

      // Not find.byType(Scrollable) — the tag chip strip is one too.
      final controller = tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!;
      expect(controller.position.pixels, 0);

      // Grab the thumb where it rests at offset 0: top of the track, hard
      // against the right edge.
      final track = tester.getRect(find.byType(CustomScrollView));
      await tester.dragFrom(track.topRight + const Offset(-2, 20), const Offset(0, 100));
      await tester.pumpAndSettle();

      // A thumb drag maps track distance onto content distance, so 100px of
      // finger travel moves the list further than 100px. Dragging the list
      // itself would have moved it exactly 100px, and the wrong way.
      expect(controller.position.pixels, greaterThan(150));
    });

    testWidgets('scrollbar thumb stays visible on a long list', (tester) async {
      final manyClient = http_testing.MockClient(
        (request) async => http.Response(jsonEncode(manyJson()), 200),
      );
      await tester.pumpWidget(buildWidget(overrideSyncService: makeSyncService(manyClient)));
      await tester.pumpAndSettle();

      // Without this the thumb fades out, and the only way to summon it back is
      // the scrolling that dragging it is meant to replace.
      expect(tester.widget<Scrollbar>(find.byType(Scrollbar)).thumbVisibility, isTrue);
    });

    testWidgets('long press enters selection mode', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      await tester.longPress(find.text('Flutter'));
      await tester.pumpAndSettle();

      // Should show selection app bar with count
      expect(find.text('1 selected'), findsOneWidget);
      // Should show the tag edit button
      expect(find.byIcon(Icons.label), findsOneWidget);
    });

    testWidgets('Select menu item enters selection mode', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      // Open popup menu on first card
      await tester.tap(find.byType(PopupMenuButton<String>).first);
      await tester.pumpAndSettle();

      await tester.tap(find.text('Select'));
      await tester.pumpAndSettle();

      expect(find.text('1 selected'), findsOneWidget);
    });

    testWidgets('selection mode hides FAB and shows cancel', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      // FAB is visible initially
      expect(find.byType(FloatingActionButton), findsOneWidget);

      await tester.longPress(find.text('Flutter'));
      await tester.pumpAndSettle();

      // FAB hidden
      expect(find.byType(FloatingActionButton), findsNothing);
      // Cancel button (close icon in app bar)
      expect(find.byIcon(Icons.close), findsOneWidget);
    });

    testWidgets('cancel clears selection mode', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      await tester.longPress(find.text('Flutter'));
      await tester.pumpAndSettle();

      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();

      // Back to normal
      expect(find.byType(FloatingActionButton), findsOneWidget);
      expect(find.text('1 selected'), findsNothing);
    });

    testWidgets('bulk tag dialog opens and applies changes', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      // Select two items
      await tester.longPress(find.text('Flutter'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Dart Language'));
      await tester.pumpAndSettle();

      expect(find.text('2 selected'), findsOneWidget);

      // Tap tag edit button
      await tester.tap(find.byIcon(Icons.label));
      await tester.pumpAndSettle();

      // Bulk tag dialog should appear
      expect(find.text('Edit tags (2 items)'), findsOneWidget);

      // Both items have 'dev' tag, so it should be in active area
      expect(find.widgetWithText(InputChip, 'dev'), findsOneWidget);
      // 'mobile' is only on item 1 (some state)
      expect(find.widgetWithText(InputChip, 'mobile'), findsOneWidget);
      // 'read-later' is a suggestion (from item 3 which isn't selected)
      expect(find.widgetWithText(ActionChip, 'read-later'), findsOneWidget);

      // Add 'read-later' from suggestions
      await tester.tap(find.widgetWithText(ActionChip, 'read-later'));
      await tester.pumpAndSettle();

      // Apply
      await tester.tap(find.text('Apply'));
      await tester.pumpAndSettle();

      // Selection should be cleared
      expect(find.text('2 selected'), findsNothing);
      expect(find.byType(FloatingActionButton), findsOneWidget);
    });

    testWidgets('bulk delete removes the selected bookmarks', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      await tester.longPress(find.text('Flutter'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Dart Language'));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.delete));
      await tester.pumpAndSettle();

      expect(find.text('Deleted 2 bookmarks'), findsOneWidget);
      expect(find.text('Flutter'), findsNothing);
      expect(find.text('Dart Language'), findsNothing);
      expect(find.text('Interesting Article'), findsOneWidget);
      expect(find.byType(FloatingActionButton), findsOneWidget);

      await letUndoExpire(tester);
      expect(await repo.getDeleteCount(), 2);
    });

    testWidgets('one Undo restores a whole bulk delete', (tester) async {
      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      await tester.longPress(find.text('Flutter'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Dart Language'));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.delete));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle();

      expect(find.text('Flutter'), findsOneWidget);
      expect(find.text('Dart Language'), findsOneWidget);

      await letUndoExpire(tester);
      expect(await repo.getDeleteCount(), 0);
    });

    testWidgets('only the bookmarks that fail to delete come back', (tester) async {
      repo = ThrowingDeleteQueueRepository(failFor: {'2'});
      final client = http_testing.MockClient(
        (request) async => request.method == 'GET'
            ? http.Response(jsonEncode(sampleJson()), 200)
            : http.Response('', 204),
      );
      await tester.pumpWidget(buildWidget(overrideSyncService: makeSyncService(client)));
      await tester.pumpAndSettle();

      await tester.longPress(find.text('Flutter'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Dart Language'));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.delete));
      await tester.pumpAndSettle();
      await letUndoExpire(tester);

      expect(find.textContaining('Failed to delete 1 bookmark'), findsOneWidget);
      expect(find.text('Flutter'), findsNothing);
      expect(find.text('Dart Language'), findsOneWidget);
    });
  });
}

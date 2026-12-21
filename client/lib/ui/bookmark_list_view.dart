import 'dart:async';

import 'package:florilegio/data/api_client.dart';
import 'package:florilegio/domain/bookmark.dart';
import 'package:florilegio/domain/bookmark_repository.dart';
import 'package:florilegio/services/sync_service.dart';
import 'package:florilegio/ui/bulk_tag_dialog.dart';
import 'package:florilegio/ui/tag_editor.dart';
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

/// Height of a standard [FloatingActionButton] (Material 3 default).
/// Flutter doesn't expose this as a public constant.
const kFabHeight = 56.0;

/// Bookmark count past which the scrollbar thumb stays visible: roughly two
/// screenfuls, the point where dragging beats flinging.
const _kDragScrollThreshold = 20;

String _friendlyError(Object e) {
  if (e is ApiException) return e.userMessage;
  final s = e.toString();
  if (s.contains('SocketException') || s.contains('HandshakeException')) {
    return 'No internet connection';
  }
  return 'Something went wrong';
}

class BookmarkListView extends StatefulWidget {
  final BookmarkRepository repository;
  final SyncService syncService;
  final VoidCallback onSettingsTap;

  const BookmarkListView({
    super.key,
    required this.repository,
    required this.syncService,
    required this.onSettingsTap,
  });

  @override
  State<BookmarkListView> createState() => _BookmarkListViewState();
}

class _BookmarkListViewState extends State<BookmarkListView> {
  List<Bookmark> _bookmarks = [];
  bool _loading = true;
  bool _syncing = false;
  String? _syncMessage;
  bool _syncSuccess = true;
  String _query = '';
  SortOrder _sortOrder = SortOrder.newestFirst;
  bool _showSearch = false;
  String? _selectedTag;
  Timer? _bannerTimer;
  Timer? _searchDebounce;

  /// Bumped on every load; a completing load only applies if it's still the
  /// latest, so slow queries can't overwrite newer results.
  int _loadGeneration = 0;
  final FocusNode _searchFocusNode = FocusNode();
  final ScrollController _scrollController = ScrollController();

  /// IDs of bookmarks currently selected for bulk operations.
  final Set<String> _selectedIds = {};

  bool get _selectionMode => _selectedIds.isNotEmpty;

  /// All tags in the library, for the filter chips and editor suggestions.
  /// Computed from the full collection, not the filtered view.
  Set<String> _allTags = {};

  @override
  void initState() {
    super.initState();
    _loadAndSync();
  }

  @override
  void dispose() {
    _bannerTimer?.cancel();
    _searchDebounce?.cancel();
    _searchFocusNode.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _closeSearch() {
    _searchDebounce?.cancel();
    setState(() {
      _showSearch = false;
      _query = '';
    });
    _loadBookmarks();
  }

  void _toggleSelection(String id) {
    setState(() {
      if (_selectedIds.contains(id)) {
        _selectedIds.remove(id);
      } else {
        _selectedIds.add(id);
      }
    });
  }

  void _clearSelection() {
    setState(_selectedIds.clear);
  }

  Future<void> _showBulkTagDialog() async {
    final selectedBookmarks = _bookmarks.where((b) => _selectedIds.contains(b.id)).toList();
    if (selectedBookmarks.isEmpty) return;

    final selectedItemTags = <String, Set<String>>{
      for (final b in selectedBookmarks) b.id: b.tags.toSet(),
    };

    final result = await showDialog<Map<String, List<String>>>(
      context: context,
      builder: (_) => BulkTagDialog(selectedItemTags: selectedItemTags, allLibraryTags: _allTags),
    );

    if (result == null || !mounted) return;

    // Only PATCH items whose tags actually changed.
    final changes = {
      for (final e in result.entries)
        if (!setEquals(e.value.toSet(), selectedItemTags[e.key])) e.key: e.value,
    };
    if (changes.isEmpty) {
      _clearSelection();
      return;
    }

    final outcomes = await Future.wait(
      changes.entries.map((e) async {
        try {
          await widget.syncService.updateBookmark(e.key, tags: e.value);
          return true;
        } catch (_) {
          return false;
        }
      }),
    );
    final failed = outcomes.where((ok) => !ok).length;

    if (!mounted) return;
    _clearSelection();
    await _loadBookmarks();
    if (!mounted) return;

    final applied = changes.length - failed;
    final msg = failed == 0
        ? 'Updated $applied bookmark${applied == 1 ? '' : 's'}'
        : 'Updated $applied bookmark${applied == 1 ? '' : 's'}, $failed failed';
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _loadAndSync({bool force = false}) async {
    setState(() => _loading = true);
    await _loadBookmarks();
    await _sync(force: force);
  }

  Future<void> _loadBookmarks() async {
    final generation = ++_loadGeneration;
    final bookmarks = await widget.repository.getAll(
      query: _query.isEmpty ? null : _query,
      tag: _selectedTag,
      order: _sortOrder,
    );
    final allTags = await widget.repository.getAllTags();
    if (mounted && generation == _loadGeneration) {
      setState(() {
        _bookmarks = bookmarks;
        _allTags = allTags;
        _loading = false;
      });
    }
  }

  void _clearFilters() {
    _searchDebounce?.cancel();
    setState(() {
      _showSearch = false;
      _query = '';
      _selectedTag = null;
    });
    _loadBookmarks();
  }

  Future<void> _sync({bool force = false}) async {
    if (!mounted || _syncing) return;
    setState(() => _syncing = true);
    try {
      final result = await widget.syncService.sync(force: force);
      if (!mounted) return;
      if (result.success) {
        if (!result.notModified) await _loadBookmarks();
        // Only a sync the user asked for reports success.
        if (!mounted || !force) return;
        var msg = 'Synced ${result.count} bookmarks';
        if (result.flushed > 0) {
          msg += ' (${result.flushed} queued ${result.flushed == 1 ? "item" : "items"} pushed)';
        }
        setState(() {
          _syncMessage = msg;
          _syncSuccess = true;
        });
      } else {
        setState(() {
          _syncMessage = 'Sync failed: ${_friendlyError(result.exception!)}';
          _syncSuccess = false;
        });
      }
      _bannerTimer?.cancel();
      _bannerTimer = Timer(const Duration(seconds: 3), () {
        if (mounted) setState(() => _syncMessage = null);
      });
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  Future<bool> _confirmDelete(Bookmark bookmark) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete bookmark?'),
        content: Text(
          'Are you sure you want to delete "${bookmark.title?.isNotEmpty == true ? bookmark.title! : bookmark.url}"?',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  Future<void> _confirmAndDeleteFromMenu(Bookmark bookmark) async {
    if (await _confirmDelete(bookmark) && await _deleteBookmark(bookmark) && mounted) {
      _removeRow(bookmark);
    }
  }

  /// Leaves the row in place: callers remove it, so a swipe can let
  /// [Dismissible] animate it out first.
  Future<bool> _deleteBookmark(Bookmark bookmark) async {
    final result = await widget.syncService.deleteBookmark(bookmark.id);
    if (!mounted) return result.error == null;
    if (result.error != null) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Failed to delete: ${_friendlyError(result.error!)}')));
      return false;
    }
    // The delete already happened, so the chip refresh is best-effort.
    var allTags = _allTags;
    try {
      allTags = await widget.repository.getAllTags();
    } catch (_) {}
    if (!mounted) return true;
    setState(() => _allTags = allTags);
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Bookmark deleted')));
    return true;
  }

  void _removeRow(Bookmark bookmark) {
    setState(() => _bookmarks.removeWhere((b) => b.id == bookmark.id));
  }

  Future<void> _confirmBulkDelete() async {
    final ids = _selectedIds.toList();
    if (ids.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Delete ${ids.length} bookmark${ids.length == 1 ? '' : 's'}?'),
        content: const Text('This cannot be undone.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await _deleteBookmarks(ids);
    }
  }

  Future<void> _deleteBookmarks(List<String> ids) async {
    final result = await widget.syncService.deleteBookmarks(ids);
    if (!mounted) return;
    // As in _deleteBookmark: the deletes already happened, so the chip refresh
    // is best-effort.
    var allTags = _allTags;
    try {
      allTags = await widget.repository.getAllTags();
    } catch (_) {}
    if (!mounted) return;
    final deleted = result.deleted.toSet();
    setState(() {
      _bookmarks.removeWhere((b) => deleted.contains(b.id));
      // Whatever failed stays selected, so a retry doesn't need reselecting.
      _selectedIds.removeAll(deleted);
      _allTags = allTags;
    });

    final failed = result.failures.length;
    final msg = switch ((deleted.length, failed)) {
      (0, _) => 'Failed to delete: ${_friendlyError(result.failures.values.first)}',
      (final n, 0) => 'Deleted $n bookmark${n == 1 ? '' : 's'}',
      (final n, _) => 'Deleted $n bookmark${n == 1 ? '' : 's'}, $failed failed',
    };
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  void _copyUrl(Bookmark bookmark) {
    Clipboard.setData(ClipboardData(text: bookmark.url));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('URL copied to clipboard'), duration: Duration(seconds: 2)),
    );
  }

  Future<void> _showStatsDialog() async {
    final count = await widget.repository.getDeleteCount();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Stats'),
        content: Text('You have read $count ${count == 1 ? "item" : "items"}.'),
        actions: [
          TextButton(
            onPressed: () async {
              await widget.repository.resetDeleteCount();
              if (ctx.mounted) Navigator.pop(ctx);
            },
            child: const Text('Reset'),
          ),
          FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK')),
        ],
      ),
    );
  }

  void _showAddDialog() {
    final urlController = TextEditingController();
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Add Bookmark'),
        content: TextField(
          controller: urlController,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'URL', hintText: 'https://example.com'),
          keyboardType: TextInputType.url,
          onSubmitted: (_) {
            Navigator.pop(ctx);
            _addBookmark(urlController.text.trim());
          },
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx);
              _addBookmark(urlController.text.trim());
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  Future<void> _addBookmark(String url) async {
    if (url.isEmpty) return;
    final result = await widget.syncService.saveBookmark(url);
    if (!mounted) return;
    if (result.savedRemotely) {
      await _loadBookmarks();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Bookmark saved')));
    } else if (result.queuedLocally) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Saved locally — will sync when online')));
    } else if (result.alreadyExists) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Already bookmarked')));
    } else {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Failed to save: ${_friendlyError(result.error!)}')));
    }
  }

  void _showEditDialog(Bookmark bookmark) {
    final titleController = TextEditingController(text: bookmark.title ?? '');
    var tags = List<String>.from(bookmark.tags);

    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Edit Bookmark'),
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: titleController,
                  decoration: const InputDecoration(labelText: 'Title'),
                ),
                const SizedBox(height: 20),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text('Tags', style: Theme.of(context).textTheme.titleSmall),
                ),
                const SizedBox(height: 8),
                TagEditor(tags: tags, allTags: _allTags, onChanged: (newTags) => tags = newTags),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            onPressed: () async {
              Navigator.pop(ctx);
              try {
                await widget.syncService.updateBookmark(
                  bookmark.id,
                  title: titleController.text.trim().isEmpty ? null : titleController.text.trim(),
                  tags: tags,
                );
                await _loadBookmarks();
              } catch (e) {
                if (mounted) {
                  ScaffoldMessenger.of(
                    context,
                  ).showSnackBar(SnackBar(content: Text('Failed to update: ${_friendlyError(e)}')));
                }
              }
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_showSearch && !_selectionMode,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          if (_selectionMode) {
            _clearSelection();
          } else {
            _closeSearch();
          }
        }
      },
      child: Scaffold(
        appBar: _selectionMode
            ? AppBar(
                leading: IconButton(
                  icon: const Icon(Icons.close),
                  tooltip: 'Cancel selection',
                  onPressed: _clearSelection,
                ),
                title: Text('${_selectedIds.length} selected'),
                actions: [
                  IconButton(
                    icon: const Icon(Icons.label),
                    tooltip: 'Edit tags',
                    onPressed: _showBulkTagDialog,
                  ),
                  IconButton(
                    icon: const Icon(Icons.delete),
                    tooltip: 'Delete',
                    onPressed: _confirmBulkDelete,
                  ),
                ],
              )
            : AppBar(
                title: _showSearch
                    ? TextField(
                        focusNode: _searchFocusNode,
                        autofocus: true,
                        decoration: InputDecoration(
                          hintText: 'Search bookmarks...',
                          hintStyle: TextStyle(color: theme.colorScheme.onSurfaceVariant),
                          border: InputBorder.none,
                        ),
                        onChanged: (val) {
                          _query = val;
                          _searchDebounce?.cancel();
                          _searchDebounce = Timer(
                            const Duration(milliseconds: 200),
                            _loadBookmarks,
                          );
                        },
                      )
                    : InkWell(
                        onTap: _showStatsDialog,
                        borderRadius: BorderRadius.circular(8),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Image.asset('assets/icon.png', width: 28, height: 28),
                            const SizedBox(width: 8),
                            const Text('Florilegio'),
                          ],
                        ),
                      ),
                actions: [
                  IconButton(
                    icon: Icon(_showSearch ? Icons.close : Icons.search),
                    tooltip: _showSearch ? 'Close search' : 'Search',
                    onPressed: () {
                      if (_showSearch) {
                        _closeSearch();
                      } else {
                        setState(() => _showSearch = true);
                      }
                    },
                  ),
                  IconButton(
                    icon: _syncing
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.refresh),
                    tooltip: 'Sync',
                    onPressed: _loading || _syncing ? null : () => _loadAndSync(force: true),
                  ),
                  PopupMenuButton<SortOrder>(
                    icon: const Icon(Icons.sort),
                    tooltip: 'Sort order',
                    onSelected: (order) {
                      _sortOrder = order;
                      _loadBookmarks();
                    },
                    itemBuilder: (_) => [
                      for (final (order, label) in const [
                        (SortOrder.newestFirst, 'Newest first'),
                        (SortOrder.oldestFirst, 'Oldest first'),
                        (SortOrder.random, 'Random'),
                        (SortOrder.byHost, 'By host'),
                      ])
                        PopupMenuItem(
                          value: order,
                          child: Row(
                            children: [
                              if (_sortOrder == order) ...[
                                const Icon(Icons.check, size: 18),
                                const SizedBox(width: 8),
                              ],
                              Text(label),
                            ],
                          ),
                        ),
                    ],
                  ),
                  IconButton(
                    icon: const Icon(Icons.settings),
                    tooltip: 'Settings',
                    onPressed: widget.onSettingsTap,
                  ),
                ],
              ),
        floatingActionButton: _selectionMode
            ? null
            : FloatingActionButton(
                onPressed: _showAddDialog,
                tooltip: 'Add bookmark',
                child: const Icon(Icons.add),
              ),
        body: Stack(
          children: [
            Scrollbar(
              controller: _scrollController,
              // Styling lives in ThemeData.scrollbarTheme; only this depends on
              // the content. Left to fade, the thumb has to be summoned by the
              // very scrolling it exists to replace, so on a list long enough
              // to drag through it stays put.
              thumbVisibility: _bookmarks.length >= _kDragScrollThreshold,
              child: RefreshIndicator(
                onRefresh: () => _loadAndSync(force: true),
                child: Stack(
                  children: [
                    CustomScrollView(
                      controller: _scrollController,
                      slivers: [
                        // Tag filter chips
                        if (_allTags.isNotEmpty || _selectedTag != null)
                          SliverToBoxAdapter(
                            child: Center(
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 600),
                                child: SingleChildScrollView(
                                  scrollDirection: Axis.horizontal,
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                  // A horizontal ListView would force a tight height on
                                  // the chips, clipping them off-centre.
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    spacing: 6,
                                    children: [
                                      // Keep the selected chip visible even when its
                                      // last bookmark is gone, so it can be deselected.
                                      for (final tag in {
                                        ..._allTags,
                                        ?_selectedTag,
                                      }.toList()..sort())
                                        FilterChip(
                                          label: Text(tag),
                                          selected: _selectedTag == tag,
                                          onSelected: (selected) {
                                            setState(() => _selectedTag = selected ? tag : null);
                                            _loadBookmarks();
                                          },
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        // Content
                        if (_bookmarks.isEmpty)
                          SliverFillRemaining(
                            child: _EmptyState(
                              hasFilters: _query.isNotEmpty || _selectedTag != null,
                              onClearFilters: _clearFilters,
                            ),
                          )
                        else
                          SliverList(
                            delegate: SliverChildBuilderDelegate((context, index) {
                              final bookmark = _bookmarks[index];
                              final card = _BookmarkCard(
                                bookmark: bookmark,
                                apiClient: widget.syncService.apiClient,
                                selected: _selectedIds.contains(bookmark.id),
                                selectionMode: _selectionMode,
                                onTap: _selectionMode
                                    ? () => _toggleSelection(bookmark.id)
                                    : () => _openUrl(bookmark.url),
                                onLongPress: () => _toggleSelection(bookmark.id),
                                onEdit: () => _showEditDialog(bookmark),
                                onDelete: () => _confirmAndDeleteFromMenu(bookmark),
                                onSelect: () => _toggleSelection(bookmark.id),
                                onCopy: () => _copyUrl(bookmark),
                              );
                              return Center(
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(maxWidth: 600),
                                  child: _selectionMode
                                      ? card
                                      // Keeps the sliding card inside the column on wide screens.
                                      : ClipRect(
                                          child: Dismissible(
                                            key: ValueKey(bookmark.id),
                                            direction: DismissDirection.startToEnd,
                                            confirmDismiss: (_) async =>
                                                await _confirmDelete(bookmark) &&
                                                await _deleteBookmark(bookmark),
                                            onDismissed: (_) => _removeRow(bookmark),
                                            background: Container(
                                              alignment: Alignment.centerLeft,
                                              padding: const EdgeInsets.only(left: 20),
                                              margin: const EdgeInsets.symmetric(
                                                horizontal: 12,
                                                vertical: 4,
                                              ),
                                              decoration: BoxDecoration(
                                                color: Theme.of(context).colorScheme.errorContainer,
                                                borderRadius: BorderRadius.circular(12),
                                              ),
                                              child: Icon(
                                                Icons.delete,
                                                color: Theme.of(context)
                                                    .colorScheme
                                                    .onErrorContainer,
                                              ),
                                            ),
                                            child: card,
                                          ),
                                        ),
                                ),
                              );
                            }, childCount: _bookmarks.length),
                          ),
                        // Extra bottom padding so the FAB doesn't obscure the last
                        // item. Scaffold floats the FAB clear of the system bars,
                        // so that inset stacks on top of the FAB's own height.
                        SliverPadding(
                          padding: EdgeInsets.only(
                            bottom:
                                kFloatingActionButtonMargin +
                                kFabHeight +
                                MediaQuery.viewPaddingOf(context).bottom,
                          ),
                        ),
                      ],
                    ),
                    // Covers the list rather than replacing it, which would lose
                    // the scroll position.
                    if (_loading)
                      Positioned.fill(
                        child: ColoredBox(
                          color: theme.colorScheme.surface,
                          child: const Center(child: CircularProgressIndicator()),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            // Sync banner. Overlaid rather than in the scroll view, so
            // appearing and expiring don't reflow the list underneath.
            if (_syncMessage != null)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 600),
                    child: MaterialBanner(
                      elevation: 2,
                      backgroundColor: _syncSuccess
                          ? theme.colorScheme.primaryContainer
                          : theme.colorScheme.errorContainer,
                      content: Text(
                        _syncMessage!,
                        style: TextStyle(
                          color: _syncSuccess
                              ? theme.colorScheme.onPrimaryContainer
                              : theme.colorScheme.onErrorContainer,
                        ),
                      ),
                      actions: [
                        if (!_syncSuccess)
                          TextButton(
                            onPressed: () {
                              setState(() => _syncMessage = null);
                              _sync(force: true);
                            },
                            child: const Text('RETRY'),
                          ),
                        TextButton(
                          onPressed: () => setState(() => _syncMessage = null),
                          child: const Text('DISMISS'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _openUrl(String url) async {
    final uri = Uri.parse(url);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }
}

class _EmptyState extends StatelessWidget {
  final bool hasFilters;
  final VoidCallback onClearFilters;
  const _EmptyState({required this.hasFilters, required this.onClearFilters});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              hasFilters ? Icons.filter_list_off : Icons.bookmark_border,
              size: 64,
              color: theme.colorScheme.outline,
            ),
            const SizedBox(height: 16),
            Text(
              hasFilters ? 'No bookmarks match your filters' : 'No bookmarks yet',
              style: theme.textTheme.titleMedium?.copyWith(color: theme.colorScheme.outline),
            ),
            const SizedBox(height: 8),
            Text(
              hasFilters
                  ? 'Try adjusting your search or filters'
                  : 'Share a URL from any app to save it here',
              style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.outline),
              textAlign: TextAlign.center,
            ),
            if (hasFilters) ...[
              const SizedBox(height: 16),
              TextButton(onPressed: onClearFilters, child: const Text('Clear filters')),
            ],
          ],
        ),
      ),
    );
  }
}

class _BookmarkCard extends StatelessWidget {
  final Bookmark bookmark;
  final BookmarkApiClient apiClient;
  final bool selected;
  final bool selectionMode;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final VoidCallback onSelect;
  final VoidCallback onCopy;

  const _BookmarkCard({
    required this.bookmark,
    required this.apiClient,
    this.selected = false,
    this.selectionMode = false,
    required this.onTap,
    required this.onLongPress,
    required this.onEdit,
    required this.onDelete,
    required this.onSelect,
    required this.onCopy,
  });

  String get _faviconUrl {
    final host = Uri.tryParse(bookmark.url)?.host ?? '';
    return apiClient.faviconUrl(host);
  }

  String _timeAgo(DateTime dt) {
    final diff = DateTime.now().difference(dt);
    if (diff.inDays > 365) return '${diff.inDays ~/ 365}y ago';
    if (diff.inDays > 30) return '${diff.inDays ~/ 30}mo ago';
    if (diff.inDays > 0) return '${diff.inDays}d ago';
    if (diff.inHours > 0) return '${diff.inHours}h ago';
    if (diff.inMinutes > 0) return '${diff.inMinutes}m ago';
    return 'just now';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: InkWell(
        onTap: onTap,
        onLongPress: onLongPress,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Selection checkbox
                  if (selectionMode)
                    Padding(
                      padding: const EdgeInsets.only(right: 8, top: 2),
                      child: Icon(
                        selected ? Icons.check_circle : Icons.circle_outlined,
                        size: 22,
                        color: selected ? theme.colorScheme.primary : theme.colorScheme.outline,
                      ),
                    ),
                  Padding(
                    padding: const EdgeInsets.only(right: 10, top: 2),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: Image.network(
                        _faviconUrl,
                        width: 20,
                        height: 20,
                        headers: apiClient.faviconHeaders,
                        errorBuilder: (_, e, st) =>
                            Icon(Icons.language, size: 20, color: theme.colorScheme.outline),
                      ),
                    ),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          bookmark.title?.isNotEmpty == true ? bookmark.title! : bookmark.url,
                          style: theme.textTheme.titleSmall,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${Uri.tryParse(bookmark.url)?.host ?? bookmark.url}  ·  ${_timeAgo(bookmark.createdAt)}',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.outline,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  PopupMenuButton<String>(
                    popUpAnimationStyle: const AnimationStyle(
                      duration: Duration(milliseconds: 150),
                      curve: Curves.easeOut,
                      reverseDuration: Duration(milliseconds: 100),
                      reverseCurve: Curves.easeIn,
                    ),
                    onSelected: (action) {
                      switch (action) {
                        case 'edit':
                          onEdit();
                        case 'copy':
                          onCopy();
                        case 'delete':
                          onDelete();
                        case 'select':
                          onSelect();
                      }
                    },
                    itemBuilder: (_) => [
                      const PopupMenuItem(
                        value: 'edit',
                        child: ListTile(
                          title: Text('Edit'),
                          leading: Icon(Icons.edit),
                          dense: true,
                        ),
                      ),
                      const PopupMenuItem(
                        value: 'select',
                        child: ListTile(
                          title: Text('Select'),
                          leading: Icon(Icons.check_circle_outline),
                          dense: true,
                        ),
                      ),
                      const PopupMenuItem(
                        value: 'copy',
                        child: ListTile(
                          title: Text('Copy URL'),
                          leading: Icon(Icons.copy),
                          dense: true,
                        ),
                      ),
                      const PopupMenuItem(
                        value: 'delete',
                        child: ListTile(
                          title: Text('Delete'),
                          leading: Icon(Icons.delete),
                          dense: true,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
              if (bookmark.tags.isNotEmpty) ...[
                const SizedBox(height: 6),
                Wrap(
                  spacing: 4,
                  runSpacing: 2,
                  children: bookmark.tags
                      .map(
                        (tag) => Chip(
                          label: Text(tag, style: const TextStyle(fontSize: 11)),
                          visualDensity: VisualDensity.compact,
                          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          padding: EdgeInsets.zero,
                        ),
                      )
                      .toList(),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

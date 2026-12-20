import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'comic_identity.dart';

/// Persistent registry of every comic the user has imported.
///
/// [ReadingProgressService] only remembers the single most recent comic; this
/// service keeps the full list (newest import first) so the home screen can
/// render a library. Reading positions stay in [ReadingProgressService]; this
/// only stores identity (`id`, `title`, `sourcePath`) plus, for comics that came
/// from a folder import, the optional shelf group (`groupId`, `groupName`).
class ComicLibraryService {
  ComicLibraryService._();

  static const String _libraryKey = 'panelshift.library.v1';

  /// Bumped after every successful change to the registry so the UI can reload.
  static final ValueNotifier<int> libraryChanges = ValueNotifier<int>(0);

  /// Tail-serialised mutex: read-modify-write cycles must not interleave, or two
  /// quick imports could overwrite each other. The tail never completes with an
  /// error, so one failed write cannot block later ones.
  static Future<void> _writeTail = Future<void>.value();

  static Future<T> _serialized<T>(Future<T> Function() action) {
    final Future<void> previous = _writeTail;
    final Completer<void> done = Completer<void>();
    _writeTail = done.future;

    return () async {
      try {
        await previous;
        return await action();
      } finally {
        done.complete();
      }
    }();
  }

  /// Returns all imported comics, newest import first.
  static Future<List<ComicIdentity>> loadLibrary() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      return _decode(prefs.getString(_libraryKey));
    } catch (e) {
      debugPrint('ComicLibraryService.loadLibrary failed: $e');
      return <ComicIdentity>[];
    }
  }

  /// Registers [comic]. Duplicates are detected by [ComicIdentity.id].
  ///
  /// The id survives renames and moves, so when the same comic is imported
  /// again from a different path, the existing entry keeps its position and
  /// just has its path/title refreshed. Nothing is written (and nobody is
  /// notified) when the entry is already up to date.
  static Future<void> addComic(ComicIdentity comic) {
    return _serialized<void>(() async {
      try {
        final SharedPreferences prefs = await SharedPreferences.getInstance();
        final List<ComicIdentity> library = _decode(
          prefs.getString(_libraryKey),
        );

        final int index = library.indexWhere(
          (ComicIdentity c) => c.id == comic.id,
        );
        if (index >= 0) {
          final ComicIdentity existing = library[index];

          // A comic that carries a group (folder import) moves into that
          // group. One without a group (a single-file import, or simply
          // re-opening a comic from the library) never takes it out of the
          // folder shelf it already lives on.
          final String? nextGroupId = comic.isGrouped
              ? comic.groupId
              : existing.groupId;
          final String? nextGroupName = comic.isGrouped
              ? comic.groupName
              : existing.groupName;

          if (existing.sourcePath == comic.sourcePath &&
              existing.title == comic.title &&
              existing.groupId == nextGroupId &&
              existing.groupName == nextGroupName) {
            return;
          }
          library[index] = comic.copyWith(
            groupId: nextGroupId,
            groupName: nextGroupName,
          );
        } else {
          // New entries keep exactly the grouping they arrive with: a
          // single-file import (groupId == null) stays ungrouped.
          library.insert(0, comic);
        }

        if (await prefs.setString(_libraryKey, _encode(library))) {
          libraryChanges.value++;
        }
      } catch (e, st) {
        // A registry failure must never stop the user from reading.
        debugPrint('ComicLibraryService.addComic failed: $e\n$st');
      }
    });
  }

  /// Registers many comics in ONE serialized read-modify-write.
  ///
  /// Every comic follows exactly the rules of [addComic]: duplicates are found
  /// by [ComicIdentity.id] (a duplicate keeps its position and only has its
  /// path/title refreshed), a comic that carries a group moves into that group,
  /// and one without a group never takes an existing entry out of its shelf
  /// section. New comics are inserted the way repeated [addComic] calls would
  /// insert them, one after the other.
  ///
  /// [libraryChanges] is bumped once, after the single write, and only when
  /// something changed. Returns how many comics were newly inserted (comics that
  /// only refreshed an existing entry are not counted); 0 when nothing was
  /// written or the write failed.
  static Future<int> addComics(Iterable<ComicIdentity> comics) {
    final List<ComicIdentity> batch = comics.toList(growable: false);
    if (batch.isEmpty) return Future<int>.value(0);

    return _serialized<int>(() async {
      try {
        final SharedPreferences prefs = await SharedPreferences.getInstance();
        final List<ComicIdentity> library = _decode(
          prefs.getString(_libraryKey),
        );

        int inserted = 0;
        bool changed = false;
        for (final ComicIdentity comic in batch) {
          final int index = library.indexWhere(
            (ComicIdentity c) => c.id == comic.id,
          );
          if (index < 0) {
            // New entries keep exactly the grouping they arrive with.
            library.insert(0, comic);
            inserted++;
            changed = true;
            continue;
          }

          final ComicIdentity existing = library[index];
          final String? nextGroupId = comic.isGrouped
              ? comic.groupId
              : existing.groupId;
          final String? nextGroupName = comic.isGrouped
              ? comic.groupName
              : existing.groupName;

          if (existing.sourcePath == comic.sourcePath &&
              existing.title == comic.title &&
              existing.groupId == nextGroupId &&
              existing.groupName == nextGroupName) {
            continue;
          }
          library[index] = comic.copyWith(
            groupId: nextGroupId,
            groupName: nextGroupName,
          );
          changed = true;
        }
        if (!changed) return 0;

        if (await prefs.setString(_libraryKey, _encode(library))) {
          libraryChanges.value++;
          return inserted;
        }
        return 0;
      } catch (e, st) {
        // A registry failure must never stop the user from reading.
        debugPrint('ComicLibraryService.addComics failed: $e\n$st');
        return 0;
      }
    });
  }

  /// Moves every comic in [comicIds] onto one shelf section ([groupId] /
  /// [groupName]) in a single serialized read-modify-write, so the whole
  /// selection lands in the new section at once (and a concurrent import or
  /// removal cannot interleave with it). Comics keep their place in the
  /// registry; ids that are no longer registered are ignored.
  ///
  /// Returns false only when the write failed. Nothing is written (and nobody
  /// is notified) when every comic is already in that section.
  static Future<bool> groupComics(
    Iterable<String> comicIds, {
    required String groupId,
    required String groupName,
  }) {
    final Set<String> ids = comicIds.toSet();
    final String id = groupId.trim();
    final String name = groupName.trim();
    if (ids.isEmpty || id.isEmpty || name.isEmpty) {
      return Future<bool>.value(false);
    }

    return _serialized<bool>(() async {
      try {
        final SharedPreferences prefs = await SharedPreferences.getInstance();
        final List<ComicIdentity> library = _decode(
          prefs.getString(_libraryKey),
        );

        bool changed = false;
        for (int i = 0; i < library.length; i++) {
          final ComicIdentity comic = library[i];
          if (!ids.contains(comic.id)) continue;
          if (comic.groupId == id && comic.groupName == name) continue;
          library[i] = comic.inGroup(groupId: id, groupName: name);
          changed = true;
        }
        if (!changed) return true;

        if (!await prefs.setString(_libraryKey, _encode(library))) {
          return false;
        }
        libraryChanges.value++;
        return true;
      } catch (e, st) {
        debugPrint('ComicLibraryService.groupComics failed: $e\n$st');
        return false;
      }
    });
  }

  /// Takes every comic in [comicIds] off its shelf section in a single
  /// serialized read-modify-write, so they all return to the ungrouped section
  /// at once. Comics that are not registered, or are already ungrouped, are
  /// ignored; comics keep their place in the registry.
  ///
  /// Returns false only when the write failed. Nothing is written (and nobody
  /// is notified) when none of the comics is grouped.
  static Future<bool> ungroupComics(Iterable<String> comicIds) {
    final Set<String> ids = comicIds.toSet();
    if (ids.isEmpty) return Future<bool>.value(false);

    return _serialized<bool>(() async {
      try {
        final SharedPreferences prefs = await SharedPreferences.getInstance();
        final List<ComicIdentity> library = _decode(
          prefs.getString(_libraryKey),
        );

        bool changed = false;
        for (int i = 0; i < library.length; i++) {
          final ComicIdentity comic = library[i];
          if (!ids.contains(comic.id) || !comic.isGrouped) continue;
          library[i] = comic.ungrouped();
          changed = true;
        }
        if (!changed) return true;

        if (!await prefs.setString(_libraryKey, _encode(library))) {
          return false;
        }
        libraryChanges.value++;
        return true;
      } catch (e, st) {
        debugPrint('ComicLibraryService.ungroupComics failed: $e\n$st');
        return false;
      }
    });
  }


  /// Renames every comic belonging to [groupId] to [newName] in a single
  /// serialized read-modify-write. Comics keep their place in the registry.
  ///
  /// Returns false only when the write failed. Nothing is written (and nobody
  /// is notified) when the section already has that name.
  static Future<bool> renameGroup({
    required String groupId,
    required String newName,
  }) {
    final String id = groupId.trim();
    final String name = newName.trim();
    if (id.isEmpty || name.isEmpty) {
      return Future<bool>.value(false);
    }

    return _serialized<bool>(() async {
      try {
        final SharedPreferences prefs = await SharedPreferences.getInstance();
        final List<ComicIdentity> library = _decode(
          prefs.getString(_libraryKey),
        );

        bool changed = false;
        for (int i = 0; i < library.length; i++) {
          final ComicIdentity comic = library[i];
          if (comic.groupId != id) continue;
          if (comic.groupName == name) continue;
          library[i] = comic.inGroup(groupId: id, groupName: name);
          changed = true;
        }
        if (!changed) return true;

        if (!await prefs.setString(_libraryKey, _encode(library))) {
          return false;
        }
        libraryChanges.value++;
        return true;
      } catch (e, st) {
        debugPrint('ComicLibraryService.renameGroup failed: $e\n$st');
        return false;
      }
    });
  }

  /// Removes a comic from the registry. The file on disk and the saved reading
  /// position are left alone.
  static Future<void> removeComic(String comicId) {
    return _serialized<void>(() async {
      try {
        final SharedPreferences prefs = await SharedPreferences.getInstance();
        final List<ComicIdentity> library = _decode(
          prefs.getString(_libraryKey),
        );

        final int before = library.length;
        library.removeWhere((ComicIdentity c) => c.id == comicId);
        if (library.length == before) return;

        if (await prefs.setString(_libraryKey, _encode(library))) {
          libraryChanges.value++;
        }
      } catch (e, st) {
        debugPrint('ComicLibraryService.removeComic failed: $e\n$st');
      }
    });
  }

  // ---------------------------------------------------------------------------
  // (De)serialisation. Same field names as ReadingProgressService's "last
  // comic" record, so the two stay easy to reason about together.
  // ---------------------------------------------------------------------------

  static String _encode(List<ComicIdentity> library) => jsonEncode(
    <Map<String, String>>[
      for (final ComicIdentity c in library)
        <String, String>{
          'id': c.id,
          'title': c.title,
          'path': c.sourcePath,
          // Only written for folder imports, so ungrouped entries keep the
          // exact shape older versions of the app wrote and read.
          if (c.isGrouped) 'groupId': c.groupId!,
          if (c.isGrouped && (c.groupName?.isNotEmpty ?? false))
            'groupName': c.groupName!,
        },
    ],
  );

  /// Tolerant decoder: corrupt entries are skipped, duplicates collapsed.
  static List<ComicIdentity> _decode(String? raw) {
    final List<ComicIdentity> result = <ComicIdentity>[];
    if (raw == null) return result;

    try {
      final Object? parsed = jsonDecode(raw);
      if (parsed is! List) return result;

      final Set<String> seen = <String>{};
      for (final Object? item in parsed) {
        if (item is! Map) continue;
        final Object? id = item['id'];
        final Object? title = item['title'];
        final Object? path = item['path'];
        if (id is! String || title is! String || path is! String) continue;
        if (!seen.add(id)) continue;

        // Entries written before folder shelves existed have no group keys:
        // they load as ungrouped (null / null), no migration needed.
        final Object? rawGroupId = item['groupId'];
        final Object? rawGroupName = item['groupName'];
        final String? groupId = rawGroupId is String && rawGroupId.isNotEmpty
            ? rawGroupId
            : null;
        final String? groupName =
            groupId != null && rawGroupName is String && rawGroupName.isNotEmpty
            ? rawGroupName
            : null;

        result.add(
          ComicIdentity(
            id: id,
            title: title,
            sourcePath: path,
            groupId: groupId,
            groupName: groupName,
          ),
        );
      }
    } catch (e) {
      debugPrint('ComicLibraryService: corrupt library record ignored: $e');
    }
    return result;
  }
}

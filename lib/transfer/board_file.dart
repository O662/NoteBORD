import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import '../board/codec.dart';
import '../board/ids.dart';
import '../board/model.dart';
import '../board/store.dart';
import '../state/assets.dart';

// A `.board` file is the notebook's package folder, zipped
// (docs/BOARD_FORMAT.md). Export writes what is on disk, so locked pages
// stay sealed; import makes a notebook from one, or replaces the one it
// came from.

/// Raised when a file can't be imported; [message] is shown as it is.
class ImportProblem implements Exception {
  const ImportProblem(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Files a `.board` may hold, and limits that keep a hostile one from
/// filling the tablet.
const _maxEntries = 50000;
const _maxTotalBytes = 2 * 1024 * 1024 * 1024;
final _pageIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,100}$');
final _notebookIdPattern = RegExp(r'^nb_[A-Za-z0-9_-]{1,100}$');
final _assetPattern = RegExp(r'^[A-Za-z0-9_-][A-Za-z0-9._-]{0,199}$');

/// Zips notebook [notebookId] as read from [store]. [pageIds] (in any
/// order) limits it to those pages, kept in the notebook's order. Without
/// [includeAssets] the pictures are left out (they show as empty boxes).
/// With [includeRecognition] what the handwriting says goes along
/// (`index/recognition.json`), so search works straight after import.
Future<Uint8List> exportBoardFile(
  BoardStore store,
  String notebookId, {
  Set<String>? pageIds,
  bool includeAssets = true,
  bool includeRecognition = true,
  Set<String> leaveOut = const {},
}) async {
  final loaded = await store.loadNotebook(notebookId);
  if (loaded == null) throw StateError('Notebook $notebookId was not found');
  final nb = loaded.notebook;
  final pages = [
    for (final p in loaded.pages)
      if (pageIds == null || pageIds.contains(p.id)) p,
  ];
  final archive = Archive();
  void add(String name, List<int> bytes, {bool compress = true}) => archive.addFile(
        compress ? ArchiveFile.bytes(name, bytes) : ArchiveFile.noCompress(name, bytes.length, bytes),
      );

  final meta = Notebook(
    id: nb.id,
    title: nb.title,
    folderPath: nb.folderPath,
    coverColor: nb.coverColor,
    createdAt: nb.createdAt,
    updatedAt: nb.updatedAt,
    pageIds: [for (final p in pages) p.id],
    defaultPaper: nb.defaultPaper,
    theme: nb.theme,
    locked: nb.locked,
    pinned: nb.pinned,
    trashedAt: nb.trashedAt,
    extra: nb.extra,
    extraDefaults: nb.extraDefaults,
  );
  add('notebook.json', utf8.encode(encodeNotebook(meta)));

  final refs = <String>{};
  var anySealed = false;
  for (final p in pages) {
    final sealed = loaded.sealed[p.id];
    if (sealed != null) {
      anySealed = true;
      add('pages/${p.id}.json.enc', sealed, compress: false);
    } else {
      add('pages/${p.id}.json', utf8.encode(encodePage(p)));
      for (final item in p.items) {
        refs.addAll(assetRefs(item.toJson()));
      }
    }
  }

  final lock = loaded.lock;
  if (lock != null) {
    final kept = {
      for (final e in ((lock['pages'] as Map?) ?? const {}).entries)
        if (pages.any((p) => p.id == e.key)) e.key: e.value,
    };
    if (lock['notebook'] != null || kept.isNotEmpty) {
      add('lock.json', utf8.encode(const JsonEncoder.withIndent('  ').convert({...lock, 'pages': kept})));
    }
  }

  if (includeRecognition) {
    final read = recognitionFor(await store.loadRecognition(notebookId), {
      for (final p in pages)
        if (!loaded.sealed.containsKey(p.id)) p.id,
    });
    if (read != null) add('index/recognition.json', utf8.encode(jsonEncode(read)));
  }

  // How well its flashcards are known goes along, for the cards that do.
  final study = studyFor(await store.loadStudy(notebookId), {
    for (final p in pages)
      for (final i in p.items)
        if (i is FlashcardItem) i.id,
  }, keepAll: anySealed);
  if (study != null) add('study.json', utf8.encode(jsonEncode(study)));

  if (includeAssets) {
    for (final name in await store.listAssets(notebookId)) {
      final sealed = name.endsWith('.enc');
      final base = sealed ? name.substring(0, name.length - 4) : name;
      // The whole notebook takes every file. Some pages take the files
      // they use, and, when a locked page goes along, the sealed files
      // (which pages use them can't be read without the password).
      final wanted = pageIds == null || refs.contains(base) || (sealed && anySealed);
      // Share without "Include audio and video": recordings and videos stay.
      if (!wanted || leaveOut.contains(base)) continue;
      final bytes = await store.loadAsset(notebookId, name);
      if (bytes != null) add('assets/$name', bytes, compress: false);
    }
  }
  return ZipEncoder().encodeBytes(archive);
}

/// What [importBoardFile] made.
class ImportedBoard {
  const ImportedBoard(this.notebookId, {this.unreadablePages = 0});

  final String notebookId;

  /// Pages whose file was damaged; they come in empty.
  final int unreadablePages;
}

/// The notebook the `.board` file [bytes] holds, as the file has it (its id
/// and title), read before anything is written. Throws [ImportProblem] if
/// it isn't a board file.
Notebook boardFileNotebook(Uint8List bytes) => _open(bytes).$2;

/// Its files by name, and its notebook.json.
(Map<String, ArchiveFile>, Notebook) _open(Uint8List bytes) {
  final Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(bytes);
  } on Object {
    throw const ImportProblem('This file isn’t a board file, or it’s damaged.');
  }
  final files = [for (final f in archive.files) if (f.isFile) f];
  if (files.length > _maxEntries || files.fold<int>(0, (n, f) => n + f.size) > _maxTotalBytes) {
    throw const ImportProblem('This board file is too large to import.');
  }

  // Our files have notebook.json at the top; a zipped package folder has it
  // one level down.
  final metaFile = files.where((f) => f.name == 'notebook.json').firstOrNull ??
      files.where((f) => RegExp(r'^[^/]+/notebook\.json$').hasMatch(f.name)).firstOrNull;
  if (metaFile == null) throw const ImportProblem('This file isn’t a board file: it has no notebook.json.');
  final root = metaFile.name.substring(0, metaFile.name.length - 'notebook.json'.length);
  final byName = {
    for (final f in files)
      if (f.name.startsWith(root)) f.name.substring(root.length): f,
  };
  try {
    return (byName, decodeNotebook(utf8.decode(byName['notebook.json']!.readBytes()!)));
  } on Object {
    throw const ImportProblem('This board file’s notebook.json can’t be read.');
  }
}

/// Makes a notebook in [folder] from the `.board` file [bytes]; items keep
/// their ids. A notebook new to this tablet keeps its id too, so the same
/// file imported again can [replace] it; else it gets a new one (keep
/// both). [replace] is a notebook to write over, everything in it gone;
/// [saveTo] is where that one was saved (`Notebook.saveTo`), so it stays
/// there. Throws [ImportProblem] if it isn't a board file, before anything
/// is written.
Future<ImportedBoard> importBoardFile(
  BoardStore store,
  Uint8List bytes, {
  required List<String> folder,
  required DateTime now,
  String? replace,
  bool pinned = false,
  String? saveTo,
}) async {
  final (byName, source) = _open(bytes);
  Uint8List? read(String name) => byName[name]?.readBytes();

  final lockBytes = read('lock.json');
  Json? lock;
  if (lockBytes != null) {
    try {
      lock = jsonDecode(utf8.decode(lockBytes)) as Json;
    } on Object {
      throw const ImportProblem('This board file’s password information is damaged.');
    }
  }

  // [id] is where the files are written. A replacement is written beside
  // the notebook it replaces and put in its place at the end, so a failure
  // part way leaves that notebook as it was.
  final String id;
  final String notebookId;
  if (replace != null) {
    notebookId = replace;
    id = BoardStore.stagingId(replace);
    await store.deleteNotebook(id); // One left by an import that failed.
  } else {
    final taken = await store.listNotebookIds();
    id = notebookId = _notebookIdPattern.hasMatch(source.id) && !taken.contains(source.id) ? source.id : newId('nb', now: now);
  }
  try {
    return await _write(store, byName, source, lock,
        id: id, notebookId: notebookId, folder: folder, now: now, replace: replace != null, pinned: pinned, saveTo: saveTo);
  } catch (_) {
    if (replace != null) {
      try {
        await store.deleteNotebook(id);
      } on Object {
        // Removed at the next start (BoardStore.recoverReplaces).
      }
    }
    rethrow;
  }
}

Future<ImportedBoard> _write(
  BoardStore store,
  Map<String, ArchiveFile> byName,
  Notebook source,
  Json? lock, {
  required String id,
  required String notebookId,
  required List<String> folder,
  required DateTime now,
  required bool replace,
  required bool pinned,
  required String? saveTo,
}) async {
  Uint8List? read(String name) => byName[name]?.readBytes();
  final pageIds = <String>[];
  var unreadable = 0;
  for (final pageId in source.pageIds) {
    if (!_pageIdPattern.hasMatch(pageId) || pageIds.contains(pageId)) continue;
    pageIds.add(pageId);
    final sealed = read('pages/$pageId.json.enc');
    if (sealed != null) {
      await store.saveSealedPage(id, pageId, sealed);
      continue;
    }
    final clear = read('pages/$pageId.json');
    var page = BoardPage(id: pageId);
    if (clear != null) {
      try {
        page = decodePage(utf8.decode(clear));
      } on Object {
        unreadable++;
      }
    }
    if (page.id != pageId) {
      page = BoardPage(
        id: pageId,
        title: page.title,
        color: page.color,
        paper: page.paper,
        template: page.template,
        locked: page.locked,
        items: page.items,
        spellIgnore: page.spellIgnore,
        extra: page.extra,
      );
    }
    await store.savePage(id, page);
  }
  if (pageIds.isEmpty) {
    final page = BoardPage(id: newId('pg', now: now), paper: source.defaultPaper);
    pageIds.add(page.id);
    await store.savePage(id, page);
  }

  if (lock != null) await store.saveLock(id, lock);

  for (final entry in byName.entries) {
    if (!entry.key.startsWith('assets/')) continue;
    final name = entry.key.substring('assets/'.length);
    if (!_assetPattern.hasMatch(name) || name.endsWith('.tmp')) continue;
    final data = entry.value.readBytes();
    if (data != null) await store.saveAsset(id, name, data);
  }

  // notebook.json last, so the library never lists a half-written notebook.
  final notebook = Notebook(
    id: notebookId,
    title: source.title,
    folderPath: [...folder],
    coverColor: source.coverColor,
    createdAt: source.createdAt,
    updatedAt: now.toUtc(),
    pageIds: pageIds,
    defaultPaper: source.defaultPaper,
    theme: source.theme,
    locked: source.locked,
    pinned: pinned,
    saveTo: saveTo,
    extra: source.extra,
    extraDefaults: source.extraDefaults,
  );
  if (replace) {
    await store.replaceNotebook(notebook, id);
  } else {
    await store.saveNotebook(notebook);
  }

  // How well its flashcards are known (after notebook.json: it's only kept
  // for a notebook that exists).
  final studyBytes = read('study.json');
  if (studyBytes != null && studyBytes.length < 16 * 1024 * 1024) {
    try {
      final json = jsonDecode(utf8.decode(studyBytes));
      if (json is Map && json['cards'] is Map) await store.saveStudy(notebookId, json.cast<String, dynamic>());
    } on Object {
      // A damaged study.json only means the cards start again as new.
    }
  }

  // What the handwriting says, for the clear pages only (never a locked one).
  if (!source.locked && lock == null) {
    final raw = read('index/recognition.json');
    if (raw != null && raw.length < 64 * 1024 * 1024) {
      Object? json;
      try {
        json = jsonDecode(utf8.decode(raw));
      } on Object {
        json = null;
      }
      final kept = recognitionFor(json is Map ? json.cast<String, dynamic>() : null, {
        for (final p in pageIds)
          if (byName['pages/$p.json'] != null) p,
      });
      if (kept != null) await store.saveRecognition(notebookId, kept);
    }
  }
  return ImportedBoard(notebookId, unreadablePages: unreadable);
}

/// [json] (a study.json) with only the cards in [cardIds] (all of them with
/// [keepAll]: a locked page's cards can't be told apart), or null if none
/// are left.
Json? studyFor(Json? json, Set<String> cardIds, {bool keepAll = false}) {
  final cards = json?['cards'];
  if (cards is! Map) return null;
  final kept = {
    for (final e in cards.entries)
      if (e.key is String && (keepAll || cardIds.contains(e.key)) && e.value is Map) e.key as String: e.value,
  };
  return kept.isEmpty ? null : {'version': 1, 'cards': kept};
}

/// [json] (a recognition.json) with only [pageIds]' pages, or null if none
/// are left.
Json? recognitionFor(Json? json, Set<String> pageIds) {
  final pages = json?['pages'];
  if (pages is! Map) return null;
  final kept = {
    for (final e in pages.entries)
      if (e.key is String && pageIds.contains(e.key) && e.value is Map) e.key as String: e.value,
  };
  return kept.isEmpty ? null : {'version': 1, 'pages': kept};
}

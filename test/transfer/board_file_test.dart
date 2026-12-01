import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show Color;

import 'package:archive/archive.dart';
import 'package:endless/board/codec.dart';
import 'package:endless/board/lock.dart';
import 'package:endless/board/model.dart';
import 'package:endless/board/store.dart';
import 'package:endless/transfer/board_file.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers.dart';
import 'everything.dart';

void main() {
  test('round trip: every item type, every page, the lock and the files come back', () async {
    final (store, password) = await everythingNotebook();
    const id = 'nb_board';
    final bytes = await exportBoardFile(store, id);

    final into = MemoryBoardStore();
    final result = await importBoardFile(into, bytes, folder: const ['Imports'], now: testNow);
    expect(result.notebookId, id, reason: 'new to this tablet, it keeps its id (a later import can replace it)');
    expect(result.unreadablePages, 0);

    final before = (await store.loadNotebook(id))!;
    final after = (await into.loadNotebook(result.notebookId))!;
    expect(after.notebook.title, before.notebook.title);
    expect(after.notebook.coverColor, before.notebook.coverColor);
    expect(after.notebook.pageIds, before.notebook.pageIds);
    expect(after.notebook.defaultPaper, Paper.grid);
    expect(after.notebook.createdAt, before.notebook.createdAt);
    expect(after.notebook.extra, before.notebook.extra);
    expect(after.notebook.folderPath, ['Imports']);
    expect(after.notebook.pinned, isFalse);

    // Every clear page is the same, item for item, field for field.
    for (final (i, page) in before.pages.indexed) {
      if (before.sealed.containsKey(page.id)) continue;
      expect(encodePage(after.pages[i]), encodePage(page), reason: 'page ${page.id}');
    }
    final types = {for (final p in after.pages) for (final i in p.items) i.type};
    expect(types, containsAll(['stroke', 'shape', 'text', 'sticky', 'frame', 'image', 'file', 'kanban', 'timeline', 'diagram', 'table', 'embed', 'math']));
    final connector = after.pages.first.items.whereType<StrokeItem>().singleWhere((s) => s.isAttached);
    expect((connector.startItemId, connector.endItemId, connector.arrow?.style), ('it_a', 'it_b', ArrowStyle.filled));
    final stack = after.pages.first.items.whereType<StickyItem>().singleWhere((s) => s.isStack);
    expect(stack.count, 5);
    expect(stack.items.whereType<StrokeItem>(), hasLength(4));

    // The locked page is still sealed, and opens with its password.
    expect(after.sealed.keys, ['pg_secret']);
    expect(after.sealed['pg_secret'], before.sealed['pg_secret']);
    final lock = LockFile.fromJson(after.lock!);
    final key = await testCrypto.open(lock.pages['pg_secret']!, password);
    expect(key, isNotNull);
    expect(decodePage(await testCrypto.unseal(key!, after.sealed['pg_secret']!)).items.single, isA<StrokeItem>());

    // Pictures and the PDF, byte for byte.
    expect((await into.listAssets(result.notebookId)).toSet(), (await store.listAssets(id)).toSet());
    for (final name in await store.listAssets(id)) {
      expect(await into.loadAsset(result.notebookId, name), await store.loadAsset(id, name));
    }

    // And exported again, it's the same file inside.
    final again = await exportBoardFile(into, result.notebookId);
    final x = ZipDecoder().decodeBytes(bytes), y = ZipDecoder().decodeBytes(again);
    expect({for (final f in y.files) f.name}, {for (final f in x.files) f.name});
    for (final f in x.files) {
      if (f.name == 'notebook.json') continue;
      expect(y.findFile(f.name)!.readBytes(), f.readBytes(), reason: f.name);
    }
  });

  test('some pages: only those pages, the files they use and their lock entry', () async {
    final (store, _) = await everythingNotebook();
    final bytes = await exportBoardFile(store, 'nb_board', pageIds: {'pg_pdf'});
    final names = {for (final f in ZipDecoder().decodeBytes(bytes).files) f.name};
    expect(names, contains('pages/pg_pdf.json'));
    expect(names, isNot(contains('pages/pg_board.json')));
    expect(names, isNot(contains('lock.json')), reason: 'the page with a password stayed behind');
    expect(names.where((n) => n.startsWith('assets/')), hasLength(3), reason: 'the PDF, its page picture and the recording, not the photo');
    expect(names.where((n) => n.endsWith('.m4a')), hasLength(1));
    final meta = decodeNotebook(utf8.decode(ZipDecoder().decodeBytes(bytes).findFile('notebook.json')!.readBytes()!));
    expect(meta.pageIds, ['pg_pdf']);

    final locked = {for (final f in ZipDecoder().decodeBytes(await exportBoardFile(store, 'nb_board', pageIds: {'pg_secret'})).files) f.name};
    expect(locked, containsAll(['pages/pg_secret.json.enc', 'lock.json']));
  });

  test('without images the pictures stay out', () async {
    final (store, _) = await everythingNotebook();
    final names = {for (final f in ZipDecoder().decodeBytes(await exportBoardFile(store, 'nb_board', includeAssets: false)).files) f.name};
    expect(names.where((n) => n.startsWith('assets/')), isEmpty);
  });

  group('import refuses or tidies what it shouldn’t trust', () {
    Uint8List zip(Map<String, String> files) {
      final a = Archive();
      for (final e in files.entries) {
        a.addFile(ArchiveFile.string(e.key, e.value));
      }
      return ZipEncoder().encodeBytes(a);
    }

    final meta = encodeNotebook(Notebook(id: 'nb_x', title: 'X', createdAt: everythingAt, updatedAt: everythingAt, pageIds: ['pg_1', '../../evil', 'pg_1']));
    final page = encodePage(BoardPage(id: 'pg_1', items: [strokeFrom([Offset.zero, const Offset(10, 10)])]));

    test('not a zip, or a zip without notebook.json', () async {
      await expectLater(importBoardFile(MemoryBoardStore(), Uint8List.fromList([1, 2, 3]), folder: const [], now: testNow), throwsA(isA<ImportProblem>()));
      await expectLater(importBoardFile(MemoryBoardStore(), zip({'readme.txt': 'hi'}), folder: const [], now: testNow), throwsA(isA<ImportProblem>()));
      await expectLater(importBoardFile(MemoryBoardStore(), zip({'notebook.json': '{"format":"other"}'}), folder: const [], now: testNow), throwsA(isA<ImportProblem>()));
    });

    test('paths that climb out, odd asset names and repeated pages are ignored', () async {
      final store = MemoryBoardStore();
      final result = await importBoardFile(
        store,
        zip({
          'notebook.json': meta,
          'pages/pg_1.json': page,
          'pages/../../evil.json': '{}',
          'assets/../escape.png': 'x',
          'assets/.hidden': 'x',
          'assets/ok.png': 'png',
        }),
        folder: const [],
        now: testNow,
      );
      final loaded = (await store.loadNotebook(result.notebookId))!;
      expect(loaded.notebook.pageIds, ['pg_1']);
      expect(loaded.pages.single.items, hasLength(1));
      expect(await store.listAssets(result.notebookId), ['ok.png']);
    });

    test('a zipped package folder works too, and a damaged page comes in empty', () async {
      final store = MemoryBoardStore();
      final result = await importBoardFile(
        store,
        zip({'Physics.board/notebook.json': meta, 'Physics.board/pages/pg_1.json': '{not json'}),
        folder: const ['School'],
        now: testNow,
      );
      expect(result.unreadablePages, 1);
      final loaded = (await store.loadNotebook(result.notebookId))!;
      expect(loaded.pages.single.items, isEmpty);
      expect(loaded.notebook.folderPath, ['School']);
    });

    test('a page file that names another page comes in under its own name, with all it had', () async {
      final store = MemoryBoardStore();
      final other = encodePage(BoardPage(
        id: 'pg_other',
        title: 'Forces',
        color: const Color(0xFF2F6FED),
        paper: Paper.grid,
        items: [strokeFrom([Offset.zero, const Offset(10, 10)])],
        spellIgnore: ['Kirchhoff'],
      ));
      final result = await importBoardFile(store, zip({'notebook.json': meta, 'pages/pg_1.json': other}), folder: const [], now: testNow);
      final got = (await store.loadNotebook(result.notebookId))!.pages.single;
      expect(got.id, 'pg_1');
      expect(got.title, 'Forces');
      expect(got.color, const Color(0xFF2F6FED));
      expect(got.paper, Paper.grid);
      expect(got.items, hasLength(1));
      expect(got.spellIgnore, ['Kirchhoff']);
    });
  });

  group('the same notebook again', () {
    Future<MemoryBoardStore> withPages(List<String> pageIds, {String title = 'Physics'}) async {
      final store = MemoryBoardStore();
      for (final p in pageIds) {
        await store.savePage('nb_same', BoardPage(id: p, items: [
          TextItem(id: 't_$p', x: 0, y: 0, z: 1, createdAt: testNow, wrap: 200, text: '$title $p', color: const Color(0xFF1E1C19)),
        ]));
      }
      await store.saveNotebook(Notebook(id: 'nb_same', title: title, folderPath: const ['From'], createdAt: testNow, updatedAt: testNow, pageIds: pageIds));
      return store;
    }

    test('a notebook already here: keep both gives the copy a new id', () async {
      final store = await withPages(['pg_1']);
      final bytes = await exportBoardFile(store, 'nb_same');
      final copy = await importBoardFile(store, bytes, folder: const [], now: testNow);
      expect(copy.notebookId, isNot('nb_same'));
      expect((await store.listNotebookIds()).toSet(), {'nb_same', copy.notebookId});
      expect(boardFileNotebook(bytes).id, 'nb_same');
    });

    test('replace: the file’s pages, files and flashcard progress, in the notebook’s place', () async {
      final file = await withPages(['pg_1', 'pg_2'], title: 'Physics (backup)');
      await file.saveStudy('nb_same', {'version': 1, 'cards': <String, dynamic>{}});
      await file.saveAsset('nb_same', 'kept.png', Uint8List.fromList([1, 2]));
      final bytes = await exportBoardFile(file, 'nb_same');

      final store = await withPages(['pg_1', 'pg_3']);
      await store.saveAsset('nb_same', 'old.png', Uint8List.fromList([3]));
      await store.saveStudy('nb_same', {'version': 1, 'cards': {'fc_old': <String, dynamic>{}}});
      final result = await importBoardFile(store, bytes, folder: const ['School'], now: testNow, replace: 'nb_same', pinned: true, saveTo: 'device');
      expect(result.notebookId, 'nb_same');
      expect(await store.listNotebookIds(), ['nb_same']);
      final after = (await store.loadNotebook('nb_same'))!;
      expect(after.notebook.title, 'Physics (backup)');
      expect(after.notebook.folderPath, ['School']);
      expect(after.notebook.pinned, isTrue);
      // Still saved where it was (on this tablet only, here).
      expect(after.notebook.saveTo, 'device');
      expect([for (final p in after.pages) (p.items.single as TextItem).text], ['Physics (backup) pg_1', 'Physics (backup) pg_2']);
      expect(await store.listAssets('nb_same'), ['kept.png']);
      expect(((await store.loadStudy('nb_same'))?['cards'] as Map?)?.keys ?? const [], isNot(contains('fc_old')));
    });

    test('replace keeps the notebook’s version history', () async {
      final bytes = await exportBoardFile(await withPages(['pg_1'], title: 'Backup'), 'nb_same');
      final store = await withPages(['pg_1', 'pg_3']);
      final version = Uint8List.fromList(utf8.encode(store.pages['nb_same']!['pg_3']!));
      store.versions['nb_same'] = {'pg_3': {'1000-edit.json': version}};

      await importBoardFile(store, bytes, folder: const [], now: testNow, replace: 'nb_same');
      expect(store.versions['nb_same']!['pg_3']!['1000-edit.json'], version);
      expect(store.pages.keys, ['nb_same'], reason: 'nothing left under the staging id');
    });

    test('replace: a failure part way leaves the notebook as it was', () async {
      final file = await withPages(['pg_1', 'pg_2'], title: 'Backup');
      await file.saveAsset('nb_same', 'big.png', Uint8List.fromList([1, 2]));
      final bytes = await exportBoardFile(file, 'nb_same');
      final store = _FailingAssets();
      for (final p in ['pg_1', 'pg_3']) {
        await store.savePage('nb_same', BoardPage(id: p, items: [
          TextItem(id: 't_$p', x: 0, y: 0, z: 1, createdAt: testNow, wrap: 200, text: 'Physics $p', color: const Color(0xFF1E1C19)),
        ]));
      }
      await store.saveNotebook(Notebook(id: 'nb_same', title: 'Physics', createdAt: testNow, updatedAt: testNow, pageIds: ['pg_1', 'pg_3']));
      store.versions['nb_same'] = {'pg_3': {'1000-edit.json': Uint8List.fromList([7])}};

      await expectLater(
        importBoardFile(store, bytes, folder: const [], now: testNow, replace: 'nb_same'),
        throwsA(isA<FileSystemException>()),
      );
      final after = (await store.loadNotebook('nb_same'))!;
      expect(after.notebook.title, 'Physics');
      expect([for (final p in after.pages) (p.items.single as TextItem).text], ['Physics pg_1', 'Physics pg_3']);
      expect(store.versions['nb_same']!['pg_3'], isNotEmpty);
      expect(store.pages.keys, ['nb_same'], reason: 'the half-written replacement is gone');
    });

    group('on the disk', () {
      late Directory dir;
      late FileBoardStore store;

      setUp(() async {
        dir = await Directory.systemTemp.createTemp('endless_replace');
        store = FileBoardStore(dir);
      });
      tearDown(() => dir.delete(recursive: true));

      Directory folder(String name) => Directory('${dir.path}/notebooks/$name');

      test('replace swaps the package in and leaves nothing behind', () async {
        final bytes = await exportBoardFile(await withPages(['pg_1', 'pg_2'], title: 'Backup'), 'nb_same');
        await store.savePage('nb_same', BoardPage(id: 'pg_9'));
        await store.saveNotebook(Notebook(id: 'nb_same', title: 'Physics', createdAt: testNow, updatedAt: testNow, pageIds: ['pg_9']));
        await store.saveVersion('nb_same', 'pg_9', '1000-edit.json', Uint8List.fromList([7]));

        await importBoardFile(store, bytes, folder: const [], now: testNow, replace: 'nb_same');
        expect(await store.listNotebookIds(), ['nb_same']);
        expect((await store.loadNotebook('nb_same'))!.notebook.title, 'Backup');
        expect([for (final e in folder('').listSync()) e.uri.pathSegments.where((s) => s.isNotEmpty).last], ['nb_same.board']);
        expect(File('${folder('nb_same.board').path}/pages/pg_9.json').existsSync(), isFalse);
        expect(await store.listVersions('nb_same', 'pg_9'), ['1000-edit.json']);
      });

      test('a crash between the renames: still listed, and put back at the next start', () async {
        await store.savePage('nb_same', BoardPage(id: 'pg_1'));
        await store.saveNotebook(Notebook(id: 'nb_same', title: 'Physics', createdAt: testNow, updatedAt: testNow, pageIds: ['pg_1']));
        await store.savePage(BoardStore.stagingId('nb_same'), BoardPage(id: 'pg_2'));
        folder('nb_same.board').renameSync(folder('nb_same.board.old').path);

        expect(await store.listNotebookIds(), ['nb_same'], reason: 'sync mustn’t take it for deleted here');
        await store.recoverReplaces();
        expect((await store.loadNotebook('nb_same'))!.notebook.title, 'Physics');
        expect(folder('nb_same.board.old').existsSync(), isFalse);
        expect(folder('nb_same.board.import').existsSync(), isFalse);
      });

      test('a crash after the swap: the old package is removed at the next start', () async {
        await store.saveNotebook(Notebook(id: 'nb_same', title: 'New', createdAt: testNow, updatedAt: testNow, pageIds: const []));
        folder('nb_same.board.old').createSync(recursive: true);
        expect(await store.listNotebookIds(), ['nb_same']);
        await store.recoverReplaces();
        expect(folder('nb_same.board.old').existsSync(), isFalse);
        expect((await store.loadNotebook('nb_same'))!.notebook.title, 'New');
      });
    });

    test('a damaged file changes nothing', () async {
      final store = await withPages(['pg_1']);
      final bad = ZipEncoder().encodeBytes(Archive()
        ..addFile(ArchiveFile.bytes('notebook.json', utf8.encode(encodeNotebook((await store.loadNotebook('nb_same'))!.notebook))))
        ..addFile(ArchiveFile.bytes('lock.json', utf8.encode('{nope'))));
      await expectLater(
        importBoardFile(store, Uint8List.fromList(bad), folder: const [], now: testNow, replace: 'nb_same'),
        throwsA(isA<ImportProblem>()),
      );
      expect((await store.loadNotebook('nb_same'))!.pages.single.items, hasLength(1));
    });
  });
}

/// A store whose disk fills up when a file is added.
class _FailingAssets extends MemoryBoardStore {
  @override
  Future<void> saveAsset(String notebookId, String name, Uint8List bytes) async =>
      throw const FileSystemException('No space left on device');
}

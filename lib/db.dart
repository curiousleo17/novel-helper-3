import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'core/ai_client.dart';

/// 本地存储。所有操作即时写入 SQLite，关掉重开不丢。
const String _messagesSql = '''CREATE TABLE IF NOT EXISTS messages(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          book_id INTEGER NOT NULL, role TEXT NOT NULL,
          content TEXT NOT NULL, meta TEXT NOT NULL DEFAULT '',
          created INTEGER NOT NULL)''';

class Db {
  Db._();
  static final Db I = Db._();

  Database? _db;

  Future<Database> get db async {
    _db ??= await _open();
    return _db!;
  }

  Future<Database> _open() async {
    final dir = await getDatabasesPath();
    return openDatabase(
      p.join(dir, 'novel_helper.db'),
      version: 2,
      onCreate: (d, v) async {
        await d.execute('''CREATE TABLE ais(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL, format TEXT NOT NULL,
          base_url TEXT NOT NULL, api_key TEXT NOT NULL, model TEXT NOT NULL,
          is_default INTEGER NOT NULL DEFAULT 0)''');
        await d.execute('CREATE TABLE settings(k TEXT PRIMARY KEY, v TEXT NOT NULL)');
        await d.execute('''CREATE TABLE books(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          title TEXT NOT NULL, checkpoint TEXT NOT NULL DEFAULT '',
          created INTEGER NOT NULL)''');
        await d.execute('''CREATE TABLE entries(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          book_id INTEGER NOT NULL, kind TEXT NOT NULL,
          content TEXT NOT NULL, created INTEGER NOT NULL)''');
        await d.execute('''CREATE TABLE chapters(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          book_id INTEGER NOT NULL, idx INTEGER NOT NULL,
          title TEXT NOT NULL DEFAULT '',
          summary TEXT NOT NULL DEFAULT '',
          selected TEXT NOT NULL DEFAULT '',
          step INTEGER NOT NULL DEFAULT 1,
          plan TEXT NOT NULL DEFAULT '',
          first_half TEXT NOT NULL DEFAULT '',
          second_half TEXT NOT NULL DEFAULT '',
          body TEXT NOT NULL DEFAULT '',
          accepted INTEGER NOT NULL DEFAULT 0)''');
        await d.execute(_messagesSql);
      },
      onUpgrade: (d, oldV, newV) async {
        if (oldV < 2) await d.execute(_messagesSql);
      },
    );
  }

  // ---------- AI 接口 ----------
  Future<List<Map<String, Object?>>> ais() async {
    final d = await db;
    return d.query('ais', orderBy: 'id');
  }

  Future<int> saveAi(Map<String, Object?> m) async {
    final d = await db;
    final id = m['id'] as int?;
    final vals = Map<String, Object?>.from(m)..remove('id');
    if (id == null) {
      final n = Sqflite.firstIntValue(await d.rawQuery('SELECT COUNT(*) FROM ais')) ?? 0;
      vals['is_default'] = n == 0 ? 1 : 0;
      return d.insert('ais', vals);
    }
    await d.update('ais', vals, where: 'id=?', whereArgs: [id]);
    return id;
  }

  Future<void> deleteAi(int id) async {
    final d = await db;
    await d.delete('ais', where: 'id=?', whereArgs: [id]);
    final rest = await d.query('ais', orderBy: 'id');
    if (rest.isNotEmpty && !rest.any((e) => e['is_default'] == 1)) {
      await d.update('ais', {'is_default': 1}, where: 'id=?', whereArgs: [rest.first['id']]);
    }
  }

  Future<void> setDefaultAi(int id) async {
    final d = await db;
    await d.update('ais', {'is_default': 0});
    await d.update('ais', {'is_default': 1}, where: 'id=?', whereArgs: [id]);
  }

  Future<AiConfig?> defaultAi() async {
    final rows = await ais();
    if (rows.isEmpty) return null;
    final r = rows.firstWhere((e) => e['is_default'] == 1, orElse: () => rows.first);
    return aiFromRow(r);
  }

  static AiConfig aiFromRow(Map<String, Object?> r) => AiConfig(
        name: '${r['name']}',
        format: '${r['format']}',
        baseUrl: '${r['base_url']}',
        apiKey: '${r['api_key']}',
        model: '${r['model']}',
      );

  // ---------- 设置 ----------
  Future<String?> getSetting(String k) async {
    final d = await db;
    final r = await d.query('settings', where: 'k=?', whereArgs: [k]);
    return r.isEmpty ? null : r.first['v'] as String;
  }

  Future<void> setSetting(String k, String v) async {
    final d = await db;
    await d.insert('settings', {'k': k, 'v': v}, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  // ---------- 书 ----------
  Future<List<Map<String, Object?>>> books() async {
    final d = await db;
    return d.query('books', orderBy: 'id');
  }

  Future<Map<String, Object?>> book(int id) async {
    final d = await db;
    final r = await d.query('books', where: 'id=?', whereArgs: [id]);
    if (r.isEmpty) throw StateError('这本书已不存在');
    return Map<String, Object?>.from(r.first);
  }

  Future<int> addBook(String title) async {
    final d = await db;
    return d.insert('books', {'title': title, 'checkpoint': '', 'created': DateTime.now().millisecondsSinceEpoch});
  }

  Future<void> renameBook(int id, String title) async {
    final d = await db;
    await d.update('books', {'title': title}, where: 'id=?', whereArgs: [id]);
  }

  Future<void> setCheckpoint(int id, String text) async {
    final d = await db;
    await d.update('books', {'checkpoint': text}, where: 'id=?', whereArgs: [id]);
  }

  Future<void> deleteBook(int id) async {
    final d = await db;
    await d.transaction((t) async {
      await t.delete('entries', where: 'book_id=?', whereArgs: [id]);
      await t.delete('chapters', where: 'book_id=?', whereArgs: [id]);
      await t.delete('messages', where: 'book_id=?', whereArgs: [id]);
      await t.delete('books', where: 'id=?', whereArgs: [id]);
    });
  }

  // ---------- 设定条目 ----------
  Future<List<Map<String, Object?>>> entries(int bookId, [String? kind]) async {
    final d = await db;
    if (kind == null) {
      return d.query('entries', where: 'book_id=?', whereArgs: [bookId], orderBy: 'id');
    }
    return d.query('entries', where: 'book_id=? AND kind=?', whereArgs: [bookId, kind], orderBy: 'id');
  }

  Future<void> saveEntry({int? id, required int bookId, required String kind, required String content}) async {
    final d = await db;
    if (id == null) {
      await d.insert('entries', {
        'book_id': bookId,
        'kind': kind,
        'content': content,
        'created': DateTime.now().millisecondsSinceEpoch,
      });
    } else {
      await d.update('entries', {'content': content}, where: 'id=?', whereArgs: [id]);
    }
  }

  Future<void> deleteEntry(int id) async {
    final d = await db;
    await d.delete('entries', where: 'id=?', whereArgs: [id]);
  }

  // ---------- 章节 ----------
  Future<List<Map<String, Object?>>> chapters(int bookId) async {
    final d = await db;
    return d.query('chapters', where: 'book_id=?', whereArgs: [bookId], orderBy: 'idx');
  }

  Future<Map<String, Object?>> chapter(int id) async {
    final d = await db;
    final r = await d.query('chapters', where: 'id=?', whereArgs: [id]);
    if (r.isEmpty) throw StateError('这一章已不存在');
    return Map<String, Object?>.from(r.first);
  }

  Future<int> addChapter(int bookId, String title) async {
    final d = await db;
    final mx = Sqflite.firstIntValue(
            await d.rawQuery('SELECT MAX(idx) FROM chapters WHERE book_id=?', [bookId])) ??
        0;
    return d.insert('chapters', {'book_id': bookId, 'idx': mx + 1, 'title': title});
  }

  Future<void> updateChapter(int id, Map<String, Object?> vals) async {
    final d = await db;
    await d.update('chapters', vals, where: 'id=?', whereArgs: [id]);
  }

  Future<void> deleteChapter(int id) async {
    final d = await db;
    await d.delete('chapters', where: 'id=?', whereArgs: [id]);
  }

  /// 本章之前最近一个已接受章节的正文（用于取「上一章结尾」）。
  Future<String?> prevAcceptedBody(int bookId, int idx) async {
    final d = await db;
    final r = await d.query('chapters',
        where: 'book_id=? AND idx<? AND accepted=1', whereArgs: [bookId, idx], orderBy: 'idx DESC', limit: 1);
    return r.isEmpty ? null : r.first['body'] as String;
  }

  // ---------- 聊天消息 ----------
  Future<List<Map<String, Object?>>> messages(int bookId) async {
    final d = await db;
    return d.query('messages', where: 'book_id=?', whereArgs: [bookId], orderBy: 'id');
  }

  Future<int> addMessage(int bookId, String role, String content, String meta) async {
    final d = await db;
    return d.insert('messages', {
      'book_id': bookId,
      'role': role,
      'content': content,
      'meta': meta,
      'created': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<void> updateMessageMeta(int id, String meta) async {
    final d = await db;
    await d.update('messages', {'meta': meta}, where: 'id=?', whereArgs: [id]);
  }

  Future<void> deleteMessage(int id) async {
    final d = await db;
    await d.delete('messages', where: 'id=?', whereArgs: [id]);
  }

  Future<void> clearMessages(int bookId) async {
    final d = await db;
    await d.delete('messages', where: 'book_id=?', whereArgs: [bookId]);
  }

  // ---------- 设定条目（返回新 id） ----------
  Future<int> addEntry(int bookId, String kind, String content) async {
    final d = await db;
    return d.insert('entries', {
      'book_id': bookId,
      'kind': kind,
      'content': content,
      'created': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<void> setEntryContent(int id, String content) async {
    final d = await db;
    await d.update('entries', {'content': content}, where: 'id=?', whereArgs: [id]);
  }

  // ---------- 聊天写作的章节 ----------
  Future<int> maxChapterIdx(int bookId) async {
    final d = await db;
    return Sqflite.firstIntValue(
            await d.rawQuery('SELECT MAX(idx) FROM chapters WHERE book_id=?', [bookId])) ??
        0;
  }

  /// 最近一章（有正文的，不管是草稿还是已存档）。
  Future<Map<String, Object?>?> latestChapter(int bookId) async {
    final d = await db;
    final r = await d.query('chapters',
        where: "book_id=? AND body<>''", whereArgs: [bookId], orderBy: 'idx DESC', limit: 1);
    return r.isEmpty ? null : Map<String, Object?>.from(r.first);
  }

  /// 待确认的草稿（有正文、还没存档的最近一章）。
  Future<Map<String, Object?>?> pendingChapter(int bookId) async {
    final d = await db;
    final r = await d.query('chapters',
        where: "book_id=? AND accepted=0 AND body<>''", whereArgs: [bookId], orderBy: 'idx DESC', limit: 1);
    return r.isEmpty ? null : Map<String, Object?>.from(r.first);
  }

  /// 比 idx 小的最近一章的正文（取「再前一章的结尾」）。
  Future<String?> bodyBefore(int bookId, int idx) async {
    final d = await db;
    final r = await d.query('chapters',
        where: "book_id=? AND idx<? AND body<>''", whereArgs: [bookId, idx], orderBy: 'idx DESC', limit: 1);
    return r.isEmpty ? null : r.first['body'] as String;
  }

  /// 写入某章正文（没有就新建）。返回撤销所需的旧信息。
  Future<Map<String, Object?>> upsertChapterBody(int bookId, int idx, String title, String body,
      {required bool accepted}) async {
    final d = await db;
    final r = await d.query('chapters', where: 'book_id=? AND idx=?', whereArgs: [bookId, idx], limit: 1);
    if (r.isEmpty) {
      final id = await d.insert('chapters', {
        'book_id': bookId,
        'idx': idx,
        'title': title,
        'body': body,
        'accepted': accepted ? 1 : 0,
        'step': 7,
      });
      return {'id': id, 'idx': idx, 'title': title, 'created': true};
    }
    final row = r.first;
    final id = row['id'] as int;
    await d.update('chapters', {
      'title': title.isEmpty ? row['title'] : title,
      'body': body,
      'accepted': accepted ? 1 : 0,
      'step': 7,
    }, where: 'id=?', whereArgs: [id]);
    return {
      'id': id,
      'idx': idx,
      'title': title.isEmpty ? '${row['title']}' : title,
      'created': false,
      'oldBody': '${row['body']}',
      'oldTitle': '${row['title']}',
      'oldAccepted': row['accepted'],
    };
  }

  Future<void> setChapterAccepted(int id, bool v) async {
    final d = await db;
    await d.update('chapters', {'accepted': v ? 1 : 0}, where: 'id=?', whereArgs: [id]);
  }
}

import 'dart:convert';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../models/protocol.dart';

/// Cache-first persistence contract for `<30ms` instant account switching.
///
/// Enforces strict per-`account_id` isolation across cached messages, unsent drafts,
/// and workspace file snapshots so state never leaks between pinned accounts.
abstract class LocalCacheStore {
  Future<void> initialize();

  Future<List<AccountNodeSummary>> loadAccounts();

  Future<void> upsertAccount(AccountNodeSummary account);

  Future<void> upsertAccounts(List<AccountNodeSummary> accounts);

  /// Returns cached messages for [accountId] ordered monotonically by `seq ASC`.
  Future<List<ChatMessage>> loadMessages(String accountId, {int limit = 200});

  Future<void> upsertMessage(ChatMessage message);

  Future<int> getLastSeq(String accountId);

  /// Loads the unsent chat draft strictly scoped to [accountId].
  Future<String> loadDraft(String accountId);

  /// Saves an unsent chat draft strictly scoped to [accountId].
  Future<void> saveDraft(String accountId, String draft);

  Future<void> clearDraft(String accountId);

  Future<List<FileEntry>> loadFileSnapshot(String accountId);

  Future<void> saveFileSnapshot(String accountId, List<FileEntry> files);

  /// Loads a persisted app-wide key-value setting (e.g. `hub_connection_config`).
  Future<String?> loadSetting(String key);

  /// Persists an app-wide key-value setting.
  Future<void> saveSetting(String key, String value);

  Future<void> close();
}

void _assertValidScope(String accountId) {
  final String trimmed = accountId.trim();
  if (trimmed.isEmpty || trimmed == '*') {
    throw ArgumentError.value(
      accountId,
      'accountId',
      'Cache operations require a concrete non-wildcard account_id',
    );
  }
}

/// Production SQLite cache-first store backed by `sqflite`.
class SqliteLocalCacheDb implements LocalCacheStore {
  SqliteLocalCacheDb({this.databaseName = 'mobile_hub_cache.db'});

  final String databaseName;
  Database? _db;

  Future<Database> _ensureDb() async {
    final Database? existing = _db;
    if (existing != null && existing.isOpen) {
      return existing;
    }
    await initialize();
    return _db!;
  }

  @override
  Future<void> initialize() async {
    if (_db != null && _db!.isOpen) {
      return;
    }
    final String dbRoot = await getDatabasesPath();
    final String dbPath = p.join(dbRoot, databaseName);
    _db = await openDatabase(
      dbPath,
      version: 1,
      onCreate: (Database db, int version) async {
        await db.execute('''
          CREATE TABLE accounts (
            account_id TEXT PRIMARY KEY,
            node_id TEXT UNIQUE NOT NULL,
            json TEXT NOT NULL,
            updated_ms INTEGER NOT NULL
          )
        ''');
        await db.execute('''
          CREATE TABLE messages (
            id TEXT PRIMARY KEY,
            account_id TEXT NOT NULL,
            seq INTEGER NOT NULL,
            timestamp_ms INTEGER NOT NULL,
            json TEXT NOT NULL
          )
        ''');
        await db.execute('''
          CREATE INDEX idx_messages_account_seq
          ON messages(account_id, seq ASC, timestamp_ms ASC)
        ''');
        await db.execute('''
          CREATE TABLE drafts (
            account_id TEXT PRIMARY KEY,
            content TEXT NOT NULL,
            updated_ms INTEGER NOT NULL
          )
        ''');
        await db.execute('''
          CREATE TABLE file_snapshots (
            account_id TEXT PRIMARY KEY,
            json TEXT NOT NULL,
            updated_ms INTEGER NOT NULL
          )
        ''');
        await db.execute('''
          CREATE TABLE IF NOT EXISTS app_settings (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL,
            updated_ms INTEGER NOT NULL
          )
        ''');
      },
      onOpen: (Database db) async {
        await db.execute('''
          CREATE TABLE IF NOT EXISTS app_settings (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL,
            updated_ms INTEGER NOT NULL
          )
        ''');
      },
    );
  }

  @override
  Future<List<AccountNodeSummary>> loadAccounts() async {
    final Database db = await _ensureDb();
    final List<Map<String, Object?>> rows = await db.query(
      'accounts',
      orderBy: 'updated_ms ASC',
    );
    return rows.map((Map<String, Object?> row) {
      final Object? decoded = jsonDecode(row['json'].toString());
      return AccountNodeSummary.fromJson(
        Map<String, dynamic>.from(decoded as Map<dynamic, dynamic>),
      );
    }).toList();
  }

  @override
  Future<void> upsertAccount(AccountNodeSummary account) async {
    _assertValidScope(account.accountId);
    final Database db = await _ensureDb();
    await db.insert(
      'accounts',
      <String, Object?>{
        'account_id': account.accountId,
        'node_id': account.nodeId,
        'json': jsonEncode(account.toJson()),
        'updated_ms': nowUtcMs(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  @override
  Future<void> upsertAccounts(List<AccountNodeSummary> accounts) async {
    final Database db = await _ensureDb();
    final Batch batch = db.batch();
    final int ts = nowUtcMs();
    for (final AccountNodeSummary account in accounts) {
      _assertValidScope(account.accountId);
      batch.insert(
        'accounts',
        <String, Object?>{
          'account_id': account.accountId,
          'node_id': account.nodeId,
          'json': jsonEncode(account.toJson()),
          'updated_ms': ts,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    await batch.commit(noResult: true);
  }

  @override
  Future<List<ChatMessage>> loadMessages(
    String accountId, {
    int limit = 200,
  }) async {
    _assertValidScope(accountId);
    final Database db = await _ensureDb();
    final List<Map<String, Object?>> rows = await db.query(
      'messages',
      where: 'account_id = ?',
      whereArgs: <Object?>[accountId],
      orderBy: 'seq ASC, timestamp_ms ASC',
      limit: limit,
    );
    return rows.map((Map<String, Object?> row) {
      final Object? decoded = jsonDecode(row['json'].toString());
      return ChatMessage.fromJson(
        Map<String, dynamic>.from(decoded as Map<dynamic, dynamic>),
      );
    }).toList();
  }

  @override
  Future<void> upsertMessage(ChatMessage message) async {
    _assertValidScope(message.accountId);
    final Database db = await _ensureDb();
    await db.insert(
      'messages',
      <String, Object?>{
        'id': message.id,
        'account_id': message.accountId,
        'seq': message.seq,
        'timestamp_ms': message.timestampMs,
        'json': jsonEncode(message.toJson()),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  @override
  Future<int> getLastSeq(String accountId) async {
    _assertValidScope(accountId);
    final Database db = await _ensureDb();
    final List<Map<String, Object?>> rows = await db.rawQuery(
      'SELECT COALESCE(MAX(seq), 0) AS max_seq FROM messages WHERE account_id = ?',
      <Object?>[accountId],
    );
    if (rows.isEmpty) {
      return 0;
    }
    final Object? raw = rows.first['max_seq'];
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return 0;
  }

  @override
  Future<String> loadDraft(String accountId) async {
    _assertValidScope(accountId);
    final Database db = await _ensureDb();
    final List<Map<String, Object?>> rows = await db.query(
      'drafts',
      columns: <String>['content'],
      where: 'account_id = ?',
      whereArgs: <Object?>[accountId],
      limit: 1,
    );
    if (rows.isEmpty) {
      return '';
    }
    return (rows.first['content'] ?? '').toString();
  }

  @override
  Future<void> saveDraft(String accountId, String draft) async {
    _assertValidScope(accountId);
    final Database db = await _ensureDb();
    await db.insert(
      'drafts',
      <String, Object?>{
        'account_id': accountId,
        'content': draft,
        'updated_ms': nowUtcMs(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  @override
  Future<void> clearDraft(String accountId) async {
    _assertValidScope(accountId);
    final Database db = await _ensureDb();
    await db.delete(
      'drafts',
      where: 'account_id = ?',
      whereArgs: <Object?>[accountId],
    );
  }

  @override
  Future<List<FileEntry>> loadFileSnapshot(String accountId) async {
    _assertValidScope(accountId);
    final Database db = await _ensureDb();
    final List<Map<String, Object?>> rows = await db.query(
      'file_snapshots',
      columns: <String>['json'],
      where: 'account_id = ?',
      whereArgs: <Object?>[accountId],
      limit: 1,
    );
    if (rows.isEmpty) {
      return <FileEntry>[];
    }
    final Object? decoded = jsonDecode(rows.first['json'].toString());
    if (decoded is! List<dynamic>) {
      return <FileEntry>[];
    }
    return decoded
        .whereType<Map<dynamic, dynamic>>()
        .map(
          (Map<dynamic, dynamic> item) =>
              FileEntry.fromJson(Map<String, dynamic>.from(item)),
        )
        .toList();
  }

  @override
  Future<void> saveFileSnapshot(String accountId, List<FileEntry> files) async {
    _assertValidScope(accountId);
    final Database db = await _ensureDb();
    await db.insert(
      'file_snapshots',
      <String, Object?>{
        'account_id': accountId,
        'json': jsonEncode(
          files.map((FileEntry entry) => entry.toJson()).toList(),
        ),
        'updated_ms': nowUtcMs(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  @override
  Future<String?> loadSetting(String key) async {
    final String cleanedKey = key.trim();
    if (cleanedKey.isEmpty) {
      return null;
    }
    final Database db = await _ensureDb();
    final List<Map<String, Object?>> rows = await db.query(
      'app_settings',
      columns: <String>['value'],
      where: 'key = ?',
      whereArgs: <Object?>[cleanedKey],
      limit: 1,
    );
    if (rows.isEmpty) {
      return null;
    }
    return rows.first['value']?.toString();
  }

  @override
  Future<void> saveSetting(String key, String value) async {
    final String cleanedKey = key.trim();
    if (cleanedKey.isEmpty) {
      throw ArgumentError.value(key, 'key', 'Setting key must be non-empty');
    }
    final Database db = await _ensureDb();
    await db.insert(
      'app_settings',
      <String, Object?>{
        'key': cleanedKey,
        'value': value,
        'updated_ms': nowUtcMs(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  @override
  Future<void> close() async {
    final Database? existing = _db;
    _db = null;
    if (existing != null && existing.isOpen) {
      await existing.close();
    }
  }
}

/// Pure-Dart in-memory test driver implementing [LocalCacheStore] with identical
/// per-account isolation and monotonic `seq` ordering semantics.
class InMemoryLocalCacheDb implements LocalCacheStore {
  final Map<String, AccountNodeSummary> _accounts =
      <String, AccountNodeSummary>{};
  final Map<String, Map<String, ChatMessage>> _messagesByAccount =
      <String, Map<String, ChatMessage>>{};
  final Map<String, String> _drafts = <String, String>{};
  final Map<String, List<FileEntry>> _fileSnapshots =
      <String, List<FileEntry>>{};
  final Map<String, String> _settings = <String, String>{};
  bool _initialized = false;

  bool get isInitialized => _initialized;

  @override
  Future<void> initialize() async {
    _initialized = true;
  }

  @override
  Future<List<AccountNodeSummary>> loadAccounts() async {
    return _accounts.values.toList(growable: false);
  }

  @override
  Future<void> upsertAccount(AccountNodeSummary account) async {
    _assertValidScope(account.accountId);
    _accounts[account.accountId] = account;
  }

  @override
  Future<void> upsertAccounts(List<AccountNodeSummary> accounts) async {
    for (final AccountNodeSummary account in accounts) {
      await upsertAccount(account);
    }
  }

  @override
  Future<List<ChatMessage>> loadMessages(
    String accountId, {
    int limit = 200,
  }) async {
    _assertValidScope(accountId);
    final Map<String, ChatMessage>? bucket = _messagesByAccount[accountId];
    if (bucket == null || bucket.isEmpty) {
      return <ChatMessage>[];
    }
    final List<ChatMessage> list = bucket.values.toList()
      ..sort((ChatMessage a, ChatMessage b) {
        final int bySeq = a.seq.compareTo(b.seq);
        if (bySeq != 0) return bySeq;
        return a.timestampMs.compareTo(b.timestampMs);
      });
    if (list.length > limit) {
      return list.sublist(list.length - limit);
    }
    return list;
  }

  @override
  Future<void> upsertMessage(ChatMessage message) async {
    _assertValidScope(message.accountId);
    final Map<String, ChatMessage> bucket = _messagesByAccount.putIfAbsent(
      message.accountId,
      () => <String, ChatMessage>{},
    );
    bucket[message.id] = message;
  }

  @override
  Future<int> getLastSeq(String accountId) async {
    _assertValidScope(accountId);
    final Map<String, ChatMessage>? bucket = _messagesByAccount[accountId];
    if (bucket == null || bucket.isEmpty) {
      return 0;
    }
    int maxSeq = 0;
    for (final ChatMessage msg in bucket.values) {
      if (msg.seq > maxSeq) {
        maxSeq = msg.seq;
      }
    }
    return maxSeq;
  }

  @override
  Future<String> loadDraft(String accountId) async {
    _assertValidScope(accountId);
    return _drafts[accountId] ?? '';
  }

  @override
  Future<void> saveDraft(String accountId, String draft) async {
    _assertValidScope(accountId);
    _drafts[accountId] = draft;
  }

  @override
  Future<void> clearDraft(String accountId) async {
    _assertValidScope(accountId);
    _drafts.remove(accountId);
  }

  @override
  Future<List<FileEntry>> loadFileSnapshot(String accountId) async {
    _assertValidScope(accountId);
    final List<FileEntry>? entries = _fileSnapshots[accountId];
    if (entries == null) {
      return <FileEntry>[];
    }
    return List<FileEntry>.from(entries);
  }

  @override
  Future<void> saveFileSnapshot(String accountId, List<FileEntry> files) async {
    _assertValidScope(accountId);
    _fileSnapshots[accountId] = List<FileEntry>.from(files);
  }

  @override
  Future<String?> loadSetting(String key) async {
    final String cleanedKey = key.trim();
    if (cleanedKey.isEmpty) {
      return null;
    }
    return _settings[cleanedKey];
  }

  @override
  Future<void> saveSetting(String key, String value) async {
    final String cleanedKey = key.trim();
    if (cleanedKey.isEmpty) {
      throw ArgumentError.value(key, 'key', 'Setting key must be non-empty');
    }
    _settings[cleanedKey] = value;
  }

  @override
  Future<void> close() async {
    _initialized = false;
  }
}

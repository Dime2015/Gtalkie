import Foundation
import NaturalLanguage
import SQLite3

private let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

actor SQLiteDB {
    static let shared = SQLiteDB()

    nonisolated(unsafe) private var db: OpaquePointer?
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dbURL = docs.appendingPathComponent("gtalkie_v1.sqlite")
        var handle: OpaquePointer?
        if sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK {
            db = handle
            Self.exec(handle, "PRAGMA journal_mode = WAL;")
            Self.exec(handle, "PRAGMA foreign_keys = ON;")
            Self.createSchema(handle)
        }
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private static func exec(_ db: OpaquePointer?, _ sql: String) {
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            if let errMsg {
                print("[SQLiteDB] SQL error: \(String(cString: errMsg))")
                sqlite3_free(errMsg)
            }
        }
    }

    private func stepDone(_ stmt: OpaquePointer?, label: String) {
        let rc = sqlite3_step(stmt)
        if rc != SQLITE_DONE, let db {
            print("[SQLiteDB] \(label) failed (\(rc)): \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    private func inTransaction(_ body: () -> Void) {
        Self.exec(db, "BEGIN IMMEDIATE;")
        body()
        Self.exec(db, "COMMIT;")
    }

    private static func createSchema(_ db: OpaquePointer?) {
        let schema = """
        CREATE TABLE IF NOT EXISTS conversation_folders (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            created_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS conversations (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            pinned_notebook_ids TEXT NOT NULL DEFAULT '[]',
            is_reflected INTEGER NOT NULL DEFAULT 0,
            is_pinned INTEGER NOT NULL DEFAULT 0,
            folder_id TEXT
        );

        CREATE TABLE IF NOT EXISTS messages (
            id TEXT PRIMARY KEY,
            conversation_id TEXT NOT NULL,
            role TEXT NOT NULL,
            content TEXT NOT NULL,
            thought_summary TEXT NOT NULL DEFAULT '',
            search_queries TEXT NOT NULL DEFAULT '[]',
            grounding_sources TEXT NOT NULL DEFAULT '[]',
            retrieved_snippets TEXT NOT NULL DEFAULT '[]',
            created_at REAL NOT NULL,
            model_id TEXT NOT NULL DEFAULT '',
            total_audio_duration REAL NOT NULL DEFAULT 0,
            FOREIGN KEY(conversation_id) REFERENCES conversations(id) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS idx_messages_conv ON messages(conversation_id, created_at);

        CREATE TABLE IF NOT EXISTS audio_chunks (
            message_id TEXT NOT NULL,
            chunk_index INTEGER NOT NULL,
            text TEXT NOT NULL,
            paragraph_index INTEGER NOT NULL,
            file_path TEXT NOT NULL,
            duration REAL NOT NULL,
            voice_name TEXT NOT NULL,
            tts_model_id TEXT NOT NULL,
            created_at REAL NOT NULL,
            PRIMARY KEY(message_id, chunk_index)
        );

        CREATE TABLE IF NOT EXISTS kv_store (
            key TEXT PRIMARY KEY,
            value_json TEXT NOT NULL,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS memory_revisions (
            id TEXT PRIMARY KEY,
            created_at REAL NOT NULL,
            conversation_id TEXT,
            summary_note TEXT NOT NULL,
            diff_json TEXT NOT NULL,
            previous_profile_json TEXT NOT NULL,
            new_profile_json TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS pending_diffs (
            id TEXT PRIMARY KEY,
            conversation_id TEXT NOT NULL,
            created_at REAL NOT NULL,
            diff_json TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS episodes (
            id TEXT PRIMARY KEY,
            conversation_id TEXT NOT NULL,
            title TEXT NOT NULL,
            summary TEXT NOT NULL,
            insights_json TEXT NOT NULL,
            keywords_json TEXT NOT NULL,
            embedding BLOB,
            created_at REAL NOT NULL
        );

        CREATE VIRTUAL TABLE IF NOT EXISTS episodes_fts USING fts5(
            episode_id UNINDEXED,
            title,
            summary,
            keywords,
            tokenize='unicode61'
        );

        CREATE TABLE IF NOT EXISTS notebooks (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            raw_content TEXT NOT NULL,
            is_default_pinned INTEGER NOT NULL DEFAULT 0,
            chunk_count INTEGER NOT NULL DEFAULT 0,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS notebook_chunks (
            id TEXT PRIMARY KEY,
            notebook_id TEXT NOT NULL,
            notebook_title TEXT NOT NULL,
            chunk_index INTEGER NOT NULL,
            content TEXT NOT NULL,
            embedding BLOB,
            FOREIGN KEY(notebook_id) REFERENCES notebooks(id) ON DELETE CASCADE
        );

        CREATE VIRTUAL TABLE IF NOT EXISTS notebook_chunks_fts USING fts5(
            chunk_id UNINDEXED,
            notebook_title,
            content,
            tokenize='unicode61'
        );

        CREATE TABLE IF NOT EXISTS usage_ledger (
            id TEXT PRIMARY KEY,
            created_at REAL NOT NULL,
            month_key TEXT NOT NULL,
            category TEXT NOT NULL,
            model_id TEXT NOT NULL,
            prompt_tokens INTEGER NOT NULL,
            cached_tokens INTEGER NOT NULL,
            output_tokens INTEGER NOT NULL,
            thought_tokens INTEGER NOT NULL,
            audio_output_tokens INTEGER NOT NULL,
            grounding_calls INTEGER NOT NULL,
            estimated_usd REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_usage_month ON usage_ledger(month_key, created_at);
        """
        exec(db, schema)
        // Idempotent migrations for existing installs
        sqlite3_exec(db, "ALTER TABLE conversations ADD COLUMN is_pinned INTEGER NOT NULL DEFAULT 0;", nil, nil, nil)
        sqlite3_exec(db, "ALTER TABLE conversations ADD COLUMN folder_id TEXT;", nil, nil, nil)
        sqlite3_exec(db, "ALTER TABLE conversations ADD COLUMN history_summary TEXT NOT NULL DEFAULT '';", nil, nil, nil)
        sqlite3_exec(db, "ALTER TABLE conversations ADD COLUMN summarized_message_count INTEGER NOT NULL DEFAULT 0;", nil, nil, nil)
        sqlite3_exec(db, "ALTER TABLE audio_chunks ADD COLUMN char_start INTEGER NOT NULL DEFAULT 0;", nil, nil, nil)
        sqlite3_exec(db, "ALTER TABLE audio_chunks ADD COLUMN char_end INTEGER NOT NULL DEFAULT 0;", nil, nil, nil)
        sqlite3_exec(db, "ALTER TABLE audio_chunks ADD COLUMN alignment_json TEXT NOT NULL DEFAULT '';", nil, nil, nil)
        sqlite3_exec(db, "ALTER TABLE audio_chunks ADD COLUMN is_exact_alignment INTEGER NOT NULL DEFAULT 0;", nil, nil, nil)
    }

    // MARK: - CJK + Latin Tokenization via Apple NaturalLanguage (Fixes CJK FTS5)

    private static func tokenizeForFTS(_ text: String) -> String {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var tokens: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let w = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !w.isEmpty {
                tokens.append(w)
            }
            return true
        }
        return tokens.isEmpty ? text : tokens.joined(separator: " ")
    }

    private func buildFTSQueryTokens(_ raw: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = raw
        var seen = Set<String>()
        var result: [String] = []
        tokenizer.enumerateTokens(in: raw.startIndex..<raw.endIndex) { range, _ in
            let w = String(raw[range])
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\"", with: "")
            let hasCJK = w.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
            if (hasCJK && w.count >= 1) || w.count >= 2 {
                if seen.insert(w.lowercased()).inserted {
                    result.append(w)
                }
            }
            return true
        }
        return Array(result.prefix(10))
    }

    // MARK: - Helpers

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT_DESTRUCTOR)
    }

    private func bindOptionalBlob(_ stmt: OpaquePointer?, _ index: Int32, _ floats: [Float]?) {
        guard let floats, !floats.isEmpty else {
            sqlite3_bind_null(stmt, index)
            return
        }
        floats.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(raw.count), SQLITE_TRANSIENT_DESTRUCTOR)
        }
    }

    private func readString(_ stmt: OpaquePointer?, _ index: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cStr)
    }

    private func readFloats(_ stmt: OpaquePointer?, _ index: Int32) -> [Float]? {
        guard let ptr = sqlite3_column_blob(stmt, index) else { return nil }
        let byteCount = Int(sqlite3_column_bytes(stmt, index))
        guard byteCount > 0, byteCount % MemoryLayout<Float>.size == 0 else { return nil }
        let count = byteCount / MemoryLayout<Float>.size
        let buffer = UnsafeBufferPointer(start: ptr.assumingMemoryBound(to: Float.self), count: count)
        return Array(buffer)
    }

    private func encodeJSON<T: Encodable>(_ value: T) -> String {
        guard let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    private func decodeJSON<T: Decodable>(_ type: T.Type, from str: String, fallback: T) -> T {
        guard let data = str.data(using: .utf8), let val = try? decoder.decode(type, from: data) else {
            return fallback
        }
        return val
    }

    // MARK: - Key-Value (Settings & Core Profile)

    func loadSettings() -> AppSettings {
        guard let raw = readKV("app_settings") else { return AppSettings() }
        return decodeJSON(AppSettings.self, from: raw, fallback: AppSettings())
    }

    func saveSettings(_ settings: AppSettings) {
        writeKV("app_settings", encodeJSON(settings))
    }

    func loadCoreProfile() -> CoreProfile {
        guard let raw = readKV("core_profile") else { return .defaultProfile }
        return decodeJSON(CoreProfile.self, from: raw, fallback: .defaultProfile)
    }

    func saveCoreProfile(_ profile: CoreProfile) {
        writeKV("core_profile", encodeJSON(profile))
    }

    private func readKV(_ key: String) -> String? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT value_json FROM kv_store WHERE key = ?;", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        bindText(stmt, 1, key)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return readString(stmt, 0)
        }
        return nil
    }

    private func writeKV(_ key: String, _ json: String) {
        guard let db else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(
            db,
            "INSERT INTO kv_store(key, value_json, updated_at) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET value_json = excluded.value_json, updated_at = excluded.updated_at;",
            -1, &stmt, nil
        ) == SQLITE_OK else { return }
        bindText(stmt, 1, key)
        bindText(stmt, 2, json)
        sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
        stepDone(stmt, label: "writeKV")
    }

    // MARK: - Folders, Conversations & Messages

    func listFolders() -> [ConversationFolder] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT id, name, created_at FROM conversation_folders ORDER BY created_at ASC;", -1, &stmt, nil) == SQLITE_OK else { return [] }
        var list: [ConversationFolder] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            list.append(ConversationFolder(
                id: readString(stmt, 0),
                name: readString(stmt, 1),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
            ))
        }
        return list
    }

    func upsertFolder(_ folder: ConversationFolder) {
        guard let db else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "INSERT INTO conversation_folders(id, name, created_at) VALUES (?, ?, ?) ON CONFLICT(id) DO UPDATE SET name = excluded.name;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, folder.id)
        bindText(stmt, 2, folder.name)
        sqlite3_bind_double(stmt, 3, folder.createdAt.timeIntervalSince1970)
        stepDone(stmt, label: "upsertFolder")
    }

    func deleteFolder(id: String) {
        guard let db else { return }
        inTransaction {
            var upd: OpaquePointer?
            if sqlite3_prepare_v2(db, "UPDATE conversations SET folder_id = NULL WHERE folder_id = ?;", -1, &upd, nil) == SQLITE_OK {
                bindText(upd, 1, id)
                stepDone(upd, label: "clearFolderRef")
            }
            sqlite3_finalize(upd)

            var del: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM conversation_folders WHERE id = ?;", -1, &del, nil) == SQLITE_OK {
                bindText(del, 1, id)
                stepDone(del, label: "deleteFolder")
            }
            sqlite3_finalize(del)
        }
    }

    func listConversations() -> [Conversation] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "SELECT id, title, created_at, updated_at, pinned_notebook_ids, is_reflected, is_pinned, folder_id, history_summary, summarized_message_count FROM conversations ORDER BY is_pinned DESC, updated_at DESC;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        var result: [Conversation] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let pinned = decodeJSON([String].self, from: readString(stmt, 4), fallback: [])
            let folderId = sqlite3_column_type(stmt, 7) == SQLITE_NULL ? nil : readString(stmt, 7)
            result.append(Conversation(
                id: readString(stmt, 0),
                title: readString(stmt, 1),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)),
                updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3)),
                pinnedNotebookIds: pinned,
                isReflected: sqlite3_column_int(stmt, 5) != 0,
                isPinned: sqlite3_column_int(stmt, 6) != 0,
                folderId: folderId,
                historySummary: readString(stmt, 8),
                summarizedMessageCount: Int(sqlite3_column_int(stmt, 9))
            ))
        }
        return result
    }

    func upsertConversation(_ conv: Conversation) {
        guard let db else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = """
        INSERT INTO conversations(id, title, created_at, updated_at, pinned_notebook_ids, is_reflected, is_pinned, folder_id, history_summary, summarized_message_count)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            title = excluded.title,
            updated_at = excluded.updated_at,
            pinned_notebook_ids = excluded.pinned_notebook_ids,
            is_reflected = excluded.is_reflected,
            is_pinned = excluded.is_pinned,
            folder_id = excluded.folder_id,
            history_summary = excluded.history_summary,
            summarized_message_count = excluded.summarized_message_count;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, conv.id)
        bindText(stmt, 2, conv.title)
        sqlite3_bind_double(stmt, 3, conv.createdAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 4, conv.updatedAt.timeIntervalSince1970)
        bindText(stmt, 5, encodeJSON(conv.pinnedNotebookIds))
        sqlite3_bind_int(stmt, 6, conv.isReflected ? 1 : 0)
        sqlite3_bind_int(stmt, 7, conv.isPinned ? 1 : 0)
        if let fid = conv.folderId {
            bindText(stmt, 8, fid)
        } else {
            sqlite3_bind_null(stmt, 8)
        }
        bindText(stmt, 9, conv.historySummary)
        sqlite3_bind_int(stmt, 10, Int32(conv.summarizedMessageCount))
        stepDone(stmt, label: "upsertConversation")
    }

    func updateConversationSummary(id: String, summary: String, summarizedCount: Int) {
        guard let db else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "UPDATE conversations SET history_summary = ?, summarized_message_count = ? WHERE id = ?;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, summary)
        sqlite3_bind_int(stmt, 2, Int32(summarizedCount))
        bindText(stmt, 3, id)
        stepDone(stmt, label: "updateConversationSummary")
    }

    func markConversationReflected(id: String) {
        guard let db else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "UPDATE conversations SET is_reflected = 1 WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, id)
        stepDone(stmt, label: "markConversationReflected")
    }

    func deleteConversation(id: String) {
        guard let db else { return }
        let msgs = loadMessages(conversationId: id)
        inTransaction {
            for m in msgs {
                AudioDiskCache.shared.deleteAudio(for: m.id)
                var delChunks: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM audio_chunks WHERE message_id = ?;", -1, &delChunks, nil) == SQLITE_OK {
                    bindText(delChunks, 1, m.id)
                    stepDone(delChunks, label: "deleteAudioChunksForConv")
                }
                sqlite3_finalize(delChunks)
            }
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM conversations WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
                bindText(stmt, 1, id)
                stepDone(stmt, label: "deleteConversation")
            }
            sqlite3_finalize(stmt)
        }
    }

    func loadMessages(conversationId: String) -> [ChatMessage] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = """
        SELECT id, conversation_id, role, content, thought_summary, search_queries, grounding_sources, retrieved_snippets, created_at, model_id, total_audio_duration
        FROM messages WHERE conversation_id = ? ORDER BY created_at ASC;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        bindText(stmt, 1, conversationId)
        var list: [ChatMessage] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let role = MessageRole(rawValue: readString(stmt, 2)) ?? .assistant
            list.append(ChatMessage(
                id: readString(stmt, 0),
                conversationId: readString(stmt, 1),
                role: role,
                content: readString(stmt, 3),
                thoughtSummary: readString(stmt, 4),
                searchQueries: decodeJSON([String].self, from: readString(stmt, 5), fallback: []),
                groundingSources: decodeJSON([GroundingSource].self, from: readString(stmt, 6), fallback: []),
                retrievedSnippets: decodeJSON([RetrievedContextSnippet].self, from: readString(stmt, 7), fallback: []),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8)),
                modelId: readString(stmt, 9),
                totalAudioDuration: sqlite3_column_double(stmt, 10),
                isStreaming: false
            ))
        }
        return list
    }

    func upsertMessage(_ msg: ChatMessage) {
        guard let db else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = """
        INSERT INTO messages(id, conversation_id, role, content, thought_summary, search_queries, grounding_sources, retrieved_snippets, created_at, model_id, total_audio_duration)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET
            content = excluded.content,
            thought_summary = excluded.thought_summary,
            search_queries = excluded.search_queries,
            grounding_sources = excluded.grounding_sources,
            retrieved_snippets = excluded.retrieved_snippets,
            total_audio_duration = MAX(messages.total_audio_duration, excluded.total_audio_duration);
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, msg.id)
        bindText(stmt, 2, msg.conversationId)
        bindText(stmt, 3, msg.role.rawValue)
        bindText(stmt, 4, msg.content)
        bindText(stmt, 5, msg.thoughtSummary)
        bindText(stmt, 6, encodeJSON(msg.searchQueries))
        bindText(stmt, 7, encodeJSON(msg.groundingSources))
        bindText(stmt, 8, encodeJSON(msg.retrievedSnippets))
        sqlite3_bind_double(stmt, 9, msg.createdAt.timeIntervalSince1970)
        bindText(stmt, 10, msg.modelId)
        sqlite3_bind_double(stmt, 11, msg.totalAudioDuration)
        stepDone(stmt, label: "upsertMessage")
    }

    func updateMessageAudioDuration(messageId: String, duration: Double) {
        guard let db else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "UPDATE messages SET total_audio_duration = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_double(stmt, 1, duration)
        bindText(stmt, 2, messageId)
        stepDone(stmt, label: "updateMessageAudioDuration")
    }

    func deleteMessages(ids: [String]) {
        guard let db, !ids.isEmpty else { return }
        inTransaction {
            for id in ids {
                AudioDiskCache.shared.deleteAudio(for: id)
                var delChunks: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM audio_chunks WHERE message_id = ?;", -1, &delChunks, nil) == SQLITE_OK {
                    bindText(delChunks, 1, id)
                    stepDone(delChunks, label: "deleteAudioChunksForMsg")
                }
                sqlite3_finalize(delChunks)

                var delMsg: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM messages WHERE id = ?;", -1, &delMsg, nil) == SQLITE_OK {
                    bindText(delMsg, 1, id)
                    stepDone(delMsg, label: "deleteMessage")
                }
                sqlite3_finalize(delMsg)
            }
        }
    }

    // MARK: - Audio Chunks

    func upsertAudioChunk(_ chunk: AudioChunkRecord) {
        guard let db else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = """
        INSERT INTO audio_chunks(message_id, chunk_index, text, paragraph_index, file_path, duration, voice_name, tts_model_id, created_at, char_start, char_end, alignment_json, is_exact_alignment)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(message_id, chunk_index) DO UPDATE SET
            text = excluded.text,
            paragraph_index = excluded.paragraph_index,
            file_path = excluded.file_path,
            duration = excluded.duration,
            voice_name = excluded.voice_name,
            tts_model_id = excluded.tts_model_id,
            char_start = excluded.char_start,
            char_end = excluded.char_end,
            alignment_json = excluded.alignment_json,
            is_exact_alignment = excluded.is_exact_alignment;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, chunk.messageId)
        sqlite3_bind_int(stmt, 2, Int32(chunk.chunkIndex))
        bindText(stmt, 3, chunk.text)
        sqlite3_bind_int(stmt, 4, Int32(chunk.paragraphIndex))
        bindText(stmt, 5, chunk.filePath)
        sqlite3_bind_double(stmt, 6, chunk.duration)
        bindText(stmt, 7, chunk.voiceName)
        bindText(stmt, 8, chunk.ttsModelId)
        sqlite3_bind_double(stmt, 9, chunk.createdAt.timeIntervalSince1970)
        sqlite3_bind_int(stmt, 10, Int32(chunk.charStart))
        sqlite3_bind_int(stmt, 11, Int32(chunk.charEnd))
        let alignJSON = chunk.wordTimings.isEmpty ? "" : encodeJSON(chunk.wordTimings)
        bindText(stmt, 12, alignJSON)
        sqlite3_bind_int(stmt, 13, chunk.isExactAlignment ? 1 : 0)
        stepDone(stmt, label: "upsertAudioChunk")
    }

    func updateAudioChunkAlignment(
        messageId: String,
        chunkIndex: Int,
        charStart: Int,
        charEnd: Int,
        wordTimings: [WordTiming],
        isExact: Bool
    ) {
        guard let db else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = """
        UPDATE audio_chunks
        SET char_start = ?, char_end = ?, alignment_json = ?, is_exact_alignment = ?
        WHERE message_id = ? AND chunk_index = ?;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_int(stmt, 1, Int32(charStart))
        sqlite3_bind_int(stmt, 2, Int32(charEnd))
        bindText(stmt, 3, wordTimings.isEmpty ? "" : encodeJSON(wordTimings))
        sqlite3_bind_int(stmt, 4, isExact ? 1 : 0)
        bindText(stmt, 5, messageId)
        sqlite3_bind_int(stmt, 6, Int32(chunkIndex))
        stepDone(stmt, label: "updateAudioChunkAlignment")
    }

    func loadAudioChunks(messageId: String) -> [AudioChunkRecord] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = """
        SELECT message_id, chunk_index, text, paragraph_index, file_path, duration, voice_name, tts_model_id, created_at, char_start, char_end, alignment_json, is_exact_alignment
        FROM audio_chunks WHERE message_id = ? ORDER BY chunk_index ASC;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        bindText(stmt, 1, messageId)
        var list: [AudioChunkRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let alignStr = readString(stmt, 11)
            let timings: [WordTiming] = alignStr.isEmpty ? [] : decodeJSON([WordTiming].self, from: alignStr, fallback: [])
            list.append(AudioChunkRecord(
                messageId: readString(stmt, 0),
                chunkIndex: Int(sqlite3_column_int(stmt, 1)),
                text: readString(stmt, 2),
                paragraphIndex: Int(sqlite3_column_int(stmt, 3)),
                filePath: readString(stmt, 4),
                duration: sqlite3_column_double(stmt, 5),
                voiceName: readString(stmt, 6),
                ttsModelId: readString(stmt, 7),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8)),
                charStart: Int(sqlite3_column_int(stmt, 9)),
                charEnd: Int(sqlite3_column_int(stmt, 10)),
                wordTimings: timings,
                isExactAlignment: sqlite3_column_int(stmt, 12) != 0
            ))
        }
        return list
    }

    func deleteAudioChunks(messageId: String) {
        guard let db else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "DELETE FROM audio_chunks WHERE message_id = ?;", -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, messageId)
        stepDone(stmt, label: "deleteAudioChunks")
    }

    func listWavAudioChunks() -> [AudioChunkRecord] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = """
        SELECT message_id, chunk_index, text, paragraph_index, file_path, duration, voice_name, tts_model_id, created_at
        FROM audio_chunks WHERE LOWER(file_path) LIKE '%.wav' ORDER BY created_at ASC;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        var list: [AudioChunkRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            list.append(AudioChunkRecord(
                messageId: readString(stmt, 0),
                chunkIndex: Int(sqlite3_column_int(stmt, 1)),
                text: readString(stmt, 2),
                paragraphIndex: Int(sqlite3_column_int(stmt, 3)),
                filePath: readString(stmt, 4),
                duration: sqlite3_column_double(stmt, 5),
                voiceName: readString(stmt, 6),
                ttsModelId: readString(stmt, 7),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8))
            ))
        }
        return list
    }

    func updateAudioChunkFilePath(messageId: String, chunkIndex: Int, filePath: String, duration: Double) {
        guard let db else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "UPDATE audio_chunks SET file_path = ?, duration = ? WHERE message_id = ? AND chunk_index = ?;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, filePath)
        sqlite3_bind_double(stmt, 2, duration)
        bindText(stmt, 3, messageId)
        sqlite3_bind_int(stmt, 4, Int32(chunkIndex))
        stepDone(stmt, label: "updateAudioChunkFilePath")
    }

    func clearAllAudioChunksAndDurations() {
        inTransaction {
            Self.exec(db, "DELETE FROM audio_chunks;")
            Self.exec(db, "UPDATE messages SET total_audio_duration = 0;")
        }
    }

    // MARK: - Memory Revisions & Pending Diffs

    func insertMemoryRevision(_ rev: MemoryRevision) {
        guard let db else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = """
        INSERT INTO memory_revisions(id, created_at, conversation_id, summary_note, diff_json, previous_profile_json, new_profile_json)
        VALUES (?, ?, ?, ?, ?, ?, ?);
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, rev.id)
        sqlite3_bind_double(stmt, 2, rev.createdAt.timeIntervalSince1970)
        if let cid = rev.conversationId {
            bindText(stmt, 3, cid)
        } else {
            sqlite3_bind_null(stmt, 3)
        }
        bindText(stmt, 4, rev.summaryNote)
        bindText(stmt, 5, rev.diffJSON)
        bindText(stmt, 6, rev.previousProfileJSON)
        bindText(stmt, 7, rev.newProfileJSON)
        stepDone(stmt, label: "insertMemoryRevision")
    }

    func listMemoryRevisions(limit: Int = 50) -> [MemoryRevision] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = """
        SELECT id, created_at, conversation_id, summary_note, diff_json, previous_profile_json, new_profile_json
        FROM memory_revisions ORDER BY created_at DESC LIMIT ?;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_int(stmt, 1, Int32(limit))
        var result: [MemoryRevision] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let cid = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : readString(stmt, 2)
            result.append(MemoryRevision(
                id: readString(stmt, 0),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
                conversationId: cid,
                summaryNote: readString(stmt, 3),
                diffJSON: readString(stmt, 4),
                previousProfileJSON: readString(stmt, 5),
                newProfileJSON: readString(stmt, 6)
            ))
        }
        return result
    }

    func savePendingDiff(_ diff: MemoryDiff) {
        guard let db else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "INSERT OR REPLACE INTO pending_diffs(id, conversation_id, created_at, diff_json) VALUES (?, ?, ?, ?);"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, diff.id)
        bindText(stmt, 2, diff.conversationId)
        sqlite3_bind_double(stmt, 3, diff.createdAt.timeIntervalSince1970)
        bindText(stmt, 4, encodeJSON(diff))
        stepDone(stmt, label: "savePendingDiff")
    }

    func listPendingDiffs() -> [MemoryDiff] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT diff_json FROM pending_diffs ORDER BY created_at DESC;", -1, &stmt, nil) == SQLITE_OK else {
            return []
        }
        var result: [MemoryDiff] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let raw = readString(stmt, 0)
            if let data = raw.data(using: .utf8), let d = try? decoder.decode(MemoryDiff.self, from: data) {
                result.append(d)
            }
        }
        return result
    }

    func deletePendingDiff(id: String) {
        guard let db else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "DELETE FROM pending_diffs WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, id)
        stepDone(stmt, label: "deletePendingDiff")
    }

    // MARK: - Episodes (Layer 3 Conversation Cards)

    func upsertEpisode(_ card: EpisodeCard, embedding: [Float]?) {
        guard let db else { return }
        inTransaction {
            var stmt: OpaquePointer?
            let sql = """
            INSERT OR REPLACE INTO episodes(id, conversation_id, title, summary, insights_json, keywords_json, embedding, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?);
            """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                bindText(stmt, 1, card.id)
                bindText(stmt, 2, card.conversationId)
                bindText(stmt, 3, card.title)
                bindText(stmt, 4, card.summary)
                bindText(stmt, 5, encodeJSON(card.insights))
                bindText(stmt, 6, encodeJSON(card.keywords))
                bindOptionalBlob(stmt, 7, embedding)
                sqlite3_bind_double(stmt, 8, card.createdAt.timeIntervalSince1970)
                stepDone(stmt, label: "upsertEpisode")
            }
            sqlite3_finalize(stmt)

            var delStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM episodes_fts WHERE episode_id = ?;", -1, &delStmt, nil) == SQLITE_OK {
                bindText(delStmt, 1, card.id)
                stepDone(delStmt, label: "deleteEpisodeFTS")
            }
            sqlite3_finalize(delStmt)

            var ftsStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "INSERT INTO episodes_fts(episode_id, title, summary, keywords) VALUES (?, ?, ?, ?);", -1, &ftsStmt, nil) == SQLITE_OK {
                bindText(ftsStmt, 1, card.id)
                bindText(ftsStmt, 2, Self.tokenizeForFTS(card.title))
                bindText(ftsStmt, 3, Self.tokenizeForFTS(card.summary + " " + card.insights.joined(separator: " ")))
                bindText(ftsStmt, 4, Self.tokenizeForFTS(card.keywords.joined(separator: " ")))
                stepDone(ftsStmt, label: "insertEpisodeFTS")
            }
            sqlite3_finalize(ftsStmt)
        }
    }

    func listEpisodes() -> [EpisodeCard] {
        loadAllEpisodesWithEmbeddings().map(\.0)
    }

    func loadAllEpisodesWithEmbeddings() -> [(EpisodeCard, [Float]?)] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "SELECT id, conversation_id, title, summary, insights_json, keywords_json, embedding, created_at FROM episodes ORDER BY created_at DESC;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        var result: [(EpisodeCard, [Float]?)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let card = EpisodeCard(
                id: readString(stmt, 0),
                conversationId: readString(stmt, 1),
                title: readString(stmt, 2),
                summary: readString(stmt, 3),
                insights: decodeJSON([String].self, from: readString(stmt, 4), fallback: []),
                keywords: decodeJSON([String].self, from: readString(stmt, 5), fallback: []),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7))
            )
            result.append((card, readFloats(stmt, 6)))
        }
        return result
    }

    func searchEpisodeIdsFTS(query: String, limit: Int = 8) -> [String] {
        guard let db else { return [] }
        let tokens = buildFTSQueryTokens(query)
        guard !tokens.isEmpty else { return [] }

        let matchExpr = tokens.map { "\"\($0)\"" }.joined(separator: " OR ")
        var ids: [String] = []

        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT episode_id FROM episodes_fts WHERE episodes_fts MATCH ? ORDER BY bm25(episodes_fts) LIMIT ?;", -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, 1, matchExpr)
            sqlite3_bind_int(stmt, 2, Int32(limit))
            while sqlite3_step(stmt) == SQLITE_ROW {
                ids.append(readString(stmt, 0))
            }
        }
        sqlite3_finalize(stmt)

        // Substring LIKE fallback for short CJK terms or legacy untokenized rows
        if ids.isEmpty, let firstTok = tokens.first {
            var likeStmt: OpaquePointer?
            let pattern = "%\(firstTok)%"
            if sqlite3_prepare_v2(db, "SELECT id FROM episodes WHERE title LIKE ? OR summary LIKE ? OR keywords_json LIKE ? ORDER BY created_at DESC LIMIT ?;", -1, &likeStmt, nil) == SQLITE_OK {
                bindText(likeStmt, 1, pattern)
                bindText(likeStmt, 2, pattern)
                bindText(likeStmt, 3, pattern)
                sqlite3_bind_int(likeStmt, 4, Int32(limit))
                while sqlite3_step(likeStmt) == SQLITE_ROW {
                    ids.append(readString(likeStmt, 0))
                }
            }
            sqlite3_finalize(likeStmt)
        }
        return ids
    }

    // MARK: - Notebooks & Chunks

    func listNotebooks() -> [Notebook] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "SELECT id, title, raw_content, is_default_pinned, chunk_count, updated_at FROM notebooks ORDER BY updated_at DESC;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        var list: [Notebook] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            list.append(Notebook(
                id: readString(stmt, 0),
                title: readString(stmt, 1),
                rawContent: readString(stmt, 2),
                isDefaultPinned: sqlite3_column_int(stmt, 3) != 0,
                chunkCount: Int(sqlite3_column_int(stmt, 4)),
                updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5))
            ))
        }
        return list
    }

    func upsertNotebook(_ nb: Notebook, chunks: [NotebookChunk]) {
        guard let db else { return }
        let oldIds = loadChunkIds(notebookId: nb.id)
        inTransaction {
            for cid in oldIds {
                var delFTS: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM notebook_chunks_fts WHERE chunk_id = ?;", -1, &delFTS, nil) == SQLITE_OK {
                    bindText(delFTS, 1, cid)
                    stepDone(delFTS, label: "delOldNbFTS")
                }
                sqlite3_finalize(delFTS)
            }

            var delChunks: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM notebook_chunks WHERE notebook_id = ?;", -1, &delChunks, nil) == SQLITE_OK {
                bindText(delChunks, 1, nb.id)
                stepDone(delChunks, label: "delOldNbChunks")
            }
            sqlite3_finalize(delChunks)

            var stmt: OpaquePointer?
            let sql = """
            INSERT OR REPLACE INTO notebooks(id, title, raw_content, is_default_pinned, chunk_count, updated_at)
            VALUES (?, ?, ?, ?, ?, ?);
            """
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                bindText(stmt, 1, nb.id)
                bindText(stmt, 2, nb.title)
                bindText(stmt, 3, nb.rawContent)
                sqlite3_bind_int(stmt, 4, nb.isDefaultPinned ? 1 : 0)
                sqlite3_bind_int(stmt, 5, Int32(chunks.count))
                sqlite3_bind_double(stmt, 6, nb.updatedAt.timeIntervalSince1970)
                stepDone(stmt, label: "upsertNotebook")
            }
            sqlite3_finalize(stmt)

            for ch in chunks {
                var cStmt: OpaquePointer?
                if sqlite3_prepare_v2(
                    db,
                    "INSERT INTO notebook_chunks(id, notebook_id, notebook_title, chunk_index, content, embedding) VALUES (?, ?, ?, ?, ?, ?);",
                    -1, &cStmt, nil
                ) == SQLITE_OK {
                    bindText(cStmt, 1, ch.id)
                    bindText(cStmt, 2, ch.notebookId)
                    bindText(cStmt, 3, ch.notebookTitle)
                    sqlite3_bind_int(cStmt, 4, Int32(ch.chunkIndex))
                    bindText(cStmt, 5, ch.content)
                    bindOptionalBlob(cStmt, 6, ch.embedding)
                    stepDone(cStmt, label: "insertNbChunk")
                }
                sqlite3_finalize(cStmt)

                var fStmt: OpaquePointer?
                if sqlite3_prepare_v2(
                    db,
                    "INSERT INTO notebook_chunks_fts(chunk_id, notebook_title, content) VALUES (?, ?, ?);",
                    -1, &fStmt, nil
                ) == SQLITE_OK {
                    bindText(fStmt, 1, ch.id)
                    bindText(fStmt, 2, Self.tokenizeForFTS(ch.notebookTitle))
                    bindText(fStmt, 3, Self.tokenizeForFTS(ch.content))
                    stepDone(fStmt, label: "insertNbFTS")
                }
                sqlite3_finalize(fStmt)
            }
        }
    }

    func updateNotebookPinned(id: String, pinned: Bool) {
        guard let db else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "UPDATE notebooks SET is_default_pinned = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_int(stmt, 1, pinned ? 1 : 0)
        bindText(stmt, 2, id)
        stepDone(stmt, label: "updateNotebookPinned")
    }

    func deleteNotebook(id: String) {
        guard let db else { return }
        let oldIds = loadChunkIds(notebookId: id)
        inTransaction {
            for cid in oldIds {
                var delFTS: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM notebook_chunks_fts WHERE chunk_id = ?;", -1, &delFTS, nil) == SQLITE_OK {
                    bindText(delFTS, 1, cid)
                    stepDone(delFTS, label: "deleteNbFTS")
                }
                sqlite3_finalize(delFTS)
            }
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM notebooks WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK {
                bindText(stmt, 1, id)
                stepDone(stmt, label: "deleteNotebook")
            }
            sqlite3_finalize(stmt)
        }
    }

    private func loadChunkIds(notebookId: String) -> [String] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT id FROM notebook_chunks WHERE notebook_id = ?;", -1, &stmt, nil) == SQLITE_OK else { return [] }
        bindText(stmt, 1, notebookId)
        var ids: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            ids.append(readString(stmt, 0))
        }
        return ids
    }

    func loadAllNotebookChunks() -> [NotebookChunk] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "SELECT id, notebook_id, notebook_title, chunk_index, content, embedding FROM notebook_chunks;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        var list: [NotebookChunk] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            list.append(NotebookChunk(
                id: readString(stmt, 0),
                notebookId: readString(stmt, 1),
                notebookTitle: readString(stmt, 2),
                chunkIndex: Int(sqlite3_column_int(stmt, 3)),
                content: readString(stmt, 4),
                embedding: readFloats(stmt, 5)
            ))
        }
        return list
    }

    func searchNotebookChunkIdsFTS(query: String, limit: Int = 10) -> [String] {
        guard let db else { return [] }
        let tokens = buildFTSQueryTokens(query)
        guard !tokens.isEmpty else { return [] }

        let matchExpr = tokens.map { "\"\($0)\"" }.joined(separator: " OR ")
        var ids: [String] = []

        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT chunk_id FROM notebook_chunks_fts WHERE notebook_chunks_fts MATCH ? ORDER BY bm25(notebook_chunks_fts) LIMIT ?;", -1, &stmt, nil) == SQLITE_OK {
            bindText(stmt, 1, matchExpr)
            sqlite3_bind_int(stmt, 2, Int32(limit))
            while sqlite3_step(stmt) == SQLITE_ROW {
                ids.append(readString(stmt, 0))
            }
        }
        sqlite3_finalize(stmt)

        if ids.isEmpty, let firstTok = tokens.first {
            var likeStmt: OpaquePointer?
            let pattern = "%\(firstTok)%"
            if sqlite3_prepare_v2(db, "SELECT id FROM notebook_chunks WHERE notebook_title LIKE ? OR content LIKE ? LIMIT ?;", -1, &likeStmt, nil) == SQLITE_OK {
                bindText(likeStmt, 1, pattern)
                bindText(likeStmt, 2, pattern)
                sqlite3_bind_int(likeStmt, 3, Int32(limit))
                while sqlite3_step(likeStmt) == SQLITE_ROW {
                    ids.append(readString(likeStmt, 0))
                }
            }
            sqlite3_finalize(likeStmt)
        }
        return ids
    }

    // MARK: - Usage Ledger

    func insertUsage(_ entry: UsageEntry) {
        guard let db else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = """
        INSERT INTO usage_ledger(id, created_at, month_key, category, model_id, prompt_tokens, cached_tokens, output_tokens, thought_tokens, audio_output_tokens, grounding_calls, estimated_usd)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, entry.id)
        sqlite3_bind_double(stmt, 2, entry.createdAt.timeIntervalSince1970)
        bindText(stmt, 3, Self.monthKey(for: entry.createdAt))
        bindText(stmt, 4, entry.category.rawValue)
        bindText(stmt, 5, entry.modelId)
        sqlite3_bind_int(stmt, 6, Int32(entry.promptTokens))
        sqlite3_bind_int(stmt, 7, Int32(entry.cachedTokens))
        sqlite3_bind_int(stmt, 8, Int32(entry.outputTokens))
        sqlite3_bind_int(stmt, 9, Int32(entry.thoughtTokens))
        sqlite3_bind_int(stmt, 10, Int32(entry.audioOutputTokens))
        sqlite3_bind_int(stmt, 11, Int32(entry.groundingCalls))
        sqlite3_bind_double(stmt, 12, entry.estimatedUSD)
        stepDone(stmt, label: "insertUsage")
    }

    func loadMonthlyUsage(date: Date = Date()) -> [UsageEntry] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = """
        SELECT id, created_at, category, model_id, prompt_tokens, cached_tokens, output_tokens, thought_tokens, audio_output_tokens, grounding_calls, estimated_usd
        FROM usage_ledger WHERE month_key = ? ORDER BY created_at DESC;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        bindText(stmt, 1, Self.monthKey(for: date))
        var list: [UsageEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            list.append(UsageEntry(
                id: readString(stmt, 0),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
                category: UsageCategory(rawValue: readString(stmt, 2)) ?? .chat,
                modelId: readString(stmt, 3),
                promptTokens: Int(sqlite3_column_int(stmt, 4)),
                cachedTokens: Int(sqlite3_column_int(stmt, 5)),
                outputTokens: Int(sqlite3_column_int(stmt, 6)),
                thoughtTokens: Int(sqlite3_column_int(stmt, 7)),
                audioOutputTokens: Int(sqlite3_column_int(stmt, 8)),
                groundingCalls: Int(sqlite3_column_int(stmt, 9)),
                estimatedUSD: sqlite3_column_double(stmt, 10)
            ))
        }
        return list
    }

    func resetCurrentMonthUsage(date: Date = Date()) {
        guard let db else { return }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "DELETE FROM usage_ledger WHERE month_key = ?;", -1, &stmt, nil) == SQLITE_OK else { return }
        bindText(stmt, 1, Self.monthKey(for: date))
        stepDone(stmt, label: "resetCurrentMonthUsage")
    }

    static func monthKey(for date: Date) -> String {
        let cal = Calendar.current
        let comps = cal.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", comps.year ?? 2026, comps.month ?? 1)
    }
}

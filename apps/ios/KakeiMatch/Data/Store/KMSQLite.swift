import Foundation
import SQLite3

/// Small, bound-parameter SQLite boundary. SQL and table names are never taken from an archive.
/// Owned by MainActor; no connection escapes into a View or a service.
@MainActor final class KMSQLite {
    // Connection is only used on MainActor. Unsafe annotation permits Swift 6's nonisolated deinit to close it.
    nonisolated(unsafe) private var handle: OpaquePointer?
    enum Value { case text(String), integer(Int), blob(Data), null }
    struct Row {
        var values: [String: Value]
        func string(_ key: String) -> String? { if case .text(let value) = values[key] { return value }; return nil }
        func int(_ key: String) -> Int? { if case .integer(let value) = values[key] { return value }; return nil }
        func data(_ key: String) -> Data? { if case .blob(let value) = values[key] { return value }; return nil }
        func required(_ key: String) throws -> String {
            guard let value = string(key), !value.isEmpty else { throw KMDataError.invalidData("端末DBの文字列が不正です。") }; return value
        }
        func yen(_ key: String) throws -> Int {
            guard let value = int(key) else { throw KMDataError.invalidData("端末DBの金額が整数ではありません。") }; return try KMYen.checked(value)
        }
    }
    init(url: URL, readOnly: Bool = false) throws {
        let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(Self.openPath(url), &handle, flags, nil) == SQLITE_OK else {
            if let handle { sqlite3_close(handle) }; handle = nil
            throw KMDataError.invalidData("端末DBを開けません。保存済みデータは削除しないでください。")
        }
        sqlite3_busy_timeout(handle, 3000)
        // Leave row overhead above a maximum-size (128 MiB) portable artifact.
        sqlite3_limit(handle, SQLITE_LIMIT_LENGTH, 258 * 1024 * 1024)
        do {
            try execute("PRAGMA trusted_schema=OFF")
            if readOnly { try execute("PRAGMA query_only=ON") }
        } catch { sqlite3_close(handle); handle = nil; throw error }
    }
    /// `SQLITE_OPEN_NOFOLLOW` refuses to open a database when *any* path component is a symbolic
    /// link, not only the last one. On device, Application Support resolves through `/var`, itself a
    /// symbolic link to `/private/var`, so the parent directory is resolved before opening.
    ///
    /// Only the parent is resolved: the final component is passed through untouched, so NOFOLLOW
    /// still refuses a database file that was swapped for a symbolic link. `realpath(3)` is used
    /// because `URL.resolvingSymlinksInPath()` leaves the `/var` spelling in place on Darwin.
    nonisolated static func openPath(_ url: URL) -> String {
        let parent = url.deletingLastPathComponent()
        guard parent.path != "/", !parent.path.isEmpty else { return url.path }
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(parent.path, &buffer) != nil else { return url.path }
        let resolved = URL(fileURLWithPath: String(cString: buffer), isDirectory: true)
        return resolved.appendingPathComponent(url.lastPathComponent).path
    }
    deinit { if let handle { sqlite3_close(handle) } }
    func execute(_ sql: String, _ bindings: [Value] = []) throws { _ = try rows(sql, bindings) }
    func rows(_ sql: String, _ bindings: [Value] = []) throws -> [Row] {
        var statement: OpaquePointer?
        // Do not expose SQLite messages: imported schema may contain household values.
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw storageError() }
        defer { sqlite3_finalize(statement) }
        try bind(statement, bindings)
        var result: [Row] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return result }
            guard code == SQLITE_ROW else { throw storageError() }
            var values: [String: Value] = [:]
            for column in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, column))
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: values[name] = .integer(Int(sqlite3_column_int64(statement, column)))
                case SQLITE_TEXT:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    if let bytes = sqlite3_column_text(statement, column), let text = String(bytes: UnsafeBufferPointer(start: bytes, count: count), encoding: .utf8) { values[name] = .text(text) }
                    else { throw storageError() }
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    values[name] = .blob(sqlite3_column_blob(statement, column).map { Data(bytes: $0, count: count) } ?? Data())
                case SQLITE_NULL: values[name] = .null
                // REAL is intentionally not converted to a yen integer. Sort columns are sorted by SQL, not read.
                default: break
                }
            }
            result.append(Row(values: values))
        }
    }
    /// Runs one statement for many rows with a single prepare. A full save writes every object of the ledger,
    /// and preparing the same INSERT per row dominated the transaction time.
    func executeMany(_ sql: String, _ rows: [[Value]]) throws {
        guard !rows.isEmpty else { return }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw storageError() }
        defer { sqlite3_finalize(statement) }
        for bindings in rows {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            try bind(statement, bindings)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw storageError() }
        }
    }
    private func bind(_ statement: OpaquePointer, _ bindings: [Value]) throws {
        guard sqlite3_bind_parameter_count(statement) == bindings.count else { throw storageError() }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in bindings.enumerated() {
            let position = Int32(index + 1)
            let code: Int32
            switch value {
            case .text(let value):
                code = value.withCString { sqlite3_bind_text(statement, position, $0, Int32(value.utf8.count), transient) }
            case .integer(let value): code = sqlite3_bind_int64(statement, position, Int64(value))
            case .blob(let value):
                code = value.isEmpty ? sqlite3_bind_zeroblob(statement, position, 0) : value.withUnsafeBytes {
                    sqlite3_bind_blob(statement, position, $0.baseAddress, Int32($0.count), transient)
                }
            case .null: code = sqlite3_bind_null(statement, position)
            }
            guard code == SQLITE_OK else { throw storageError() }
        }
    }
    func transaction<T>(_ operation: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do { let value = try operation(); try execute("COMMIT"); return value }
        catch {
            do { try execute("ROLLBACK") } catch { throw KMDataError.invalidData("端末DBの書き込みと取り消しに失敗しました。再起動して確認してください。") }
            throw error
        }
    }
    private func storageError() -> KMDataError {
        .invalidData(sqlite3_errcode(handle) == SQLITE_FULL ? "端末の空き容量が不足しています。変更は保存されていません。" : "端末DBの読み書きに失敗しました。保存済みデータを削除せず再試行してください。")
    }

    /// Creates a consistent SQLite snapshot from `sourceURL` into `destinationURL` via the SQLite Online Backup API.
    /// Opens `sourceURL` strictly read-only (`SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW`) with `trusted_schema=OFF`
    /// and `query_only=ON`, never writing, modifying journal mode, or mutating the source file.
    static func copyDatabaseBackup(from sourceURL: URL, to destinationURL: URL) throws {
        guard !FileManager.default.fileExists(atPath: destinationURL.path) else {
            throw KMDataError.invalidData("移行ステージングのコピー先が既に存在します。")
        }
        var sourceHandle: OpaquePointer?
        let sourceFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(Self.openPath(sourceURL), &sourceHandle, sourceFlags, nil) == SQLITE_OK,
              let src = sourceHandle else {
            if let sourceHandle { sqlite3_close(sourceHandle) }
            throw KMDataError.invalidData("バックアップ元のSQLiteを読み取り専用で開けません。")
        }
        defer { sqlite3_close(src) }
        sqlite3_busy_timeout(src, 3000)
        sqlite3_limit(src, SQLITE_LIMIT_LENGTH, 258 * 1024 * 1024)
        guard sqlite3_exec(src, "PRAGMA trusted_schema=OFF; PRAGMA query_only=ON;", nil, nil, nil) == SQLITE_OK else {
            throw KMDataError.invalidData("バックアップ元SQLiteの読み取り専用設定に失敗しました。")
        }

        var destinationHandle: OpaquePointer?
        let destFlags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(Self.openPath(destinationURL), &destinationHandle, destFlags, nil) == SQLITE_OK,
              let dst = destinationHandle else {
            if let destinationHandle { sqlite3_close(destinationHandle) }
            throw KMDataError.invalidData("移行ステージングSQLiteを作成できません。")
        }
        defer { sqlite3_close(dst) }
        sqlite3_busy_timeout(dst, 3000)
        sqlite3_limit(dst, SQLITE_LIMIT_LENGTH, 258 * 1024 * 1024)

        guard let backup = sqlite3_backup_init(dst, "main", src, "main") else {
            throw KMDataError.invalidData("SQLiteバックアップの初期化に失敗しました。")
        }
        let stepResult = sqlite3_backup_step(backup, -1)
        let finishResult = sqlite3_backup_finish(backup)
        guard stepResult == SQLITE_DONE, finishResult == SQLITE_OK else {
            throw KMDataError.invalidData("SQLiteスナップショットの抽出に失敗しました。")
        }
    }
}

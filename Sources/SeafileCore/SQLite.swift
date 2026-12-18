import CSQLite
import Foundation

public enum SQLiteError: Error, Equatable {
    case open(String)
    case prepare(String)
    case step(String)
}

/// A small SQLite wrapper. Not Sendable on purpose: each instance is owned by one actor (StateStore).
/// WAL mode, foreign keys on, busy timeout so the app and the extension can share a database.
public final class SQLiteDB {
    private var db: OpaquePointer?

    public enum Value: Equatable, Sendable {
        case null, int(Int64), double(Double), text(String), blob(Data)
        public var int: Int64? { if case .int(let v) = self { v } else { nil } }
        public var text: String? { if case .text(let v) = self { v } else { nil } }
        public var blob: Data? { if case .blob(let v) = self { v } else { nil } }
    }
    public typealias Row = [Value]

    /// `path` nil = an in-memory database (tests). `readOnly`: another process's database, read without
    /// creating, migrating or changing anything (the Finder actions, finding 88).
    public init(path: String?, readOnly: Bool = false) throws {
        let p = path ?? ":memory:"
        let flags = readOnly ? SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(p, &db, flags, nil) == SQLITE_OK else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(db)
            throw SQLiteError.open(msg)
        }
        sqlite3_busy_timeout(db, 5000)
        if readOnly { return }
        if path != nil { try exec("PRAGMA journal_mode=WAL") }
        try exec("PRAGMA foreign_keys=ON")
        // FULL: a committed journal row survives a power cut, not only a crash (review finding 37). The
        // writes are few and batched, so the extra fsync per commit is cheap.
        try exec("PRAGMA synchronous=FULL")
    }

    deinit { sqlite3_close(db) }

    /// Commits since open (test seam: one transaction per batch, review findings 57 and 58).
    public private(set) var commits = 0
    /// Starts counting commits (a commit hook; the database must outlive nothing it is not owned by).
    public func countCommits() {
        sqlite3_commit_hook(db, { ctx in
            Unmanaged<SQLiteDB>.fromOpaque(ctx!).takeUnretainedValue().commits += 1
            return 0
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    private var errmsg: String { String(cString: sqlite3_errmsg(db)) }
    /// The extended result code of the last failed call (logged publicly; finding 94).
    public var lastErrorCode: Int32 { sqlite3_extended_errcode(db) }

    public func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            let m = err.map { String(cString: $0) } ?? errmsg
            sqlite3_free(err)
            throw SQLiteError.step(m)
        }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    @discardableResult
    public func query(_ sql: String, _ args: [Value] = []) throws -> [Row] {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { throw SQLiteError.prepare("\(errmsg) in \(sql)") }
        defer { sqlite3_finalize(st) }
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a {
            case .null: sqlite3_bind_null(st, idx)
            case .int(let v): sqlite3_bind_int64(st, idx, v)
            case .double(let v): sqlite3_bind_double(st, idx, v)
            case .text(let v):
                // explicit byte length: a NUL inside the text must not cut it short (review finding 20)
                let bytes = Array(v.utf8)
                _ = bytes.withUnsafeBufferPointer { b in
                    b.baseAddress.map { p in p.withMemoryRebound(to: CChar.self, capacity: b.count) {
                        sqlite3_bind_text(st, idx, $0, Int32(b.count), Self.transient) } } ?? sqlite3_bind_text(st, idx, "", 0, Self.transient)
                }
            case .blob(let v): _ = v.withUnsafeBytes { sqlite3_bind_blob(st, idx, $0.baseAddress, Int32(v.count), Self.transient) }
            }
        }
        var rows: [Row] = []
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw SQLiteError.step("\(errmsg) in \(sql)") }
            var row: Row = []
            for c in 0..<sqlite3_column_count(st) {
                switch sqlite3_column_type(st, c) {
                case SQLITE_INTEGER: row.append(.int(sqlite3_column_int64(st, c)))
                case SQLITE_FLOAT: row.append(.double(sqlite3_column_double(st, c)))
                case SQLITE_TEXT:
                    let n = Int(sqlite3_column_bytes(st, c))
                    let p = sqlite3_column_text(st, c)
                    row.append(.text(n == 0 || p == nil ? "" : String(decoding: UnsafeBufferPointer(start: p, count: n), as: UTF8.self)))
                case SQLITE_BLOB:
                    let n = Int(sqlite3_column_bytes(st, c))
                    row.append(.blob(n == 0 ? Data() : Data(bytes: sqlite3_column_blob(st, c), count: n)))
                default: row.append(.null)
                }
            }
            rows.append(row)
        }
        return rows
    }

    public var lastInsertRowID: Int64 { sqlite3_last_insert_rowid(db) }
    public var changes: Int { Int(sqlite3_changes(db)) }

    public func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do { let r = try body(); try exec("COMMIT"); return r } catch { try? exec("ROLLBACK"); throw error }
    }
}

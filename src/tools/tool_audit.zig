//! Structured SQLite Tool Audit Log & Query Tool (`tool_audit_query`).
//!
//! Records tool execution events with secret-redacted arguments in a capped
//! SQLite ring table (`tool_audit_logs`, default retention 1000 rows), and
//! exposes a read-only `tool_audit_query` tool strictly scoped to the current
//! user's `effective_user_id`.

const std = @import("std");
const std_compat = @import("compat");
const root = @import("root.zig");
const json_util = @import("../json_util.zig");
const confirmation = @import("../security/confirmation.zig");
const util = @import("../util.zig");
const Tool = root.Tool;
const ToolResult = root.ToolResult;
const JsonObjectMap = root.JsonObjectMap;

pub const c = @cImport({
    @cInclude("sqlite3.h");
});

const SQLITE_STATIC: c.sqlite3_destructor_type = null;
const BUSY_TIMEOUT_MS: c_int = 2000;
pub const DEFAULT_MAX_AUDIT_ROWS: usize = 1000;
const MAX_SUMMARY_BYTES: usize = 256;
const DEFAULT_QUERY_LIMIT: usize = 20;
const MAX_QUERY_LIMIT: usize = 100;

pub const AuditEntry = struct {
    user_id: []const u8,
    session_key: []const u8,
    tool_name: []const u8,
    arguments_json: []const u8,
    status: []const u8, // "ok" | "error" | "denied"
    duration_ms: i64 = 0,
    result_summary: []const u8 = "",
    error_msg: []const u8 = "",
    timestamp: i64 = 0,
};

pub const OwnedAuditRow = struct {
    id: i64,
    user_id: []u8,
    session_key: []u8,
    tool_name: []u8,
    args_redacted: []u8,
    status: []u8,
    duration_ms: i64,
    result_summary: []u8,
    error_msg: []u8,
    timestamp: i64,

    pub fn deinit(self: *OwnedAuditRow, allocator: std.mem.Allocator) void {
        allocator.free(self.user_id);
        allocator.free(self.session_key);
        allocator.free(self.tool_name);
        allocator.free(self.args_redacted);
        allocator.free(self.status);
        allocator.free(self.result_summary);
        allocator.free(self.error_msg);
    }
};

pub const ToolAuditStore = struct {
    db: *c.sqlite3,
    max_rows: usize = DEFAULT_MAX_AUDIT_ROWS,

    pub const Error = error{
        SqliteOpenFailed,
        SqliteExecFailed,
        SqlitePrepareFailed,
        SqliteStepFailed,
    };

    pub fn init(db_path_z: [*:0]const u8, max_rows: usize) !ToolAuditStore {
        var db: ?*c.sqlite3 = null;
        if (c.sqlite3_open(db_path_z, &db) != c.SQLITE_OK or db == null) {
            if (db) |h| _ = c.sqlite3_close(h);
            return Error.SqliteOpenFailed;
        }
        errdefer _ = c.sqlite3_close(db.?);

        _ = c.sqlite3_busy_timeout(db.?, BUSY_TIMEOUT_MS);

        const schema_sql =
            \\PRAGMA journal_mode=WAL;
            \\CREATE TABLE IF NOT EXISTS tool_audit_logs (
            \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\    user_id TEXT NOT NULL,
            \\    session_key TEXT NOT NULL,
            \\    tool_name TEXT NOT NULL,
            \\    args_redacted TEXT NOT NULL,
            \\    status TEXT NOT NULL,
            \\    duration_ms INTEGER NOT NULL DEFAULT 0,
            \\    result_summary TEXT NOT NULL DEFAULT '',
            \\    error_msg TEXT NOT NULL DEFAULT '',
            \\    timestamp INTEGER NOT NULL
            \\);
            \\CREATE INDEX IF NOT EXISTS idx_tool_audit_user_ts ON tool_audit_logs(user_id, id DESC);
        ;
        if (c.sqlite3_exec(db.?, schema_sql, null, null, null) != c.SQLITE_OK) {
            return Error.SqliteExecFailed;
        }

        return .{
            .db = db.?,
            .max_rows = if (max_rows > 0) max_rows else DEFAULT_MAX_AUDIT_ROWS,
        };
    }

    pub fn deinit(self: *ToolAuditStore) void {
        _ = c.sqlite3_close(self.db);
    }

    /// Record a tool execution entry with sensitive arguments masked, and prune
    /// rows exceeding `max_rows`.
    pub fn record(self: *ToolAuditStore, allocator: std.mem.Allocator, entry: AuditEntry) !void {
        const args_masked = try confirmation.maskToolArgsJson(allocator, entry.arguments_json);
        defer allocator.free(args_masked);

        const summary = util.truncateUtf8(entry.result_summary, MAX_SUMMARY_BYTES);
        const err_msg = util.truncateUtf8(entry.error_msg, MAX_SUMMARY_BYTES);
        const ts = if (entry.timestamp > 0) entry.timestamp else std_compat.time.timestamp();

        const sql =
            \\INSERT INTO tool_audit_logs (
            \\    user_id, session_key, tool_name, args_redacted,
            \\    status, duration_ms, result_summary, error_msg, timestamp
            \\) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9);
        ;
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
            return Error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt.?);

        _ = c.sqlite3_bind_text(stmt.?, 1, entry.user_id.ptr, @intCast(entry.user_id.len), SQLITE_STATIC);
        _ = c.sqlite3_bind_text(stmt.?, 2, entry.session_key.ptr, @intCast(entry.session_key.len), SQLITE_STATIC);
        _ = c.sqlite3_bind_text(stmt.?, 3, entry.tool_name.ptr, @intCast(entry.tool_name.len), SQLITE_STATIC);
        _ = c.sqlite3_bind_text(stmt.?, 4, args_masked.ptr, @intCast(args_masked.len), SQLITE_STATIC);
        _ = c.sqlite3_bind_text(stmt.?, 5, entry.status.ptr, @intCast(entry.status.len), SQLITE_STATIC);
        _ = c.sqlite3_bind_int64(stmt.?, 6, entry.duration_ms);
        _ = c.sqlite3_bind_text(stmt.?, 7, summary.ptr, @intCast(summary.len), SQLITE_STATIC);
        _ = c.sqlite3_bind_text(stmt.?, 8, err_msg.ptr, @intCast(err_msg.len), SQLITE_STATIC);
        _ = c.sqlite3_bind_int64(stmt.?, 9, ts);

        if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) {
            return Error.SqliteStepFailed;
        }

        // Enforce capped ring retention
        const prune_sql =
            \\DELETE FROM tool_audit_logs
            \\WHERE id NOT IN (SELECT id FROM tool_audit_logs ORDER BY id DESC LIMIT ?1);
        ;
        var prune_stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, prune_sql, -1, &prune_stmt, null) == c.SQLITE_OK and prune_stmt != null) {
            defer _ = c.sqlite3_finalize(prune_stmt.?);
            _ = c.sqlite3_bind_int64(prune_stmt.?, 1, @intCast(self.max_rows));
            _ = c.sqlite3_step(prune_stmt.?);
        }
    }

    fn colText(allocator: std.mem.Allocator, stmt: *c.sqlite3_stmt, col: c_int) ![]u8 {
        const ptr = c.sqlite3_column_text(stmt, col);
        const len = c.sqlite3_column_bytes(stmt, col);
        if (ptr == null or len <= 0) return allocator.dupe(u8, "");
        return allocator.dupe(u8, ptr[0..@intCast(len)]);
    }

    /// Query recent audit logs strictly scoped to `user_id`.
    pub fn queryByUser(
        self: *ToolAuditStore,
        allocator: std.mem.Allocator,
        user_id: []const u8,
        tool_filter: ?[]const u8,
        limit: usize,
    ) ![]OwnedAuditRow {
        const eff_limit: usize = @min(@max(limit, 1), MAX_QUERY_LIMIT);

        const sql_all =
            \\SELECT id, user_id, session_key, tool_name, args_redacted,
            \\       status, duration_ms, result_summary, error_msg, timestamp
            \\FROM tool_audit_logs
            \\WHERE user_id = ?1
            \\ORDER BY id DESC LIMIT ?2;
        ;
        const sql_filtered =
            \\SELECT id, user_id, session_key, tool_name, args_redacted,
            \\       status, duration_ms, result_summary, error_msg, timestamp
            \\FROM tool_audit_logs
            \\WHERE user_id = ?1 AND tool_name = ?2
            \\ORDER BY id DESC LIMIT ?3;
        ;

        const has_filter = tool_filter != null and tool_filter.?.len > 0;
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, if (has_filter) sql_filtered else sql_all, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
            return Error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt.?);

        _ = c.sqlite3_bind_text(stmt.?, 1, user_id.ptr, @intCast(user_id.len), SQLITE_STATIC);
        if (has_filter) {
            _ = c.sqlite3_bind_text(stmt.?, 2, tool_filter.?.ptr, @intCast(tool_filter.?.len), SQLITE_STATIC);
            _ = c.sqlite3_bind_int64(stmt.?, 3, @intCast(eff_limit));
        } else {
            _ = c.sqlite3_bind_int64(stmt.?, 2, @intCast(eff_limit));
        }

        var rows: std.ArrayListUnmanaged(OwnedAuditRow) = .empty;
        errdefer {
            for (rows.items) |*r| r.deinit(allocator);
            rows.deinit(allocator);
        }

        while (true) {
            const rc = c.sqlite3_step(stmt.?);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return Error.SqliteStepFailed;

            var row = OwnedAuditRow{
                .id = c.sqlite3_column_int64(stmt.?, 0),
                .user_id = try colText(allocator, stmt.?, 1),
                .session_key = undefined,
                .tool_name = undefined,
                .args_redacted = undefined,
                .status = undefined,
                .duration_ms = c.sqlite3_column_int64(stmt.?, 6),
                .result_summary = undefined,
                .error_msg = undefined,
                .timestamp = c.sqlite3_column_int64(stmt.?, 9),
            };
            errdefer allocator.free(row.user_id);
            row.session_key = try colText(allocator, stmt.?, 2);
            errdefer allocator.free(row.session_key);
            row.tool_name = try colText(allocator, stmt.?, 3);
            errdefer allocator.free(row.tool_name);
            row.args_redacted = try colText(allocator, stmt.?, 4);
            errdefer allocator.free(row.args_redacted);
            row.status = try colText(allocator, stmt.?, 5);
            errdefer allocator.free(row.status);
            row.result_summary = try colText(allocator, stmt.?, 7);
            errdefer allocator.free(row.result_summary);
            row.error_msg = try colText(allocator, stmt.?, 8);
            errdefer allocator.free(row.error_msg);

            try rows.append(allocator, row);
        }

        return rows.toOwnedSlice(allocator);
    }
};

pub const ToolAuditQueryTool = struct {
    audit_db_path: ?[]const u8 = null,
    effective_user_id: ?[]const u8 = null,

    pub const tool_name = "tool_audit_query";
    pub const tool_description =
        "Query recent tool execution audit logs for the currently interacting user " ++
        "(strictly scoped to caller identity; sensitive arguments are redacted).";
    pub const tool_params =
        \\{"type":"object","properties":{"tool_name":{"type":"string","description":"Optional tool name filter."},"limit":{"type":"integer","description":"Maximum rows to return (1..100). Default: 20."}}}
    ;

    pub const vtable = root.ToolVTable(@This());

    pub fn tool(self: *ToolAuditQueryTool) Tool {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn setContext(self: *ToolAuditQueryTool, effective_user_id: ?[]const u8, audit_db_path: ?[]const u8) void {
        self.effective_user_id = effective_user_id;
        if (audit_db_path != null) {
            self.audit_db_path = audit_db_path;
        }
    }

    pub fn execute(self: *ToolAuditQueryTool, allocator: std.mem.Allocator, args: JsonObjectMap) !ToolResult {
        const uid = self.effective_user_id orelse return ToolResult.fail("Could not identify current user from context.");
        const db_path = self.audit_db_path orelse return ToolResult.fail("Tool audit store is not configured.");

        const filter = root.getString(args, "tool_name");
        const limit_raw = root.getInt(args, "limit") orelse @as(i64, DEFAULT_QUERY_LIMIT);
        const limit: usize = if (limit_raw > 0) @intCast(@min(limit_raw, @as(i64, MAX_QUERY_LIMIT))) else DEFAULT_QUERY_LIMIT;

        const db_path_z = try allocator.dupeZ(u8, db_path);
        defer allocator.free(db_path_z);
        var store = ToolAuditStore.init(db_path_z, DEFAULT_MAX_AUDIT_ROWS) catch return ToolResult.fail("Failed to open tool audit store.");
        defer store.deinit();

        const rows = try store.queryByUser(allocator, uid, filter, limit);
        defer {
            for (rows) |*r| r.deinit(allocator);
            allocator.free(rows);
        }

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(allocator);
        try buf.appendSlice(allocator, "{\"entries\":[");
        for (rows, 0..) |row, idx| {
            if (idx > 0) try buf.append(allocator, ',');
            try buf.appendSlice(allocator, "{\"tool\":");
            try json_util.appendJsonString(&buf, allocator, row.tool_name);
            try buf.appendSlice(allocator, ",\"status\":");
            try json_util.appendJsonString(&buf, allocator, row.status);
            try buf.appendSlice(allocator, ",\"args\":");
            try json_util.appendJsonString(&buf, allocator, row.args_redacted);
            const meta = try std.fmt.allocPrint(allocator, ",\"duration_ms\":{d},\"timestamp\":{d}}}", .{ row.duration_ms, row.timestamp });
            defer allocator.free(meta);
            try buf.appendSlice(allocator, meta);
        }
        try buf.appendSlice(allocator, "]}");

        return .{ .success = true, .output = try buf.toOwnedSlice(allocator) };
    }
};

// ═══════════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════════

test "tool audit store enforces ring cap, redacts secrets, and isolates users" {
    const alloc = std.testing.allocator;
    var store = try ToolAuditStore.init(":memory:", 2);
    defer store.deinit();

    try store.record(alloc, .{
        .user_id = "user_a",
        .session_key = "s1",
        .tool_name = "shell",
        .arguments_json = "{\"command\":\"echo hi\",\"api_key\":\"sk-secret-1\"}",
        .status = "ok",
        .duration_ms = 12,
        .timestamp = 100,
    });
    try store.record(alloc, .{
        .user_id = "user_b",
        .session_key = "s2",
        .tool_name = "weather",
        .arguments_json = "{\"location\":\"Tokyo\"}",
        .status = "ok",
        .duration_ms = 30,
        .timestamp = 101,
    });
    try store.record(alloc, .{
        .user_id = "user_a",
        .session_key = "s1",
        .tool_name = "file_read",
        .arguments_json = "{\"path\":\"README.md\",\"token\":\"tok-hidden\"}",
        .status = "ok",
        .duration_ms = 5,
        .timestamp = 102,
    });

    // Ring cap = 2 -> oldest row (id=1) pruned; user_a sees only file_read, never user_b
    const rows_a = try store.queryByUser(alloc, "user_a", null, 10);
    defer {
        for (rows_a) |*r| r.deinit(alloc);
        alloc.free(rows_a);
    }
    try std.testing.expectEqual(@as(usize, 1), rows_a.len);
    try std.testing.expectEqualStrings("file_read", rows_a[0].tool_name);
    try std.testing.expect(std.mem.indexOf(u8, rows_a[0].args_redacted, "tok-hidden") == null);
    try std.testing.expect(std.mem.indexOf(u8, rows_a[0].args_redacted, "***") != null);
}

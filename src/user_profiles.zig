//! Multi-user personalization store backed by SQLite.
//!
//! Stores per-user preferences keyed strictly by `effective_user_id`
//! (canonical verified user ID when bound, or `channel:account:sender_id`).
//! Enforces strict user isolation and group-chat privacy masking so personal
//! fields such as `weather_location` are never leaked into group prompts.

const std = @import("std");
const std_compat = @import("compat");
const prompt = @import("agent/prompt.zig");
const config_types = @import("config_types.zig");
const util = @import("util.zig");

pub const c = @cImport({
    @cInclude("sqlite3.h");
});

const SQLITE_STATIC: c.sqlite3_destructor_type = null;
const BUSY_TIMEOUT_MS: c_int = 2000;

pub const MAX_IMPRESSION_NOTE_BYTES: usize = 1000;
pub const MAX_FIELD_BYTES: usize = 256;

pub const UserProfile = struct {
    user_id: []const u8,
    nickname: []const u8 = "",
    timezone: []const u8 = "",
    locale: []const u8 = "",
    weather_location: []const u8 = "",
    weather_lat: ?f64 = null,
    weather_lon: ?f64 = null,
    weather_resolved_name: []const u8 = "",
    weather_unit: []const u8 = "C",
    style_pref: []const u8 = "",
    impression_note: []const u8 = "",
    updated_at: i64 = 0,
};

pub const OwnedUserProfile = struct {
    user_id: []u8,
    nickname: []u8,
    timezone: []u8,
    locale: []u8,
    weather_location: []u8,
    weather_lat: ?f64,
    weather_lon: ?f64,
    weather_resolved_name: []u8,
    weather_unit: []u8,
    style_pref: []u8,
    impression_note: []u8,
    updated_at: i64,

    pub fn asView(self: *const OwnedUserProfile) UserProfile {
        return .{
            .user_id = self.user_id,
            .nickname = self.nickname,
            .timezone = self.timezone,
            .locale = self.locale,
            .weather_location = self.weather_location,
            .weather_lat = self.weather_lat,
            .weather_lon = self.weather_lon,
            .weather_resolved_name = self.weather_resolved_name,
            .weather_unit = self.weather_unit,
            .style_pref = self.style_pref,
            .impression_note = self.impression_note,
            .updated_at = self.updated_at,
        };
    }

    pub fn deinit(self: *OwnedUserProfile, allocator: std.mem.Allocator) void {
        allocator.free(self.user_id);
        allocator.free(self.nickname);
        allocator.free(self.timezone);
        allocator.free(self.locale);
        allocator.free(self.weather_location);
        allocator.free(self.weather_resolved_name);
        allocator.free(self.weather_unit);
        allocator.free(self.style_pref);
        allocator.free(self.impression_note);
    }
};

pub const ProfilePatch = struct {
    nickname: ?[]const u8 = null,
    timezone: ?[]const u8 = null,
    locale: ?[]const u8 = null,
    weather_location: ?[]const u8 = null,
    weather_lat: ?f64 = null,
    weather_lon: ?f64 = null,
    weather_resolved_name: ?[]const u8 = null,
    weather_unit: ?[]const u8 = null,
    style_pref: ?[]const u8 = null,
    impression_note: ?[]const u8 = null,
};

/// Resolve the trusted effective user ID for multi-user isolation.
/// Priority:
/// 1. `canonical_user_id` (verified cross-channel identity binding)
/// 2. `<channel>:<account_id>:<sender_id>` from `ConversationContext`
/// 3. `session_key` fallback
pub fn resolveEffectiveUserId(
    allocator: std.mem.Allocator,
    canonical_user_id: ?[]const u8,
    conversation_context: ?prompt.ConversationContext,
    session_key: []const u8,
) ![]u8 {
    if (canonical_user_id) |cid| {
        const trimmed = std.mem.trim(u8, cid, " \t\r\n");
        if (trimmed.len > 0) return allocator.dupe(u8, trimmed);
    }
    if (conversation_context) |cc| {
        const sender = cc.sender_id orelse cc.sender_uuid orelse cc.peer_id orelse cc.sender_number;
        if (sender) |s| {
            const trimmed_sender = std.mem.trim(u8, s, " \t\r\n");
            if (trimmed_sender.len > 0) {
                const channel = cc.channel orelse "default";
                const account = cc.account_id orelse "default";
                return std.fmt.allocPrint(allocator, "{s}:{s}:{s}", .{ channel, account, trimmed_sender });
            }
        }
    }
    return allocator.dupe(u8, session_key);
}

/// Validate weather unit string and return normalized "C" or "F".
pub fn normalizeWeatherUnit(raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "c") or std.ascii.eqlIgnoreCase(trimmed, "celsius")) return "C";
    if (std.ascii.eqlIgnoreCase(trimmed, "f") or std.ascii.eqlIgnoreCase(trimmed, "fahrenheit")) return "F";
    return null;
}

/// Validate timezone label: accepts `UTC`, `UTC+HH:MM`, `UTC-HH:MM`, or IANA-style `Region/City`.
pub fn isValidProfileTimezone(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > 64) return false;
    if (config_types.AgentConfig.isValidTimezone(trimmed)) return true;
    // Allow IANA identifiers like "Asia/Taipei", "America/New_York", "Etc/GMT+8"
    if (std.mem.indexOfScalar(u8, trimmed, '/') == null) return false;
    for (trimmed) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or ch == '/' or ch == '_' or ch == '-' or ch == '+';
        if (!ok) return false;
    }
    return true;
}

/// Format a compact `<user_profile>` XML block for ephemeral tail injection.
/// When `is_group` is true, personal location fields are omitted to prevent
/// leaking private location data into shared group chats.
pub fn formatEphemeralProfileXml(
    allocator: std.mem.Allocator,
    profile: UserProfile,
    is_group: bool,
) !?[]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    var writer: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
    const w = &writer.writer;

    var has_any = false;
    const ensureOpen = struct {
        fn call(out: anytype, opened: *bool) !void {
            if (!opened.*) {
                try out.writeAll("<user_profile>\n");
                opened.* = true;
            }
        }
    }.call;

    if (profile.nickname.len > 0) {
        try ensureOpen(w, &has_any);
        try w.print("nickname: {s}\n", .{profile.nickname});
    }
    if (profile.timezone.len > 0) {
        try ensureOpen(w, &has_any);
        try w.print("timezone: {s}\n", .{profile.timezone});
    }
    if (profile.locale.len > 0) {
        try ensureOpen(w, &has_any);
        try w.print("locale: {s}\n", .{profile.locale});
    }
    if (profile.style_pref.len > 0) {
        try ensureOpen(w, &has_any);
        try w.print("style_pref: {s}\n", .{profile.style_pref});
    }
    if (!is_group) {
        if (profile.weather_resolved_name.len > 0) {
            try ensureOpen(w, &has_any);
            try w.print("weather_location: {s} (unit: {s})\n", .{ profile.weather_resolved_name, profile.weather_unit });
        } else if (profile.weather_location.len > 0) {
            try ensureOpen(w, &has_any);
            try w.print("weather_location: {s} (unit: {s})\n", .{ profile.weather_location, profile.weather_unit });
        }
    }
    if (profile.impression_note.len > 0) {
        try ensureOpen(w, &has_any);
        try w.print("impression_note: {s}\n", .{profile.impression_note});
    }

    if (!has_any) {
        buf = writer.toArrayList();
        buf.deinit(allocator);
        return null;
    }

    try w.writeAll("</user_profile>");
    buf = writer.toArrayList();
    return try buf.toOwnedSlice(allocator);
}

pub const UserProfileStore = struct {
    db: *c.sqlite3,

    pub const Error = error{
        SqliteOpenFailed,
        SqliteExecFailed,
        SqlitePrepareFailed,
        SqliteStepFailed,
        InvalidUserId,
    };

    pub fn init(db_path_z: [*:0]const u8) !UserProfileStore {
        var db: ?*c.sqlite3 = null;
        if (c.sqlite3_open(db_path_z, &db) != c.SQLITE_OK or db == null) {
            if (db) |handle| _ = c.sqlite3_close(handle);
            return Error.SqliteOpenFailed;
        }
        errdefer _ = c.sqlite3_close(db.?);

        _ = c.sqlite3_busy_timeout(db.?, BUSY_TIMEOUT_MS);

        const schema_sql =
            \\PRAGMA journal_mode=WAL;
            \\CREATE TABLE IF NOT EXISTS user_profiles (
            \\    user_id TEXT PRIMARY KEY,
            \\    nickname TEXT NOT NULL DEFAULT '',
            \\    timezone TEXT NOT NULL DEFAULT '',
            \\    locale TEXT NOT NULL DEFAULT '',
            \\    weather_location TEXT NOT NULL DEFAULT '',
            \\    weather_lat REAL,
            \\    weather_lon REAL,
            \\    weather_resolved_name TEXT NOT NULL DEFAULT '',
            \\    weather_unit TEXT NOT NULL DEFAULT 'C',
            \\    style_pref TEXT NOT NULL DEFAULT '',
            \\    impression_note TEXT NOT NULL DEFAULT '',
            \\    updated_at INTEGER NOT NULL DEFAULT 0
            \\);
        ;
        if (c.sqlite3_exec(db.?, schema_sql, null, null, null) != c.SQLITE_OK) {
            return Error.SqliteExecFailed;
        }

        return .{ .db = db.? };
    }

    pub fn deinit(self: *UserProfileStore) void {
        _ = c.sqlite3_close(self.db);
    }

    fn columnTextDup(allocator: std.mem.Allocator, stmt: *c.sqlite3_stmt, col: c_int) ![]u8 {
        const ptr = c.sqlite3_column_text(stmt, col);
        const len = c.sqlite3_column_bytes(stmt, col);
        if (ptr == null or len <= 0) return allocator.dupe(u8, "");
        return allocator.dupe(u8, ptr[0..@intCast(len)]);
    }

    pub fn get(self: *UserProfileStore, allocator: std.mem.Allocator, user_id: []const u8) !?OwnedUserProfile {
        if (user_id.len == 0) return null;

        const sql =
            \\SELECT user_id, nickname, timezone, locale, weather_location,
            \\       weather_lat, weather_lon, weather_resolved_name,
            \\       weather_unit, style_pref, impression_note, updated_at
            \\FROM user_profiles WHERE user_id = ?1;
        ;
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
            return Error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt.?);

        _ = c.sqlite3_bind_text(stmt.?, 1, user_id.ptr, @intCast(user_id.len), SQLITE_STATIC);

        const rc = c.sqlite3_step(stmt.?);
        if (rc == c.SQLITE_DONE) return null;
        if (rc != c.SQLITE_ROW) return Error.SqliteStepFailed;

        const uid = try columnTextDup(allocator, stmt.?, 0);
        errdefer allocator.free(uid);
        const nickname = try columnTextDup(allocator, stmt.?, 1);
        errdefer allocator.free(nickname);
        const timezone = try columnTextDup(allocator, stmt.?, 2);
        errdefer allocator.free(timezone);
        const locale = try columnTextDup(allocator, stmt.?, 3);
        errdefer allocator.free(locale);
        const weather_location = try columnTextDup(allocator, stmt.?, 4);
        errdefer allocator.free(weather_location);
        const weather_lat: ?f64 = if (c.sqlite3_column_type(stmt.?, 5) == c.SQLITE_NULL) null else c.sqlite3_column_double(stmt.?, 5);
        const weather_lon: ?f64 = if (c.sqlite3_column_type(stmt.?, 6) == c.SQLITE_NULL) null else c.sqlite3_column_double(stmt.?, 6);
        const weather_resolved_name = try columnTextDup(allocator, stmt.?, 7);
        errdefer allocator.free(weather_resolved_name);
        const weather_unit = try columnTextDup(allocator, stmt.?, 8);
        errdefer allocator.free(weather_unit);
        const style_pref = try columnTextDup(allocator, stmt.?, 9);
        errdefer allocator.free(style_pref);
        const impression_note = try columnTextDup(allocator, stmt.?, 10);
        errdefer allocator.free(impression_note);
        const updated_at = c.sqlite3_column_int64(stmt.?, 11);

        return OwnedUserProfile{
            .user_id = uid,
            .nickname = nickname,
            .timezone = timezone,
            .locale = locale,
            .weather_location = weather_location,
            .weather_lat = weather_lat,
            .weather_lon = weather_lon,
            .weather_resolved_name = weather_resolved_name,
            .weather_unit = weather_unit,
            .style_pref = style_pref,
            .impression_note = impression_note,
            .updated_at = updated_at,
        };
    }

    pub fn upsert(self: *UserProfileStore, profile: UserProfile) !void {
        if (profile.user_id.len == 0) return Error.InvalidUserId;

        const sql =
            \\INSERT INTO user_profiles (
            \\    user_id, nickname, timezone, locale, weather_location,
            \\    weather_lat, weather_lon, weather_resolved_name,
            \\    weather_unit, style_pref, impression_note, updated_at
            \\) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
            \\ON CONFLICT(user_id) DO UPDATE SET
            \\    nickname = excluded.nickname,
            \\    timezone = excluded.timezone,
            \\    locale = excluded.locale,
            \\    weather_location = excluded.weather_location,
            \\    weather_lat = excluded.weather_lat,
            \\    weather_lon = excluded.weather_lon,
            \\    weather_resolved_name = excluded.weather_resolved_name,
            \\    weather_unit = excluded.weather_unit,
            \\    style_pref = excluded.style_pref,
            \\    impression_note = excluded.impression_note,
            \\    updated_at = excluded.updated_at;
        ;
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.db, sql, -1, &stmt, null) != c.SQLITE_OK or stmt == null) {
            return Error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt.?);

        const ts = if (profile.updated_at > 0) profile.updated_at else std_compat.time.timestamp();
        const unit = if (profile.weather_unit.len > 0) profile.weather_unit else "C";

        _ = c.sqlite3_bind_text(stmt.?, 1, profile.user_id.ptr, @intCast(profile.user_id.len), SQLITE_STATIC);
        _ = c.sqlite3_bind_text(stmt.?, 2, profile.nickname.ptr, @intCast(profile.nickname.len), SQLITE_STATIC);
        _ = c.sqlite3_bind_text(stmt.?, 3, profile.timezone.ptr, @intCast(profile.timezone.len), SQLITE_STATIC);
        _ = c.sqlite3_bind_text(stmt.?, 4, profile.locale.ptr, @intCast(profile.locale.len), SQLITE_STATIC);
        _ = c.sqlite3_bind_text(stmt.?, 5, profile.weather_location.ptr, @intCast(profile.weather_location.len), SQLITE_STATIC);
        if (profile.weather_lat) |lat| {
            _ = c.sqlite3_bind_double(stmt.?, 6, lat);
        } else {
            _ = c.sqlite3_bind_null(stmt.?, 6);
        }
        if (profile.weather_lon) |lon| {
            _ = c.sqlite3_bind_double(stmt.?, 7, lon);
        } else {
            _ = c.sqlite3_bind_null(stmt.?, 7);
        }
        _ = c.sqlite3_bind_text(stmt.?, 8, profile.weather_resolved_name.ptr, @intCast(profile.weather_resolved_name.len), SQLITE_STATIC);
        _ = c.sqlite3_bind_text(stmt.?, 9, unit.ptr, @intCast(unit.len), SQLITE_STATIC);
        _ = c.sqlite3_bind_text(stmt.?, 10, profile.style_pref.ptr, @intCast(profile.style_pref.len), SQLITE_STATIC);
        _ = c.sqlite3_bind_text(stmt.?, 11, profile.impression_note.ptr, @intCast(profile.impression_note.len), SQLITE_STATIC);
        _ = c.sqlite3_bind_int64(stmt.?, 12, ts);

        if (c.sqlite3_step(stmt.?) != c.SQLITE_DONE) {
            return Error.SqliteStepFailed;
        }
    }

    /// Merge a partial patch into an existing profile (or create a new one).
    pub fn applyPatch(
        self: *UserProfileStore,
        allocator: std.mem.Allocator,
        user_id: []const u8,
        patch: ProfilePatch,
    ) !OwnedUserProfile {
        var existing = try self.get(allocator, user_id);
        defer if (existing) |*e| e.deinit(allocator);

        const merged = UserProfile{
            .user_id = user_id,
            .nickname = util.truncateUtf8(patch.nickname orelse if (existing) |e| e.nickname else "", MAX_FIELD_BYTES),
            .timezone = util.truncateUtf8(patch.timezone orelse if (existing) |e| e.timezone else "", 64),
            .locale = util.truncateUtf8(patch.locale orelse if (existing) |e| e.locale else "", 32),
            .weather_location = util.truncateUtf8(patch.weather_location orelse if (existing) |e| e.weather_location else "", MAX_FIELD_BYTES),
            .weather_lat = patch.weather_lat orelse if (existing) |e| e.weather_lat else null,
            .weather_lon = patch.weather_lon orelse if (existing) |e| e.weather_lon else null,
            .weather_resolved_name = util.truncateUtf8(patch.weather_resolved_name orelse if (existing) |e| e.weather_resolved_name else "", MAX_FIELD_BYTES),
            .weather_unit = patch.weather_unit orelse if (existing) |e| e.weather_unit else "C",
            .style_pref = util.truncateUtf8(patch.style_pref orelse if (existing) |e| e.style_pref else "", MAX_FIELD_BYTES),
            .impression_note = util.truncateUtf8(patch.impression_note orelse if (existing) |e| e.impression_note else "", MAX_IMPRESSION_NOTE_BYTES),
            .updated_at = std_compat.time.timestamp(),
        };

        try self.upsert(merged);
        return (try self.get(allocator, user_id)).?;
    }
};

// ═══════════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════════

test "user profiles store isolates multiple users and merges partial patches" {
    const alloc = std.testing.allocator;
    var store = try UserProfileStore.init(":memory:");
    defer store.deinit();

    var alice = try store.applyPatch(alloc, "user_alice", .{
        .nickname = "Alice",
        .timezone = "Asia/Taipei",
        .weather_location = "Taipei",
        .weather_lat = 25.033,
        .weather_lon = 121.565,
        .weather_resolved_name = "Taipei, Taiwan",
        .weather_unit = "C",
    });
    defer alice.deinit(alloc);

    var bob = try store.applyPatch(alloc, "user_bob", .{
        .nickname = "Bob",
        .weather_unit = "F",
    });
    defer bob.deinit(alloc);

    // Partial update for Alice preserves her weather fields and never touches Bob
    var alice2 = try store.applyPatch(alloc, "user_alice", .{
        .style_pref = "concise",
    });
    defer alice2.deinit(alloc);

    try std.testing.expectEqualStrings("Alice", alice2.nickname);
    try std.testing.expectEqualStrings("Taipei, Taiwan", alice2.weather_resolved_name);
    try std.testing.expectEqualStrings("concise", alice2.style_pref);
    try std.testing.expect(alice2.weather_lat != null);

    var bob_check = (try store.get(alloc, "user_bob")).?;
    defer bob_check.deinit(alloc);
    try std.testing.expectEqualStrings("Bob", bob_check.nickname);
    try std.testing.expectEqualStrings("F", bob_check.weather_unit);
    try std.testing.expectEqualStrings("", bob_check.weather_location);
}

test "formatEphemeralProfileXml masks private location in group chats" {
    const alloc = std.testing.allocator;
    const prof = UserProfile{
        .user_id = "user_a",
        .nickname = "Alice",
        .timezone = "Asia/Taipei",
        .weather_location = "Taipei",
        .weather_resolved_name = "Taipei, Taiwan",
        .weather_unit = "C",
        .style_pref = "direct",
    };

    const dm_xml = (try formatEphemeralProfileXml(alloc, prof, false)).?;
    defer alloc.free(dm_xml);
    try std.testing.expect(std.mem.indexOf(u8, dm_xml, "nickname: Alice") != null);
    try std.testing.expect(std.mem.indexOf(u8, dm_xml, "weather_location: Taipei, Taiwan") != null);

    const group_xml = (try formatEphemeralProfileXml(alloc, prof, true)).?;
    defer alloc.free(group_xml);
    try std.testing.expect(std.mem.indexOf(u8, group_xml, "nickname: Alice") != null);
    try std.testing.expect(std.mem.indexOf(u8, group_xml, "weather_location") == null);
    try std.testing.expect(std.mem.indexOf(u8, group_xml, "Taipei, Taiwan") == null);
}

test "resolveEffectiveUserId prioritizes canonical id over channel sender and session key" {
    const alloc = std.testing.allocator;

    const cc = prompt.ConversationContext{
        .channel = "line",
        .account_id = "bot1",
        .sender_id = "U12345",
    };

    const id1 = try resolveEffectiveUserId(alloc, "canon_alice", cc, "line:bot1:U12345");
    defer alloc.free(id1);
    try std.testing.expectEqualStrings("canon_alice", id1);

    const id2 = try resolveEffectiveUserId(alloc, null, cc, "line:group:C999");
    defer alloc.free(id2);
    try std.testing.expectEqualStrings("line:bot1:U12345", id2);

    const id3 = try resolveEffectiveUserId(alloc, null, null, "cli:default");
    defer alloc.free(id3);
    try std.testing.expectEqualStrings("cli:default", id3);
}

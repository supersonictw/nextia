//! Runtime Human-in-the-Loop (HITL) Confirmation Manager.
//!
//! Pauses sensitive tool executions until the initiating user explicitly
//! approves or rejects the operation within a short TTL (default 5 minutes).
//!
//! Security invariants:
//! - Tokens are 128-bit cryptographically random hex strings compared in
//!   constant time.
//! - Every pending confirmation is bound to `(session_key, user_id)`: another
//!   user in the same group chat cannot approve or consume someone else's
//!   pending operation.
//! - Consume-on-use: once approved or rejected, the token is immediately
//!   removed and cannot be replayed.
//! - Sensitive argument values (password, token, secret, api_key, etc.) are
//!   masked before displaying the confirmation summary to the user.

const std = @import("std");
const std_compat = @import("compat");
const pairing = @import("pairing.zig");
const util = @import("../util.zig");

pub const DEFAULT_CONFIRMATION_TTL_SECS: i64 = 300;
pub const TOKEN_HEX_LEN: usize = 32;
pub const MAX_SUMMARY_ARG_BYTES: usize = 160;
pub const APPROVE_PREFIX = "hitl:approve:";
pub const REJECT_PREFIX = "hitl:reject:";

pub const ResolveError = error{
    NotFound,
    Expired,
    UnauthorizedUser,
    SessionMismatch,
} || std.mem.Allocator.Error;

pub const ResolvedAction = struct {
    tool_name: []u8,
    arguments_json: []u8,

    pub fn deinit(self: *ResolvedAction, allocator: std.mem.Allocator) void {
        allocator.free(self.tool_name);
        allocator.free(self.arguments_json);
    }
};

pub const Resolution = union(enum) {
    approved: ResolvedAction,
    rejected: void,
};

pub const ParsedCallback = struct {
    approved: bool,
    token: []const u8,
};

pub const CreatedConfirmation = struct {
    token: [TOKEN_HEX_LEN]u8,
    masked_summary: []u8,
    expires_at: i64,

    pub fn deinit(self: *CreatedConfirmation, allocator: std.mem.Allocator) void {
        allocator.free(self.masked_summary);
    }
};

const PendingEntry = struct {
    token: [TOKEN_HEX_LEN]u8,
    session_key: []u8,
    user_id: []u8,
    tool_name: []u8,
    arguments_json: []u8,
    masked_summary: []u8,
    created_at: i64,
    expires_at: i64,

    fn deinit(self: *PendingEntry, allocator: std.mem.Allocator) void {
        allocator.free(self.session_key);
        allocator.free(self.user_id);
        allocator.free(self.tool_name);
        allocator.free(self.arguments_json);
        allocator.free(self.masked_summary);
    }
};

const sensitive_arg_keys = [_][]const u8{
    "password",
    "passwd",
    "secret",
    "token",
    "api_key",
    "apikey",
    "authorization",
    "auth",
    "credential",
    "private_key",
    "cookie",
};

fn isSensitiveKey(key: []const u8) bool {
    for (sensitive_arg_keys) |needle| {
        if (containsAsciiIgnoreCase(key, needle)) return true;
    }
    return false;
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Mask sensitive top-level JSON string values for safe display in HITL prompts.
pub fn maskToolArgsJson(allocator: std.mem.Allocator, raw_json: []const u8) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, raw_json, .{}) catch {
        return allocator.dupe(u8, util.truncateUtf8(raw_json, MAX_SUMMARY_ARG_BYTES));
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return allocator.dupe(u8, util.truncateUtf8(raw_json, MAX_SUMMARY_ARG_BYTES));
    }

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.append(allocator, '{');

    var it = parsed.value.object.iterator();
    var first = true;
    while (it.next()) |entry| {
        if (!first) try buf.appendSlice(allocator, ", ");
        first = false;
        try buf.appendSlice(allocator, entry.key_ptr.*);
        try buf.appendSlice(allocator, "=");
        if (isSensitiveKey(entry.key_ptr.*)) {
            try buf.appendSlice(allocator, "***");
        } else {
            switch (entry.value_ptr.*) {
                .string => |s| try buf.appendSlice(allocator, util.truncateUtf8(s, 64)),
                .integer => |n| {
                    const num = try std.fmt.allocPrint(allocator, "{d}", .{n});
                    defer allocator.free(num);
                    try buf.appendSlice(allocator, num);
                },
                .float => |f| {
                    const num = try std.fmt.allocPrint(allocator, "{d:.2}", .{f});
                    defer allocator.free(num);
                    try buf.appendSlice(allocator, num);
                },
                .bool => |b| try buf.appendSlice(allocator, if (b) "true" else "false"),
                .null => try buf.appendSlice(allocator, "null"),
                .array => try buf.appendSlice(allocator, "[...]"),
                .object => try buf.appendSlice(allocator, "{...}"),
                .number_string => |ns| try buf.appendSlice(allocator, ns),
            }
        }
    }
    try buf.append(allocator, '}');

    if (buf.items.len > MAX_SUMMARY_ARG_BYTES) {
        const truncated = try std.fmt.allocPrint(
            allocator,
            "{s}...",
            .{util.truncateUtf8(buf.items, MAX_SUMMARY_ARG_BYTES - 3)},
        );
        buf.deinit(allocator);
        return truncated;
    }
    return buf.toOwnedSlice(allocator);
}

/// Parse an interactive callback payload (`hitl:approve:<token>` / `hitl:reject:<token>`)
/// or text fallback (`/approve <token>` / `/reject <token>`).
pub fn parseCallbackData(raw: []const u8) ?ParsedCallback {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, APPROVE_PREFIX)) {
        const tok = trimmed[APPROVE_PREFIX.len..];
        if (tok.len == TOKEN_HEX_LEN) return .{ .approved = true, .token = tok };
    }
    if (std.mem.startsWith(u8, trimmed, REJECT_PREFIX)) {
        const tok = trimmed[REJECT_PREFIX.len..];
        if (tok.len == TOKEN_HEX_LEN) return .{ .approved = false, .token = tok };
    }
    if (std.mem.startsWith(u8, trimmed, "/approve ")) {
        const tok = std.mem.trim(u8, trimmed["/approve ".len..], " \t");
        if (tok.len == TOKEN_HEX_LEN) return .{ .approved = true, .token = tok };
    }
    if (std.mem.startsWith(u8, trimmed, "/reject ")) {
        const tok = std.mem.trim(u8, trimmed["/reject ".len..], " \t");
        if (tok.len == TOKEN_HEX_LEN) return .{ .approved = false, .token = tok };
    }
    return null;
}

/// Format a user-facing confirmation prompt with masked arguments.
pub fn formatConfirmationPrompt(
    allocator: std.mem.Allocator,
    tool_name: []const u8,
    masked_summary: []const u8,
    token: []const u8,
) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "Confirmation required before executing sensitive tool `{s}`:\n" ++
            "Arguments: {s}\n\n" ++
            "Reply `/approve {s}` to allow or `/reject {s}` to deny (expires in 5 minutes).",
        .{ tool_name, masked_summary, token, token },
    );
}

pub const ConfirmationManager = struct {
    allocator: std.mem.Allocator,
    mu: std_compat.sync.Mutex = .{},
    entries: std.ArrayListUnmanaged(PendingEntry) = .empty,

    pub fn init(allocator: std.mem.Allocator) ConfirmationManager {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ConfirmationManager) void {
        self.mu.lock();
        defer self.mu.unlock();
        for (self.entries.items) |*e| {
            e.deinit(self.allocator);
        }
        self.entries.deinit(self.allocator);
    }

    pub fn pendingCount(self: *ConfirmationManager) usize {
        self.mu.lock();
        defer self.mu.unlock();
        return self.entries.items.len;
    }

    pub fn pruneExpired(self: *ConfirmationManager, now_ts: i64) usize {
        self.mu.lock();
        defer self.mu.unlock();
        return self.pruneExpiredLocked(now_ts);
    }

    fn pruneExpiredLocked(self: *ConfirmationManager, now_ts: i64) usize {
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.entries.items.len) {
            if (now_ts >= self.entries.items[i].expires_at) {
                var e = self.entries.swapRemove(i);
                e.deinit(self.allocator);
                removed += 1;
            } else {
                i += 1;
            }
        }
        return removed;
    }

    pub fn create(
        self: *ConfirmationManager,
        session_key: []const u8,
        user_id: []const u8,
        tool_name: []const u8,
        arguments_json: []const u8,
        ttl_secs: i64,
    ) !CreatedConfirmation {
        const now = std_compat.time.timestamp();
        return self.createAt(session_key, user_id, tool_name, arguments_json, now, ttl_secs);
    }

    pub fn createAt(
        self: *ConfirmationManager,
        session_key: []const u8,
        user_id: []const u8,
        tool_name: []const u8,
        arguments_json: []const u8,
        now_ts: i64,
        ttl_secs: i64,
    ) !CreatedConfirmation {
        var raw_bytes: [16]u8 = undefined;
        std_compat.crypto.random.bytes(&raw_bytes);
        const hex_chars = "0123456789abcdef";
        var token: [TOKEN_HEX_LEN]u8 = undefined;
        for (raw_bytes, 0..) |b, idx| {
            token[idx * 2] = hex_chars[b >> 4];
            token[idx * 2 + 1] = hex_chars[b & 0x0f];
        }

        const effective_ttl = if (ttl_secs > 0) ttl_secs else DEFAULT_CONFIRMATION_TTL_SECS;
        const expires_at = now_ts + effective_ttl;

        const sk = try self.allocator.dupe(u8, session_key);
        errdefer self.allocator.free(sk);
        const uid = try self.allocator.dupe(u8, user_id);
        errdefer self.allocator.free(uid);
        const tn = try self.allocator.dupe(u8, tool_name);
        errdefer self.allocator.free(tn);
        const aj = try self.allocator.dupe(u8, arguments_json);
        errdefer self.allocator.free(aj);
        const ms = try maskToolArgsJson(self.allocator, arguments_json);
        errdefer self.allocator.free(ms);
        const ms_ret = try self.allocator.dupe(u8, ms);
        errdefer self.allocator.free(ms_ret);

        self.mu.lock();
        defer self.mu.unlock();
        _ = self.pruneExpiredLocked(now_ts);
        try self.entries.append(self.allocator, .{
            .token = token,
            .session_key = sk,
            .user_id = uid,
            .tool_name = tn,
            .arguments_json = aj,
            .masked_summary = ms,
            .created_at = now_ts,
            .expires_at = expires_at,
        });

        return .{
            .token = token,
            .masked_summary = ms_ret,
            .expires_at = expires_at,
        };
    }

    /// Resolve a pending confirmation. Enforces constant-time token match,
    /// expiration, session match, and strict user ownership.
    /// Does NOT consume the entry if `UnauthorizedUser` or `SessionMismatch`
    /// is returned, preventing denial-of-service by third parties in groups.
    pub fn resolve(
        self: *ConfirmationManager,
        allocator: std.mem.Allocator,
        token: []const u8,
        session_key: []const u8,
        user_id: []const u8,
        approved: bool,
    ) ResolveError!Resolution {
        return self.resolveAt(allocator, token, session_key, user_id, approved, std_compat.time.timestamp());
    }

    pub fn resolveAt(
        self: *ConfirmationManager,
        allocator: std.mem.Allocator,
        token: []const u8,
        session_key: []const u8,
        user_id: []const u8,
        approved: bool,
        now_ts: i64,
    ) ResolveError!Resolution {
        self.mu.lock();
        defer self.mu.unlock();

        var match_idx: ?usize = null;
        for (self.entries.items, 0..) |*entry, i| {
            if (pairing.constantTimeEq(&entry.token, token)) {
                match_idx = i;
                break;
            }
        }
        const idx = match_idx orelse return ResolveError.NotFound;

        if (now_ts >= self.entries.items[idx].expires_at) {
            var expired = self.entries.swapRemove(idx);
            expired.deinit(self.allocator);
            return ResolveError.Expired;
        }
        if (!std.mem.eql(u8, self.entries.items[idx].session_key, session_key)) {
            return ResolveError.SessionMismatch;
        }
        if (!std.mem.eql(u8, self.entries.items[idx].user_id, user_id)) {
            return ResolveError.UnauthorizedUser;
        }

        // Consume-on-use
        var entry = self.entries.swapRemove(idx);
        defer entry.deinit(self.allocator);

        if (!approved) return .rejected;

        const tn = try allocator.dupe(u8, entry.tool_name);
        errdefer allocator.free(tn);
        const aj = try allocator.dupe(u8, entry.arguments_json);
        return .{ .approved = .{ .tool_name = tn, .arguments_json = aj } };
    }
};

// ═══════════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════════

test "confirmation manager enforces owner binding, consume-on-use, and masks secrets" {
    const alloc = std.testing.allocator;
    var mgr = ConfirmationManager.init(alloc);
    defer mgr.deinit();

    var created = try mgr.createAt(
        "line:group:C1",
        "user_alice",
        "shell",
        "{\"command\":\"deploy\",\"api_key\":\"sk-super-secret\",\"password\":\"hunter2\"}",
        1000,
        300,
    );
    defer created.deinit(alloc);

    // Sensitive fields must be masked
    try std.testing.expect(std.mem.indexOf(u8, created.masked_summary, "sk-super-secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, created.masked_summary, "hunter2") == null);
    try std.testing.expect(std.mem.indexOf(u8, created.masked_summary, "***") != null);

    // Unauthorized user (Bob) in same group cannot approve or consume Alice's token
    try std.testing.expectError(
        ResolveError.UnauthorizedUser,
        mgr.resolveAt(alloc, &created.token, "line:group:C1", "user_bob", true, 1010),
    );
    try std.testing.expectEqual(@as(usize, 1), mgr.pendingCount());

    // Wrong session rejected
    try std.testing.expectError(
        ResolveError.SessionMismatch,
        mgr.resolveAt(alloc, &created.token, "line:group:C2", "user_alice", true, 1010),
    );

    // Original owner approves -> returns raw arguments & consumes token
    const res = try mgr.resolveAt(alloc, &created.token, "line:group:C1", "user_alice", true, 1015);
    switch (res) {
        .approved => |act_val| {
            var act = act_val;
            defer act.deinit(alloc);
            try std.testing.expectEqualStrings("shell", act.tool_name);
            try std.testing.expect(std.mem.indexOf(u8, act.arguments_json, "deploy") != null);
        },
        .rejected => return error.TestUnexpectedResult,
    }

    // Replay must fail
    try std.testing.expectError(
        ResolveError.NotFound,
        mgr.resolveAt(alloc, &created.token, "line:group:C1", "user_alice", true, 1016),
    );
}

test "confirmation manager rejects expired token and cleans up memory" {
    const alloc = std.testing.allocator;
    var mgr = ConfirmationManager.init(alloc);
    defer mgr.deinit();

    var created = try mgr.createAt("s1", "user_a", "file_delete", "{\"path\":\"a.txt\"}", 1000, 300);
    defer created.deinit(alloc);

    try std.testing.expectError(
        ResolveError.Expired,
        mgr.resolveAt(alloc, &created.token, "s1", "user_a", true, 1300),
    );
    try std.testing.expectEqual(@as(usize, 0), mgr.pendingCount());
}

test "parseCallbackData parses hitl postback and slash command forms" {
    const tok = "0123456789abcdef0123456789abcdef";
    const p1 = parseCallbackData("hitl:approve:" ++ tok).?;
    try std.testing.expect(p1.approved);
    try std.testing.expectEqualStrings(tok, p1.token);

    const p2 = parseCallbackData("hitl:reject:" ++ tok).?;
    try std.testing.expect(!p2.approved);

    const p3 = parseCallbackData("/approve " ++ tok).?;
    try std.testing.expect(p3.approved);

    try std.testing.expect(parseCallbackData("hitl:approve:too_short") == null);
}

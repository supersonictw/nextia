//! Session Recap Manager — idle and scheduled session summarization into memory.
//!
//! Tracks per-session recap watermarks (`last_recapped_turn`) so idle sessions
//! are summarized at most once per conversational burst, and builds compact
//! non-system digests scoped to `effective_user_id`.

const std = @import("std");
const std_compat = @import("compat");
const providers = @import("../providers/root.zig");
const ChatMessage = providers.ChatMessage;
const util = @import("../util.zig");

pub const DEFAULT_IDLE_RECAP_SECS: i64 = 1800; // 30 minutes
pub const DEFAULT_MIN_RECAP_TURNS: u64 = 2;
pub const DEFAULT_MAX_DIGEST_CHARS: usize = 2000;

const SessionRecapState = struct {
    last_recapped_turn: u64 = 0,
    last_recapped_at: i64 = 0,
};

pub const RecapManager = struct {
    allocator: std.mem.Allocator,
    idle_threshold_secs: i64 = DEFAULT_IDLE_RECAP_SECS,
    min_turns_delta: u64 = DEFAULT_MIN_RECAP_TURNS,
    mu: std_compat.sync.Mutex = .{},
    states: std.StringHashMapUnmanaged(SessionRecapState) = .empty,

    pub fn init(allocator: std.mem.Allocator) RecapManager {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *RecapManager) void {
        self.mu.lock();
        defer self.mu.unlock();
        var it = self.states.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.states.deinit(self.allocator);
    }

    /// Return true if the session has been idle past `idle_threshold_secs`
    /// and has accumulated at least `min_turns_delta` new turns since its last recap.
    pub fn shouldRecap(
        self: *RecapManager,
        session_key: []const u8,
        last_active_ts: i64,
        turn_count: u64,
        now_ts: i64,
    ) bool {
        if (now_ts - last_active_ts < self.idle_threshold_secs) return false;
        self.mu.lock();
        defer self.mu.unlock();
        const prev_turn = if (self.states.get(session_key)) |st| st.last_recapped_turn else 0;
        if (turn_count <= prev_turn) return false;
        return (turn_count - prev_turn) >= self.min_turns_delta;
    }

    /// Record that `session_key` was recapped up through `turn_count`.
    pub fn markRecapped(self: *RecapManager, session_key: []const u8, turn_count: u64, now_ts: i64) !void {
        self.mu.lock();
        defer self.mu.unlock();
        if (self.states.getPtr(session_key)) |st| {
            st.last_recapped_turn = turn_count;
            st.last_recapped_at = now_ts;
            return;
        }
        const key_copy = try self.allocator.dupe(u8, session_key);
        errdefer self.allocator.free(key_copy);
        try self.states.put(self.allocator, key_copy, .{
            .last_recapped_turn = turn_count,
            .last_recapped_at = now_ts,
        });
    }

    /// Build a compact plain-text digest of user/assistant messages for memory
    /// storage, skipping system prompts and capping total size at `max_chars`.
    pub fn buildDigest(
        allocator: std.mem.Allocator,
        messages: []const ChatMessage,
        max_chars: usize,
    ) !?[]u8 {
        const cap = if (max_chars > 0) max_chars else DEFAULT_MAX_DIGEST_CHARS;
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(allocator);

        var included: usize = 0;
        for (messages) |msg| {
            if (msg.role != .user and msg.role != .assistant) continue;
            const trimmed = std.mem.trim(u8, msg.content, " \t\r\n");
            if (trimmed.len == 0) continue;

            const prefix = if (msg.role == .user) "User: " else "Assistant: ";
            const snippet = util.truncateUtf8(trimmed, 240);
            const needed = prefix.len + snippet.len + 1;
            if (buf.items.len + needed > cap) break;

            try buf.appendSlice(allocator, prefix);
            try buf.appendSlice(allocator, snippet);
            try buf.append(allocator, '\n');
            included += 1;
        }

        if (included == 0) {
            buf.deinit(allocator);
            return null;
        }
        return try buf.toOwnedSlice(allocator);
    }
};

// ═══════════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════════

test "recap manager gates by idle threshold and prevents duplicate recaps" {
    const alloc = std.testing.allocator;
    var mgr = RecapManager.init(alloc);
    defer mgr.deinit();

    // Not idle long enough
    try std.testing.expect(!mgr.shouldRecap("s1", 1000, 3, 2000));
    // Not enough turns
    try std.testing.expect(!mgr.shouldRecap("s1", 1000, 1, 3000));
    // Ready to recap
    try std.testing.expect(mgr.shouldRecap("s1", 1000, 3, 3000));

    try mgr.markRecapped("s1", 3, 3000);
    // Duplicate suppressed
    try std.testing.expect(!mgr.shouldRecap("s1", 1000, 3, 5000));
    // New turns after recap re-enable
    try std.testing.expect(mgr.shouldRecap("s1", 4000, 5, 6000));
}

test "recap buildDigest excludes system messages and respects max_chars" {
    const alloc = std.testing.allocator;
    const msgs = [_]ChatMessage{
        ChatMessage.system("secret system prompt"),
        ChatMessage.user("Please remember my coffee order is latte."),
        ChatMessage.assistant("Noted, you prefer latte."),
    };

    const digest = (try RecapManager.buildDigest(alloc, &msgs, 500)).?;
    defer alloc.free(digest);

    try std.testing.expect(std.mem.indexOf(u8, digest, "secret system prompt") == null);
    try std.testing.expect(std.mem.indexOf(u8, digest, "User: Please remember my coffee order is latte.") != null);
    try std.testing.expect(std.mem.indexOf(u8, digest, "Assistant: Noted, you prefer latte.") != null);
}

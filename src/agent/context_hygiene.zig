//! Context Hygiene & Prefix Cache Protection helpers.
//!
//! Keeps `messages[0]` (system prompt) 100% immutable across turns so LLM
//! prefix caches (Gemini, Anthropic, OpenAI) stay warm, while:
//! 1. Injecting volatile per-turn context (time, conversation context,
//!    user profile, step-budget wrap-up) onto an arena-owned shallow copy of
//!    the tail message without polluting persisted conversation history.
//! 2. Compressing oversized historical `.tool` outputs from earlier turns
//!    before sending them to the provider.

const std = @import("std");
const std_compat = @import("compat");
const providers = @import("../providers/root.zig");
const ChatMessage = providers.ChatMessage;
const ContentPart = providers.ContentPart;
const config_types = @import("../config_types.zig");
const prompt = @import("prompt.zig");
const util = @import("../util.zig");

/// Default maximum characters retained for historical (previous-turn) tool outputs.
pub const DEFAULT_MAX_HISTORICAL_TOOL_CHARS: u32 = 1500;

/// Suffix appended when a historical tool output is truncated.
pub const HISTORICAL_TOOL_TRUNCATED_SUFFIX = "\n... [truncated historical tool output]";

/// Critical wrap-up instruction injected into the ephemeral tail when
/// the agent reaches the soft step budget limit and tools are revoked.
pub const STEP_BUDGET_WRAP_UP_INSTRUCTION =
    "<step_budget_limit priority=\"critical\">" ++
    "You have reached the maximum tool execution step limit for this turn. " ++
    "All tools have been revoked. Do NOT attempt to call any tools. " ++
    "Immediately synthesize and summarize all findings, progress, and any unfinished items truthfully based on what you already have." ++
    "</step_budget_limit>";

/// Hard iteration-limit convergence instruction sent ephemerally when all tool
/// iterations are exhausted.
pub const HARD_WRAP_UP_INSTRUCTION =
    "You have reached the maximum number of tool iterations for this turn. " ++
    "You MUST NOT call any more tools. Summarize what you have accomplished " ++
    "so far and what remains to be done. Respond in the same language the user used.";

/// Ephemeral nudge sent on a single retry when a model returns an empty reply.
pub const EMPTY_RESPONSE_RETRY_INSTRUCTION =
    "Your previous reply was empty. Respond with a direct user-visible answer " ++
    "or call the necessary tool(s). Do not return an empty response.";

pub const EphemeralTailOptions = struct {
    timezone: ?[]const u8 = null,
    /// Optional pre-formatted `<current_time ...>...</current_time>` tag captured
    /// once per turn so intra-turn tool iterations preserve an identical prefix.
    preformatted_time_tag: ?[]const u8 = null,
    conversation_context: ?prompt.ConversationContext = null,
    user_profile_xml: ?[]const u8 = null,
    step_budget_wrap_up: bool = false,
    extra_tail: ?[]const u8 = null,
};

/// Compress `.tool` messages strictly preceding the latest `.user` message
/// when their content exceeds `max_chars`. Current-turn tool results are left
/// intact so the model can reason over fresh tool output.
///
/// Returns `messages` unchanged if `max_chars == 0` or no truncation is needed;
/// otherwise returns a shallow-copied slice allocated from `arena`.
pub fn compressHistoricalToolMessages(
    arena: std.mem.Allocator,
    messages: []ChatMessage,
    max_chars: usize,
) ![]ChatMessage {
    if (max_chars == 0 or messages.len == 0) return messages;

    var last_user_idx: ?usize = null;
    var idx = messages.len;
    while (idx > 0) {
        idx -= 1;
        if (messages[idx].role == .user) {
            last_user_idx = idx;
            break;
        }
    }
    const cutoff = last_user_idx orelse return messages;
    if (cutoff == 0) return messages;

    var needs_compression = false;
    for (messages[0..cutoff]) |msg| {
        if (msg.role == .tool and msg.content.len > max_chars) {
            needs_compression = true;
            break;
        }
    }
    if (!needs_compression) return messages;

    const out = try arena.dupe(ChatMessage, messages);
    for (out[0..cutoff]) |*msg| {
        if (msg.role == .tool and msg.content.len > max_chars) {
            const prefix = util.truncateUtf8(msg.content, max_chars);
            msg.content = try std.fmt.allocPrint(
                arena,
                "{s}{s}",
                .{ prefix, HISTORICAL_TOOL_TRUNCATED_SUFFIX },
            );
        }
    }
    return out;
}

/// Format current wall-clock time as `<current_time timezone="...">YYYY-MM-DD HH:MM TZ</current_time>`.
pub fn formatCurrentTimeTag(
    arena: std.mem.Allocator,
    timezone: []const u8,
) ![]const u8 {
    const offset_secs = config_types.AgentConfig.parseTimezoneOffsetSeconds(timezone) orelse 0;
    const tz_label = if (config_types.AgentConfig.isValidTimezone(timezone)) timezone else "UTC";
    const raw_ts = std_compat.time.timestamp();
    const adjusted_ts = raw_ts + offset_secs;
    const epoch_secs: u64 = if (adjusted_ts > 0) @intCast(adjusted_ts) else 0;
    const es = std.time.epoch.EpochSeconds{ .secs = epoch_secs };
    const epoch_day = es.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = es.getDaySeconds();

    return std.fmt.allocPrint(
        arena,
        "<current_time timezone=\"{s}\">{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} {s}</current_time>",
        .{
            tz_label,
            year_day.year,
            month_day.month.numeric(),
            month_day.day_index + 1,
            day_secs.getHoursIntoDay(),
            day_secs.getMinutesIntoHour(),
            tz_label,
        },
    );
}

/// Format dynamic ConversationContext for ephemeral tail injection.
pub fn formatConversationContextTag(
    arena: std.mem.Allocator,
    cc: prompt.ConversationContext,
) !?[]const u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    var writer: std.Io.Writer.Allocating = .fromArrayList(arena, &buf);
    const w = &writer.writer;

    var has_any = false;
    if (cc.channel) |ch| {
        if (!has_any) try w.writeAll("<conversation_context>\n");
        has_any = true;
        try w.print("channel: {s}\n", .{ch});
    }
    if (cc.is_group) |ig| {
        if (!has_any) try w.writeAll("<conversation_context>\n");
        has_any = true;
        try w.print("chat_type: {s}\n", .{if (ig) "group" else "direct_message"});
        if (ig) {
            if (cc.group_id) |gid| {
                try w.print("group_id: {s}\n", .{gid});
            }
        }
    }
    if (cc.sender_id) |sid| {
        if (!has_any) try w.writeAll("<conversation_context>\n");
        has_any = true;
        try w.print("sender_id: {s}\n", .{sid});
    }
    if (cc.sender_name) |name| {
        if (!has_any) try w.writeAll("<conversation_context>\n");
        has_any = true;
        try w.print("sender_name: {s}\n", .{name});
    }
    if (cc.sender_username) |uname| {
        if (!has_any) try w.writeAll("<conversation_context>\n");
        has_any = true;
        try w.print("sender_username: {s}\n", .{uname});
    }
    if (cc.sender_display_name) |dname| {
        if (!has_any) try w.writeAll("<conversation_context>\n");
        has_any = true;
        try w.print("sender_display_name: {s}\n", .{dname});
    }
    if (cc.sender_uuid) |uuid| {
        if (!has_any) try w.writeAll("<conversation_context>\n");
        has_any = true;
        try w.print("sender_uuid: {s}\n", .{uuid});
    }
    if (cc.sender_number) |num| {
        if (!has_any) try w.writeAll("<conversation_context>\n");
        has_any = true;
        try w.print("sender_phone: {s}\n", .{num});
    }

    if (!has_any) return null;
    try w.writeAll("</conversation_context>");
    buf = writer.toArrayList();
    return try buf.toOwnedSlice(arena);
}

/// Build the ephemeral tail text block from active options, or `null` if empty.
pub fn buildEphemeralTail(
    arena: std.mem.Allocator,
    opts: EphemeralTailOptions,
) !?[]const u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    var writer: std.Io.Writer.Allocating = .fromArrayList(arena, &buf);
    const w = &writer.writer;

    var count: usize = 0;

    if (opts.preformatted_time_tag) |time_tag| {
        if (time_tag.len > 0) {
            try w.writeAll(time_tag);
            count += 1;
        }
    } else if (opts.timezone) |tz| {
        const time_tag = try formatCurrentTimeTag(arena, tz);
        try w.writeAll(time_tag);
        count += 1;
    }

    if (opts.conversation_context) |cc| {
        if (try formatConversationContextTag(arena, cc)) |cc_tag| {
            if (count > 0) try w.writeByte('\n');
            try w.writeAll(cc_tag);
            count += 1;
        }
    }

    if (opts.user_profile_xml) |profile_xml| {
        if (profile_xml.len > 0) {
            if (count > 0) try w.writeByte('\n');
            try w.writeAll(profile_xml);
            count += 1;
        }
    }

    if (opts.extra_tail) |extra| {
        if (extra.len > 0) {
            if (count > 0) try w.writeByte('\n');
            try w.writeAll(extra);
            count += 1;
        }
    }

    if (opts.step_budget_wrap_up) {
        if (count > 0) try w.writeByte('\n');
        try w.writeAll(STEP_BUDGET_WRAP_UP_INSTRUCTION);
        count += 1;
    }

    if (count == 0) return null;
    buf = writer.toArrayList();
    return try buf.toOwnedSlice(arena);
}

/// Append `tail` onto a shallow-copied tail message (the last non-system message)
/// allocated from `arena`. Leaves `messages[0]` (system prompt) and persisted
/// history completely untouched.
pub fn appendEphemeralTail(
    arena: std.mem.Allocator,
    messages: []ChatMessage,
    tail: []const u8,
) ![]ChatMessage {
    if (tail.len == 0 or messages.len == 0) return messages;

    var target_idx: ?usize = null;
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        if (messages[i].role != .system) {
            target_idx = i;
            break;
        }
    }
    const idx = target_idx orelse return messages;

    const out = try arena.dupe(ChatMessage, messages);
    if (out[idx].content_parts) |parts| {
        const new_parts = try arena.alloc(ContentPart, parts.len + 1);
        @memcpy(new_parts[0..parts.len], parts);
        new_parts[parts.len] = .{ .text = tail };
        out[idx].content_parts = new_parts;
    } else if (out[idx].content.len == 0) {
        out[idx].content = tail;
    } else {
        out[idx].content = try std.fmt.allocPrint(
            arena,
            "{s}\n\n{s}",
            .{ out[idx].content, tail },
        );
    }
    return out;
}

/// Append turn-scoped volatile context (`<current_time>`, `<conversation_context>`,
/// `<user_profile>`) onto the latest `.user` message in `messages` so that:
/// 1. `messages[0]` (system prompt) stays byte-identical across turns.
/// 2. Multi-step intra-turn tool calls keep `messages[0..turn_user_idx]`
///    byte-identical for provider prefix caching and never pollute `.tool` outputs.
pub fn appendEphemeralUserContext(
    arena: std.mem.Allocator,
    messages: []ChatMessage,
    tail: []const u8,
) ![]ChatMessage {
    if (tail.len == 0 or messages.len == 0) return messages;

    var target_idx: ?usize = null;
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        if (messages[i].role == .user) {
            target_idx = i;
            break;
        }
    }
    const idx = target_idx orelse return appendEphemeralTail(arena, messages, tail);

    const out = try arena.dupe(ChatMessage, messages);
    if (out[idx].content_parts) |parts| {
        const new_parts = try arena.alloc(ContentPart, parts.len + 1);
        @memcpy(new_parts[0..parts.len], parts);
        new_parts[parts.len] = .{ .text = tail };
        out[idx].content_parts = new_parts;
    } else if (out[idx].content.len == 0) {
        out[idx].content = tail;
    } else {
        out[idx].content = try std.fmt.allocPrint(
            arena,
            "{s}\n\n{s}",
            .{ out[idx].content, tail },
        );
    }
    return out;
}

/// Append an ephemeral step-scoped notice (wrap-up or empty-response retry)
/// without polluting persisted history. If the last message is already `.user`,
/// merges into it to avoid consecutive `.user` turns; otherwise appends a new
/// `.user` message (keeping `.tool` messages pure tool outputs).
pub fn appendEphemeralNotice(
    arena: std.mem.Allocator,
    messages: []ChatMessage,
    notice: []const u8,
) ![]ChatMessage {
    const trimmed = std.mem.trim(u8, notice, " \t\r\n");
    if (trimmed.len == 0) return messages;

    if (messages.len > 0 and messages[messages.len - 1].role == .user) {
        return appendEphemeralTail(arena, messages, trimmed);
    }

    const out = try arena.alloc(ChatMessage, messages.len + 1);
    @memcpy(out[0..messages.len], messages);
    out[messages.len] = ChatMessage.user(trimmed);
    return out;
}
// ═══════════════════════════════════════════════════════════════════════════

test "compressHistoricalToolMessages truncates prior-turn tool output only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const long_tool_output = "x" ** 200;
    var msgs = [_]ChatMessage{
        ChatMessage.system("static system prompt"),
        ChatMessage.user("turn 1"),
        .{ .role = .tool, .content = long_tool_output, .tool_call_id = "call_1" },
        ChatMessage.assistant("turn 1 reply"),
        ChatMessage.user("turn 2"),
        .{ .role = .tool, .content = long_tool_output, .tool_call_id = "call_2" },
    };

    const compressed = try compressHistoricalToolMessages(alloc, &msgs, 50);

    // Prior-turn tool message (index 2) is truncated
    try std.testing.expect(compressed[2].content.len < long_tool_output.len);
    try std.testing.expect(std.mem.endsWith(u8, compressed[2].content, HISTORICAL_TOOL_TRUNCATED_SUFFIX));

    // Current-turn tool message (index 5) is preserved in full
    try std.testing.expectEqualStrings(long_tool_output, compressed[5].content);

    // System prompt and original input slice remain untouched
    try std.testing.expectEqualStrings("static system prompt", compressed[0].content);
    try std.testing.expectEqualStrings(long_tool_output, msgs[2].content);
}

test "compressHistoricalToolMessages disabled when max_chars is zero" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const long_tool_output = "y" ** 200;
    var msgs = [_]ChatMessage{
        ChatMessage.user("turn 1"),
        .{ .role = .tool, .content = long_tool_output, .tool_call_id = "call_1" },
        ChatMessage.user("turn 2"),
    };

    const out = try compressHistoricalToolMessages(arena.allocator(), &msgs, 0);
    try std.testing.expectEqualStrings(long_tool_output, out[1].content);
}

test "appendEphemeralTail appends to last non-system message without mutating system" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var msgs = [_]ChatMessage{
        ChatMessage.system("immutable system"),
        ChatMessage.user("hello"),
    };

    const out = try appendEphemeralTail(arena.allocator(), &msgs, "<current_time>2026-12-28</current_time>");
    try std.testing.expectEqualStrings("immutable system", out[0].content);
    try std.testing.expect(std.mem.indexOf(u8, out[1].content, "hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, out[1].content, "<current_time>2026-12-28</current_time>") != null);
    // Original slice untouched
    try std.testing.expectEqualStrings("hello", msgs[1].content);
}

test "appendEphemeralTail appends text ContentPart when content_parts is set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const parts = [_]ContentPart{
        .{ .text = "look at this" },
    };
    var msgs = [_]ChatMessage{
        ChatMessage.system("immutable system"),
        .{ .role = .user, .content = "", .content_parts = &parts },
    };

    const out = try appendEphemeralTail(arena.allocator(), &msgs, "<step_budget_limit/>");
    try std.testing.expect(out[1].content_parts != null);
    try std.testing.expectEqual(@as(usize, 2), out[1].content_parts.?.len);
    try std.testing.expectEqualStrings("<step_budget_limit/>", out[1].content_parts.?[1].text);
}

test "buildEphemeralTail composes time, conversation_context, user_profile, and step_budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const empty = try buildEphemeralTail(arena.allocator(), .{});
    try std.testing.expect(empty == null);

    const tail = (try buildEphemeralTail(arena.allocator(), .{
        .timezone = "UTC+08:00",
        .conversation_context = .{
            .channel = "line",
            .is_group = true,
            .group_id = "C_group_1",
            .sender_id = "U_alice",
        },
        .user_profile_xml = "<user_profile><nickname>Alice</nickname></user_profile>",
        .step_budget_wrap_up = true,
    })).?;

    try std.testing.expect(std.mem.indexOf(u8, tail, "<current_time timezone=\"UTC+08:00\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, tail, "<conversation_context>") != null);
    try std.testing.expect(std.mem.indexOf(u8, tail, "sender_id: U_alice") != null);
    try std.testing.expect(std.mem.indexOf(u8, tail, "<user_profile><nickname>Alice</nickname></user_profile>") != null);
    try std.testing.expect(std.mem.indexOf(u8, tail, "<step_budget_limit priority=\"critical\">") != null);
}

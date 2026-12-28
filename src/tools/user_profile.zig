//! Multi-user profile tools (`user_profile_get` and `user_profile_save`).
//!
//! Security boundary:
//! - Caller identity (`effective_user_id`) is injected per-turn by
//!   `SessionManager.setTurnToolContext`, NEVER accepted from LLM arguments.
//! - User A can never read or modify User B's profile.
//! - When `weather_location` is updated, it is validated via Open-Meteo
//!   Geocoding API before persisting; invalid locations are rejected without
//!   overwriting the user's previous valid location.

const std = @import("std");
const root = @import("root.zig");
const json_util = @import("../json_util.zig");
const user_profiles = @import("../user_profiles.zig");
const weather = @import("weather.zig");
const Tool = root.Tool;
const ToolResult = root.ToolResult;
const JsonObjectMap = root.JsonObjectMap;

pub const UserProfileGetTool = struct {
    profiles_db_path: ?[]const u8 = null,
    effective_user_id: ?[]const u8 = null,
    is_group: bool = false,

    pub const tool_name = "user_profile_get";
    pub const tool_description =
        "Get the personal profile (nickname, timezone, locale, weather preferences, style, impression note) " ++
        "for the currently interacting user.";
    pub const tool_params =
        \\{"type":"object","properties":{},"additionalProperties":false}
    ;

    pub const vtable = root.ToolVTable(@This());

    pub fn tool(self: *UserProfileGetTool) Tool {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn setContext(self: *UserProfileGetTool, effective_user_id: ?[]const u8, is_group: bool, profiles_db_path: ?[]const u8) void {
        self.effective_user_id = effective_user_id;
        self.is_group = is_group;
        if (profiles_db_path != null) {
            self.profiles_db_path = profiles_db_path;
        }
    }

    pub fn execute(self: *UserProfileGetTool, allocator: std.mem.Allocator, _: JsonObjectMap) !ToolResult {
        const uid = self.effective_user_id orelse return ToolResult.fail("Could not identify current user from context.");
        const db_path = self.profiles_db_path orelse return ToolResult.fail("User profile store is not configured.");

        const db_path_z = try allocator.dupeZ(u8, db_path);
        defer allocator.free(db_path_z);
        var store = user_profiles.UserProfileStore.init(db_path_z) catch return ToolResult.fail("Failed to open user profile store.");
        defer store.deinit();

        var prof = (try store.get(allocator, uid)) orelse {
            return .{ .success = true, .output = try allocator.dupe(u8, "{\"found\":false,\"message\":\"User profile not found.\"}") };
        };
        defer prof.deinit(allocator);

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(allocator);
        try buf.appendSlice(allocator, "{\"found\":true,\"user_id\":");
        try json_util.appendJsonString(&buf, allocator, prof.user_id);
        try buf.appendSlice(allocator, ",\"nickname\":");
        try json_util.appendJsonString(&buf, allocator, prof.nickname);
        try buf.appendSlice(allocator, ",\"timezone\":");
        try json_util.appendJsonString(&buf, allocator, prof.timezone);
        try buf.appendSlice(allocator, ",\"locale\":");
        try json_util.appendJsonString(&buf, allocator, prof.locale);
        if (!self.is_group) {
            try buf.appendSlice(allocator, ",\"weather_location\":");
            try json_util.appendJsonString(&buf, allocator, prof.weather_location);
            try buf.appendSlice(allocator, ",\"weather_resolved_name\":");
            try json_util.appendJsonString(&buf, allocator, prof.weather_resolved_name);
        }
        try buf.appendSlice(allocator, ",\"weather_unit\":");
        try json_util.appendJsonString(&buf, allocator, prof.weather_unit);
        try buf.appendSlice(allocator, ",\"style_pref\":");
        try json_util.appendJsonString(&buf, allocator, prof.style_pref);
        try buf.appendSlice(allocator, ",\"impression_note\":");
        try json_util.appendJsonString(&buf, allocator, prof.impression_note);
        try buf.append(allocator, '}');

        return .{ .success = true, .output = try buf.toOwnedSlice(allocator) };
    }
};

pub const UserProfileSaveTool = struct {
    profiles_db_path: ?[]const u8 = null,
    effective_user_id: ?[]const u8 = null,
    is_group: bool = false,

    pub const tool_name = "user_profile_save";
    pub const tool_description =
        "Partially update the personal profile for the currently interacting user. " ++
        "If weather_location is provided, it is validated via Open-Meteo geocoding before saving.";
    pub const tool_params =
        \\{"type":"object","properties":{"nickname":{"type":"string","description":"Preferred name or nickname."},"timezone":{"type":"string","description":"Timezone (e.g. 'Asia/Taipei' or 'UTC+08:00')."},"locale":{"type":"string","description":"Preferred language/locale (e.g. 'zh-TW', 'en')."},"weather_location":{"type":"string","description":"City/region for weather queries (validated before saving)."},"weather_unit":{"type":"string","enum":["C","F"],"description":"Temperature unit ('C' or 'F')."},"style_pref":{"type":"string","description":"Preferred response style (e.g. concise, formal)."},"impression_note":{"type":"string","description":"Long-term note about user preferences (max 1000 bytes)."}}}
    ;

    pub const vtable = root.ToolVTable(@This());

    pub fn tool(self: *UserProfileSaveTool) Tool {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn setContext(self: *UserProfileSaveTool, effective_user_id: ?[]const u8, is_group: bool, profiles_db_path: ?[]const u8) void {
        self.effective_user_id = effective_user_id;
        self.is_group = is_group;
        if (profiles_db_path != null) {
            self.profiles_db_path = profiles_db_path;
        }
    }

    pub fn execute(self: *UserProfileSaveTool, allocator: std.mem.Allocator, args: JsonObjectMap) !ToolResult {
        const uid = self.effective_user_id orelse return ToolResult.fail("Could not identify current user from context.");
        const db_path = self.profiles_db_path orelse return ToolResult.fail("User profile store is not configured.");

        var patch = user_profiles.ProfilePatch{
            .nickname = root.getString(args, "nickname"),
            .locale = root.getString(args, "locale"),
            .style_pref = root.getString(args, "style_pref"),
            .impression_note = root.getString(args, "impression_note"),
        };

        if (root.getString(args, "timezone")) |tz| {
            if (tz.len > 0 and !user_profiles.isValidProfileTimezone(tz)) {
                return ToolResult.fail("Invalid timezone format. Use 'UTC', 'UTC+HH:MM', or IANA 'Region/City'.");
            }
            patch.timezone = tz;
        }

        if (root.getString(args, "weather_unit")) |raw_unit| {
            patch.weather_unit = user_profiles.normalizeWeatherUnit(raw_unit) orelse
                return ToolResult.fail("Invalid weather_unit: must be 'C' or 'F'.");
        }

        if (patch.impression_note) |note| {
            if (note.len > user_profiles.MAX_IMPRESSION_NOTE_BYTES) {
                return ToolResult.fail("impression_note exceeds 1000-byte limit.");
            }
        }

        var geo_opt: ?weather.GeoLocation = null;
        defer if (geo_opt) |*g| g.deinit(allocator);

        if (root.getString(args, "weather_location")) |raw_loc| {
            const trimmed = std.mem.trim(u8, raw_loc, " \t\r\n");
            if (trimmed.len > 0) {
                geo_opt = (try weather.geocodeLocation(allocator, trimmed, "en")) orelse {
                    return ToolResult.fail("Invalid weather_location: could not resolve location via Open-Meteo geocoding. Existing profile was not modified.");
                };
                patch.weather_location = trimmed;
                patch.weather_lat = geo_opt.?.latitude;
                patch.weather_lon = geo_opt.?.longitude;
                patch.weather_resolved_name = geo_opt.?.resolved_name;
            } else {
                patch.weather_location = "";
                patch.weather_resolved_name = "";
            }
        }

        const db_path_z = try allocator.dupeZ(u8, db_path);
        defer allocator.free(db_path_z);
        var store = user_profiles.UserProfileStore.init(db_path_z) catch return ToolResult.fail("Failed to open user profile store.");
        defer store.deinit();

        var saved = try store.applyPatch(allocator, uid, patch);
        defer saved.deinit(allocator);

        const msg = try std.fmt.allocPrint(
            allocator,
            "Profile updated for user '{s}'.",
            .{saved.user_id},
        );
        return .{ .success = true, .output = msg };
    }
};

// ═══════════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════════

test "user_profile_save validates weather_location and preserves existing on failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try @import("compat").fs.Dir.wrap(tmp.dir).realpathAlloc(alloc, ".");
    defer alloc.free(tmp_path);
    const db_path = try std.fs.path.join(alloc, &.{ tmp_path, "profiles.db" });
    defer alloc.free(db_path);

    var save_tool = UserProfileSaveTool{};
    save_tool.setContext("user_a", false, db_path);

    var get_tool = UserProfileGetTool{};
    get_tool.setContext("user_a", false, db_path);

    // Valid save
    var args1 = try root.parseTestArgs("{\"nickname\":\"Alice\",\"weather_location\":\"Taipei\",\"weather_unit\":\"C\"}");
    defer args1.deinit();
    const res1 = try save_tool.execute(alloc, args1.value.object);
    defer alloc.free(res1.output);
    try std.testing.expect(res1.success);

    // Invalid location must fail without overwriting Taipei
    var args2 = try root.parseTestArgs("{\"weather_location\":\"__invalid__\"}");
    defer args2.deinit();
    const res2 = try save_tool.execute(alloc, args2.value.object);
    try std.testing.expect(!res2.success);

    // Verify Taipei is still intact in DM, and masked in group chat
    var empty_args = try root.parseTestArgs("{}");
    defer empty_args.deinit();
    const dm_res = try get_tool.execute(alloc, empty_args.value.object);
    defer alloc.free(dm_res.output);
    try std.testing.expect(dm_res.success);
    try std.testing.expect(std.mem.indexOf(u8, dm_res.output, "Taipei, TestLand") != null);

    get_tool.setContext("user_a", true, db_path);
    const grp_res = try get_tool.execute(alloc, empty_args.value.object);
    defer alloc.free(grp_res.output);
    try std.testing.expect(grp_res.success);
    try std.testing.expect(std.mem.indexOf(u8, grp_res.output, "weather_location") == null);
}

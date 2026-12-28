//! Weather tool powered by Open-Meteo (zero API key, HTTPS-only).
//!
//! - Uses `https://geocoding-api.open-meteo.com/v1/search` to resolve and
//!   validate city/region names into coordinates.
//! - Uses `https://api.open-meteo.com/v1/forecast` to fetch current weather
//!   and optional 3-day daily forecast.
//! - Integrates with multi-user `user_profiles`: when `location` is omitted,
//!   automatically falls back to the caller's saved coordinates and unit.
//! - Includes a bounded in-memory TTL cache (64 entries, 10 min TTL).

const std = @import("std");
const builtin = @import("builtin");
const std_compat = @import("compat");
const root = @import("root.zig");
const http_util = @import("../http_util.zig");
const url_percent = @import("../url_percent.zig");
const user_profiles = @import("../user_profiles.zig");
const Tool = root.Tool;
const ToolResult = root.ToolResult;
const JsonObjectMap = root.JsonObjectMap;

const GEOCODING_BASE_URL = "https://geocoding-api.open-meteo.com/v1/search";
const FORECAST_BASE_URL = "https://api.open-meteo.com/v1/forecast";
const DEFAULT_TIMEOUT_SECS = "15";
const CACHE_TTL_SECS: i64 = 600;
const MAX_CACHE_ENTRIES: usize = 64;

pub const GeoLocation = struct {
    name: []u8,
    country: []u8,
    resolved_name: []u8,
    latitude: f64,
    longitude: f64,
    timezone: []u8,

    pub fn deinit(self: *GeoLocation, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.country);
        allocator.free(self.resolved_name);
        allocator.free(self.timezone);
    }
};

pub const WmoInfo = struct {
    emoji: []const u8,
    description: []const u8,
};

pub fn wmoWeatherInfo(code: i64) WmoInfo {
    return switch (code) {
        0 => .{ .emoji = "☀️", .description = "Clear sky" },
        1 => .{ .emoji = "🌤️", .description = "Mainly clear" },
        2 => .{ .emoji = "⛅", .description = "Partly cloudy" },
        3 => .{ .emoji = "☁️", .description = "Overcast" },
        45, 48 => .{ .emoji = "🌫️", .description = "Fog" },
        51, 53, 55, 56, 57 => .{ .emoji = "🌦️", .description = "Drizzle" },
        61, 63, 65, 66, 67 => .{ .emoji = "🌧️", .description = "Rain" },
        71, 73, 75, 77 => .{ .emoji = "❄️", .description = "Snow" },
        80, 81, 82 => .{ .emoji = "🌧️", .description = "Rain showers" },
        85, 86 => .{ .emoji = "🌨️", .description = "Snow showers" },
        95, 96, 99 => .{ .emoji = "⛈️", .description = "Thunderstorm" },
        else => .{ .emoji = "🌡️", .description = "Unknown" },
    };
}

pub fn buildGeocodingUrl(allocator: std.mem.Allocator, location: []const u8, lang: []const u8) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, GEOCODING_BASE_URL ++ "?name=");
    try url_percent.appendPercentEncodedList(&buf, allocator, location);
    try buf.appendSlice(allocator, "&count=1&language=");
    try url_percent.appendPercentEncodedList(&buf, allocator, lang);
    try buf.appendSlice(allocator, "&format=json");
    return buf.toOwnedSlice(allocator);
}

pub fn buildForecastUrl(
    allocator: std.mem.Allocator,
    lat: f64,
    lon: f64,
    unit: []const u8,
    forecast_days: u8,
) ![]u8 {
    const temp_unit = if (std.ascii.eqlIgnoreCase(unit, "F")) "fahrenheit" else "celsius";
    const days: u8 = @min(@max(forecast_days, 1), 7);
    return std.fmt.allocPrint(
        allocator,
        FORECAST_BASE_URL ++
            "?latitude={d:.4}&longitude={d:.4}" ++
            "&current=temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m" ++
            "&daily=weather_code,temperature_2m_max,temperature_2m_min" ++
            "&temperature_unit={s}&wind_speed_unit=kmh&timezone=auto&forecast_days={d}",
        .{ lat, lon, temp_unit, days },
    );
}

pub fn parseGeocodingResponse(allocator: std.mem.Allocator, body: []const u8) !?GeoLocation {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;

    const results_val = parsed.value.object.get("results") orelse return null;
    if (results_val != .array or results_val.array.items.len == 0) return null;
    const first = results_val.array.items[0];
    if (first != .object) return null;

    const name_str = if (first.object.get("name")) |v| (if (v == .string) v.string else "") else "";
    if (name_str.len == 0) return null;

    const lat = jsonNumberToF64(first.object.get("latitude") orelse return null) orelse return null;
    const lon = jsonNumberToF64(first.object.get("longitude") orelse return null) orelse return null;

    const country_str = if (first.object.get("country")) |v| (if (v == .string) v.string else "") else "";
    const tz_str = if (first.object.get("timezone")) |v| (if (v == .string) v.string else "") else "";

    const name = try allocator.dupe(u8, name_str);
    errdefer allocator.free(name);
    const country = try allocator.dupe(u8, country_str);
    errdefer allocator.free(country);
    const resolved_name = if (country_str.len > 0)
        try std.fmt.allocPrint(allocator, "{s}, {s}", .{ name_str, country_str })
    else
        try allocator.dupe(u8, name_str);
    errdefer allocator.free(resolved_name);
    const timezone = try allocator.dupe(u8, tz_str);
    errdefer allocator.free(timezone);

    return GeoLocation{
        .name = name,
        .country = country,
        .resolved_name = resolved_name,
        .latitude = lat,
        .longitude = lon,
        .timezone = timezone,
    };
}

pub fn formatForecastResponse(
    allocator: std.mem.Allocator,
    location_label: []const u8,
    unit: []const u8,
    include_forecast: bool,
    body: []const u8,
) !?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;

    const cur_val = parsed.value.object.get("current") orelse return null;
    if (cur_val != .object) return null;

    const temp = jsonNumberToF64(cur_val.object.get("temperature_2m") orelse return null) orelse return null;
    const feels = jsonNumberToF64(cur_val.object.get("apparent_temperature") orelse cur_val.object.get("temperature_2m").?) orelse temp;
    const humidity = jsonNumberToI64(cur_val.object.get("relative_humidity_2m")) orelse 0;
    const wmo_code = jsonNumberToI64(cur_val.object.get("weather_code")) orelse -1;
    const wind = jsonNumberToF64(cur_val.object.get("wind_speed_10m") orelse std.json.Value{ .float = 0.0 }) orelse 0.0;

    const info = wmoWeatherInfo(wmo_code);
    const unit_sym = if (std.ascii.eqlIgnoreCase(unit, "F")) "°F" else "°C";

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    var writer: std.Io.Writer.Allocating = .fromArrayList(allocator, &buf);
    const w = &writer.writer;

    try w.print(
        "{s}: {s} {s}, Temp: {d:.1}{s} (Feels like: {d:.1}{s}), Humidity: {d}%, Wind: {d:.1} km/h",
        .{ location_label, info.emoji, info.description, temp, unit_sym, feels, unit_sym, humidity, wind },
    );

    if (include_forecast) {
        if (parsed.value.object.get("daily")) |daily_val| {
            if (daily_val == .object) {
                const times = daily_val.object.get("time");
                const codes = daily_val.object.get("weather_code");
                const tmaxs = daily_val.object.get("temperature_2m_max");
                const tmins = daily_val.object.get("temperature_2m_min");
                if (times != null and times.? == .array and
                    codes != null and codes.? == .array and
                    tmaxs != null and tmaxs.? == .array and
                    tmins != null and tmins.? == .array)
                {
                    const n = @min(
                        @min(times.?.array.items.len, codes.?.array.items.len),
                        @min(tmaxs.?.array.items.len, tmins.?.array.items.len),
                    );
                    if (n > 0) {
                        try w.writeAll("\nForecast:");
                        for (0..n) |i| {
                            const date_str = if (times.?.array.items[i] == .string) times.?.array.items[i].string else "?";
                            const dcode = jsonNumberToI64(codes.?.array.items[i]) orelse -1;
                            const dinfo = wmoWeatherInfo(dcode);
                            const hi = jsonNumberToF64(tmaxs.?.array.items[i]) orelse 0.0;
                            const lo = jsonNumberToF64(tmins.?.array.items[i]) orelse 0.0;
                            try w.print(
                                "\n- {s}: {s} {s} ({d:.1}{s} .. {d:.1}{s})",
                                .{ date_str, dinfo.emoji, dinfo.description, lo, unit_sym, hi, unit_sym },
                            );
                        }
                    }
                }
            }
        }
    }

    buf = writer.toArrayList();
    return try buf.toOwnedSlice(allocator);
}

fn jsonNumberToF64(val: std.json.Value) ?f64 {
    return switch (val) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

fn jsonNumberToI64(val: ?std.json.Value) ?i64 {
    const v = val orelse return null;
    return switch (v) {
        .integer => |i| i,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

/// Resolve a location name via Open-Meteo Geocoding API.
/// In unit tests (`builtin.is_test`), returns a deterministic stub for
/// non-empty locations (rejecting `"__invalid__"` to exercise error paths)
/// without making external network requests.
pub fn geocodeLocation(allocator: std.mem.Allocator, location: []const u8, lang: []const u8) !?GeoLocation {
    const trimmed = std.mem.trim(u8, location, " \t\r\n");
    if (trimmed.len == 0) return null;

    if (builtin.is_test) {
        if (std.mem.eql(u8, trimmed, "__invalid__")) return null;
        return GeoLocation{
            .name = try allocator.dupe(u8, trimmed),
            .country = try allocator.dupe(u8, "TestLand"),
            .resolved_name = try std.fmt.allocPrint(allocator, "{s}, TestLand", .{trimmed}),
            .latitude = 25.0330,
            .longitude = 121.5654,
            .timezone = try allocator.dupe(u8, "Asia/Taipei"),
        };
    }

    const url = try buildGeocodingUrl(allocator, trimmed, lang);
    defer allocator.free(url);

    const body = http_util.curlGet(allocator, url, &.{}, DEFAULT_TIMEOUT_SECS) catch return null;
    defer allocator.free(body);

    return parseGeocodingResponse(allocator, body);
}

const CacheEntry = struct {
    key: []u8,
    value: []u8,
    created_at: i64,
};

pub const WeatherTool = struct {
    /// Path to the SQLite user profiles database (borrowed or null if unset).
    profiles_db_path: ?[]const u8 = null,
    /// Trusted per-turn user ID set by SessionManager (never from LLM args).
    effective_user_id: ?[]const u8 = null,
    is_group: bool = false,
    cache_mu: std_compat.sync.Mutex = .{},
    cache: std.ArrayListUnmanaged(CacheEntry) = .empty,

    pub const tool_name = "weather";
    pub const tool_description =
        "Fetch current weather and optional 3-day forecast via Open-Meteo (no API key required). " ++
        "If location is omitted, uses the current user's saved profile location and preferred unit.";
    pub const tool_params =
        \\{"type":"object","properties":{"location":{"type":"string","description":"City or region name (optional if user profile has a saved location)."},"unit":{"type":"string","enum":["C","F"],"description":"Temperature unit ('C' or 'F'). Defaults to user preference or 'C'."},"forecast":{"type":"boolean","description":"Include 3-day daily forecast. Default: false."},"lang":{"type":"string","description":"Language code for geocoding (e.g. 'zh', 'en', 'ja'). Default: 'en'."}}}
    ;

    pub const vtable = root.ToolVTable(@This());

    pub fn tool(self: *WeatherTool) Tool {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn setContext(self: *WeatherTool, effective_user_id: ?[]const u8, is_group: bool, profiles_db_path: ?[]const u8) void {
        self.effective_user_id = effective_user_id;
        self.is_group = is_group;
        if (profiles_db_path != null) {
            self.profiles_db_path = profiles_db_path;
        }
    }

    pub fn deinit(self: *WeatherTool, allocator: std.mem.Allocator) void {
        for (self.cache.items) |entry| {
            allocator.free(entry.key);
            allocator.free(entry.value);
        }
        self.cache.deinit(allocator);
        allocator.destroy(self);
    }

    fn cacheGet(self: *WeatherTool, allocator: std.mem.Allocator, key: []const u8) !?[]u8 {
        self.cache_mu.lock();
        defer self.cache_mu.unlock();
        const now = std_compat.time.timestamp();
        for (self.cache.items) |entry| {
            if (std.mem.eql(u8, entry.key, key) and (now - entry.created_at) < CACHE_TTL_SECS) {
                return try allocator.dupe(u8, entry.value);
            }
        }
        return null;
    }

    fn cachePut(self: *WeatherTool, allocator: std.mem.Allocator, key: []const u8, value: []const u8) void {
        self.cache_mu.lock();
        defer self.cache_mu.unlock();
        const now = std_compat.time.timestamp();
        for (self.cache.items) |*entry| {
            if (std.mem.eql(u8, entry.key, key)) {
                const new_val = allocator.dupe(u8, value) catch return;
                allocator.free(entry.value);
                entry.value = new_val;
                entry.created_at = now;
                return;
            }
        }
        if (self.cache.items.len >= MAX_CACHE_ENTRIES) {
            const oldest = self.cache.orderedRemove(0);
            allocator.free(oldest.key);
            allocator.free(oldest.value);
        }
        const k_copy = allocator.dupe(u8, key) catch return;
        const v_copy = allocator.dupe(u8, value) catch {
            allocator.free(k_copy);
            return;
        };
        self.cache.append(allocator, .{ .key = k_copy, .value = v_copy, .created_at = now }) catch {
            allocator.free(k_copy);
            allocator.free(v_copy);
        };
    }

    pub fn execute(self: *WeatherTool, allocator: std.mem.Allocator, args: JsonObjectMap) !ToolResult {
        const arg_location = root.getString(args, "location");
        const arg_unit = root.getString(args, "unit");
        const forecast = root.getBool(args, "forecast") orelse false;
        const lang = root.getString(args, "lang") orelse "en";

        var unit: []const u8 = "C";
        if (arg_unit) |u| {
            unit = user_profiles.normalizeWeatherUnit(u) orelse return ToolResult.fail("Invalid unit: must be 'C' or 'F'.");
        }

        var lat: ?f64 = null;
        var lon: ?f64 = null;
        var label_owned: ?[]u8 = null;
        defer if (label_owned) |l| allocator.free(l);

        if (arg_location != null and std.mem.trim(u8, arg_location.?, " \t\r\n").len > 0) {
            var geo = (try geocodeLocation(allocator, arg_location.?, lang)) orelse {
                return ToolResult.fail("Location not found via Open-Meteo geocoding.");
            };
            defer geo.deinit(allocator);
            lat = geo.latitude;
            lon = geo.longitude;
            label_owned = try allocator.dupe(u8, geo.resolved_name);
        } else if (self.effective_user_id) |uid| {
            if (self.profiles_db_path) |db_path| {
                const db_path_z = try allocator.dupeZ(u8, db_path);
                defer allocator.free(db_path_z);
                if (user_profiles.UserProfileStore.init(db_path_z)) |store_val| {
                    var store = store_val;
                    defer store.deinit();
                    if (try store.get(allocator, uid)) |prof_val| {
                        var prof = prof_val;
                        defer prof.deinit(allocator);
                        if (arg_unit == null and prof.weather_unit.len > 0) {
                            unit = user_profiles.normalizeWeatherUnit(prof.weather_unit) orelse "C";
                        }
                        if (prof.weather_lat != null and prof.weather_lon != null) {
                            lat = prof.weather_lat;
                            lon = prof.weather_lon;
                            const lbl = if (prof.weather_resolved_name.len > 0) prof.weather_resolved_name else prof.weather_location;
                            label_owned = try allocator.dupe(u8, if (lbl.len > 0) lbl else "Saved location");
                        } else if (prof.weather_location.len > 0) {
                            if (try geocodeLocation(allocator, prof.weather_location, lang)) |geo_val| {
                                var geo = geo_val;
                                defer geo.deinit(allocator);
                                lat = geo.latitude;
                                lon = geo.longitude;
                                label_owned = try allocator.dupe(u8, geo.resolved_name);
                            }
                        }
                    }
                } else |_| {}
            }
        }

        if (lat == null or lon == null) {
            return ToolResult.fail("No location provided and no saved weather location in user profile.");
        }

        const label = label_owned orelse "Location";
        const cache_key = try std.fmt.allocPrint(allocator, "{d:.3},{d:.3}:{s}:{any}", .{ lat.?, lon.?, unit, forecast });
        defer allocator.free(cache_key);

        if (try self.cacheGet(allocator, cache_key)) |hit| {
            return .{ .success = true, .output = hit };
        }

        if (builtin.is_test) {
            const stub_body =
                \\{"current":{"temperature_2m":24.5,"apparent_temperature":25.0,"relative_humidity_2m":68,"weather_code":1,"wind_speed_10m":11.2},"daily":{"time":["2026-12-28","2026-12-29","2026-12-30"],"weather_code":[1,2,61],"temperature_2m_max":[26.0,25.0,22.0],"temperature_2m_min":[19.0,18.5,17.0]}}
            ;
            const formatted = (try formatForecastResponse(allocator, label, unit, forecast, stub_body)) orelse
                return ToolResult.fail("Failed to format weather response.");
            self.cachePut(allocator, cache_key, formatted);
            return .{ .success = true, .output = formatted };
        }

        const url = try buildForecastUrl(allocator, lat.?, lon.?, unit, if (forecast) 3 else 1);
        defer allocator.free(url);

        const body = http_util.curlGet(allocator, url, &.{}, DEFAULT_TIMEOUT_SECS) catch {
            return ToolResult.fail("Failed to fetch weather from Open-Meteo.");
        };
        defer allocator.free(body);

        const formatted = (try formatForecastResponse(allocator, label, unit, forecast, body)) orelse {
            return ToolResult.fail("Unexpected weather API response format.");
        };
        self.cachePut(allocator, cache_key, formatted);
        return .{ .success = true, .output = formatted };
    }
};

// ═══════════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════════

test "weather builds properly encoded HTTPS Open-Meteo URLs" {
    const alloc = std.testing.allocator;
    const geo_url = try buildGeocodingUrl(alloc, "New York", "zh");
    defer alloc.free(geo_url);
    try std.testing.expect(std.mem.startsWith(u8, geo_url, "https://geocoding-api.open-meteo.com/v1/search?name=New%20York"));

    const fc_url = try buildForecastUrl(alloc, 25.0330, 121.5654, "F", 3);
    defer alloc.free(fc_url);
    try std.testing.expect(std.mem.startsWith(u8, fc_url, "https://api.open-meteo.com/v1/forecast?"));
    try std.testing.expect(std.mem.indexOf(u8, fc_url, "temperature_unit=fahrenheit") != null);
    try std.testing.expect(std.mem.indexOf(u8, fc_url, "forecast_days=3") != null);
}

test "weather parses geocoding and forecast JSON cleanly" {
    const alloc = std.testing.allocator;
    const geo_json =
        \\{"results":[{"name":"Taipei","country":"Taiwan","latitude":25.0478,"longitude":121.5319,"timezone":"Asia/Taipei"}]}
    ;
    var geo = (try parseGeocodingResponse(alloc, geo_json)).?;
    defer geo.deinit(alloc);
    try std.testing.expectEqualStrings("Taipei, Taiwan", geo.resolved_name);
    try std.testing.expectEqualStrings("Asia/Taipei", geo.timezone);

    const fc_json =
        \\{"current":{"temperature_2m":23.4,"apparent_temperature":24.1,"relative_humidity_2m":70,"weather_code":2,"wind_speed_10m":9.5},"daily":{"time":["2026-12-28","2026-12-29"],"weather_code":[2,61],"temperature_2m_max":[25.0,21.0],"temperature_2m_min":[18.0,16.0]}}
    ;
    const out = (try formatForecastResponse(alloc, geo.resolved_name, "C", true, fc_json)).?;
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "Taipei, Taiwan:") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "23.4°C") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Forecast:") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "2026-12-29:") != null);
}

test "weather tool executes with explicit location and caches result" {
    const alloc = std.testing.allocator;
    const wt = try alloc.create(WeatherTool);
    wt.* = .{};
    defer wt.deinit(alloc);

    var parsed = try root.parseTestArgs("{\"location\":\"Taipei\",\"forecast\":true}");
    defer parsed.deinit();

    const res = try wt.execute(alloc, parsed.value.object);
    defer alloc.free(res.output);
    try std.testing.expect(res.success);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "Taipei, TestLand") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "Forecast:") != null);
}

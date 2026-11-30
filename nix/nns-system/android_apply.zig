//! Native Android settings applier. The Python implementation defines the wire protocol.
//! All owned data uses the process arena: plans and journal snapshots live until exit.
const std = @import("std");

pub fn main(init: std.process.Init) void {
    const status = mainInner(init) catch |err| status: {
        std.Io.File.stderr().writeStreamingAll(init.io, @errorName(err)) catch {};
        std.Io.File.stderr().writeStreamingAll(init.io, "\n") catch {};
        break :status @as(u8, 1);
    };
    std.process.exit(status);
}

const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const Object = std.json.ObjectMap;
const Wants = std.StringArrayHashMapUnmanaged(Want);
const Want = struct { label: []const u8, state: []const u8 };
const Change = struct {
    app: ?[]const u8,
    key: []const u8,
    label: []const u8,
    current: ?[]const u8,
    wanted: ?[]const u8,
    restore: bool = false,
};
const Dump = struct {
    requested: std.StringHashMapUnmanaged(void) = .empty,
    runtime: std.StringHashMapUnmanaged([]const u8) = .empty,
    enabled: []const u8 = "0",
    suspended: bool = false,
};
const Result = struct { ok: bool, output: []const u8 };
const allow = "1,1,0";
const deny = "0,1,1";
const ask = "0,0,0";
const permission_prefix = "android.permission.";
// Bound external input while allowing large package dumps and generated profiles.
const input_size_max = 16 * 1024 * 1024;
const input_limit: std.Io.Limit = .limited(input_size_max);

fn mainInner(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const usage = "usage: nns-android-apply {apply,plan,restore} " ++
        "[--profile PROFILE] --state STATE [--dry-run]\n";
    if (args.len == 2 and (eq(args[1], "--help") or eq(args[1], "-h"))) {
        try std.Io.File.stdout().writeStreamingAll(init.io, usage);
        return 0;
    }
    if (args.len < 2) {
        try std.Io.File.stderr().writeStreamingAll(init.io, usage);
        return 2;
    }
    const restoring = eq(args[1], "restore");
    if (!restoring and !eq(args[1], "apply") and !eq(args[1], "plan")) {
        try std.Io.File.stderr().writeStreamingAll(init.io, usage);
        return 2;
    }
    var profile_path: ?[]const u8 = null;
    var state_path: ?[]const u8 = null;
    var dry_run = eq(args[1], "plan");
    var index: usize = 2;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (eq(arg, "--help") or eq(arg, "-h")) {
            try std.Io.File.stdout().writeStreamingAll(init.io, usage);
            return 0;
        }
        if (eq(arg, "--dry-run") and !restoring) {
            dry_run = true;
            continue;
        }
        const separator = std.mem.indexOfScalar(u8, arg, '=');
        const name = arg[0 .. separator orelse arg.len];
        if (eq(name, "--state") or (eq(name, "--profile") and !restoring)) {
            const value = if (separator) |offset| arg[offset + 1 ..] else value: {
                index += 1;
                if (index == args.len) {
                    try std.Io.File.stderr().writeStreamingAll(init.io, usage);
                    return 2;
                }
                break :value args[index];
            };
            if (eq(name, "--state")) state_path = value else profile_path = value;
        } else {
            try std.Io.File.stderr().writeStreamingAll(init.io, usage);
            return 2;
        }
    }
    if (state_path == null or (!restoring and profile_path == null)) {
        try std.Io.File.stderr().writeStreamingAll(init.io, usage);
        return 2;
    }
    var applier: Applier = .{ .arena = arena, .io = init.io, .dry_run = dry_run };
    try applier.initialize(profile_path, state_path.?);
    defer applier.state.close(init.io);
    const lock = try applier.state.createFile(init.io, "build.lock", .{});
    defer lock.close(init.io);
    if (!try lock.tryLock(init.io, .exclusive)) {
        try std.Io.File.stderr().writeStreamingAll(init.io, "another Android apply is running\n");
        return 1;
    }
    defer lock.unlock(init.io);
    // Read the originals under the same lock used for all journal updates.
    try applier.loadJournal();
    if (restoring) return applier.restore();
    if (!valueEqual(get(applier.profile, "schemaVersion"), .{ .integer = 1 })) {
        try applier.line("FAIL profile schemaVersion is not 1", .{});
        return 2;
    }
    const user = get(applier.android, "user");
    if (user != .null) {
        const user_number = try integer(user);
        if (user_number != 0) {
            try applier.line("FAIL only Android user 0 is supported", .{});
            return 2;
        }
    }
    try validateProfile(applier.profile);
    return applier.apply();
}

const Applier = struct {
    arena: Allocator,
    io: std.Io,
    dry_run: bool,
    state: std.Io.Dir = undefined,
    profile: Value = .null,
    android: Value = .null,
    journal: Value = .null,
    changes: std.ArrayList(Change) = .empty,
    warnings: std.ArrayList([]const u8) = .empty,
    failures: std.ArrayList([]const u8) = .empty,
    dumps: std.StringHashMapUnmanaged(?*Dump) = .empty,

    fn initialize(self: *Applier, profile_path: ?[]const u8, state_path: []const u8) !void {
        self.state = try std.Io.Dir.cwd().createDirPathOpen(self.io, state_path, .{
            // fchmod requires a readable descriptor, not Linux O_PATH.
            .open_options = .{ .iterate = true },
        });
        try self.state.setPermissions(self.io, .fromMode(0o700));
        self.journal = .{ .object = .empty };
        try self.journal.object.put(self.arena, "apps", .{ .object = .empty });
        try self.journal.object.put(self.arena, "system", .{ .object = .empty });
        if (profile_path) |path| {
            const source = try std.Io.Dir.cwd().readFileAlloc(
                self.io,
                path,
                self.arena,
                input_limit,
            );
            self.profile = (try std.json.parseFromSlice(Value, self.arena, source, .{
                .allocate = .alloc_always,
            })).value;
            self.android = get(self.profile, "android");
        }
    }

    fn loadJournal(self: *Applier) !void {
        const source = self.state.readFileAlloc(
            self.io,
            "journal.json",
            self.arena,
            input_limit,
        ) catch |err|
            switch (err) {
                error.FileNotFound => return,
                else => return err,
            };
        const loaded = (try std.json.parseFromSlice(Value, self.arena, source, .{
            .allocate = .alloc_always,
        })).value;
        try validateJournal(loaded);
        for ([_][]const u8{ "apps", "system" }) |scope| {
            if (has(loaded, scope)) {
                try self.journal.object.put(self.arena, scope, get(loaded, scope));
            }
        }
    }

    fn line(self: *Applier, comptime format: []const u8, args: anytype) !void {
        const text = try self.arena.print(format ++ "\n", args);
        try std.Io.File.stdout().writeStreamingAll(self.io, text);
    }

    fn warning(self: *Applier, comptime format: []const u8, args: anytype) !void {
        try self.warnings.append(self.arena, try self.arena.print(format, args));
    }

    fn failure(self: *Applier, comptime format: []const u8, args: anytype) !void {
        try self.failures.append(self.arena, try self.arena.print(format, args));
    }

    fn scalar(self: *Applier, value: Value) ![]const u8 {
        return switch (value) {
            .string, .number_string => |text| text,
            .integer => |number| self.arena.print("{d}", .{number}),
            .float => |number| pythonFloat(self.arena, number),
            .bool => |boolean| if (boolean) "True" else "False",
            .null => "None",
            else => error.InvalidScalar,
        };
    }

    fn run(self: *Applier, argv: []const []const u8) !Result {
        const result = std.process.run(self.arena, self.io, .{
            .argv = argv,
            .stdout_limit = input_limit,
            .stderr_limit = input_limit,
        }) catch |err| {
            if (err == error.FileNotFound) {
                return .{
                    .ok = false,
                    .output = try self.arena.print("{s}: not found", .{argv[0]}),
                };
            }
            return err;
        };
        return .{
            .ok = switch (result.term) {
                .exited => |code| code == 0,
                else => false,
            },
            .output = try std.mem.concat(self.arena, u8, &.{ result.stdout, result.stderr }),
        };
    }

    fn command(self: *Applier, argv: []const []const u8) ![]const u8 {
        return (try self.run(argv)).output;
    }

    fn ok(self: *Applier, argv: []const []const u8) !bool {
        return (try self.run(argv)).ok;
    }

    fn settingsGet(self: *Applier, table: []const u8, key: []const u8) !?[]const u8 {
        const result = try self.run(&.{ "settings", "--user", "0", "get", table, key });
        const value = trim(result.output);
        return if (!result.ok or value.len == 0 or eq(value, "null")) null else value;
    }

    fn settingsPut(self: *Applier, table: []const u8, key: []const u8, state: ?[]const u8) !bool {
        if (state) |value| {
            return self.ok(&.{ "settings", "--user", "0", "put", table, key, value });
        }
        return self.ok(&.{ "settings", "--user", "0", "delete", table, key });
    }

    fn dump(self: *Applier, app: []const u8) !?*Dump {
        if (self.dumps.get(app)) |cached| return cached;
        const result = try self.run(&.{ "dumpsys", "package", app });
        const marker = try self.arena.print("Package [{s}]", .{app});
        if (!result.ok or !contains(result.output, marker)) {
            try self.dumps.put(self.arena, app, null);
            return null;
        }
        const parsed = try self.parseDump(result.output);
        try self.dumps.put(self.arena, app, parsed);
        return parsed;
    }

    fn parseDump(self: *Applier, output: []const u8) !?*Dump {
        const parsed = try self.arena.create(Dump);
        parsed.* = .{};
        var installed = false;
        var apk = true;
        var user: i64 = -1;
        const Section = enum { none, requested, runtime };
        var section: Section = .none;
        var section_indent: usize = 0;
        var in_packages = false;
        var lines = std.mem.splitScalar(u8, output, '\n');
        while (lines.next()) |raw| {
            const text = trim(raw);
            if (text.len == 0) continue;
            if (!in_packages) {
                if (eq(text, "Packages:")) in_packages = true;
                continue;
            }
            if (starts(text, "Hidden system packages:")) break;
            const indent = raw.len - std.mem.trimStart(u8, raw, " \t\r").len;
            if (section != .none and indent <= section_indent) section = .none;
            switch (section) {
                .requested => {
                    const end = std.mem.indexOfScalar(u8, text, ':') orelse text.len;
                    try parsed.requested.put(self.arena, trim(text[0..end]), {});
                },
                .runtime => {
                    const end = std.mem.indexOf(u8, text, ": granted=") orelse continue;
                    const permission = text[0..end];
                    if (!permissionName(permission)) continue;
                    const tail = text[end + ": granted=".len ..];
                    if (!starts(tail, "true") and !starts(tail, "false")) continue;
                    var user_set = false;
                    var user_fixed = false;
                    if (std.mem.indexOf(u8, tail, ", flags=[")) |offset| {
                        const flags_start = offset + ", flags=[".len;
                        const flags_end = std.mem.indexOfScalarPos(
                            u8,
                            tail,
                            flags_start,
                            ']',
                        ) orelse
                            tail.len;
                        const flags = trim(tail[flags_start..flags_end]);
                        var items = std.mem.splitScalar(u8, flags, '|');
                        while (items.next()) |flag| {
                            if (eq(flag, "USER_SET")) user_set = true;
                            if (eq(flag, "USER_FIXED")) user_fixed = true;
                        }
                    }
                    try parsed.runtime.put(self.arena, permission, try self.arena.print(
                        "{s},{s},{s}",
                        .{ bit(starts(tail, "true")), bit(user_set), bit(user_fixed) },
                    ));
                },
                .none => {
                    if (eq(text, "pkg=null")) {
                        apk = false;
                    } else if (eq(text, "requested permissions:")) {
                        section = .requested;
                        section_indent = indent;
                    } else if (eq(text, "runtime permissions:") and user == 0) {
                        section = .runtime;
                        section_indent = indent;
                    } else if (starts(text, "User ")) {
                        const end = std.mem.indexOfScalarPos(u8, text, 5, ':') orelse continue;
                        user = std.fmt.parseInt(i64, text[5..end], 10) catch continue;
                        if (user == 0 and contains(text, "installed=")) {
                            installed = wordValue(text, "installed=", "true");
                            parsed.enabled = digitsAfter(text, "enabled=") orelse "0";
                            parsed.suspended = wordValue(text, "suspended=", "true");
                        }
                    }
                },
            }
        }
        const value: ?*Dump = if (installed and apk) parsed else null;
        return value;
    }

    fn batteryWhitelist(self: *Applier, app: []const u8) !struct { user: bool, system: bool } {
        const text = try self.command(&.{ "cmd", "deviceidle", "whitelist" });
        var result: struct { user: bool, system: bool } = .{ .user = false, .system = false };
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line_text| {
            var parts = std.mem.splitScalar(u8, trim(line_text), ',');
            const kind = parts.next().?;
            const package = parts.next() orelse continue;
            if (!eq(package, app)) continue;
            if (eq(kind, "user")) result.user = true;
            if (eq(kind, "system")) result.system = true;
        }
        return .{ .user = result.user, .system = result.system };
    }

    fn appopsGet(self: *Applier, app: []const u8, op: []const u8) !?[]const u8 {
        const result = try self.run(&.{ "appops", "get", app, op });
        if (!result.ok or contains(result.output, "Unknown operation") or
            contains(result.output, "Error")) return null;
        var uid_mode: []const u8 = "default";
        var package_mode: []const u8 = "default";
        const uid_prefix = try self.arena.print("Uid mode: {s}:", .{op});
        const package_prefix = try self.arena.print("{s}:", .{op});
        var lines = std.mem.splitScalar(u8, result.output, '\n');
        while (lines.next()) |raw| {
            const text = trim(raw);
            if (starts(text, uid_prefix)) {
                uid_mode = trim(before(text[uid_prefix.len..], ';'));
            } else if (starts(text, package_prefix)) {
                package_mode = trim(before(text[package_prefix.len..], ';'));
            }
        }
        return try self.arena.print("{s},{s}", .{ uid_mode, package_mode });
    }

    fn opensLinks(self: *Applier, app: []const u8) !?bool {
        const text = try self.command(&.{ "pm", "get-app-links", "--user", "0", app });
        const lower = try std.ascii.allocLowerString(self.arena, text);
        const tail = after(lower, "link handling allowed: ") orelse return null;
        if (starts(tail, "true")) return true;
        if (starts(tail, "false")) return false;
        return null;
    }

    fn appLanguages(self: *Applier, app: []const u8) ![]const u8 {
        const text = try self.command(&.{ "cmd", "locale", "get-app-locales", app, "--user", "0" });
        const tail = after(text, "[") orelse return "";
        const inside = before(tail, ']');
        var tags: std.ArrayList([]const u8) = .empty;
        var parts = std.mem.splitScalar(u8, inside, ',');
        while (parts.next()) |part| {
            const tag = trim(part);
            if (tag.len == 0) continue;
            const normalized = try self.arena.dupe(u8, tag);
            std.mem.replaceScalar(u8, normalized, '_', '-');
            try tags.append(self.arena, normalized);
        }
        return std.mem.join(self.arena, ",", tags.items);
    }

    fn roleHolders(self: *Applier, role: []const u8) ![]const u8 {
        const text = try self.command(&.{ "cmd", "role", "get-role-holders", "--user", "0", role });
        var holders: Object = .empty;
        var index: usize = 0;
        while (index < text.len) {
            if (!std.ascii.isAlphabetic(text[index])) {
                index += 1;
                continue;
            }
            const start = index;
            index += 1;
            while (index < text.len and (std.ascii.isAlphanumeric(text[index]) or
                text[index] == '_' or text[index] == '.')) : (index += 1)
            {}
            const item = text[start..index];
            if (!starts(item, "android.app.role.") and packageName(item)) {
                try holders.put(self.arena, item, .null);
            }
        }
        return std.mem.join(self.arena, ",", try sortedKeys(self.arena, .{ .object = holders }));
    }

    fn want(
        self: *Applier,
        wants: *Wants,
        key: []const u8,
        label: []const u8,
        state: []const u8,
    ) !void {
        try wants.put(self.arena, key, .{ .label = label, .state = state });
    }

    fn appWants(self: *Applier, app: []const u8, settings: Value, parsed: *Dump) !Wants {
        var wants: Wants = .empty;
        const permissions = get(settings, "permissions");
        for (permission_groups) |group| {
            if (!has(permissions, group.name)) continue;
            const choice = get(permissions, group.name);
            const state = if (choice == .bool) (if (choice.bool) allow else deny) else ask;
            for (group.members) |member| {
                const permission = if (starts(member, "com."))
                    member
                else
                    try self.arena.print("{s}{s}", .{ permission_prefix, member });
                if (!parsed.requested.contains(permission)) {
                    if (eq(state, allow)) {
                        try self.warning(
                            "{s}: does not ask for {s}, so permissions.{s} is left out",
                            .{ app, group.name, group.name },
                        );
                    }
                    continue;
                }
                try self.want(
                    &wants,
                    try self.arena.print("perm:{s}", .{permission}),
                    try self.arena.print("permissions.{s}", .{group.name}),
                    state,
                );
            }
        }
        if (has(permissions, "location")) {
            const location = get(permissions, "location");
            const precise = get(permissions, "preciseLocation");
            var foreground: []const u8 = allow;
            var background: []const u8 = deny;
            if (isFalse(location)) {
                foreground = deny;
            } else if (isString(location, "ask")) {
                foreground = ask;
                background = ask;
            } else if (isString(location, "always")) {
                background = allow;
            }
            const fine = if (eq(foreground, allow) and isFalse(precise)) deny else foreground;
            const states = [_][]const u8{ foreground, fine, background };
            const members = [_][]const u8{
                "ACCESS_COARSE_LOCATION", "ACCESS_FINE_LOCATION", "ACCESS_BACKGROUND_LOCATION",
            };
            for (members, states) |member, state| {
                const permission = try self.arena.print(
                    "{s}{s}",
                    .{ permission_prefix, member },
                );
                if (parsed.requested.contains(permission)) {
                    try self.want(
                        &wants,
                        try self.arena.print("perm:{s}", .{permission}),
                        "permissions.location",
                        state,
                    );
                } else if (eq(state, allow)) {
                    try self.warning(
                        "{s}: does not ask for {s}, so it is left out",
                        .{ app, member },
                    );
                }
            }
        }
        const battery = get(settings, "battery");
        if (battery != .null) {
            const whitelist = try self.batteryWhitelist(app);
            const unrestricted = isString(battery, "unrestricted");
            if (whitelist.system and !unrestricted) {
                try self.failure(
                    "{s}: the system keeps it unrestricted, so battery cannot be {s}",
                    .{ app, try self.scalar(battery) },
                );
            } else {
                try self.want(&wants, "battery", "battery", bit(unrestricted));
            }
        }
        const access = get(settings, "access");
        if (access == .object) {
            var entries = access.object.iterator();
            while (entries.next()) |entry| {
                const option = entry.key_ptr.*;
                const allowed = truth(entry.value_ptr.*);
                for (access_ops) |op| {
                    if (!eq(op.name, option)) continue;
                    if (op.permission) |member| {
                        const permission = try self.arena.print(
                            "{s}{s}",
                            .{ permission_prefix, member },
                        );
                        if (!parsed.requested.contains(permission)) {
                            if (allowed) {
                                try self.warning(
                                    "{s}: does not ask for {s}, so access.{s} is left out",
                                    .{ app, member, option },
                                );
                            }
                            break;
                        }
                    }
                    if (try self.appopsGet(app, op.op) == null) {
                        try self.warning(
                            "{s}: this Android has no {s}, so access.{s} is left out",
                            .{ app, op.op, option },
                        );
                        break;
                    }
                    try self.want(
                        &wants,
                        try self.arena.print("op:{s}", .{op.op}),
                        try self.arena.print("access.{s}", .{option}),
                        if (allowed) "allow,allow" else "deny,deny",
                    );
                    break;
                }
            }
        }
        const pause = get(settings, "pauseIfUnused");
        if (pause != .null) {
            const op = "AUTO_REVOKE_PERMISSIONS_IF_UNUSED";
            if (try self.appopsGet(app, op) != null) {
                try self.want(&wants, "op:" ++ op, "pauseIfUnused", if (truth(pause))
                    "allow,allow"
                else
                    "ignore,ignore");
            }
        }
        for ([_][2][]const u8{ .{ "enabled", "enabled" }, .{ "paused", "suspended" } }) |pair| {
            const value = get(settings, pair[0]);
            if (value == .null) continue;
            const state = if (eq(pair[0], "enabled"))
                (if (truth(value)) "1" else "3")
            else
                bit(truth(value));
            try self.want(&wants, pair[1], pair[0], state);
        }
        const links = get(settings, "openLinks");
        if (links != .null) {
            if (try self.opensLinks(app) == null) {
                if (truth(links)) {
                    try self.warning(
                        "{s}: supports no web links, so openLinks is left out",
                        .{app},
                    );
                }
            } else {
                try self.want(&wants, "links", "openLinks", bit(truth(links)));
            }
        }
        const language = get(settings, "language");
        if (language != .null) {
            try self.want(&wants, "language", "language", if (isString(language, "system"))
                ""
            else
                try self.scalar(language));
        }
        const defaults = get(settings, "defaultFor");
        if (defaults == .array) {
            for (defaults.array.items) |name| {
                for (roles) |role| {
                    if (!isString(name, role[0])) continue;
                    try self.want(
                        &wants,
                        try self.arena.print("role:{s}", .{role[1]}),
                        try self.arena.print("defaultFor {s}", .{role[0]}),
                        app,
                    );
                    break;
                }
            }
        }
        return wants;
    }

    fn systemWants(self: *Applier, settings: Value) !Wants {
        var wants: Wants = .empty;
        const raw = get(settings, "raw");
        for ([_][]const u8{ "system", "secure", "global" }) |table| {
            const values = get(raw, table);
            if (values != .object) continue;
            var entries = values.object.iterator();
            while (entries.next()) |entry| {
                const value = entry.value_ptr.*;
                try self.want(
                    &wants,
                    try self.arena.print("raw:{s}:{s}", .{ table, entry.key_ptr.* }),
                    try self.arena.print("raw.{s}.{s}", .{ table, entry.key_ptr.* }),
                    if (value == .bool) bit(value.bool) else try self.scalar(value),
                );
            }
        }
        for (system_options) |option| {
            const group = if (option.group.len == 0) settings else get(settings, option.group);
            if (!has(group, option.name)) continue;
            const value = get(group, option.name);
            const state = switch (option.encoding) {
                .scalar => try self.scalar(value),
                .bit => bit(truth(value)),
                .boolean => if (truth(value)) "true" else "false",
                .night => if (truth(value)) "yes" else "no",
                .weight => if (truth(value)) "300" else "0",
                .hour => if (truth(value)) "24" else "12",
                .milliseconds => try self.arena.print("{d}", .{
                    try std.math.mul(i64, try integer(value), 1000),
                }),
                .languages => state: {
                    if (value != .array) break :state try self.scalar(value);
                    var tags: std.ArrayList([]const u8) = .empty;
                    for (value.array.items) |tag| try tags.append(self.arena, try self.scalar(tag));
                    break :state try std.mem.join(self.arena, ",", tags.items);
                },
            };
            const label = if (option.group.len == 0)
                option.name
            else
                try self.arena.print("{s}.{s}", .{ option.group, option.name });
            try self.want(&wants, option.key, label, state);
        }
        return wants;
    }

    fn readState(self: *Applier, app: ?[]const u8, key: []const u8) !?[]const u8 {
        if (app) |package| {
            if (starts(key, "perm:")) {
                const parsed = try self.dump(package) orelse return null;
                return parsed.runtime.get(key[5..]);
            }
            if (starts(key, "op:")) return self.appopsGet(package, key[3..]);
            if (eq(key, "battery")) return bit((try self.batteryWhitelist(package)).user);
            if (eq(key, "enabled") or eq(key, "suspended")) {
                const parsed = try self.dump(package) orelse return null;
                return if (eq(key, "enabled")) parsed.enabled else bit(parsed.suspended);
            }
            if (eq(key, "links")) {
                const value = try self.opensLinks(package) orelse return null;
                return bit(value);
            }
            if (eq(key, "language")) return try self.appLanguages(package);
            if (starts(key, "role:")) return try self.roleHolders(key[5..]);
            return null;
        }
        if (starts(key, "raw:")) {
            const raw = try rawKey(key);
            return self.settingsGet(raw.table, raw.name);
        }
        if (settingKey(key)) |setting| return self.settingsGet(setting[0], setting[1]);
        if (eq(key, "darkMode")) {
            const text = try self.command(&.{ "cmd", "uimode", "night" });
            const tail = after(text, "Night mode: ") orelse return null;
            if (starts(tail, "yes")) return "yes";
            if (starts(tail, "no")) return "no";
            return null;
        }
        if (eq(key, "density")) {
            const text = try self.command(&.{ "wm", "density" });
            return digitsAfter(text, "Override density: ");
        }
        if (eq(key, "timeZone")) {
            const text = trim(try self.command(&.{ "getprop", "persist.sys.timezone" }));
            return if (text.len == 0) null else text;
        }
        if (eq(key, "dataSaver")) {
            const text = try self.command(&.{ "cmd", "netpolicy", "get", "restrict-background" });
            const tail = after(text, "status: ") orelse return null;
            if (starts(tail, "enabled")) return "true";
            if (starts(tail, "disabled")) return "false";
            return null;
        }
        if (eq(key, "location")) {
            const text = trim(try self.command(&.{
                "cmd", "location", "is-location-enabled", "--user", "0",
            }));
            return if (text.len == 0) null else text;
        }
        return null;
    }

    fn writeState(self: *Applier, app: ?[]const u8, key: []const u8, state: ?[]const u8) !bool {
        if (app) |package| {
            _ = self.dumps.remove(package);
            const value = state orelse return error.InvalidAppJournal;
            if (starts(key, "perm:")) return self.writePermission(package, key[5..], value);
            if (starts(key, "op:")) {
                const separator = std.mem.indexOfScalar(u8, value, ',') orelse
                    return error.InvalidAppOpJournal;
                const uid_ok = try self.ok(&.{
                    "appops", "set", "--uid", package, key[3..], value[0..separator],
                });
                const package_ok = try self.ok(&.{
                    "appops", "set", package, key[3..], value[separator + 1 ..],
                });
                return uid_ok and package_ok;
            }
            if (eq(key, "battery")) {
                const action = try self.arena.print("{s}{s}", .{
                    if (eq(value, "1")) "+" else "-", package,
                });
                return self.ok(&.{ "cmd", "deviceidle", "whitelist", action });
            }
            if (eq(key, "enabled")) {
                if (eq(value, "0") or eq(value, "1")) {
                    return self.ok(&.{ "pm", "enable", package });
                }
                return self.ok(&.{
                    "pm", if (eq(value, "2")) "disable" else "disable-user", "--user", "0", package,
                });
            }
            if (eq(key, "suspended")) {
                return self.ok(&.{
                    "pm", if (eq(value, "1")) "suspend" else "unsuspend", "--user", "0", package,
                });
            }
            if (eq(key, "links")) {
                return self.ok(&.{
                    "pm",
                    "set-app-links-allowed",
                    "--user",
                    "0",
                    "--package",
                    package,
                    if (eq(value, "1")) "true" else "false",
                });
            }
            if (eq(key, "language")) {
                if (value.len == 0) {
                    return self.ok(&.{
                        "cmd", "locale", "set-app-locales", package, "--user", "0",
                    });
                }
                return self.ok(&.{
                    "cmd", "locale", "set-app-locales", package, "--user", "0", "--locales", value,
                });
            }
            if (starts(key, "role:")) {
                const role = key[5..];
                _ = try self.run(&.{ "cmd", "role", "clear-role-holders", "--user", "0", role });
                var holders = std.mem.splitScalar(u8, value, ',');
                while (holders.next()) |holder| {
                    if (holder.len == 0) continue;
                    _ = try self.run(&.{
                        "cmd", "role", "add-role-holder", "--user", "0", role, holder,
                    });
                }
                return true;
            }
            return false;
        }
        if (starts(key, "raw:")) {
            const raw = try rawKey(key);
            return self.settingsPut(raw.table, raw.name, state);
        }
        if (settingKey(key)) |setting| {
            // Keyboard uses ime for non-null writes, but cannot delete an original default.
            if (!eq(key, "keyboard")) return self.settingsPut(setting[0], setting[1], state);
        }
        if (state == null) {
            if (eq(key, "density")) return self.ok(&.{ "wm", "density", "reset" });
            return true;
        }
        const value = state.?;
        if (eq(key, "darkMode")) return self.ok(&.{ "cmd", "uimode", "night", value });
        if (eq(key, "density")) return self.ok(&.{ "wm", "density", value });
        if (eq(key, "timeZone")) return self.ok(&.{ "cmd", "alarm", "set-timezone", value });
        if (eq(key, "dataSaver")) {
            return self.ok(&.{ "cmd", "netpolicy", "set", "restrict-background", value });
        }
        if (eq(key, "location")) {
            return self.ok(&.{ "cmd", "location", "set-location-enabled", value, "--user", "0" });
        }
        if (eq(key, "keyboard")) {
            return try self.ok(&.{ "ime", "enable", value }) and
                try self.ok(&.{ "ime", "set", value });
        }
        return false;
    }

    fn writePermission(
        self: *Applier,
        app: []const u8,
        permission: []const u8,
        state: []const u8,
    ) !bool {
        var parts = std.mem.splitScalar(u8, state, ',');
        const granted = parts.next() orelse return error.InvalidPermissionJournal;
        const user_set = parts.next() orelse return error.InvalidPermissionJournal;
        const user_fixed = parts.next() orelse return error.InvalidPermissionJournal;
        _ = try self.run(&.{
            "pm", "clear-permission-flags", "--user", "0", app, permission, "user-fixed",
        });
        const success = try self.ok(&.{
            "pm", if (eq(granted, "1")) "grant" else "revoke", "--user", "0", app, permission,
        });
        var set: std.ArrayList([]const u8) = .empty;
        var clear: std.ArrayList([]const u8) = .empty;
        try set.appendSlice(self.arena, &.{
            "pm", "set-permission-flags", "--user", "0", app, permission,
        });
        try clear.appendSlice(self.arena, &.{
            "pm", "clear-permission-flags", "--user", "0", app, permission,
        });
        const flags = [_][]const u8{ "user-set", "user-fixed" };
        const values = [_][]const u8{ user_set, user_fixed };
        for (flags, values) |flag, value| {
            if (eq(value, "1")) {
                try set.append(self.arena, flag);
            } else {
                try clear.append(self.arena, flag);
            }
        }
        if (set.items.len > 6) _ = try self.run(set.items);
        if (clear.items.len > 6) _ = try self.run(clear.items);
        return success;
    }

    fn readBack(self: *Applier, app: ?[]const u8, key: []const u8) !?[]const u8 {
        for (0..6) |_| {
            const value = try self.readState(app, key);
            if (value != null) return value;
            try std.Io.sleep(self.io, .fromMilliseconds(500), .awake);
        }
        return null;
    }

    fn journalEntries(self: *Applier, app: ?[]const u8) Value {
        const scope = get(self.journal, if (app != null) "apps" else "system");
        return if (app) |package| get(scope, package) else scope;
    }

    fn remember(self: *Applier, app: ?[]const u8, key: []const u8, state: ?[]const u8) !void {
        if (app != null and state == null) return;
        var entries: *Value = undefined;
        if (app) |package| {
            const apps = self.journal.object.getPtr("apps").?;
            if (!apps.object.contains(package)) {
                try apps.object.put(self.arena, package, .{ .object = .empty });
            }
            entries = apps.object.getPtr(package).?;
        } else {
            entries = self.journal.object.getPtr("system").?;
        }
        if (!entries.object.contains(key)) {
            const original: Value = if (state) |value| .{ .string = value } else .null;
            try entries.object.put(self.arena, key, original);
            try self.saveJournal();
        }
    }

    fn forget(self: *Applier, app: ?[]const u8, key: []const u8) !void {
        if (app) |package| {
            const apps = self.journal.object.getPtr("apps").?;
            const entries = apps.object.getPtr(package) orelse return;
            _ = entries.object.swapRemove(key);
            if (entries.object.count() == 0) _ = apps.object.swapRemove(package);
        } else {
            _ = self.journal.object.getPtr("system").?.object.swapRemove(key);
        }
        try self.saveJournal();
    }

    fn saveJournal(self: *Applier) !void {
        const snapshot = try sortObject(self.arena, self.journal);
        const text = try std.json.Stringify.valueAlloc(self.arena, snapshot, .{
            .whitespace = .indent_2,
        });
        const file = try self.state.createFile(self.io, "journal.json.new", .{
            .permissions = .fromMode(0o600),
        });
        defer file.close(self.io);
        try file.writeStreamingAll(self.io, text);
        try file.writeStreamingAll(self.io, "\n");
        try file.setPermissions(self.io, .fromMode(0o600));
        try self.state.rename("journal.json.new", self.state, "journal.json", self.io);
    }

    fn plan(self: *Applier) !void {
        self.changes = .empty;
        self.failures = .empty;
        self.warnings = .empty;
        self.dumps = .empty;
        const apps = get(self.android, "apps");
        var packages: Object = .empty;
        for (try sortedKeys(self.arena, apps)) |package| {
            try packages.put(self.arena, package, .null);
        }
        for (try sortedKeys(self.arena, get(self.journal, "apps"))) |package| {
            try packages.put(self.arena, package, .null);
        }
        for (try sortedKeys(self.arena, .{ .object = packages })) |app| {
            const settings = get(apps, app);
            if (!packageName(app)) {
                try self.failure("{s}: not an Android package name", .{app});
                continue;
            }
            const parsed = try self.dump(app) orelse {
                if (truth(settings)) {
                    try self.warning(
                        "{s}: not installed for user 0, so its settings are left out",
                        .{app},
                    );
                }
                continue;
            };
            const wants: Wants = if (truth(settings))
                try self.appWants(app, settings, parsed)
            else
                .empty;
            try self.planWants(app, wants);
        }
        try self.planWants(null, try self.systemWants(get(self.android, "settings")));
    }

    fn planWants(self: *Applier, app: ?[]const u8, wants: Wants) !void {
        const keys = try self.arena.dupe([]const u8, wants.keys());
        std.mem.sort([]const u8, keys, {}, lessThan);
        for (keys) |key| {
            const want_value = wants.get(key).?;
            const current = try self.readState(app, key);
            if (!optionalEqual(current, want_value.state)) {
                try self.changes.append(self.arena, .{
                    .app = app,
                    .key = key,
                    .label = want_value.label,
                    .current = current,
                    .wanted = want_value.state,
                });
            }
        }
        const entries = self.journalEntries(app);
        for (try sortedKeys(self.arena, entries)) |key| {
            if (wants.contains(key)) continue;
            try self.changes.append(self.arena, .{
                .app = app,
                .key = key,
                .label = key,
                .current = nullableString(get(entries, key)),
                .wanted = null,
                .restore = true,
            });
        }
    }

    fn printPlan(self: *Applier) !void {
        if (self.changes.items.len == 0) {
            try self.line("Android: nothing to change", .{});
        } else {
            try self.line("Android changes:", .{});
            for (self.changes.items) |change| {
                const scope = if (change.app != null) "apps" else "system";
                if (change.restore) {
                    try self.line("  {s} {s} {s}: back to {s}", .{
                        scope, change.app orelse "", change.label, show(change.current),
                    });
                } else {
                    try self.line("  {s} {s} {s}: {s} -> {s}", .{
                        scope,                change.app orelse "", change.label,
                        show(change.current), show(change.wanted),
                    });
                }
            }
        }
        for (self.warnings.items) |text| try self.line("WARN {s}", .{text});
        for (self.failures.items) |text| try self.line("FAIL {s}", .{text});
    }

    fn applyChange(self: *Applier, change: Change) !bool {
        const scope = if (change.app != null) "apps" else "system";
        const app = change.app orelse "";
        if (change.restore) {
            const original = nullableString(get(self.journalEntries(change.app), change.key));
            if (!try self.writeState(change.app, change.key, original)) {
                try self.line("FAIL {s} {s} {s}: could not restore {s}", .{
                    scope, app, change.label, show(original),
                });
                return false;
            }
            const result = try self.readBack(change.app, change.key);
            if (optionalEqual(result, original)) {
                try self.forget(change.app, change.key);
                try self.line("OK {s} {s} {s}: back to {s}", .{
                    scope, app, change.label, show(original),
                });
                return true;
            }
            try self.line("FAIL {s} {s} {s}: reads {s}, wanted {s}", .{
                scope, app, change.label, show(result), show(original),
            });
            return false;
        }
        const current = try self.readState(change.app, change.key);
        if (optionalEqual(current, change.wanted)) return true;
        try self.remember(change.app, change.key, current);
        if (!try self.writeState(change.app, change.key, change.wanted)) {
            try self.line("FAIL {s} {s} {s}: write failed", .{ scope, app, change.label });
            return false;
        }
        const result = try self.readBack(change.app, change.key);
        if (optionalEqual(result, change.wanted)) {
            try self.line("OK {s} {s} {s}: {s} -> {s}", .{
                scope, app, change.label, show(current), show(change.wanted),
            });
            return true;
        }
        try self.line("FAIL {s} {s} {s}: reads {s}, wanted {s}", .{
            scope, app, change.label, show(result), show(change.wanted),
        });
        return false;
    }

    fn apply(self: *Applier) !u8 {
        try self.plan();
        try self.printPlan();
        if (self.failures.items.len != 0) return 2;
        if (self.dry_run) return 0;
        var failed = false;
        for (self.changes.items) |change| {
            if (!try self.applyChange(change)) failed = true;
        }
        return if (failed) 1 else 0;
    }

    fn restore(self: *Applier) !u8 {
        var failed = false;
        for (try sortedKeys(self.arena, get(self.journal, "apps"))) |app| {
            for (try sortedKeys(self.arena, self.journalEntries(app))) |key| {
                if (try self.dump(app) == null) {
                    try self.forget(app, key);
                    continue;
                }
                if (!try self.applyChange(.{
                    .app = app,
                    .key = key,
                    .label = key,
                    .current = nullableString(get(self.journalEntries(app), key)),
                    .wanted = null,
                    .restore = true,
                })) failed = true;
            }
        }
        for (try sortedKeys(self.arena, self.journalEntries(null))) |key| {
            if (!try self.applyChange(.{
                .app = null,
                .key = key,
                .label = key,
                .current = nullableString(get(self.journalEntries(null), key)),
                .wanted = null,
                .restore = true,
            })) failed = true;
        }
        return if (failed) 1 else 0;
    }
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn starts(text: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, text, prefix);
}

fn contains(text: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, text, needle) != null;
}

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \t\r\n\x0b\x0c");
}

fn before(text: []const u8, delimiter: u8) []const u8 {
    return text[0 .. std.mem.indexOfScalar(u8, text, delimiter) orelse text.len];
}

fn after(text: []const u8, marker: []const u8) ?[]const u8 {
    const offset = std.mem.indexOf(u8, text, marker) orelse return null;
    return text[offset + marker.len ..];
}

fn digitsAfter(text: []const u8, marker: []const u8) ?[]const u8 {
    const tail = after(text, marker) orelse return null;
    var count: usize = 0;
    while (count < tail.len and std.ascii.isDigit(tail[count])) : (count += 1) {}
    return if (count == 0) null else tail[0..count];
}

fn wordValue(text: []const u8, marker: []const u8, value: []const u8) bool {
    const tail = after(text, marker) orelse return false;
    if (!starts(tail, value)) return false;
    if (tail.len == value.len) return true;
    const next = tail[value.len];
    return !std.ascii.isAlphanumeric(next) and next != '_';
}

fn permissionName(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |char| {
        if (!std.ascii.isAlphanumeric(char) and char != '.' and char != '_') return false;
    }
    return true;
}

fn packageName(text: []const u8) bool {
    var parts = std.mem.splitScalar(u8, text, '.');
    var count: usize = 0;
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        if (!std.ascii.isAlphabetic(part[0])) return false;
        for (part[1..]) |char| {
            if (!std.ascii.isAlphanumeric(char) and char != '_') return false;
        }
        count += 1;
    }
    return count >= 2;
}

fn bit(value: bool) []const u8 {
    return if (value) "1" else "0";
}

fn get(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn has(value: Value, key: []const u8) bool {
    return value == .object and value.object.contains(key);
}

fn truth(value: Value) bool {
    return switch (value) {
        .null => false,
        .bool => |boolean| boolean,
        .integer => |number| number != 0,
        .float => |number| number != 0,
        .string, .number_string => |text| text.len != 0,
        .object => |object| object.count() != 0,
        .array => |array| array.items.len != 0,
    };
}

fn isFalse(value: Value) bool {
    return value == .bool and !value.bool;
}

fn isString(value: Value, text: []const u8) bool {
    return value == .string and eq(value.string, text);
}

fn valueEqual(a: Value, b: Value) bool {
    // The schema check in Python uses numeric equality, including true and 1.0.
    if (b == .integer) {
        return switch (a) {
            .integer => a.integer == b.integer,
            .float => a.float == @as(f64, @floatFromInt(b.integer)),
            .bool => @as(i64, if (a.bool) 1 else 0) == b.integer,
            else => false,
        };
    }
    return false;
}

fn integer(value: Value) !i64 {
    return switch (value) {
        .integer => value.integer,
        .float => integer: {
            const number = value.float;
            // f64 cannot represent maxInt(i64), so use the exclusive upper bound 2^63.
            if (!std.math.isFinite(number)) return error.InvalidInteger;
            if (number < -0x1p63 or number >= 0x1p63) return error.Overflow;
            break :integer @intFromFloat(number);
        },
        .bool => if (value.bool) 1 else 0,
        .string => std.fmt.parseInt(i64, trim(value.string), 10),
        else => error.InvalidInteger,
    };
}

fn nullableString(value: Value) ?[]const u8 {
    return if (value == .string) value.string else null;
}

fn optionalEqual(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |value| return if (b) |other| eq(value, other) else false;
    return b == null;
}

fn show(value: ?[]const u8) []const u8 {
    return value orelse "None";
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn sortedKeys(arena: Allocator, value: Value) ![][]const u8 {
    if (value != .object) return arena.alloc([]const u8, 0);
    const keys = try arena.dupe([]const u8, value.object.keys());
    std.mem.sort([]const u8, keys, {}, lessThan);
    return keys;
}

fn sortObject(arena: Allocator, value: Value) !Value {
    // Journal nesting is exactly root, scope, app, state. No unbounded input recursion.
    return sortObjectDepth(arena, value, 0);
}

fn sortObjectDepth(arena: Allocator, value: Value, depth: u8) !Value {
    if (value != .object) return value;
    if (depth > 3) return error.InvalidJournal;
    var result: Object = .empty;
    for (try sortedKeys(arena, value)) |key| {
        try result.put(arena, key, try sortObjectDepth(arena, get(value, key), depth + 1));
    }
    return .{ .object = result };
}

fn rawKey(key: []const u8) !struct { table: []const u8, name: []const u8 } {
    std.debug.assert(starts(key, "raw:"));
    const separator = std.mem.indexOfScalarPos(u8, key, 4, ':') orelse return error.InvalidRawKey;
    return .{ .table = key[4..separator], .name = key[separator + 1 ..] };
}

fn settingKey(key: []const u8) ?[2][]const u8 {
    for (setting_keys) |entry| {
        if (eq(key, entry[0])) return .{ entry[1], entry[2] };
    }
    return null;
}

const setting_keys = [_][3][]const u8{
    .{ "fontScale", "system", "font_scale" },
    .{ "screenTimeout", "system", "screen_off_timeout" },
    .{ "autoRotate", "system", "accelerometer_rotation" },
    .{ "autoBrightness", "system", "screen_brightness_mode" },
    .{ "boldText", "secure", "font_weight_adjustment" },
    .{ "format24h", "system", "time_12_24" },
    .{ "automatic", "global", "auto_time" },
    .{ "automaticTimeZone", "global", "auto_time_zone" },
    .{ "language", "system", "system_locales" },
    .{ "deviceName", "global", "device_name" },
    .{ "keyboard", "secure", "default_input_method" },
};

const SystemOption = struct {
    group: []const u8,
    name: []const u8,
    key: []const u8,
    encoding: enum { scalar, bit, boolean, night, weight, hour, milliseconds, languages },
};
const system_options = [_]SystemOption{
    .{
        .group = "display",
        .name = "darkMode",
        .key = "darkMode",
        .encoding = .night,
    },
    .{
        .group = "display",
        .name = "fontScale",
        .key = "fontScale",
        .encoding = .scalar,
    },
    .{
        .group = "display",
        .name = "screenTimeout",
        .key = "screenTimeout",
        .encoding = .milliseconds,
    },
    .{
        .group = "display",
        .name = "autoRotate",
        .key = "autoRotate",
        .encoding = .bit,
    },
    .{
        .group = "display",
        .name = "autoBrightness",
        .key = "autoBrightness",
        .encoding = .bit,
    },
    .{
        .group = "display",
        .name = "boldText",
        .key = "boldText",
        .encoding = .weight,
    },
    .{
        .group = "display",
        .name = "density",
        .key = "density",
        .encoding = .scalar,
    },
    .{
        .group = "time",
        .name = "format24h",
        .key = "format24h",
        .encoding = .hour,
    },
    .{
        .group = "time",
        .name = "timeZone",
        .key = "timeZone",
        .encoding = .scalar,
    },
    .{
        .group = "time",
        .name = "automatic",
        .key = "automatic",
        .encoding = .bit,
    },
    .{
        .group = "time",
        .name = "automaticTimeZone",
        .key = "automaticTimeZone",
        .encoding = .bit,
    },
    .{
        .group = "",
        .name = "language",
        .key = "language",
        .encoding = .languages,
    },
    .{
        .group = "",
        .name = "deviceName",
        .key = "deviceName",
        .encoding = .scalar,
    },
    .{
        .group = "network",
        .name = "dataSaver",
        .key = "dataSaver",
        .encoding = .boolean,
    },
    .{
        .group = "location",
        .name = "enable",
        .key = "location",
        .encoding = .boolean,
    },
    .{
        .group = "keyboard",
        .name = "default",
        .key = "keyboard",
        .encoding = .scalar,
    },
};

const PermissionGroup = struct { name: []const u8, members: []const []const u8 };
const permission_groups = [_]PermissionGroup{
    .{ .name = "camera", .members = &.{"CAMERA"} },
    .{ .name = "microphone", .members = &.{"RECORD_AUDIO"} },
    .{ .name = "contacts", .members = &.{ "READ_CONTACTS", "WRITE_CONTACTS", "GET_ACCOUNTS" } },
    .{ .name = "calendar", .members = &.{ "READ_CALENDAR", "WRITE_CALENDAR" } },
    .{ .name = "phone", .members = &.{
        "READ_PHONE_STATE",
        "READ_PHONE_NUMBERS",
        "CALL_PHONE",
        "ANSWER_PHONE_CALLS",
        "USE_SIP",
        "ACCEPT_HANDOVER",
        "com.android.voicemail.permission.ADD_VOICEMAIL",
    } },
    .{ .name = "callLogs", .members = &.{
        "READ_CALL_LOG", "WRITE_CALL_LOG", "PROCESS_OUTGOING_CALLS",
    } },
    .{ .name = "sms", .members = &.{
        "SEND_SMS",             "RECEIVE_SMS", "READ_SMS", "RECEIVE_WAP_PUSH", "RECEIVE_MMS",
        "READ_CELL_BROADCASTS",
    } },
    .{ .name = "nearbyDevices", .members = &.{
        "BLUETOOTH_SCAN", "BLUETOOTH_CONNECT", "BLUETOOTH_ADVERTISE", "NEARBY_WIFI_DEVICES",
        "UWB_RANGING",    "RANGING",
    } },
    .{ .name = "physicalActivity", .members = &.{"ACTIVITY_RECOGNITION"} },
    .{ .name = "bodySensors", .members = &.{
        "BODY_SENSORS",
        "BODY_SENSORS_BACKGROUND",
        "health.READ_HEART_RATE",
        "health.READ_HEALTH_DATA_IN_BACKGROUND",
    } },
    .{ .name = "notifications", .members = &.{"POST_NOTIFICATIONS"} },
    .{ .name = "photosAndVideos", .members = &.{
        "READ_MEDIA_IMAGES", "READ_MEDIA_VIDEO", "READ_MEDIA_VISUAL_USER_SELECTED",
    } },
    .{ .name = "musicAndAudio", .members = &.{"READ_MEDIA_AUDIO"} },
    .{ .name = "files", .members = &.{ "READ_EXTERNAL_STORAGE", "WRITE_EXTERNAL_STORAGE" } },
    .{ .name = "mediaLocation", .members = &.{"ACCESS_MEDIA_LOCATION"} },
};

const AccessOp = struct { name: []const u8, op: []const u8, permission: ?[]const u8 };
const access_ops = [_]AccessOp{
    .{
        .name = "displayOverOtherApps",
        .op = "SYSTEM_ALERT_WINDOW",
        .permission = "SYSTEM_ALERT_WINDOW",
    },
    .{
        .name = "modifySystemSettings",
        .op = "WRITE_SETTINGS",
        .permission = "WRITE_SETTINGS",
    },
    .{
        .name = "installUnknownApps",
        .op = "REQUEST_INSTALL_PACKAGES",
        .permission = "REQUEST_INSTALL_PACKAGES",
    },
    .{
        .name = "allFilesAccess",
        .op = "MANAGE_EXTERNAL_STORAGE",
        .permission = "MANAGE_EXTERNAL_STORAGE",
    },
    .{
        .name = "usageAccess",
        .op = "GET_USAGE_STATS",
        .permission = "PACKAGE_USAGE_STATS",
    },
    .{
        .name = "alarmsAndReminders",
        .op = "SCHEDULE_EXACT_ALARM",
        .permission = "SCHEDULE_EXACT_ALARM",
    },
    .{
        .name = "pictureInPicture",
        .op = "PICTURE_IN_PICTURE",
        .permission = null,
    },
    .{
        .name = "mediaManagement",
        .op = "MANAGE_MEDIA",
        .permission = "MANAGE_MEDIA",
    },
    .{
        .name = "fullScreenNotifications",
        .op = "USE_FULL_SCREEN_INTENT",
        .permission = "USE_FULL_SCREEN_INTENT",
    },
    .{
        .name = "turnScreenOn",
        .op = "TURN_SCREEN_ON",
        .permission = "TURN_SCREEN_ON",
    },
    .{
        .name = "wifiControl",
        .op = "CHANGE_WIFI_STATE",
        .permission = "CHANGE_WIFI_STATE",
    },
    .{
        .name = "restrictedSettings",
        .op = "ACCESS_RESTRICTED_SETTINGS",
        .permission = null,
    },
};

const roles = [_][2][]const u8{
    .{ "browser", "android.app.role.BROWSER" },
    .{ "dialer", "android.app.role.DIALER" },
    .{ "sms", "android.app.role.SMS" },
    .{ "home", "android.app.role.HOME" },
    .{ "assistant", "android.app.role.ASSISTANT" },
    .{ "callScreening", "android.app.role.CALL_SCREENING" },
};

// Parse realistic multi-user dumps without Android processes, including hidden old packages.
test "package dump selects installed APK and user zero runtime flags" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var applier: Applier = .{ .arena = arena, .io = undefined, .dry_run = true };
    const parsed = (try applier.parseDump(
        \\Permissions:
        \\  android.permission.UNRELATED: granted=true
        \\Packages:
        \\  Package [com.example]
        \\    requested permissions:
        \\      android.permission.CAMERA: prot=dangerous
        \\      android.permission.RECORD_AUDIO
        \\    User 0: installed=true hidden=false suspended=true enabled=3
        \\      runtime permissions:
        \\        android.permission.CAMERA: granted=false, flags=[ USER_SET|USER_FIXED ]
        \\        android.permission.RECORD_AUDIO: granted=true
        \\    User 10: installed=true enabled=1
        \\      runtime permissions:
        \\        android.permission.CAMERA: granted=true, flags=[ ]
        \\Hidden system packages:
        \\  Package [com.example]
        \\    User 0: installed=true enabled=1
        \\      runtime permissions:
        \\        android.permission.CAMERA: granted=true, flags=[ ]
    )).?;
    try std.testing.expectEqual(@as(u32, 2), parsed.requested.count());
    try std.testing.expectEqual(@as(u32, 2), parsed.runtime.count());
    try std.testing.expectEqualStrings(
        "0,1,1",
        parsed.runtime.get(permission_prefix ++ "CAMERA").?,
    );
    try std.testing.expectEqualStrings(
        "1,0,0",
        parsed.runtime.get(permission_prefix ++ "RECORD_AUDIO").?,
    );
    try std.testing.expectEqualStrings("3", parsed.enabled);
    try std.testing.expect(parsed.suspended);
    try std.testing.expect(try applier.parseDump(
        \\Packages:
        \\  Package [com.example]
        \\    User 0: installed=false enabled=0
    ) == null);
    try std.testing.expect(try applier.parseDump(
        \\Packages:
        \\  Package [com.example]
        \\    pkg=null
        \\    User 0: installed=true enabled=0
    ) == null);
}

// Exercise each permission group with all three choices and every requested member.
test "all permission groups support allow deny and ask" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var applier: Applier = .{ .arena = arena, .io = undefined, .dry_run = true };
    var parsed: Dump = .{};
    var permissions: Value = .{ .object = .empty };
    for (permission_groups) |group| {
        try permissions.object.put(arena, group.name, .{ .bool = true });
        for (group.members) |member| {
            const permission = if (starts(member, "com."))
                member
            else
                try arena.print("{s}{s}", .{ permission_prefix, member });
            try parsed.requested.put(arena, permission, {});
        }
    }
    var settings: Value = .{ .object = .empty };
    const choices = [_]Value{ .{ .bool = true }, .{ .bool = false }, .{ .string = "ask" } };
    const states = [_][]const u8{ allow, deny, ask };
    for (choices, states) |choice, state| {
        for (permission_groups) |group| try permissions.object.put(arena, group.name, choice);
        try settings.object.put(arena, "permissions", permissions);
        const wants = try applier.appWants("com.example", settings, &parsed);
        try std.testing.expectEqual(parsed.requested.count(), wants.count());
        for (wants.values()) |want_value| {
            try std.testing.expectEqualStrings(state, want_value.state);
        }
    }
    try std.testing.expectEqual(@as(usize, 0), applier.warnings.items.len);
}

// Location is a coordinated foreground, precision, and background permission policy.
test "location choices preserve precision and background state" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var applier: Applier = .{ .arena = arena, .io = undefined, .dry_run = true };
    var parsed: Dump = .{};
    const members = [_][]const u8{
        "ACCESS_COARSE_LOCATION", "ACCESS_FINE_LOCATION", "ACCESS_BACKGROUND_LOCATION",
    };
    for (members) |member| {
        try parsed.requested.put(
            arena,
            try arena.print("{s}{s}", .{ permission_prefix, member }),
            {},
        );
    }
    const choices = [_][]const u8{ "false", "\"ask\"", "\"always\"", "\"whileUsing\"" };
    const states = [_][3][]const u8{
        .{ deny, deny, deny }, .{ ask, ask, ask }, .{ allow, deny, allow }, .{ allow, deny, deny },
    };
    for (choices, states) |choice, expected| {
        const source = try arena.print(
            "{{\"permissions\":{{\"location\":{s},\"preciseLocation\":false}}}}",
            .{choice},
        );
        const settings = (try std.json.parseFromSlice(Value, arena, source, .{})).value;
        const wants = try applier.appWants("com.example", settings, &parsed);
        for (members, expected) |member, state| {
            const key = try arena.print("perm:{s}{s}", .{ permission_prefix, member });
            try std.testing.expectEqualStrings(state, wants.get(key).?.state);
        }
    }
}

// Check scalar conversion, units, and every public system option without Android I/O.
test "system settings map to all native state keys" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var applier: Applier = .{ .arena = arena, .io = undefined, .dry_run = true };
    const settings = (try std.json.parseFromSlice(Value, arena,
        \\{"raw":{"system":{"foo":true},"secure":{"bar":false},"global":{"baz":42}},
        \\ "display":{"darkMode":true,"fontScale":1.0,"screenTimeout":30,"autoRotate":false,
        \\ "autoBrightness":true,"boldText":true,"density":420},
        \\ "time":{"format24h":true,"timeZone":"Europe/Sofia","automatic":false,
        \\ "automaticTimeZone":true},"language":["en-US","bg-BG"],"deviceName":"Phone",
        \\ "network":{"dataSaver":true},"location":{"enable":false},
        \\ "keyboard":{"default":"com.example/.IME"}}
    , .{})).value;
    const wants = try applier.systemWants(settings);
    try std.testing.expectEqual(@as(usize, system_options.len + 3), wants.count());
    try std.testing.expectEqualStrings("1.0", wants.get("fontScale").?.state);
    try std.testing.expectEqualStrings("30000", wants.get("screenTimeout").?.state);
    try std.testing.expectEqualStrings("en-US,bg-BG", wants.get("language").?.state);
    try std.testing.expectEqualStrings("1", wants.get("raw:system:foo").?.state);
    try std.testing.expectEqualStrings("0", wants.get("raw:secure:bar").?.state);
    try std.testing.expectEqualStrings("42", wants.get("raw:global:baz").?.state);
    try std.testing.expectEqualStrings("false", wants.get("location").?.state);
}

fn requireObject(value: Value) !void {
    if (value != .object) return error.ExpectedObject;
}

fn validateObjectField(value: Value, key: []const u8) !void {
    if (has(value, key)) try requireObject(get(value, key));
}

fn validateProfile(profile: Value) !void {
    try requireObject(profile);
    try validateObjectField(profile, "android");
    const android = get(profile, "android");
    try validateObjectField(android, "apps");
    try validateObjectField(android, "settings");
    const apps = get(android, "apps");
    if (apps == .object) {
        for (apps.object.values()) |settings| {
            // Null app settings remove management, as in the reference implementation.
            if (settings == .null) continue;
            try requireObject(settings);
            try validateObjectField(settings, "permissions");
            try validateObjectField(settings, "access");
            if (has(settings, "defaultFor")) {
                const defaults = get(settings, "defaultFor");
                if (defaults != .array) return error.ExpectedArray;
                for (defaults.array.items) |role| {
                    if (role != .string) return error.ExpectedString;
                }
            }
        }
    }
    const settings = get(android, "settings");
    for ([_][]const u8{ "raw", "display", "time", "network", "location", "keyboard" }) |key| {
        try validateObjectField(settings, key);
    }
    const raw = get(settings, "raw");
    for ([_][]const u8{ "system", "secure", "global" }) |table| {
        try validateObjectField(raw, table);
    }
}

fn validateJournal(journal: Value) !void {
    try requireObject(journal);
    try validateObjectField(journal, "apps");
    try validateObjectField(journal, "system");
    const apps = get(journal, "apps");
    if (apps == .object) {
        for (apps.object.values()) |entries| {
            try requireObject(entries);
            var iterator = entries.object.iterator();
            while (iterator.next()) |entry| {
                if (entry.value_ptr.* != .string) return error.InvalidAppJournal;
                try validateAppState(entry.key_ptr.*, entry.value_ptr.string);
            }
        }
    }
    const system = get(journal, "system");
    if (system == .object) {
        for (system.object.values()) |state| {
            if (state != .string and state != .null) return error.InvalidSystemJournal;
        }
    }
}

fn validateAppState(key: []const u8, state: []const u8) !void {
    if (starts(key, "perm:")) {
        if (state.len != 5) return error.InvalidPermissionJournal;
        if (state[1] != ',' or state[3] != ',') return error.InvalidPermissionJournal;
        for ([_]usize{ 0, 2, 4 }) |index| {
            if (state[index] != '0' and state[index] != '1') {
                return error.InvalidPermissionJournal;
            }
        }
    } else if (starts(key, "op:")) {
        const separator = std.mem.indexOfScalar(u8, state, ',') orelse
            return error.InvalidAppOpJournal;
        if (separator == 0 or separator + 1 == state.len) return error.InvalidAppOpJournal;
        if (std.mem.indexOfScalarPos(u8, state, separator + 1, ',') != null) {
            return error.InvalidAppOpJournal;
        }
    } else if (eq(key, "enabled")) {
        if (state.len != 1) return error.InvalidEnabledJournal;
        if (state[0] < '0' or state[0] > '4') return error.InvalidEnabledJournal;
    } else if (eq(key, "battery") or eq(key, "links") or eq(key, "suspended")) {
        if (!eq(state, "0") and !eq(state, "1")) return error.InvalidBooleanJournal;
    }
}

// Invalid containers must fail before an empty plan could restore existing originals.
test "malformed profiles and journal state fail closed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const profiles = [_][]const u8{
        "[]",
        "{\"android\":[]}",
        "{\"android\":{\"apps\":[]}}",
        "{\"android\":{\"settings\":[]}}",
        "{\"android\":{\"settings\":{\"raw\":{\"system\":[]}}}}",
        "{\"android\":{\"apps\":{\"com.example\":{\"permissions\":[]}}}}",
    };
    for (profiles) |source| {
        const profile = (try std.json.parseFromSlice(Value, arena, source, .{})).value;
        try std.testing.expectError(error.ExpectedObject, validateProfile(profile));
    }
    const journals = [_][]const u8{
        "[]",
        "{\"apps\":[]}",
        "{\"system\":false}",
        "{\"apps\":{\"com.example\":[]}}",
    };
    for (journals) |source| {
        const journal = (try std.json.parseFromSlice(Value, arena, source, .{})).value;
        try std.testing.expectError(error.ExpectedObject, validateJournal(journal));
    }
    const app_leaf = (try std.json.parseFromSlice(Value, arena,
        \\{"apps":{"com.example":{"language":null}}}
    , .{})).value;
    try std.testing.expectError(error.InvalidAppJournal, validateJournal(app_leaf));
    const system_leaf = (try std.json.parseFromSlice(Value, arena,
        \\{"system":{"fontScale":[]}}
    , .{})).value;
    try std.testing.expectError(error.InvalidSystemJournal, validateJournal(system_leaf));
    try std.testing.expectError(
        error.InvalidPermissionJournal,
        validateAppState("perm:android.permission.CAMERA", "1,0"),
    );
    try std.testing.expectError(
        error.InvalidAppOpJournal,
        validateAppState("op:WRITE_SETTINGS", "allow"),
    );
    try std.testing.expectError(error.InvalidEnabledJournal, validateAppState("enabled", "5"));
    try std.testing.expectError(error.InvalidBooleanJournal, validateAppState("links", "true"));
}

// Check float conversion and multiplication boundaries in every optimization mode.
test "integer and timeout conversion rejects overflow" {
    try std.testing.expectEqual(@as(i64, -1), try integer(.{ .float = -1.9 }));
    try std.testing.expectEqual(std.math.minInt(i64), try integer(.{ .float = -0x1p63 }));
    try std.testing.expectError(error.Overflow, integer(.{ .float = 0x1p63 }));
    try std.testing.expectError(error.Overflow, integer(.{ .float = -0x1.0000000000001p63 }));
    try std.testing.expectError(error.InvalidInteger, integer(.{ .float = std.math.inf(f64) }));
    try std.testing.expectError(error.InvalidInteger, integer(.{ .float = std.math.nan(f64) }));
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var applier: Applier = .{ .arena = arena, .io = undefined, .dry_run = true };
    const settings = (try std.json.parseFromSlice(Value, arena,
        \\{"display":{"screenTimeout":9223372036854776}}
    , .{})).value;
    try std.testing.expectError(error.Overflow, applier.systemWants(settings));
}

fn pythonFloat(arena: Allocator, number: f64) ![]const u8 {
    if (std.math.isNan(number)) return "nan";
    if (std.math.isInf(number)) return if (number < 0) "-inf" else "inf";
    const magnitude = @abs(number);
    // Python switches to scientific notation below 1e-4 and at or above 1e16.
    if ((magnitude != 0 and magnitude < 1e-4) or magnitude >= 1e16) {
        const scientific = try arena.print("{e}", .{number});
        const separator = std.mem.indexOfScalar(u8, scientific, 'e').?;
        const exponent = try std.fmt.parseInt(i32, scientific[separator + 1 ..], 10);
        return arena.print("{s}e{s}{d:0>2}", .{
            scientific[0..separator],
            if (exponent < 0) "-" else "+",
            @abs(exponent),
        });
    }
    const decimal = try arena.print("{d}", .{number});
    // Integral floats include a decimal point, including signed zero.
    if (std.mem.indexOfScalar(u8, decimal, '.') == null) {
        return arena.print("{s}.0", .{decimal});
    }
    return decimal;
}

// Raw settings and font scales use Python's shortest float text and exponent spelling.
test "float scalar text matches Python decimal and scientific notation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const values = [_]f64{ 0.0, -0.0, 1.0, 1.125, 0.0001, -0.00001, 1e-8, 1e16, -1.25e17 };
    const texts = [_][]const u8{
        "0.0", "-0.0", "1.0", "1.125", "0.0001", "-1e-05", "1e-08", "1e+16", "-1.25e+17",
    };
    for (values, texts) |value, text| {
        try std.testing.expectEqualStrings(text, try pythonFloat(arena, value));
    }
}

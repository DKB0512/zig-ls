const std = @import("std");
const posix = std.posix;
const fs = std.fs;
const sort = std.sort;
const time = std.time;
const ls_utils = @import("utils.zig");

const LsError = error{
    InvalidFlag,
    InvalidPath,
    PermissionDenied,
    NotADirectory,
    OutOfMemory,
    BrokenSymlink,
};

const LsOptions = struct {
    show_all: bool = false, // -a / --all
    long_format: bool = false, // -l / --long
    human_readable: bool = false, // -h / --human-readable
    reverse_sort: bool = false, // -r / --reverse
    sort_time: bool = false, // -t / --time
    sort_size: bool = false, // -S / --size
    follow_symlinks: bool = false, // -L / --follow-links
};

const DirEntry = struct {
    name: []const u8,
    kind: std.Io.File.Kind,
    size: u64,
    mtime: i128,
    is_hidden: bool,
    is_symlink: bool,
    owner: []const u8,
    group: []const u8,
    target_path: ?[]const u8 = null, // For symlink target
};

const ParseResult = struct {
    options: LsOptions,
    targets: []const []const u8,
};

fn parseArgs(init: std.process.Init) LsError!ParseResult {
    const args = try init.minimal.args.toSlice(init.gpa);
    defer init.gpa.free(args);

    var options: LsOptions = LsOptions();
    var targets: std.ArrayList([]const u8) = .empty;
    defer targets.deinit(init.gpa);

    // Skip first arg (program name)
    for (args[1..]) |arg| {
        if (arg.len == 0) continue;
        if (arg[0] == '-') {
            if (arg.len > 2 and arg[1] == '-') {
                const long_flag = arg[2..];
                if (std.mem.eql(u8, long_flag, "all")) {
                    options.show_all = true;
                } else if (std.mem.eql(u8, long_flag, "long")) {
                    options.long_format = true;
                } else if (std.mem.eql(u8, long_flag, "human-readable")) {
                    options.human_readable = true;
                } else if (std.mem.eql(u8, long_flag, "reverse")) {
                    options.reverse_sort = true;
                } else if (std.mem.eql(u8, long_flag, "time")) {
                    options.sort_time = true;
                } else if (std.mem.eql(u8, long_flag, "size")) {
                    options.sort_size = true;
                } else if (std.mem.eql(u8, long_flag, "follow-links")) {
                    options.follow_symlinks = true;
                } else {
                    return error.InvalidFlag;
                }
            } else {
                for (arg[1..]) |flag_char| {
                    switch (flag_char) {
                        'a' => options.show_all = true,
                        'l' => options.long_format = true,
                        'h' => options.human_readable = true,
                        'r' => options.reverse_sort = true,
                        't' => options.sort_time = true,
                        'S' => options.sort_size = true,
                        'L' => options.follow_symlinks = true,
                        else => return error.InvalidFlag,
                    }
                }
            }
        } else {
            // Need to dupe if targets list must outlive the args slice free
            try targets.append(init.gpa, try init.gpa.dupe(u8, arg));
        }
    }

    if (targets.items.len == 0) try targets.append(init.gpa, try init.gpa.dupe(u8, "."));

    return .{
        .options = options,
        .targets = try targets.toOwnedSlice(init.gpa),
    };
}

fn humanReadableSize(size: u64) [10]u8 {
    const units = [_][]const u8{ "B", "K", "M", "G", "T", "P" };
    var value = @as(f64, @floatFromInt(size));
    var unit_index: usize = 0;

    while (value >= 1024 and unit_index < units.len - 1) {
        value /= 1024;
        unit_index += 1;
    }

    var buf: [10]u8 = undefined;
    const written = if (unit_index == 0) {
        std.fmt.bufPrint(&buf, "{d}{s}", .{ @as(u64, @intFromFloat(value)), units[unit_index] }) catch unreachable;
    } else {
        std.fmt.bufPrint(&buf, "{d:.1}{s}", .{ value, units[unit_index] }) catch unreachable;
    };

    return written.*;
}

fn useColors(init: std.process.Init) bool {
    const mode = std.Io.Terminal.Mode.detect(init.io, std.Io.File.stdout()) catch false;
    if (mode == .escape_codes) {
        return true;
    } else {
        return true;
    }
}

fn readTarget(
    init: std.process.Init,
    path: []const u8,
    options: LsOptions,
) LsError!struct { entries: []DirEntry, is_directory: bool } {
    const io = init.io;
    const allocator = init.gpa;

    const stat = std.Io.File.stat(io, path) catch |err| {
        std.debug.print("ls: cannot access '{s}': {s}\n", .{ path, @errorName(err) });
        return error.InvalidPath;
    };

    if (stat.kind != .directory) {
        const kind = if (options.follow_symlinks and stat.kind == .sym_link) blk: {
            const target_stat = std.Io.Dir.cwd().statFile(io, path) catch {
                break :blk stat.kind;
            };
            break :blk target_stat.kind;
        } else stat.kind;

        const pw_name = ls_utils.getOwnerName(ls_utils.getFileUid(path)) orelse "unknown";
        const gr_name = ls_utils.getGroupName(ls_utils.getFileGid(path)) orelse "unknown";

        const entry = DirEntry{
            .name = path,
            .kind = kind,
            .size = stat.size,
            .mtime = stat.mtime,
            .is_hidden = std.fs.path.basename(path).len > 0 and std.fs.path.basename(path)[0] == '.',
            .is_symlink = stat.kind == .sym_link,
            .owner = pw_name,
            .group = gr_name,
            .target_path = if (stat.kind == .sym_link) std.Io.Dir.cwd().readLink(io, path, &.{}),
        };

        return .{
            .entries = try allocator.dupe(DirEntry, &.{entry}),
            .is_directory = false,
        };
    }

    // It's a directory: open and iterate entries
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
        std.debug.print("ls: cannot open '{s}': {s}\n", .{ path, @errorName(err) });
        return error.PermissionDenied;
    };
    defer dir.close(io);

    var entries: std.ArrayList(DirEntry) = .empty;
    defer entries.deinit(allocator);

    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        // Skip . and .. unless -a is set
        if (!options.show_all and (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, ".."))) continue;

        // Skip hidden files (starting with .) unless -a is set
        if (!options.show_all and entry.name.len > 0 and entry.name[0] == '.') continue;

        const pw_name = ls_utils.getOwnerName(ls_utils.getFileUid(path)) orelse "unknown";
        const gr_name = ls_utils.getGroupName(ls_utils.getFileGid(path)) orelse "unknown";

        // Read symlink target if needed
        var target_path: ?[]const u8 = null;
        if (entry.kind == .sym_link) {
            target_path = dir.readLink(io, entry.name, &.{}) catch null;
        }

        try entries.append(allocator, DirEntry{
            .name = entry.name,
            .kind = entry.kind,
            .size = 0,
            .mtime = 0,
            .is_hidden = entry.name[0] == '.',
            .is_symlink = entry.kind == .sym_link,
            .owner = pw_name,
            .group = gr_name,
            .target_path = target_path,
        });
    }

    return .{
        .entries = try entries.toOwnedSlice(allocator),
        .is_directory = true,
    };
}

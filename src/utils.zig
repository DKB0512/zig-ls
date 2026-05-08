const std = @import("std");
const linux = std.os.linux;
const c = std.c;

pub fn getFileUid(
    path: [:0]const u8,
    options: struct { symlink_nofollow: bool = false },
) !u32 {
    const statx_buf: linux.Statx = undefined;

    const rc = linux.statx(
        linux.AT.FDCWD,
        path.ptr,
        options.symlink_nofollow,
        linux.STATX.BASIC_STATS,
        &statx_buf,
    );

    if (linux.errno(rc) != .SUCCESS) {
        return error.StatFailed;
    }

    return statx_buf.uid;
}

pub fn getFileGid(
    path: [:0]const u8,
    options: struct { symlink_nofollow: bool = false },
) !u32 {
    const statx_buf: linux.Statx = undefined;

    const rc = linux.statx(
        linux.AT.FDCWD,
        path.ptr,
        options.symlink_nofollow,
        linux.STATX.BASIC_STATS,
        &statx_buf,
    );

    if (linux.errno(rc) != .SUCCESS) {
        return error.StatFailed;
    }

    return statx_buf.gid;
}

pub fn getOwnerName(uid: u32) []const u8 {
    const pw = c.getpwuid(uid) orelse return "unknown";

    return std.mem.span(pw.name);
}

pub fn getGroupName(gid: u32) []const u8 {
    const gr = c.getgrgid(gid) orelse return "unknown";
    return std.mem.span(gr.name);
}

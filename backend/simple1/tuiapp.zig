const std = @import("std");
const table = @import("client.zig").FileManager.MusicTable;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var songs = table.init(init.io);
    defer songs.deinit();
    try songs.start();

    while (true) {
        var it = songs.set.iterator();
        var count: usize = 0;
        clearScreen(init.io);
        while (it.next()) |e| {
            count += 1;
            std.debug.print("{d: >2}: {s}\n", .{count, std.Io.Dir.path.basename(e.value_ptr.path)});
        }
        it = songs.set.iterator();
        const input = cin(io);
        const entry = for (1..try std.fmt.parseInt(usize, input, 10)) |_| {
            _ = it.next() orelse continue;
        } else it.next() orelse continue;
        clearScreen(io);
        std.debug.print("Song Selected: {s}\n", .{std.Io.Dir.path.basename(entry.value_ptr.path)});
        std.debug.print(
                        \\1: Stat
                        \\2: Rename
                        \\3: Delete
                        \\
            , .{});
        const input2 = cin(io);
        const i = std.fmt.parseInt(usize, input2, 10) catch 0;
        const exepath: []const u8 = "F:\\Code\\Zig\\NME-Music-Player\\backend\\simple1\\client.exe";
        switch (i) {
            1 => {
                clearScreen(io);
                std.debug.print("2: Stat\n  1: Count\n  2: Time\n", .{});
                const num = std.fmt.parseInt(usize, cin(io), 10) catch 0;
                const string = if (num == 1) "count" else "time";
                std.debug.print("Amount: ", .{});
                var child = try std.process.spawn(io, .{.argv = &.{exepath, "stat", entry.value_ptr.path, string, cin(io)}});
                _ = try child.wait(io);
            },
            2 => {
                std.debug.print("Enter New Name: ", .{});
                const string = cin(io);
                var child = try std.process.spawn(io, .{.argv = &.{exepath, "rename", entry.value_ptr.path, string}});
                const term = try child.wait(io);
                if (term.success()) {
                    const sep: [1]u8 = .{std.Io.Dir.path.sep};
                    entry.value_ptr.path = try songs.set.allocator.print("{s}" ++ sep ++ "{s}", .{std.Io.Dir.path.dirname(entry.value_ptr.path).?, string});
                }
                _ = cin(io);
            },
            3 => {
                var child = try std.process.spawn(io, .{.argv = &.{exepath, "delete", entry.value_ptr.path}});
                _ = try child.wait(io);
            },
            else => continue,
        }
    }
}
fn clearScreen(io: std.Io) void {
    var t = std.process.spawn(io, .{ .argv = &.{"powershell", "clear"} }) catch |err| {
        std.debug.print("{t}\n", .{err});
        return;
    };
    _ = t.wait(io) catch return;
}
var cinBuffer: [1024]u8 = undefined;
fn cin(io: std.Io) []u8 {
    var reader = std.Io.File.stdin().reader(io, &cinBuffer);
    var r = &reader.interface;
    const e = r.takeDelimiter('\r') catch cinBuffer[0..0];
    r.toss(1);
    
    return e orelse return cinBuffer[0..0];
}
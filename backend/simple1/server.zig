const std = @import("std");
const Io = std.Io;
const net = Io.net;

const Server = struct {
    io: Io,
    alloc: std.mem.Allocator,
    clients: std.StringHashMap(*Pair),
    group: Io.Group = .init,
    lock: Io.Mutex = .init,
    count: i8 = 0,

    const Pair = struct {
        streams: [2]net.Stream = undefined,
        ready0: Io.Event = .unset, // client 1 finished init
        paired: Io.Event = .unset, // client 2 finished init and is attached
        finished: std.atomic.Value(u8) = .init(0),

        fn run(self: *Pair, server: *Server, io: Io, key: []const u8, me: u1) void {
            self.runInner(server, io, key, me) catch |err| {
                if (err == error.ReadFailed) return; // client does ctrl-c equivalent
                std.debug.print("Size: {d} | Client {d} ended: {t}\n", .{ server.count, @as(u8, @intCast(me)) + 1, err });
            };
            self.streams[1 - me].shutdown(io, .send) catch {};
            if (self.finished.fetchAdd(1, .acq_rel) == 1) {
                self.streams[0].close(io);
                self.streams[1].close(io);
            }
        }

        fn runInner(self: *Pair, server: *Server, io: Io, key: []const u8, me: u1) !void {
            const other = 1 - me;
            var rBuf: [64 * 1024]u8 = undefined;
            var wBuf: [64 * 1024]u8 = undefined;

            var reader = self.streams[me].reader(io, &rBuf);
            const r = &reader.interface;

            var id: u32 = undefined;
            { // INIT CLIENT ID
                var writer = self.streams[me].writer(io, &wBuf);
                const w = &writer.interface;
                id = try r.takeInt(u32, .little);
                if (id == 0) {
                    var buf: [4]u8 = undefined;
                    io.random(&buf);
                    try w.writeInt(u32, @bitCast(buf), .little);
                    std.debug.print("Size: {d} | Client got new id {d} and got added\n", .{ server.count, @as(u32, @bitCast(buf)) });
                } else {
                    try w.writeInt(u32, 0, .little);
                    std.debug.print("Size: {d} | Client with id {d} added\n", .{ server.count, id });
                }
                try w.flush();
            }

            if (me == 0) {
                self.ready0.set(io);
                _ = r.peekByte() catch |err| {
                    server.updateClientsRemove(key);
                    server.updateCount(-1);
                    std.debug.print("Size: {d} | Client with id: {d} disconnected: {t}\n", .{ server.count, id, err });
                    return err;
                };
                try self.paired.wait(io);
            } else {
                try self.ready0.wait(io);
                var a = self.streams[0].writer(io, &.{});
                try a.interface.writeByte(' ');
                var b = self.streams[1].writer(io, &.{});
                try b.interface.writeByte(' ');
                self.paired.set(io);
            }

            var ow = self.streams[other].writer(io, &wBuf);
            const w = &ow.interface;
            while (true) {
                _ = r.stream(w, .unlimited) catch |err| {
                    const reason = if (err == error.EndOfStream) "finished" else "stopped";
                    server.updateCount(-1);
                    std.debug.print("Size: {d} | Client with id: {d} {s} pumping {t}\n", .{ server.count, id, reason, err });
                    try w.flush();
                    return;
                };
                try w.flush();
            }
        }
    };
    fn init(io: Io, alloc: std.mem.Allocator) @This() {
        return .{
            .io = io,
            .alloc = alloc,
            .clients = .init(alloc),
        };
    }
    fn deinit(self: *@This()) void {
        self.clients.deinit();
    }
    fn listen(self: *@This(), listener: *net.Server) void {
        var buf: [64 * 1024]u8 = undefined;
        while (true) {
            const stream = listener.accept(self.io) catch |err| switch (err) {
                else => {
                    std.debug.print("Error accepting client {t}\n", .{err});
                    continue;
                },
            };
            var reader = stream.reader(self.io, &buf);
            var r = &reader.interface;
            const key_len = r.takeByte() catch |err| {
                std.debug.print("Error reading key length byte: {t}\n", .{err});
                stream.close(self.io);
                continue;
            };
            const key = r.readAllocAll(self.alloc, key_len) catch |err| {
                std.debug.print("Error reading key: {t}\n", .{err});
                stream.close(self.io);
                continue;
            };

            const c = self.clients.getOrPut(key) catch |err| {
                std.debug.print("Error using hash in server {t}\n", .{err});
                stream.close(self.io);
                continue;
            };
            if (c.found_existing) {
                const pair = c.value_ptr.*;
                pair.streams[1] = stream;
                self.group.concurrent(self.io, Pair.run, .{ pair, self, self.io, key, @as(u1, 1) }) catch |err| {
                    std.debug.print("Failed to start Client 1 with Client 2: {t}\n", .{err});
                    stream.close(self.io);
                    pair.streams[1] = undefined;
                    continue;
                };
                _ = self.updateClientsRemove(key);
                self.updateCount(1);
            } else {
                const pair = self.alloc.create(Pair) catch {
                    std.debug.print("Failed to create Client 1\n", .{});
                    continue;
                };
                pair.* = .{};
                pair.streams[0] = stream;
                c.value_ptr.* = pair;
                self.group.concurrent(self.io, Pair.run, .{ pair, self, self.io, key, @as(u1, 0) }) catch |err| {
                    std.debug.print("Failed to add Client 1 {t}\n", .{err});
                    stream.close(self.io);
                    _ = self.updateClientsRemove(key);
                    continue;
                };
                self.updateCount(1);
            }
        }
    }
    fn updateCount(self: *@This(), i: i8) void {
        self.lock.lockUncancelable(self.io);
        self.count += i;
        self.lock.unlock(self.io);
    }
    fn updateClientsRemove(self: *@This(), key: []const u8) void {
        self.lock.lockUncancelable(self.io);
        _ = self.clients.remove(key);
        self.lock.unlock(self.io);
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const ip = try std.Io.net.IpAddress.parse("192.168.0.62", 5252);

    var server = try ip.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    //TODO change allocator to different one
    var s = Server.init(init.io, init.gpa);
    defer s.deinit();
    s.listen(&server);
}

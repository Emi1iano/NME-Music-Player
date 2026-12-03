const std = @import("std");
const Io = std.Io;
const net = Io.net;

const Server = struct {
    io: Io,
    alloc: std.mem.Allocator,
    pairs: std.StringHashMap(*Pair),
    clients: [16]?Client = @splat(null),
    group: Io.Group = .init,
    lock: Io.Mutex = .init,
    count: i8 = 0,

    const Client = struct {
        rBuf: [64 * 1024]u8 = undefined,
        wBuf: [64 * 1024]u8 = undefined,
        key: []const u8 = undefined,
        timestamp: Io.Timestamp = undefined,
        stream: net.Stream= undefined,
        reader: net.Stream.Reader = undefined,
        writer: net.Stream.Writer = undefined,
        r: *Io.Reader = undefined,
        w: *Io.Writer = undefined,
        future: Io.Future(void) = undefined,
        did_they_respond: Io.Event = .unset,
    };
    const Pair = struct {
        // streams: [2]net.Stream = undefined,
        clients: [2]*Client = undefined,
        ready0: Io.Event = .unset, // client 1 finished init
        paired: Io.Event = .unset, // client 2 finished init and is attached
        finished: std.atomic.Value(u8) = .init(0),
        done: Io.Event = .unset,

        fn run(self: *Pair, server: *Server, client: *?Client, me: u1) void {
            const io = server.io;
            server.updateCount(1);
            self.runInner(server, client, me) catch |err| {
                std.debug.print("Size: {d} | Client {d} ended: {t}\n", .{ server.count, @as(u8, @intCast(me)) + 1, err });
            };
            if (!self.paired.isSet()) {
                client.*.?.stream.close(io);
                self.done.set(io);
                return;
            }
            self.clients[1 - me].stream.shutdown(io, .send) catch {};
            if (self.finished.fetchAdd(1, .acq_rel) == 1) {
                self.clients[0].stream.close(io);
                self.clients[1].stream.close(io);
                self.done.set(io);
            }
        }

        fn runInner(self: *Pair, server: *Server, client: *?Client, me: u1) !void {
            const other = 1 - me;
            const io = server.io;
            const key = client.*.?.key;
            const r = client.*.?.r;

            var id: u32 = undefined;
            { // INIT CLIENT ID
                const w = &self.clients[me].writer.interface;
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
                var a = self.clients[0].stream.writer(io, &.{});
                try a.interface.writeByte(' ');
                var b = self.clients[1].stream.writer(io, &.{});
                try b.interface.writeByte(' ');
                self.paired.set(io);
            }

            const w = self.clients[other].w;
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
            .pairs = .init(alloc),
        };
    }
    fn deinit(self: *@This()) void {
        self.pairs.deinit();
    }
    fn listen(self: *@This(), listener: *net.Server) void {
        const io = self.io;
        while (true) {
            const stream = listener.accept(io) catch |err| switch (err) {
                else => {
                    std.debug.print("Error accepting client: {t}\n", .{err});
                    continue;
                },
            };
            blk: { // init client
                self.lock.lockUncancelable(io);
                const client: *?Client = for (&self.clients) |*x| {
                    if (x.* == null) break x;
                } else {
                    std.debug.print("Capacity full\n", .{});
                    stream.close(io);
                    self.lock.unlock(io);
                    continue;
                };
                client.* = .{};
                client.*.?.stream = stream;
                client.*.?.timestamp = Io.Timestamp.now(io, .awake);
                client.*.?.reader = stream.reader(io, &client.*.?.rBuf);
                client.*.?.writer = stream.writer(io, &client.*.?.wBuf);
                client.*.?.r = &client.*.?.reader.interface;
                client.*.?.w = &client.*.?.writer.interface;
                client.*.?.future = io.concurrent(resolveClient, .{ self, client }) catch |err| {
                    std.debug.print("Error starting client: {t}\n", .{err});
                    stream.close(io);
                    client.* = null;
                    self.lock.unlock(io);
                    break :blk;
                };
                self.lock.unlock(io);
            }
            { // cleanup clients
                self.lock.lockUncancelable(io);
                const now = Io.Timestamp.now(io, .awake).toSeconds();
                for (&self.clients) |*x| {
                    if (x.* == null) continue;
                    if (now - x.*.?.timestamp.toSeconds() > 2) {
                        if (x.*.?.did_they_respond.isSet()) continue;
                        x.*.?.stream.shutdown(io, .both) catch {};
                        _ = x.*.?.future.cancel(io);
                        std.debug.print("Client never responded\n", .{});
                        x.* = null;
                    }
                }
                self.lock.unlock(io);
            }
            {
                var count: usize = 0;
                self.lock.lockUncancelable(io);
                for (self.clients) |x| {
                    if (x == null) count += 1;
                }
                std.debug.print("This many null {d}\n", .{count});
                self.lock.unlock(io);
            }
        }
    }
    fn resolveClient(self: *@This(), client: *?Client) void {
        const io = self.io;
        const stream = client.*.?.stream;

        var r = &client.*.?.reader.interface;
        const key_len = r.takeByte() catch |err| {
            std.debug.print("Error reading key length byte: {t}\n", .{err});
            stream.close(io);
            return;
        };
        const key = r.readAllocAll(self.alloc, key_len) catch |err| {
            std.debug.print("Error reading key: {t}\n", .{err});
            stream.close(io);
            return;
        };
        client.*.?.key = key;
        // TODO make better check
        if (key.len > 16) {
            std.debug.print("Invalid key length\n", .{});
            return;
        }
        client.*.?.did_they_respond.set(io);

        self.lock.lockUncancelable(io);
        const c = self.pairs.getOrPut(key) catch |err| {
            std.debug.print("Error using hash in server {t}\n", .{err});
            client.*.?.stream.close(io);
            self.lock.unlock(io);
            return;
        };
        if (c.found_existing) {
            const result = self.pairs.fetchRemove(key) orelse return;
            const pair = result.value;
            pair.clients[1] = &client.*.?;
            self.lock.unlock(io);
            pair.run(self, client, @as(u1, 1));
            pair.done.waitUncancelable(io);
            client.* = null;
        } else {
            var pair: Pair = .{};
            pair.clients[0] = &client.*.?;
            c.value_ptr.* = &pair;
            self.lock.unlock(io);
            pair.run(self, client, @as(u1, 0));
            pair.done.waitUncancelable(io);
            client.* = null;
        }
    }
    fn updateCount(self: *@This(), i: i8) void {
        self.lock.lockUncancelable(self.io);
        self.count += i;
        self.lock.unlock(self.io);
    }
    fn updateClientsRemove(self: *@This(), key: []const u8) void {
        self.lock.lockUncancelable(self.io);
        _ = self.pairs.remove(key);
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

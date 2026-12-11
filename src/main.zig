const std = @import("std");

const Io = std.Io;
const Net = Io.net;
const Dir = Io.Dir;

const PORT: u16 = 8080;
const HOME_ROOT = "/data/data/com.termux/files/home";
const SHARED_ROOT = "/storage/emulated/0";
const MAX_REQUEST = 16384;

const html =
    \\<!doctype html>
    \\<html><head><meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width,initial-scale=1">
    \\<title>Termux File Share</title>
    \\<style>
    \\body{background:#10151d;color:#e8eef6;font:16px system-ui;margin:25px auto;max-width:850px;padding:12px}
    \\section{background:#1a2330;border:1px solid #35465a;border-radius:12px;padding:18px;margin-bottom:15px}
    \\a{color:#74b7ff;text-decoration:none}button{padding:10px;background:#26384d;color:white;border:1px solid #456;border-radius:8px;margin:3px}
    \\td{padding:12px;border-top:1px solid #35465a}table{width:100%}#path{overflow-wrap:anywhere;color:#74b7ff}
    \\</style></head><body>
    \\<section><h2>Termux File Share</h2><p>Read-only LAN file sharing</p>
    \\<p id="path">/</p><button onclick="up()">Parent</button>
    \\<button onclick="load(current)">Refresh</button></section>
    \\<section><table><tbody id="files"></tbody></table><p id="status"></p></section>
    \\<script>
    \\let current="/";
    \\async function load(p){
    \\current=p;document.querySelector("#path").textContent=p;
    \\let body=document.querySelector("#files"),status=document.querySelector("#status");
    \\body.replaceChildren();status.textContent="Loading...";
    \\try{
    \\let r=await fetch("/api/list?path="+encodeURIComponent(p));
    \\if(!r.ok)throw Error(await r.text());
    \\let data=await r.json();status.textContent=data.entries.length?"":"Empty folder";
    \\for(let e of data.entries){
    \\let tr=document.createElement("tr"),td=document.createElement("td"),a=document.createElement("a");
    \\a.textContent=(e.kind==="dir"?"📁 ":"📄 ")+e.name;
    \\if(e.kind==="dir"){a.href="#";a.onclick=ev=>{ev.preventDefault();load(e.path)}}
    \\else a.href="/download?path="+encodeURIComponent(e.path);
    \\td.append(a);tr.append(td);body.append(tr)}
    \\}catch(e){status.textContent="Error: "+e.message}}
    \\function up(){
    \\if(current==="/"||current==="/")return;
    \\let a=current.split("/").filter(Boolean);a.pop();
    \\load(a.length?"/"+a.join("/"):"/")}
    \\load("/");
    \\</script></body></html>
;

fn sendAll(stream: Net.Stream, io: Io, data: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try writer.interface.writeAll(data);
    try writer.interface.flush();
}

fn respond(stream: Net.Stream, io: Io, status: []const u8, mime: []const u8, body: []const u8) !void {
    var header_buf: [512]u8 = undefined;
    const header = try std.fmt.bufPrint(&header_buf, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\nX-Content-Type-Options: nosniff\r\n\r\n", .{ status, mime, body.len });
    try sendAll(stream, io, header);
    try sendAll(stream, io, body);
}

fn fail(stream: Net.Stream, io: Io, status: []const u8, msg: []const u8) !void {
    var buf: [256]u8 = undefined;
    const body = try std.fmt.bufPrint(&buf, "{{\"error\":\"{s}\"}}", .{msg});
    try respond(stream, io, status, "application/json", body);
}

fn query(target: []const u8) ?[]const u8 {
    const q = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    var it = std.mem.splitScalar(u8, target[q + 1 ..], '&');
    while (it.next()) |part| {
        const eq = std.mem.indexOfScalar(u8, part, '=') orelse continue;
        if (std.mem.eql(u8, part[0..eq], "path")) return part[eq + 1 ..];
    }
    return null;
}

fn hex(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn decode(a: std.mem.Allocator, raw: []const u8) ![]u8 {
    const out = try a.alloc(u8, raw.len);
    var i: usize = 0;
    var j: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '%') {
            if (i + 2 >= raw.len) return error.BadPath;
            const hi = hex(raw[i + 1]) orelse return error.BadPath;
            const lo = hex(raw[i + 2]) orelse return error.BadPath;
            const c = (hi << 4) | lo;
            if (c == '\\' or c == 0) return error.BadPath;
            out[j] = c;
            j += 1;
            i += 3;
        } else {
            if (raw[i] == '\\' or raw[i] == 0) return error.BadPath;
            out[j] = raw[i];
            j += 1;
            i += 1;
        }
    }
    return out[0..j];
}

fn safePath(a: std.mem.Allocator, raw: []const u8) ![]u8 {
    const p = try decode(a, raw);
    if (p.len > 4096) return error.BadPath;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".")) return error.BadPath;
    }
    return p;
}

fn jsonString(a: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '"');

    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(a, "\\\""),
            '\\' => try out.appendSlice(a, "\\\\"),
            '\n' => try out.appendSlice(a, "\\n"),
            '\r' => try out.appendSlice(a, "\\r"),
            '\t' => try out.appendSlice(a, "\\t"),
            else => {
                if (c < 32) {
                    try out.append(a, ' ');
                } else {
                    try out.append(a, c);
                }
            },
        }
    }

    try out.append(a, '"');
    return out.toOwnedSlice(a);
}

fn appendEntry(
    a: std.mem.Allocator,
    body: *std.ArrayList(u8),
    first: *bool,
    name_text: []const u8,
    kind: []const u8,
    path: []const u8,
) !void {
    if (!first.*) try body.append(a, ',');
    first.* = false;

    const name = try jsonString(a, name_text);
    defer a.free(name);
    const encoded_path = try jsonString(a, path);
    defer a.free(encoded_path);

    const item = try std.fmt.allocPrint(
        a,
        "{{\"name\":{s},\"kind\":\"{s}\",\"path\":{s}}}",
        .{ name, kind, encoded_path },
    );
    defer a.free(item);
    try body.appendSlice(a, item);
}

fn listDir(
    a: std.mem.Allocator,
    io: Io,
    home: Dir,
    shared: Dir,
    s: Net.Stream,
    p: []const u8,
) !void {
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(a, "{\"entries\":[");
    var first = true;

    if (p.len == 0 or std.mem.eql(u8, p, "/")) {
        try appendEntry(a, &body, &first, "Termux Home", "dir", "/termux");
        try appendEntry(a, &body, &first, "Android Shared Storage", "dir", "/shared");
    } else {
        const relative_path = if (p[0] == '/') p[1..] else p;
        const slash = std.mem.indexOfScalar(u8, relative_path, '/');
        const root_name = if (slash) |i| relative_path[0..i] else relative_path;
        const relative = if (slash) |i| relative_path[i + 1 ..] else ".";

        const root = if (std.mem.eql(u8, root_name, "termux"))
            home
        else if (std.mem.eql(u8, root_name, "shared"))
            shared
        else {
            try fail(s, io, "404 Not Found", "Unknown storage root");
            return;
        };

        var dir = root.openDir(io, relative, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch {
            try fail(s, io, "404 Not Found", "Directory not found");
            return;
        };
        defer dir.close(io);

        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            // Keep hidden files and directories out of the LAN listing.
            if (std.mem.startsWith(u8, entry.name, ".")) continue;
            if (entry.kind != .directory and entry.kind != .file) continue;

            const kind = if (entry.kind == .directory) "dir" else "file";
            const child_path = try std.fmt.allocPrint(
                a,
                "{s}/{s}",
                .{ p, entry.name },
            );
            defer a.free(child_path);

            try appendEntry(
                a,
                &body,
                &first,
                entry.name,
                kind,
                child_path,
            );
        }
    }

    try body.appendSlice(a, "]}");
    try respond(s, io, "200 OK", "application/json", body.items);
}

fn download(
    a: std.mem.Allocator,
    io: Io,
    home: Dir,
    shared: Dir,
    s: Net.Stream,
    p: []const u8,
) !void {
    const path = if (p.len > 0 and p[0] == '/') p[1..] else p;
    const slash = std.mem.indexOfScalar(u8, path, '/');
    const root_name = if (slash) |i| path[0..i] else path;
    const relative = if (slash) |i| path[i + 1 ..] else "";

    if (relative.len == 0) {
        try fail(s, io, "400 Bad Request", "Missing file path");
        return;
    }

    const root = if (std.mem.eql(u8, root_name, "termux"))
        home
    else if (std.mem.eql(u8, root_name, "shared"))
        shared
    else {
        try fail(s, io, "404 Not Found", "Unknown storage root");
        return;
    };

    const file = root.openFile(io, relative, .{
        .mode = .read_only,
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch {
        try fail(s, io, "404 Not Found", "File not found");
        return;
    };
    defer file.close(io);

    const st = try file.stat(io);
    if (st.kind != .file) {
        try fail(s, io, "400 Bad Request", "Not a file");
        return;
    }

    const base = if (std.mem.lastIndexOfScalar(u8, relative, '/')) |i| relative[i + 1 ..] else relative;

    const name = try a.alloc(u8, base.len);
    defer a.free(name);
    for (base, 0..) |c, i| {
        name[i] = if (c == '"' or c == '\\' or c < 32 or c > 126) '_' else c;
    }

    var h: [768]u8 = undefined;
    const header = try std.fmt.bufPrint(
        &h,
        "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {d}\r\nContent-Disposition: attachment; filename=\"{s}\"\r\nConnection: close\r\nX-Content-Type-Options: nosniff\r\n\r\n",
        .{ st.size, name },
    );
    try sendAll(s, io, header);

    var buffer: [16384]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = try file.readPositional(io, &.{buffer[0..]}, offset);
        if (n == 0) break;
        try sendAll(s, io, buffer[0..n]);
        offset += n;
    }
}

fn handle(
    a: std.mem.Allocator,
    io: Io,
    home: Dir,
    shared: Dir,
    s: Net.Stream,
) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();

    var req: [MAX_REQUEST]u8 = undefined;
    var used: usize = 0;
    while (used < req.len) {
        var read_buffers = [_][]u8{req[used..]};
        const n = try s.read(io, &read_buffers);
        if (n == 0) return;
        used += n;
        if (std.mem.indexOf(u8, req[0..used], "\r\n\r\n") != null) break;
    }

    if (used == req.len) {
        try fail(s, io, "431 Request Header Fields Too Large", "Headers too large");
        return;
    }

    const end = std.mem.indexOf(u8, req[0..used], "\r\n") orelse {
        try fail(s, io, "400 Bad Request", "Malformed request");
        return;
    };

    var parts = std.mem.splitScalar(u8, req[0..end], ' ');
    const method = parts.next() orelse "";
    const target = parts.next() orelse "";

    if (!std.mem.eql(u8, method, "GET") and !std.mem.eql(u8, method, "HEAD")) {
        try fail(s, io, "405 Method Not Allowed", "GET only");
        return;
    }

    if (std.mem.eql(u8, target, "/") or std.mem.startsWith(u8, target, "/?")) {
        try respond(s, io, "200 OK", "text/html; charset=utf-8", html);
        return;
    }

    if (std.mem.startsWith(u8, target, "/api/list?")) {
        const raw = query(target) orelse "/";
        const p = safePath(arena.allocator(), raw) catch {
            try fail(s, io, "400 Bad Request", "Invalid path");
            return;
        };
        try listDir(arena.allocator(), io, home, shared, s, p);
        return;
    }

    if (std.mem.startsWith(u8, target, "/download?")) {
        const raw = query(target) orelse {
            try fail(s, io, "400 Bad Request", "Missing path");
            return;
        };
        const p = safePath(arena.allocator(), raw) catch {
            try fail(s, io, "400 Bad Request", "Invalid path");
            return;
        };
        try download(arena.allocator(), io, home, shared, s, p);
        return;
    }

    try fail(s, io, "404 Not Found", "Not found");
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.gpa;

    var home = try Dir.openDirAbsolute(io, HOME_ROOT, .{
        .iterate = false,
        .follow_symlinks = false,
    });
    defer home.close(io);

    var shared = try Dir.openDirAbsolute(io, SHARED_ROOT, .{
        .iterate = false,
        .follow_symlinks = false,
    });
    defer shared.close(io);

    const address = try Net.IpAddress.parse("0.0.0.0", PORT);
    var server = try address.listen(io, .{
        .mode = .stream,
        .reuse_address = true,
        .kernel_backlog = 32,
    });
    defer server.deinit(io);

    std.debug.print(
        "Sharing Termux Home ({s}) and Android Shared Storage ({s}) on port {d}\n",
        .{ HOME_ROOT, SHARED_ROOT, PORT },
    );

    while (true) {
        const stream = try server.accept(io);
        handle(allocator, io, home, shared, stream) catch |err| {
            std.log.warn("Request error: {s}", .{@errorName(err)});
        };
        stream.close(io);
    }
}

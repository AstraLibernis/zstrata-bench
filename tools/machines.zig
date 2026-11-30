// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

//! The saved measurements of two machines against each other, and the run that produces a
//! machine's Linux set (results/<machine>/<job>/<variant>__<n>.tsv).
//!
//!     zig build ceiling [-- LINUX WINDOWS]
//!         Is the Linux work at its ceiling target (docs/PLAN.md, "Ceiling target")? Defaults:
//!         znver5-16t-linux against znver5-16t-windows. Exit 0 = met, 1 = open gaps remain.
//!     zig build cmp-machines -- A B [--min 1.10]
//!         Every measurement of A against the same one of B: a summary per job, the rows
//!         outside 1/min .. min that the saved spreads do not explain, and where the best
//!         variant differs.
//!     zig build fullrun [-- zstrata-bench run args]
//!         Every job measured again (--force) under zstrata's custom GPU profile (GFXCLK kept
//!         at 3300 MHz or more while active). The card goes back to auto / profile 0 at the
//!         end, also on Ctrl-C or a kill. Linux, amdgpu.
//!
//! ceiling: a row is a gap when Linux's rate is under 0.85 of Windows' and the difference is
//! beyond both saved spreads. 0.85 comes from noise: two identical plain Linux runs
//! (results/linux-plain, linux-plain2) differ by up to 0.88-1.18x on 95% of rows (2026-11-27),
//! so it is the smallest gap one run can show. A job is a gap when its median ratio is under
//! 0.95. A gap is accepted when docs/ceiling-exceptions.tsv names it with a cause outside the
//! code (power, driver, permission) or as `tried` (one bounded experiment recorded in
//! docs/measurements.md did not close it). Rows where Linux is ahead are never work items.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

const row_limit = 0.85;
const job_limit = 0.95;
const exceptions_path = "docs/ceiling-exceptions.tsv";
const program = "zig-out/bin/zstrata-bench";
const custom_profile = "6 0 0 4 3300 4 800 4587520 -65536 0";

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt ++ "\n", args);
    std.process.exit(2);
}

/// One saved measurement.
const Row = struct {
    job: []const u8,
    variant: []const u8,
    n: u64,
    rate: f64,
    spread: f64,
};

/// A machine's measurements by "job/variant/n".
const Machine = struct {
    name: []const u8,
    rows: std.array_hash_map.String(Row) = .empty,

    fn load(arena: std.mem.Allocator, io: std.Io, name: []const u8) !Machine {
        var m: Machine = .{ .name = name };
        const root = try arena.print("results/{s}", .{name});
        var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |e| fail("{s}: {t} (run from the repository root, as `zig build` does)", .{ root, e });
        defer dir.close(io);
        var jobs = dir.iterate();
        while (try jobs.next(io)) |job| {
            var job_dir = dir.openDir(io, job.name, .{ .iterate = true }) catch continue;
            defer job_dir.close(io);
            var files = job_dir.iterate();
            while (try files.next(io)) |file| {
                if (!std.mem.endsWith(u8, file.name, ".tsv")) continue;
                const text = try job_dir.readFileAlloc(io, file.name, arena, .limited(1 << 20));
                try m.addText(arena, text);
            }
        }
        return m;
    }

    /// The rows of one result file: a header line naming the columns, then rows.
    fn addText(m: *Machine, arena: std.mem.Allocator, text: []const u8) !void {
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        const header = lines.next() orelse return;
        const wanted = [_][]const u8{ "job", "variant", "n", "items_per_s", "spread" };
        var at: [wanted.len]?usize = @splat(null);
        var cols = std.mem.splitScalar(u8, header, '\t');
        var c: usize = 0;
        while (cols.next()) |name| : (c += 1) {
            for (wanted, &at) |w, *slot| if (std.mem.eql(u8, name, w)) {
                slot.* = c;
            };
        }
        for (at) |slot| if (slot == null) return error.MissingColumn;
        while (lines.next()) |line| {
            var f: [32][]const u8 = undefined;
            var n: usize = 0;
            var it = std.mem.splitScalar(u8, line, '\t');
            while (it.next()) |field| : (n += 1) {
                if (n < f.len) f[n] = field;
            }
            for (at) |slot| if (slot.? >= @min(n, f.len)) return error.ShortRow;
            const row: Row = .{
                .job = f[at[0].?],
                .variant = f[at[1].?],
                .n = try std.fmt.parseInt(u64, f[at[2].?], 10),
                .rate = try std.fmt.parseFloat(f64, f[at[3].?]),
                .spread = try std.fmt.parseFloat(f64, f[at[4].?]),
            };
            try m.rows.put(arena, try arena.print("{s}/{s}/{d}", .{ row.job, row.variant, row.n }), row);
        }
    }
};

fn median(arena: std.mem.Allocator, xs: []const f64) !f64 {
    const s = try arena.dupe(f64, xs);
    std.mem.sort(f64, s, {}, std.sort.asc(f64));
    return if (s.len % 2 == 1) s[s.len / 2] else (s[s.len / 2 - 1] + s[s.len / 2]) / 2;
}

/// `name` against a pattern in which `*` stands for any run of characters.
fn glob(pattern: []const u8, name: []const u8) bool {
    const star = std.mem.findScalar(u8, pattern, '*') orelse return std.mem.eql(u8, pattern, name);
    if (!std.mem.startsWith(u8, name, pattern[0..star])) return false;
    var at: usize = star;
    while (at <= name.len) : (at += 1) if (glob(pattern[star + 1 ..], name[at..])) return true;
    return false;
}

/// A measurement both machines have, with A's rate over B's.
const Shared = struct { key: []const u8, a: Row, b: Row, ratio: f64 };

fn shared(arena: std.mem.Allocator, a: *const Machine, b: *const Machine) ![]Shared {
    var list: std.ArrayList(Shared) = .empty;
    for (a.rows.keys(), a.rows.values()) |key, ra| {
        const rb = b.rows.get(key) orelse continue;
        try list.append(arena, .{ .key = key, .a = ra, .b = rb, .ratio = ra.rate / rb.rate });
    }
    return list.toOwnedSlice(arena);
}

/// The ratios of each job, jobs ordered by median ratio (lowest first).
const Job = struct {
    name: []const u8,
    ratios: std.ArrayList(f64) = .empty,
    median: f64 = 0,
};

fn byJob(arena: std.mem.Allocator, rows: []const Shared) ![]Job {
    var map: std.array_hash_map.String(Job) = .empty;
    for (rows) |r| {
        const gop = try map.getOrPut(arena, r.a.job);
        if (!gop.found_existing) gop.value_ptr.* = .{ .name = r.a.job };
        try gop.value_ptr.ratios.append(arena, r.ratio);
    }
    const jobs = map.values();
    for (jobs) |*j| j.median = try median(arena, j.ratios.items);
    std.mem.sort(Job, jobs, {}, struct {
        fn f(_: void, x: Job, y: Job) bool {
            return x.median < y.median;
        }
    }.f);
    return jobs;
}

fn byRatio(_: void, x: Shared, y: Shared) bool {
    return x.ratio < y.ratio;
}

const Exception = struct {
    pattern: []const u8,
    cause: []const u8,
    reason: []const u8,

    fn accepts(e: Exception) bool {
        for ([_][]const u8{ "power", "driver", "permission", "tried" }) |c| if (std.mem.eql(u8, e.cause, c)) return true;
        return false;
    }
};

fn parseExceptions(arena: std.mem.Allocator, text: []const u8) ![]Exception {
    var list: std.ArrayList(Exception) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        var it = std.mem.splitScalar(u8, line, '\t');
        const pattern = it.first();
        const cause = it.next() orelse continue;
        try list.append(arena, .{ .pattern = pattern, .cause = cause, .reason = it.next() orelse "" });
    }
    return list.toOwnedSlice(arena);
}

/// Prints one gap with its verdict; returns true when it stays open.
fn show(out: *std.Io.Writer, exceptions: []const Exception, name: []const u8, ratio: f64, count: ?usize) !bool {
    if (count) |n| try out.print("{d:5.2}x n={d:<3} {s:<34} ", .{ ratio, n, name }) else try out.print("{d:5.2}x {s:<34} ", .{ ratio, name });
    for (exceptions) |e| {
        if (!glob(e.pattern, name)) continue;
        try out.print("ACCEPTED {s}: {s}\n", .{ e.cause, e.reason });
        return !e.accepts();
    }
    try out.writeAll("OPEN\n");
    return true;
}

fn ceiling(arena: std.mem.Allocator, out: *std.Io.Writer, lin: *const Machine, win: *const Machine, exceptions: []const Exception) !u8 {
    const rows = try shared(arena, lin, win);
    if (rows.len == 0) fail("no shared measurements between {s} and {s}", .{ lin.name, win.name });
    const all = try arena.alloc(f64, rows.len);
    for (rows, all) |r, *x| x.* = r.ratio;
    try out.print("{s}: {d}, {s}: {d}, shared {d}; median Linux/Windows {d:.3}\n", .{ lin.name, lin.rows.count(), win.name, win.rows.count(), rows.len, try median(arena, all) });
    var open: usize = 0;
    try out.print("\n== jobs with median under {d}\n", .{job_limit});
    for (try byJob(arena, rows)) |j| {
        if (j.median < job_limit and try show(out, exceptions, j.name, j.median, j.ratios.items.len)) open += 1;
    }
    var gaps: std.ArrayList(Shared) = .empty;
    for (rows) |r| {
        if (r.ratio < row_limit and @abs(r.ratio - 1) > r.a.spread + r.b.spread) try gaps.append(arena, r);
    }
    std.mem.sort(Shared, gaps.items, {}, byRatio);
    try out.print("\n== rows under {d}x beyond both spreads: {d}\n", .{ row_limit, gaps.items.len });
    for (gaps.items) |r| {
        if (try show(out, exceptions, r.key, r.ratio, null)) open += 1;
    }
    if (open == 0) try out.writeAll("\nceiling target: MET\n") else try out.print("\nceiling target: NOT MET, {d} open item(s)\n", .{open});
    return @intFromBool(open != 0);
}

/// The fastest variant of `job` at `n` on a machine.
fn best(m: *const Machine, job: []const u8, n: u64) ?Row {
    var top: ?Row = null;
    for (m.rows.values()) |r| {
        if (r.n != n or !std.mem.eql(u8, r.job, job)) continue;
        if (top == null or r.rate > top.?.rate) top = r;
    }
    return top;
}

fn cmp(arena: std.mem.Allocator, out: *std.Io.Writer, a: *const Machine, b: *const Machine, lim: f64) !u8 {
    const rows = try shared(arena, a, b);
    try out.print("{s}: {d} measurements, {s}: {d}, in both: {d}\n", .{ a.name, a.rows.count(), b.name, b.rows.count(), rows.len });
    try out.print("\n== per job: {s} rate / {s} rate (median, min..max)\n", .{ a.name, b.name });
    for (try byJob(arena, rows)) |j| {
        try out.print("{s:<5} {d:5.2}  {d:5.2}..{d:5.2}  n={d}\n", .{ j.name, j.median, std.mem.min(f64, j.ratios.items), std.mem.max(f64, j.ratios.items), j.ratios.items.len });
    }
    try out.print("\n== rows where {s} is under 1/{d} or over {d} of {s} (beyond both spreads)\n", .{ a.name, lim, lim, b.name });
    const sorted = try arena.dupe(Shared, rows);
    std.mem.sort(Shared, sorted, {}, byRatio);
    for (sorted) |r| {
        if (!(r.ratio < 1 / lim or r.ratio > lim) or @abs(r.ratio - 1) <= r.a.spread + r.b.spread) continue;
        try out.print("{d:6.2}x  {s:<5} {s:<16} n={d:<11} {s} {e:.3}/s  {s} {e:.3}/s\n", .{ r.ratio, r.a.job, r.a.variant, r.a.n, a.name, r.a.rate, b.name, r.b.rate });
    }
    try out.writeAll("\n== best variant differs\n");
    var seen: std.array_hash_map.String(void) = .empty;
    for (sorted) |r| {
        const gop = try seen.getOrPut(arena, try arena.print("{s}/{d}", .{ r.a.job, r.a.n }));
        if (gop.found_existing) continue;
        const ba = best(a, r.a.job, r.a.n) orelse continue;
        const bb = best(b, r.a.job, r.a.n) orelse continue;
        if (std.mem.eql(u8, ba.variant, bb.variant)) continue;
        try out.print("{s:<5} n={d:<11} {s}: {s} {e:.3}/s   {s}: {s} {e:.3}/s", .{ r.a.job, r.a.n, a.name, ba.variant, ba.rate, b.name, bb.variant, bb.rate });
        if (a.rows.get(try arena.print("{s}/{s}/{d}", .{ r.a.job, bb.variant, r.a.n }))) |with| try out.print("   ({s}'s rate with {s}: {e:.3})", .{ a.name, bb.variant, with.rate });
        try out.writeAll("\n");
    }
    return 0;
}

// ---------------------------------------------------------------- fullrun

fn readTrimmed(io: std.Io, arena: std.mem.Allocator, path: []const u8) ?[]const u8 {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    const bytes = reader.interface.allocRemaining(arena, .limited(64 << 10)) catch return null;
    return std.mem.trim(u8, bytes, " \n\t");
}

/// "/sys/class/drm/cardN/device" of the RX 9070 XT (PCI 1002:7550).
fn cardDir(io: std.Io, arena: std.mem.Allocator) ![]const u8 {
    for (0..8) |n| {
        const dir = try arena.print("/sys/class/drm/card{d}/device", .{n});
        const vendor = std.fmt.parseInt(u32, readTrimmed(io, arena, try arena.print("{s}/vendor", .{dir})) orelse continue, 0) catch continue;
        const device = std.fmt.parseInt(u32, readTrimmed(io, arena, try arena.print("{s}/device", .{dir})) orelse continue, 0) catch continue;
        if (vendor == 0x1002 and device == 0x7550) return dir;
    }
    fail("no card with PCI id 1002:7550 under /sys/class/drm", .{});
}

var restore_level_path: [128:0]u8 = @splat(0);
var restore_profile_path: [128:0]u8 = @splat(0);

/// Puts the card back with raw system calls: also what the signal handler runs.
fn restoreCard() void {
    inline for (.{ .{ &restore_level_path, "auto" }, .{ &restore_profile_path, "0" } }) |w| {
        const fd = linux.open(w[0], .{ .ACCMODE = .WRONLY }, 0);
        if (@as(isize, @bitCast(fd)) >= 0) {
            _ = linux.write(@intCast(fd), w[1].ptr, w[1].len);
            _ = linux.close(@intCast(fd));
        }
    }
}

fn restoreOnSignal(_: linux.SIG) callconv(.c) void {
    restoreCard();
    linux.exit_group(130);
}

fn fullrun(arena: std.mem.Allocator, io: std.Io, args: []const []const u8) !u8 {
    if (builtin.os.tag != .linux) fail("fullrun: Linux with an amdgpu card only", .{});
    const card = try cardDir(io, arena);
    _ = try std.mem.printSentinel(&restore_level_path, "{s}/power_dpm_force_performance_level", .{card}, 0);
    _ = try std.mem.printSentinel(&restore_profile_path, "{s}/pp_power_profile_mode", .{card}, 0);
    const act: linux.Sigaction = .{ .handler = .{ .handler = restoreOnSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
    defer restoreCard();
    const profile_path = std.mem.sliceTo(&restore_profile_path, 0);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = profile_path, .data = custom_profile }) catch |e| fail("{s}: {t}", .{ profile_path, e });
    const wait: linux.timespec = .{ .sec = 5, .nsec = 0 };
    _ = linux.nanosleep(&wait, null);
    std.debug.print("governor {s} epp {s} load {s}\n", .{
        readTrimmed(io, arena, "/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor") orelse "?",
        readTrimmed(io, arena, "/sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference") orelse "?",
        readTrimmed(io, arena, "/proc/loadavg") orelse "?",
    });
    for ([_][]const u8{ "D", "S", "M", "V" }) |group| {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ program, "run", group, "--force" });
        try argv.appendSlice(arena, args);
        var child = std.process.spawn(io, .{ .argv = argv.items }) catch |e| fail("{s}: {t} (build it first: zig build -Doptimize=ReleaseFast)", .{ program, e });
        const code: u8 = switch (try child.wait(io)) {
            .exited => |c| c,
            else => 255,
        };
        if (code != 0) return code;
    }
    return 0;
}

const Command = enum { ceiling, @"cmp-machines", fullrun };

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);
    const command = (if (argv.len > 1) std.meta.stringToEnum(Command, argv[1]) else null) orelse
        fail("usage: machines <ceiling [LINUX WINDOWS] | cmp-machines A B [--min 1.10] | fullrun [args]>", .{});
    const args = argv[2..];
    if (command == .fullrun) {
        const code = try fullrun(arena, io, args);
        restoreCard();
        std.process.exit(code);
    }
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buf);
    const out = &stdout.interface;
    const code = switch (command) {
        .ceiling => blk: {
            const lin = try Machine.load(arena, io, if (args.len > 0) args[0] else "znver5-16t-linux");
            const win = try Machine.load(arena, io, if (args.len > 1) args[1] else "znver5-16t-windows");
            const text = std.Io.Dir.cwd().readFileAlloc(io, exceptions_path, arena, .limited(1 << 20)) catch |e| fail("{s}: {t}", .{ exceptions_path, e });
            break :blk try ceiling(arena, out, &lin, &win, try parseExceptions(arena, text));
        },
        .@"cmp-machines" => blk: {
            var names: std.ArrayList([]const u8) = .empty;
            var lim: f64 = 1.10;
            var i: usize = 0;
            while (i < args.len) : (i += 1) {
                if (std.mem.eql(u8, args[i], "--min") and i + 1 < args.len) {
                    i += 1;
                    lim = std.fmt.parseFloat(f64, args[i]) catch fail("--min {s}: not a number", .{args[i]});
                } else try names.append(arena, args[i]);
            }
            if (names.items.len != 2) fail("usage: cmp-machines A B [--min 1.10]", .{});
            const a = try Machine.load(arena, io, names.items[0]);
            const b = try Machine.load(arena, io, names.items[1]);
            break :blk try cmp(arena, out, &a, &b, lim);
        },
        .fullrun => unreachable,
    };
    try out.flush();
    std.process.exit(code);
}

const head = "job\tvariant\tn\tmedian_ns\tmin_ns\tspread\truns\titems_per_s\tanswer\tstamp\tzig\n";

fn machineOf(arena: std.mem.Allocator, name: []const u8, texts: []const []const u8) !Machine {
    var m: Machine = .{ .name = name };
    for (texts) |t| try m.addText(arena, t);
    return m;
}

test "machines: a result file loads by column name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const m = try machineOf(arena, "a", &.{head ++ "D1\tlanes16\t100000000\t6016713.000\t5967643.000\t0.0137\t31\t1.6620e10\t4.9\tab\t0.17.1\n"});
    const r = m.rows.get("D1/lanes16/100000000").?;
    try std.testing.expectEqual(@as(f64, 1.6620e10), r.rate);
    try std.testing.expectEqual(@as(f64, 0.0137), r.spread);
    try std.testing.expectError(error.MissingColumn, machineOf(arena, "b", &.{"job\tvariant\tn\nD1\tx\t1\n"}));
}

test "machines: ceiling is open on an unexplained slow row, met once it is accepted or within the spreads" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const win = try machineOf(arena, "win", &.{head ++ "D6\tstd\t10000\t1\t1\t0.01\t9\t100\t0\ts\tz\nD6\tfast\t10000\t1\t1\t0.01\t9\t100\t0\ts\tz\nD6\twide\t10000\t1\t1\t0.01\t9\t100\t0\ts\tz\n"});
    const slow = try machineOf(arena, "lin", &.{head ++ "D6\tstd\t10000\t1\t1\t0.01\t9\t70\t0\ts\tz\nD6\tfast\t10000\t1\t1\t0.01\t9\t100\t0\ts\tz\nD6\twide\t10000\t1\t1\t0.01\t9\t101\t0\ts\tz\n"});
    var sink: std.Io.Writer.Discarding = .init(&.{});
    try std.testing.expectEqual(@as(u8, 1), try ceiling(arena, &sink.writer, &slow, &win, &.{}));
    const tried = try parseExceptions(arena, "# pattern\tcause\treason\nD6/std/*\ttried\tlayout\n");
    try std.testing.expectEqual(@as(u8, 0), try ceiling(arena, &sink.writer, &slow, &win, tried));
    const ours = try parseExceptions(arena, "D6/std/*\tcode\tours\n");
    try std.testing.expectEqual(@as(u8, 1), try ceiling(arena, &sink.writer, &slow, &win, ours));
    // The same 0.70x inside the saved spreads is noise, not a gap.
    const noisy = try machineOf(arena, "lin", &.{head ++ "D6\tstd\t10000\t1\t1\t0.40\t9\t70\t0\ts\tz\nD6\tfast\t10000\t1\t1\t0.01\t9\t100\t0\ts\tz\nD6\twide\t10000\t1\t1\t0.01\t9\t101\t0\ts\tz\n"});
    try std.testing.expectEqual(@as(u8, 0), try ceiling(arena, &sink.writer, &noisy, &win, &.{}));
}

test "machines: glob" {
    try std.testing.expect(glob("D6/std/*", "D6/std/10000"));
    try std.testing.expect(glob("D7/sort/10000", "D7/sort/10000"));
    try std.testing.expect(!glob("D6/std/*", "D7/std/10000"));
    try std.testing.expect(glob("*/sort/*", "D7/sort/10000"));
}

//! The best-effort `wasm-opt` pass over the exported `.wasm` files.
//! Whether it runs, and at which level, follows the emcc link (`planFor`):
//! a link at `-O2` or higher already ran binaryen's full pipeline, so a second
//! one costs minutes and gains nothing (labelle-web#65).
const std = @import("std");
const exporter = @import("../export.zig");
const FileReport = exporter.FileReport;
const Optimize = @import("../contract.zig").Optimize;
const trimTrailingSeps = @import("paths.zig").trimTrailingSeps;
const fileSize = @import("paths.zig").fileSize;

/// The environment variable the backend hook reads for its emcc link level
/// (labelle-bgfx `backend.hook.zig`, `wasm_link_opt_env`).
pub const link_opt_env = "LABELLE_WASM_LINK_OPT";

/// The `wasm-opt` level for a build whose link level is not known.
pub const default_level = "-O3";

/// What the export does with `wasm-opt`.
pub const Plan = union(enum) {
    /// Run it at this level.
    run: []const u8,
    /// `LABELLE_WASM_LINK_OPT=O0`: an unoptimized link stays unoptimized.
    skip_unoptimized,
    /// The link already ran binaryen at `-O2` or higher, or at `-Oz`.
    skip_link_optimized,
};

/// The plan for a `LABELLE_WASM_LINK_OPT` value and the mode the build was
/// linked in, null when that is unknown (`labelle web export` packages a
/// directory built earlier, or elsewhere). An unknown build is optimized, at
/// the variable's level or `-O3`. Any other value is an error, matching the
/// backend hook, which refuses it at configure time.
pub fn planFor(value: ?[]const u8, optimize: ?Optimize) error{InvalidWasmLinkOpt}!Plan {
    const v = std.mem.trim(u8, value orelse "", " \t\r\n");
    if (v.len == 0 or std.mem.eql(u8, v, "default")) return switch (optimize orelse return .{ .run = default_level }) {
        // The hook links these at -O3, -O3 and -Oz.
        .ReleaseSafe, .ReleaseFast, .ReleaseSmall => .skip_link_optimized,
        // Linked at -Og: this pass is the only one that shrinks it.
        .Debug => .{ .run = default_level },
    };
    if (std.mem.eql(u8, v, "O0")) return .skip_unoptimized;
    const levels = [_][]const u8{ "-O1", "-O2", "-O3", "-Os", "-Oz" };
    for (levels) |l| if (std.mem.eql(u8, v, l[1..])) {
        const full = std.mem.eql(u8, v, "O2") or std.mem.eql(u8, v, "O3");
        return if (full and optimize != null) .skip_link_optimized else .{ .run = l };
    };
    return error.InvalidWasmLinkOpt;
}

/// The features to allow beyond binaryen's defaults. emcc strips the
/// target-features section, so `--detect-features` can't infer them, and
/// without these `wasm-opt` rejects the module (labelle-web#22): LLVM emits
/// `memory.copy`/`memory.fill` (bulk memory) and `trunc_sat` (non-trapping
/// float-to-int) for Emscripten's default targets, and a threaded build's
/// wasm (`threaded/`) uses shared memory and atomics.
/// `--enable-bulk-memory` already implies bulk-memory-opt in binaryen
/// (`src/tools/tool-options.h`). Spelling that one out would make a binaryen
/// older than 121, which has no such flag, reject every run.
pub const feature_flags = [_][]const u8{
    "--enable-bulk-memory",
    "--enable-nontrapping-float-to-int",
    "--enable-threads",
};

/// What the `wasm-opt` pass did, for the export report.
pub const Outcome = struct {
    /// At least one file was optimized.
    optimized: bool = false,
    /// The first failed run, as `<file>: <first stderr line>` (owned).
    /// Null when every run succeeded or none started. A run that succeeded
    /// but whose output could not be swapped in counts as failed.
    failure: ?[]const u8 = null,
    /// No `wasm-opt` could be started (not on PATH, no usable fallback).
    /// Stays false when the export has no `.wasm` at all.
    missing: bool = false,

    pub fn deinit(self: Outcome, allocator: std.mem.Allocator) void {
        if (self.failure) |f| allocator.free(f);
    }
};

/// Best-effort `wasm-opt <level>` (see `planFor`) over every `.wasm` in `output_dir`.
/// `wasm-opt` is looked up on PATH (where the toolchain hooks put the
/// emsdk's `upstream/bin`), then at `fallback`. Missing everywhere is not
/// an error, and neither is a failed run: the export just ships that wasm
/// un-optimized, and the outcome says which happened.
pub fn optimizeWasm(
    allocator: std.mem.Allocator,
    io: std.Io,
    output_dir: []const u8,
    files: *std.ArrayList(FileReport),
    fallback: ?[]const u8,
    level: []const u8,
) !Outcome {
    return optimizeWith(allocator, io, output_dir, files, &.{ "wasm-opt", fallback }, level);
}

fn optimizeWith(
    allocator: std.mem.Allocator,
    io: std.Io,
    output_dir: []const u8,
    files: *std.ArrayList(FileReport),
    tools: []const ?[]const u8,
    level: []const u8,
) !Outcome {
    var tool: usize = 0;
    const cwd = std.Io.Dir.cwd();
    const scratch = try optimizerScratch(allocator, io, output_dir);
    defer allocator.free(scratch);
    defer cwd.deleteTree(io, scratch) catch {};
    var outcome: Outcome = .{};
    errdefer outcome.deinit(allocator);
    for (files.items) |*f| {
        if (!std.mem.endsWith(u8, f.rel, ".wasm")) continue;

        const in_path = try std.fs.path.join(allocator, &.{ output_dir, f.rel });
        defer allocator.free(in_path);
        const out_path = try std.fs.path.join(allocator, &.{ scratch, "optimized.wasm" });
        defer allocator.free(out_path);

        // Spawn failure (wasm-opt absent) or IO error: try the next tool;
        // with none left, leave the wasm as-is and stop trying.
        const result = while (tool < tools.len) : (tool += 1) {
            const exe = tools[tool] orelse continue;
            break std.process.run(allocator, io, .{
                .argv = &(.{ exe, level, "--strip-debug" } ++ feature_flags ++ .{ in_path, "-o", out_path }),
            }) catch continue;
        } else {
            outcome.missing = true;
            return outcome;
        };
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);

        const ok = switch (result.term) {
            .exited => |c| c == 0,
            else => false,
        };
        if (!ok) {
            cwd.deleteFile(io, out_path) catch {};
            if (outcome.failure == null) outcome.failure = try describeFailure(allocator, f.rel, result.term, result.stderr);
            continue;
        }

        // Swap the optimized file in.
        cwd.rename(out_path, cwd, in_path, io) catch |err| {
            cwd.deleteFile(io, out_path) catch {};
            if (outcome.failure == null) outcome.failure = try allocator.print("{s}: could not replace the file ({s})", .{ f.rel, @errorName(err) });
            continue;
        };
        for ([_][]const u8{ ".gz", ".br" }) |ext| {
            const stale = try std.mem.concat(allocator, u8, &.{ in_path, ext });
            defer allocator.free(stale);
            cwd.deleteFile(io, stale) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
        }
        f.after = fileSize(io, in_path);
        outcome.optimized = true;
    }
    return outcome;
}

/// `<file>: <first non-empty stderr line>`, or the exit status when
/// `wasm-opt` printed nothing.
fn describeFailure(a: std.mem.Allocator, rel: []const u8, term: std.process.Child.Term, stderr: []const u8) ![]const u8 {
    var lines = std.mem.tokenizeAny(u8, stderr, "\r\n");
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len != 0) return a.print("{s}: {s}", .{ rel, trimmed });
    }
    return switch (term) {
        .exited => |c| a.print("{s}: exit code {d}", .{ rel, c }),
        else => a.print("{s}: terminated abnormally", .{rel}),
    };
}

/// The report's note about the `wasm-opt` pass, or null when it optimized
/// everything it ran on.
pub fn reportNote(a: std.mem.Allocator, plan: Plan, outcome: Outcome) !?[]const u8 {
    switch (plan) {
        .run => {},
        .skip_unoptimized => return try a.dupe(u8, "  note: LABELLE_WASM_LINK_OPT=O0 — wasm-opt skipped\n"),
        .skip_link_optimized => return try a.dupe(u8, "  note: the emcc link already optimized the .wasm — wasm-opt skipped\n"),
    }
    if (outcome.failure) |failure| return try a.print(
        "  note: wasm-opt failed — shipping that .wasm un-optimized\n        {s}\n",
        .{failure},
    );
    // `missing` after an earlier success: wasm-opt vanished mid-export, so
    // the rest ship un-optimized; say so rather than stay silent.
    if (outcome.missing) return try a.dupe(u8, if (outcome.optimized)
        "  note: wasm-opt stopped being found mid-export — some .wasm ship un-optimized\n" ++
            "        install binaryen (`wasm-opt`) for a smaller build\n"
    else
        "  note: wasm-opt not found on PATH — shipping un-optimized .wasm\n" ++
            "        install binaryen (`wasm-opt`) for a smaller build\n");
    return null;
}

test "reportNote: missing after an earlier success still notes partial optimization" {
    const a = std.testing.allocator;
    const partial = (try reportNote(a, .{ .run = default_level }, .{ .optimized = true, .missing = true })).?;
    defer a.free(partial);
    try std.testing.expect(std.mem.indexOf(u8, partial, "some .wasm ship un-optimized") != null);
    const none = (try reportNote(a, .{ .run = default_level }, .{ .missing = true })).?;
    defer a.free(none);
    try std.testing.expect(std.mem.indexOf(u8, none, "not found on PATH") != null);
    try std.testing.expectEqual(@as(?[]const u8, null), try reportNote(a, .{ .run = default_level }, .{ .optimized = true }));
}

/// An exclusively created sibling directory stays outside the shipped tree.
pub fn optimizerScratch(a: std.mem.Allocator, io: std.Io, output: []const u8) ![]const u8 {
    while (true) {
        var random: [16]u8 = undefined;
        io.random(&random);
        const name = try a.print("{s}.wasm-opt-{s}", .{ trimTrailingSeps(output), std.fmt.bytesToHex(random, .lower) });
        std.Io.Dir.cwd().createDir(io, name, .default_dir) catch |err| {
            a.free(name);
            if (err == error.PathAlreadyExists) continue;
            return err;
        };
        return name;
    }
}

test "planFor: a link that already ran binaryen is not optimized again (#65)" {
    const t = std.testing;
    const modes = [_]Optimize{ .Debug, .ReleaseSafe, .ReleaseFast, .ReleaseSmall };
    for ([_]?[]const u8{ null, "", "default" }) |unset| {
        try t.expectEqualStrings("-O3", (try planFor(unset, .Debug)).run);
        for (modes[1..]) |m| try t.expectEqual(Plan.skip_link_optimized, try planFor(unset, m));
        try t.expectEqualStrings("-O3", (try planFor(unset, null)).run);
    }
    for (modes) |m| {
        try t.expectEqual(Plan.skip_link_optimized, try planFor("O2", m));
        try t.expectEqual(Plan.skip_link_optimized, try planFor("O3", m));
        try t.expectEqual(Plan.skip_unoptimized, try planFor("O0", m));
        try t.expectEqualStrings("-O1", (try planFor("O1", m)).run);
        try t.expectEqualStrings("-Os", (try planFor(" Os ", m)).run);
        try t.expectEqualStrings("-Oz", (try planFor("Oz", m)).run);
    }
    // The variable says nothing certain about a build made earlier.
    try t.expectEqualStrings("-O2", (try planFor("O2", null)).run);
    try t.expectEqualStrings("-O3", (try planFor("O3", null)).run);
    try t.expectEqual(Plan.skip_unoptimized, try planFor("O0", null));
    try t.expectError(error.InvalidWasmLinkOpt, planFor("-O1", .ReleaseSafe));
    try t.expectError(error.InvalidWasmLinkOpt, planFor("o1", null));
}

/// A fake `wasm-opt` (POSIX shell script) in `tmp`, and an export dir holding
/// one `game.wasm`; returns the script path and the export dir.
fn fakeExport(a: std.mem.Allocator, io: std.Io, tmp: *std.testing.TmpDir, script: []const u8) ![2][]const u8 {
    try tmp.dir.writeFile(io, .{ .sub_path = "wasm-opt", .data = script, .flags = .{ .permissions = .executable_file } });
    try tmp.dir.createDirPath(io, "out");
    try tmp.dir.writeFile(io, .{ .sub_path = "out/game.wasm", .data = "\x00asm-original" });
    const base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer a.free(base);
    return .{ try std.fs.path.join(a, &.{ base, "wasm-opt" }), try std.fs.path.join(a, &.{ base, "out" }) };
}

fn runFake(a: std.mem.Allocator, io: std.Io, tools: []const ?[]const u8, out: []const u8, report: *FileReport) !Outcome {
    var files: std.ArrayList(FileReport) = .empty;
    defer files.deinit(a);
    try files.append(a, report.*);
    const outcome = try optimizeWith(a, io, out, &files, tools, default_level);
    report.* = files.items[0];
    return outcome;
}

test "optimizeWasm: a wasm-opt that exits non-zero is reported as failed, not missing" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest; // the fake tool is a shell script
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try fakeExport(a, io, &tmp,
        \\#!/bin/sh
        \\echo "[wasm-validator error in function 11] unexpected false: memory.copy operations require bulk memory operations" >&2
        \\echo "second line" >&2
        \\exit 1
        \\
    );
    defer for (paths) |p| a.free(p);

    var report: FileReport = .{ .rel = "game.wasm", .before = 14, .after = 14 };
    const outcome = try runFake(a, io, &.{paths[0]}, paths[1], &report);
    defer outcome.deinit(a);
    try std.testing.expect(!outcome.optimized);
    try std.testing.expectEqualStrings(
        "game.wasm: [wasm-validator error in function 11] unexpected false: memory.copy operations require bulk memory operations",
        outcome.failure.?,
    );
    try std.testing.expectEqual(@as(u64, 14), report.after);
    const kept = try tmp.dir.readFileAlloc(io, "out/game.wasm", a, .unlimited);
    defer a.free(kept);
    try std.testing.expectEqualStrings("\x00asm-original", kept);

    const note = (try reportNote(a, .{ .run = default_level }, outcome)).?;
    defer a.free(note);
    try std.testing.expect(std.mem.indexOf(u8, note, "wasm-opt failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, "memory.copy operations require bulk memory") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, "not found") == null);
}

test "optimizeWasm: passes the emcc feature flags and swaps the result in" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest; // the fake tool is a shell script
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try fakeExport(a, io, &tmp,
        \\#!/bin/sh
        \\for want in -O3 --strip-debug --enable-bulk-memory --enable-nontrapping-float-to-int --enable-threads; do
        \\  found=
        \\  for arg in "$@"; do [ "$arg" = "$want" ] && found=1; done
        \\  [ -n "$found" ] || { echo "missing $want" >&2; exit 1; }
        \\done
        \\eval out=\${$#}
        \\printf small > "$out"
        \\
    );
    defer for (paths) |p| a.free(p);

    var report: FileReport = .{ .rel = "game.wasm", .before = 14, .after = 14 };
    const outcome = try runFake(a, io, &.{ "labelle-web-test-no-such-wasm-opt", paths[0] }, paths[1], &report);
    defer outcome.deinit(a);
    try std.testing.expectEqual(@as(?[]const u8, null), outcome.failure);
    try std.testing.expect(outcome.optimized);
    try std.testing.expectEqual(@as(u64, 5), report.after);
    try std.testing.expectEqual(@as(?[]const u8, null), try reportNote(a, .{ .run = default_level }, outcome));
}

test "optimizeWasm: no wasm-opt anywhere is reported as not found" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try fakeExport(a, io, &tmp, "");
    defer for (paths) |p| a.free(p);

    var report: FileReport = .{ .rel = "game.wasm", .before = 14, .after = 14 };
    const outcome = try runFake(a, io, &.{ "labelle-web-test-no-such-wasm-opt", null }, paths[1], &report);
    defer outcome.deinit(a);
    try std.testing.expect(!outcome.optimized);
    try std.testing.expect(outcome.missing);
    try std.testing.expectEqual(@as(?[]const u8, null), outcome.failure);

    const note = (try reportNote(a, .{ .run = default_level }, outcome)).?;
    defer a.free(note);
    try std.testing.expect(std.mem.startsWith(u8, note, "  note: wasm-opt not found on PATH"));
    for ([_]Plan{ .skip_unoptimized, .skip_link_optimized }) |plan| {
        const skipped = (try reportNote(a, plan, .{})).?;
        defer a.free(skipped);
        try std.testing.expect(std.mem.indexOf(u8, skipped, "skipped") != null);
        try std.testing.expect(std.mem.indexOf(u8, skipped, "not found") == null);
    }
}

test "optimizeWasm: an export with no .wasm gets no wasm-opt note" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const paths = try fakeExport(a, io, &tmp, "");
    defer for (paths) |p| a.free(p);

    var report: FileReport = .{ .rel = "index.html", .before = 14, .after = 14 };
    const outcome = try runFake(a, io, &.{ "labelle-web-test-no-such-wasm-opt", null }, paths[1], &report);
    defer outcome.deinit(a);
    try std.testing.expect(!outcome.optimized);
    try std.testing.expect(!outcome.missing);
    try std.testing.expectEqual(@as(?[]const u8, null), try reportNote(a, .{ .run = default_level }, outcome));
}

test "optimizeWasm: the real wasm-opt optimizes an emcc threaded build (#29)" {
    const options = @import("web_test_options");
    // Off unless both are given; one without the other is a CI typo that
    // would otherwise turn this test into a silent skip.
    if (options.wasm_opt_fixture == null and options.wasm_opt == null) return error.SkipZigTest;
    const fixture = options.wasm_opt_fixture orelse return error.WasmOptFixtureHalfConfigured;
    const wasm_opt = options.wasm_opt orelse return error.WasmOptFixtureHalfConfigured;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "out");
    const original = try std.Io.Dir.cwd().readFileAlloc(io, fixture, a, .limited(64 * 1024 * 1024));
    defer a.free(original);
    try tmp.dir.writeFile(io, .{ .sub_path = "out/game.wasm", .data = original });
    const out = try tmp.dir.realPathFileAlloc(io, "out", a);
    defer a.free(out);

    var report: FileReport = .{ .rel = "game.wasm", .before = original.len, .after = original.len };
    // PATH first (as in an export), then the given binary.
    const outcome = try runFake(a, io, &.{ "labelle-web-test-no-such-wasm-opt", wasm_opt }, out, &report);
    defer outcome.deinit(a);
    // Before #22 every threaded export failed validation here and silently
    // shipped emcc's output.
    try std.testing.expectEqual(@as(?[]const u8, null), outcome.failure);
    try std.testing.expect(!outcome.missing);
    try std.testing.expect(outcome.optimized);
    const optimized = try tmp.dir.readFileAlloc(io, "out/game.wasm", a, .limited(64 * 1024 * 1024));
    defer a.free(optimized);
    try std.testing.expect(std.mem.startsWith(u8, optimized, "\x00asm"));
    try std.testing.expect(!std.mem.eql(u8, original, optimized));
    // -O3 --strip-debug only ever shrinks emcc's -O2 output.
    try std.testing.expect(optimized.len < original.len);
    try std.testing.expectEqual(@as(u64, optimized.len), report.after);
}

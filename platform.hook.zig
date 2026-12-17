//! labelle-web platform provider hook (labelle-assembler#996 contract v1,
//! labelle-web#56).
//!
//! std only: the assembler stages this file next to a generated game's
//! `build.zig`. labelle-web owns the IndexedDB bridge (`src/web_storage.c`), the
//! Emscripten sysroot it compiles against, and the `storage` bindings module.
//! The assembler injects that module into the game as `platform_provider`; the
//! engine takes it as `storage.DefaultWith(.{ .web_bindings = ... })`
//! (engine#977, wiring in labelle-assembler#998).
//!
//! - `configure`: nothing to hand a renderer, so `dep_options` is empty.
//! - `wire`: compiles the bridge into the game, exactly once, on wasm only.
//!   During the transition a renderer may still compile its own copy
//!   (labelle-bgfx before #304 does). Then the bridge is already in the link
//!   and this hook adds nothing, so the symbols are never duplicated.
//! - `link` (optional stage, labelle-web#61): adds the plugins' JavaScript
//!   (`.web_js` in their `plugin.labelle`) to the Emscripten link. The
//!   assembler calls it after the backend's `post_wire`, which creates the
//!   emcc link step:
//!
//!       hook.link(b, .{ .platform = .wasm, .web_js = .{
//!           .library = &[_]std.Build.LazyPath{plugin_a_dep.path("web/a.lib.js")}, // --js-library
//!           .pre = &[_]std.Build.LazyPath{plugin_a_dep.path("web/a.pre.js")},     // --pre-js
//!       } });
//!
//!   Both lists keep the order the assembler gives (plugins in project order,
//!   then each plugin's own order). Every `std.Build.Step.Run` created with
//!   the name `emcc_step_name` and reachable from a top-level step gets them:
//!   that name is the contract a backend's link step keeps (labelle-bgfx and
//!   labelle-wgpu do). Zig renames a Run step when it gains an output file
//!   argument (`emcc (game.html)`), so that form matches too. The files go in as file arguments, so editing one relinks. With
//!   both lists empty, or off wasm, `link` does nothing; with JS to add but no
//!   emcc step, building fails with `missing_emcc_step_message` instead of
//!   dropping the JS.
//!
//! The sysroot is the activated `EMSDK` the labelle-web toolchain hook exports
//! (`labelle web toolchain install`): `<EM_CACHE>/sysroot/include` when
//! `EM_CACHE` is set, else `<EMSDK>/upstream/emscripten/cache/sysroot/include`.
//! `-Dweb_storage_sysroot=<dir>` overrides it. Without any of them the graph
//! still configures, and compiling the game fails with `missing_emsdk_message`
//! (in `emsdk.source = "package"` mode the SDK only exists after `generate`).
const std = @import("std");

/// The platform hook contract this file implements.
pub const contract_version: u32 = 1;

/// The bridge source inside this package.
pub const bridge_source = "src/web_storage.c";

pub const Configured = struct {
    dep_options: struct {} = .{},
};

pub fn configure(b: *std.Build, ctx: anytype) Configured {
    _ = b;
    _ = ctx;
    return .{};
}

pub fn wire(b: *std.Build, ctx: anytype) void {
    // Declared before any early return, so the option is always known to the
    // build (an undeclared `-D` option is an error).
    const override = b.option([]const u8, "web_storage_sysroot", "Emscripten sysroot include dir for labelle-web's IndexedDB bridge (default: from EMSDK)");
    if (!ctx.target.result.cpu.arch.isWasm()) return;
    if (bridgeLinked(b.allocator, ctx.root_module)) return;
    if (override orelse emsdkSysroot(b)) |sysroot| {
        ctx.root_module.addSystemIncludePath(b.graph.cwdRelativePath(sysroot));
    } else {
        // No SDK yet: fail when the game COMPILES, not while the graph is
        // configured. With `emsdk.source = "package"` the emsdk is fetched
        // into the target and activated only after `generate`
        // (`toolchain-package`), so `generate` and `zig build -l` must still
        // work without it.
        ctx.artifact.step.dependOn(&b.addFail(missing_emsdk_message).step);
    }
    ctx.root_module.addCSourceFile(.{ .file = ctx.provider_dep.path(bridge_source), .flags = &.{} });
}

/// The name a backend creates its Emscripten link step (`std.Build.Step.Run`)
/// with, so `link` can find it (labelle-web#61). Adding an output file
/// argument renames a Run step to `<name> (<file>)` (Zig 0.17
/// `Run.addOutputFileArg`), so `isEmccStepName` accepts both forms.
pub const emcc_step_name = "emcc";

pub fn link(b: *std.Build, ctx: anytype) void {
    if (ctx.platform != .wasm) return;
    // Slices, typed arrays and tuple literals (`&.{ dep.path("a.js") }`) all
    // coerce to a slice.
    const library: []const std.Build.LazyPath = ctx.web_js.library;
    const pre: []const std.Build.LazyPath = ctx.web_js.pre;
    if (library.len == 0 and pre.len == 0) return;
    var steps: std.ArrayList(*std.Build.Step.Run) = .empty;
    defer steps.deinit(b.allocator);
    collectEmccSteps(b.allocator, b, &steps);
    if (steps.items.len == 0) {
        // Every top-level step that exists by now (install, the backend's
        // run, ...) fails, so no way of
        // building this web game drops the JS silently.
        const fail = b.addFail(missing_emcc_step_message);
        for (b.top_level_steps.values()) |top| top.step.dependOn(&fail.step);
        return;
    }
    for (steps.items) |run| {
        for (library) |path| {
            run.addArg("--js-library");
            run.addFileArg(path);
        }
        for (pre) |path| {
            run.addArg("--pre-js");
            run.addFileArg(path);
        }
    }
}

pub const missing_emcc_step_message =
    "labelle-web: plugins declare JavaScript for this web build (`.web_js`), but no Emscripten link step named \"" ++
    emcc_step_name ++ "\" was found. The backend's emcc link step must be a std.Build.Step.Run created with the name \"" ++
    emcc_step_name ++ "\" (labelle-web#61); upgrade the backend or report it to its maintainers.";

/// Every `Run` step named `emcc_step_name` reachable from `b`'s top-level
/// steps, each once, in discovery order.
pub fn collectEmccSteps(gpa: std.mem.Allocator, b: *std.Build, out: *std.ArrayList(*std.Build.Step.Run)) void {
    var visited: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    defer visited.deinit(gpa);
    for (b.top_level_steps.values()) |top| collectFrom(gpa, &top.step, &visited, out);
}

fn collectFrom(
    gpa: std.mem.Allocator,
    step: *std.Build.Step,
    visited: *std.AutoHashMapUnmanaged(*std.Build.Step, void),
    out: *std.ArrayList(*std.Build.Step.Run),
) void {
    if (visited.contains(step)) return;
    visited.put(gpa, step, {}) catch @panic("OOM");
    if (asEmccStep(step)) |run| out.append(gpa, run) catch @panic("OOM");
    for (step.dependencies.items) |dep| collectFrom(gpa, dep, visited, out);
}

/// `step` as a backend's Emscripten link step, or null.
pub fn asEmccStep(step: *std.Build.Step) ?*std.Build.Step.Run {
    if (!isEmccStepName(step.name)) return null;
    return step.cast(std.Build.Step.Run);
}

/// Pure: `emcc`, or `emcc (<output file>)` once the step has an output
/// argument. Not `emcc-activate` or another step that only starts with it.
pub fn isEmccStepName(name: []const u8) bool {
    if (std.mem.eql(u8, name, emcc_step_name)) return true;
    return std.mem.startsWith(u8, name, emcc_step_name ++ " (") and std.mem.endsWith(u8, name, ")");
}

test "isEmccStepName: the bare name and the renamed form, nothing else" {
    try std.testing.expect(isEmccStepName("emcc"));
    try std.testing.expect(isEmccStepName("emcc (game.html)"));
    try std.testing.expect(!isEmccStepName("emcc-activate"));
    try std.testing.expect(!isEmccStepName("emcc ("));
    try std.testing.expect(!isEmccStepName("emsdk activate"));
    try std.testing.expect(!isEmccStepName("run emcc"));
}

pub const missing_emsdk_message =
    "labelle-web: the IndexedDB bridge needs an activated Emscripten SDK. " ++
    "Run `labelle web toolchain install`, or set EMSDK to an activated emsdk, " ++
    "or pass -Dweb_storage_sysroot=<emscripten sysroot include dir>.";

/// The sysroot include dir of a valid `EMSDK` (installed `emcc` and activated
/// `.emscripten`), or null. Reads the environment and the filesystem, which
/// the configure cache does not key on, so the cache is poisoned.
fn emsdkSysroot(b: *std.Build) ?[]const u8 {
    b.graph.poisonCache();
    const root = b.graph.environ_map.get("EMSDK") orelse return null;
    if (root.len == 0) return null;
    const emcc_name = if (@import("builtin").os.tag == .windows) "emcc.bat" else "emcc";
    const io = b.graph.io;
    std.Io.Dir.cwd().access(io, b.pathJoin(&.{ root, "upstream", "emscripten", emcc_name }), .{}) catch return null;
    std.Io.Dir.cwd().access(io, b.pathJoin(&.{ root, ".emscripten" }), .{}) catch return null;
    return sysrootFor(b.allocator, root, b.graph.environ_map.get("EM_CACHE")) catch @panic("OOM");
}

/// Pure: where an emsdk keeps its sysroot include dir.
pub fn sysrootFor(allocator: std.mem.Allocator, emsdk_root: []const u8, em_cache: ?[]const u8) ![]u8 {
    if (em_cache) |cache| if (cache.len != 0) return std.fs.path.join(allocator, &.{ cache, "sysroot", "include" });
    return std.fs.path.join(allocator, &.{ emsdk_root, "upstream", "emscripten", "cache", "sysroot", "include" });
}

/// Whether a module reachable from `root` already compiles the bridge.
pub fn bridgeLinked(gpa: std.mem.Allocator, root: *std.Build.Module) bool {
    var visited: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
    defer visited.deinit(gpa);
    return walk(gpa, root, &visited);
}

fn walk(gpa: std.mem.Allocator, m: *std.Build.Module, visited: *std.AutoHashMapUnmanaged(*std.Build.Module, void)) bool {
    if (visited.contains(m)) return false;
    visited.put(gpa, m, {}) catch @panic("OOM");
    for (m.link_objects.items) |lo| switch (lo) {
        .c_source_file => |c| if (isBridge(c.file)) return true,
        .c_source_files => |cs| for (cs.files) |f| {
            if (std.mem.eql(u8, std.fs.path.basename(f), std.fs.path.basename(bridge_source))) return true;
        },
        else => {},
    };
    var it = m.import_table.iterator();
    while (it.next()) |e| if (walk(gpa, e.value_ptr.*, visited)) return true;
    return false;
}

/// The bridge is recognised by its file name, whichever copy of the package
/// (url pin or path plugin) a module took it from.
pub fn isBridge(file: std.Build.LazyPath) bool {
    const p: []const u8 = switch (file) {
        .src_path => |s| s.sub_path,
        .dependency => |d| d.sub_path,
        .cwd_relative => |s| s,
        else => return false,
    };
    return std.mem.eql(u8, std.fs.path.basename(p), std.fs.path.basename(bridge_source));
}

test "sysrootFor: EM_CACHE wins, else the emsdk's own cache" {
    const a = std.testing.allocator;
    // Expected paths are joined the same way, so the separator is the host's
    // (`\` on Windows).
    const want_cache = try std.fs.path.join(a, &.{ "/c", "sysroot", "include" });
    defer a.free(want_cache);
    const want_emsdk = try std.fs.path.join(a, &.{ "/e", "upstream", "emscripten", "cache", "sysroot", "include" });
    defer a.free(want_emsdk);
    const x = try sysrootFor(a, "/e", "/c");
    defer a.free(x);
    try std.testing.expectEqualStrings(want_cache, x);
    const y = try sysrootFor(a, "/e", null);
    defer a.free(y);
    try std.testing.expectEqualStrings(want_emsdk, y);
    const z = try sysrootFor(a, "/e", "");
    defer a.free(z);
    try std.testing.expectEqualStrings(want_emsdk, z);
}

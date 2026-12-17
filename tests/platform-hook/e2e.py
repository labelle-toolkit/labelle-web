#!/usr/bin/env python3
"""platform.hook.zig e2e (labelle-web#56, labelle-assembler#996 contract v1).

Stages `platform.hook.zig` next to a tiny game build.zig, as the assembler
does, with this checkout as the `labelle_web` dependency, and calls
`configure`/`wire` the way a generated build does. A fake renderer module
either compiles its own copy of the bridge (labelle-bgfx before #304) or not.

Default mode (any host, fake EMSDK, `zig build -l`):
  - no renderer copy: wire adds the bridge exactly once;
  - renderer copy present: wire adds nothing (one bridge in the link);
  - a native target: no bridge;
  - no EMSDK (package mode before activation): the graph configures and
    compiling fails with the actionable message; -Dweb_storage_sysroot
    overrides it.
  - `link` (labelle-web#61): plugin JS goes to every step named "emcc"
    (`--js-library`, then `--pre-js`, in the order given); nothing happens
    with no JS, off wasm, or with no emcc step when there is no JS; JS with
    no emcc step fails the build with the actionable message.
--real-emsdk (CI emcc job, EMSDK activated): compiles the game library, so
web_storage.c really builds against the provider-resolved sysroot, and the
game imports both the plugin module and the provider module (`storage`, as
`platform_provider`) without web_storage.zig landing in two modules. Then a
real emcc step, built the way a backend's is, links a game whose Zig code
calls a `--js-library` function; that function reads a flag a `--pre-js`
set, and node runs the result. With PLUGIN_JS_FIXTURE_OUT set, the linked
game.js/game.wasm are also copied there: the same build (ENVIRONMENT=web,node)
is the browser gate's plugin-JS fixture (tests/shell, `PLUGIN_JS_FIXTURE`).
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile
import zlib

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

GAME_BUILD = r'''
const std = @import("std");
const hook = @import("platform.hook.zig");

pub fn build(b: *std.Build) void {
    const renderer_copy = b.option(bool, "renderer_copy", "the renderer compiles its own bridge") orelse false;
    const native = b.option(bool, "native", "build for the host instead of wasm") orelse false;
    const target = if (native) b.graph.host else b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .emscripten });
    const optimize: std.builtin.OptimizeMode = .ReleaseSmall;
    const web = b.dependency("labelle_web", .{ .target = target, .optimize = optimize });

    const renderer = b.createModule(.{ .root_source_file = b.path("renderer.zig"), .target = target, .optimize = optimize });
    if (renderer_copy) renderer.addCSourceFile(.{ .file = web.path("src/web_storage.c"), .flags = &.{} });
    const root = b.createModule(.{
        .root_source_file = b.path("game.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "backend_gfx", .module = renderer }},
    });
    // As a generated game: the plugin module and the provider module
    // (`storage`, injected as `platform_provider`) in one compilation.
    root.addImport("labelle_web", web.module("labelle_web"));
    root.addImport("platform_provider", web.module("storage"));
    const lib = b.addLibrary(.{ .name = "game", .linkage = .static, .root_module = root });

    const configured = hook.configure(b, .{ .platform = .wasm, .target = target, .optimize = optimize, .provider_dep = web });
    hook.wire(b, .{ .platform = .wasm, .target = target, .optimize = optimize, .provider_dep = web, .artifact = lib, .root_module = root, .configured = configured });

    var visited: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
    std.debug.print("hook-event: bridges={d}\n", .{count(b.allocator, root, &visited)});
    if (!(b.option(bool, "no_lib", "do not install the game library") orelse false)) b.installArtifact(lib);
    // A top-level step besides install (a backend's `run`), declared before `link`.
    _ = b.step("run", "stand-in for a backend's run step");

    // labelle-web#61: N emcc steps, built the way a backend's post_wire builds
    // its link (the output file argument renames each to "emcc (gameN.html)"),
    // plus a step whose name only starts with "emcc", then the `link` stage
    // with the plugins' JS.
    const emcc_steps = b.option(u32, "emcc_steps", "emcc link steps to create") orelse 0;
    const web_js = b.option(bool, "web_js", "pass plugin JavaScript to link") orelse false;
    var runs: [4]*std.Build.Step.Run = undefined;
    for (runs[0..emcc_steps], 0..) |*r, i| {
        r.* = std.Build.Step.Run.create(b, "emcc");
        r.*.addArg(b.fmt("emcc{d}", .{i}));
        r.*.addArg("-o");
        _ = r.*.addOutputFileArg(b.fmt("game{d}.html", .{i}));
        b.getInstallStep().dependOn(&r.*.step);
    }
    const decoy = std.Build.Step.Run.create(b, "emcc-activate");
    decoy.addArg("activate");
    if (emcc_steps > 0) runs[0].step.dependOn(&decoy.step);
    const library = [_]std.Build.LazyPath{ b.path("web/a.lib.js"), b.path("web/b.lib.js") };
    const pre = [_]std.Build.LazyPath{b.path("web/a.pre.js")};
    if (web_js) {
        // Typed arrays on one path, tuple literals on the other: `link` takes both.
        if (native) hook.link(b, .{ .platform = .desktop, .web_js = .{ .library = &library, .pre = &pre } }) else hook.link(b, .{ .platform = .wasm, .web_js = .{
            .library = &.{ b.path("web/a.lib.js"), b.path("web/b.lib.js") },
            .pre = &.{b.path("web/a.pre.js")},
        } });
    } else {
        hook.link(b, .{ .platform = .wasm, .web_js = .{ .library = &.{}, .pre = &.{} } });
    }
    for (runs[0..emcc_steps]) |r| printArgv(b, "emcc", r);
    if (emcc_steps > 0) printArgv(b, "decoy", decoy);
}

fn printArgv(b: *std.Build, what: []const u8, r: *std.Build.Step.Run) void {
    var line: std.ArrayList(u8) = .empty;
    line.print(b.allocator, "[{s}]", .{r.step.name}) catch @panic("OOM");
    for (r.argv.items) |arg| switch (arg) {
        .bytes => |s| line.print(b.allocator, " {s}", .{s}) catch @panic("OOM"),
        .lazy_path => |p| line.print(b.allocator, " file:{s}", .{p.lazy_path.src_path.sub_path}) catch @panic("OOM"),
        .output_file => |o| line.print(b.allocator, " out:{s}", .{o.basename}) catch @panic("OOM"),
        else => line.appendSlice(b.allocator, " ?") catch @panic("OOM"),
    };
    std.debug.print("hook-event: {s}={s}\n", .{ what, line.items });
}

fn count(gpa: std.mem.Allocator, m: *std.Build.Module, visited: *std.AutoHashMapUnmanaged(*std.Build.Module, void)) usize {
    if (visited.contains(m)) return 0;
    visited.put(gpa, m, {}) catch @panic("OOM");
    var n: usize = 0;
    for (m.link_objects.items) |lo| switch (lo) {
        .c_source_file => |c| n += @intFromBool(hook.isBridge(c.file)),
        else => {},
    };
    var it = m.import_table.iterator();
    while (it.next()) |e| n += count(gpa, e.value_ptr.*, visited);
    return n;
}
'''

ZON = '''.{
    .name = .web_hook_game,
    .version = "0.0.0",
    .fingerprint = 0x%x,
    .minimum_zig_version = "0.17.1",
    .dependencies = .{ .labelle_web = .{ .path = "%s" } },
    .paths = .{""},
}
'''


# The plugin's `storage` and the provider module are one module: web_storage.zig
# belongs to exactly one module of the compilation (labelle-bgfx#304).
GAME_ZIG = r'''
comptime {
    _ = @import("backend_gfx");
    if (@import("labelle_web").storage != @import("platform_provider")) @compileError("two storage modules");
}
export fn game_probe() i32 {
    return @intCast(@intFromBool(@import("platform_provider").copy(0, &.{})));
}
'''


LINK_BUILD = r'''
const std = @import("std");
const hook = @import("platform.hook.zig");

// A game linked the way a backend's post_wire links it: a static library
// handed to a Run step named "emcc", then the hook's `link` stage.
pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .emscripten });
    const lib = b.addLibrary(.{ .name = "game", .linkage = .static, .root_module = b.createModule(.{
        .root_source_file = b.path("link_game.zig"),
        .target = target,
        .optimize = .ReleaseSmall,
    }) });
    const emcc = std.Build.Step.Run.create(b, "emcc");
    emcc.addArg(b.graph.environ_map.get("EMCC").?);
    emcc.addArgs(&.{ "-O2", "--no-entry", "-sENVIRONMENT=web,node", "-sEXPORTED_FUNCTIONS=_game_probe" });
    emcc.addArg("--pre-js");
    emcc.addFileArg(b.path("web/print.pre.js"));
    emcc.addArtifactArg(lib);
    emcc.addArg("-o");
    const out = emcc.addOutputFileArg("game.js");
    b.getInstallStep().dependOn(&b.addInstallFile(out, "game.js").step);
    b.getInstallStep().dependOn(&b.addInstallFile(out.dirname().path(b, "game.wasm"), "game.wasm").step);
    hook.link(b, .{ .platform = .wasm, .web_js = .{
        .library = &.{b.path("web/probe.lib.js")},
        .pre = &.{b.path("web/probe.pre.js")},
    } });
}
'''

LINK_GAME_ZIG = r'''
extern fn labelle_web_probe_value() i32;
export fn game_probe() i32 {
    return labelle_web_probe_value();
}
'''

# The plugin's files (`--js-library`, `--pre-js`) and the test's own printer.
LINK_JS = {
    "probe.lib.js": (
        "mergeInto(LibraryManager.library, {\n"
        "  labelle_web_probe_value: function () {\n"
        "    var v = Module['labelleWebProbePre'] ? 42 : 7;\n"
        "    if (typeof document !== 'undefined') document.body.dataset.pluginJs = String(v);\n"
        "    return v;\n"
        "  },\n"
        "});\n"
    ),
    "probe.pre.js": "Module['labelleWebProbePre'] = true;\n",
    # Chains the hook a page's loader may have installed (tests/shell).
    "print.pre.js": (
        "var labelleWebPrevInit = Module['onRuntimeInitialized'];\n"
        "Module['onRuntimeInitialized'] = function () {\n"
        "  if (labelleWebPrevInit) labelleWebPrevInit();\n"
        "  console.log('probe=' + Module['_game_probe']());\n"
        "};\n"
    ),
}


def stage(work):
    shutil.copy(os.path.join(ROOT, "platform.hook.zig"), os.path.join(work, "platform.hook.zig"))
    with open(os.path.join(work, "build.zig"), "w") as f:
        f.write(GAME_BUILD)
    with open(os.path.join(work, "renderer.zig"), "w") as f:
        f.write("pub const name = \"renderer\";\n")
    with open(os.path.join(work, "game.zig"), "w") as f:
        f.write(GAME_ZIG)
    os.makedirs(os.path.join(work, "web"), exist_ok=True)
    for name in ("a.lib.js", "b.lib.js", "a.pre.js"):
        open(os.path.join(work, "web", name), "w").close()
    rel = os.path.relpath(ROOT, work).replace(os.sep, "/")
    with open(os.path.join(work, "build.zig.zon"), "w") as f:
        f.write(ZON % ((zlib.crc32(b"web_hook_game") << 32) | 0x5eed1234, rel))


LINK_ZON = '''.{
    .name = .web_link_game,
    .version = "0.0.0",
    .fingerprint = 0x%x,
    .minimum_zig_version = "0.17.1",
    .paths = .{""},
}
'''


def run(zig, work, env, *args):
    cache = os.path.join(work, ".zig-cache-%d" % len(os.listdir(work)))
    p = subprocess.run([zig, "build", *args, "--cache-dir", cache], cwd=work, env=env, capture_output=True, text=True)
    return p.returncode, p.stdout + p.stderr


def emcc_lines(out, what="emcc"):
    return [l.split("=", 1)[1].strip().replace("\\", "/") for l in out.splitlines() if l.startswith("hook-event: %s=" % what)]


def emcc(i, js=True):
    line = "[emcc (game%d.html)] emcc%d -o out:game%d.html" % (i, i, i)
    return line + " " + JS_ARGS if js else line


DECOY = "[emcc-activate] activate"


JS_ARGS = "--js-library file:web/a.lib.js --js-library file:web/b.lib.js --pre-js file:web/a.pre.js"


def bridges(out):
    for line in out.splitlines():
        if line.startswith("hook-event: bridges="):
            return int(line.split("=", 1)[1])
    return None


def expect(cond, msg, out=""):
    if not cond:
        print("FAIL: " + msg + ("\n" + out if out else ""))
        sys.exit(1)
    print("ok: " + msg)


def base_env():
    env = dict(os.environ)
    env.pop("EMSDK", None)
    env.pop("EM_CACHE", None)
    return env


def fake_emsdk(base):
    root = os.path.join(base, "emsdk")
    os.makedirs(os.path.join(root, "upstream", "emscripten", "cache", "sysroot", "include"))
    for name in ("emcc", "emcc.bat"):
        open(os.path.join(root, "upstream", "emscripten", name), "w").close()
    open(os.path.join(root, ".emscripten"), "w").close()
    return root


def fake_mode(zig):
    tmp = tempfile.mkdtemp(dir=os.path.dirname(ROOT))
    try:
        work = os.path.join(tmp, "game")
        os.makedirs(work)
        stage(work)
        env = base_env()
        env["EMSDK"] = fake_emsdk(tmp)

        rc, out = run(zig, work, env, "-l")
        expect(rc == 0 and bridges(out) == 1, "no renderer copy: wire adds the bridge once", out)
        rc, out = run(zig, work, env, "-l", "-Drenderer_copy=true")
        expect(rc == 0 and bridges(out) == 1, "renderer copy present: wire adds nothing (one bridge)", out)
        rc, out = run(zig, work, env, "-l", "-Dnative=true")
        expect(rc == 0 and bridges(out) == 0, "native target: no bridge", out)

        # emsdk.source = "package": no EMSDK while the graph is configured
        # (generate, `zig build -l`); the SDK is activated after generate.
        rc, out = run(zig, work, base_env(), "-l")
        expect(rc == 0 and bridges(out) == 1, "no EMSDK (package mode): the graph still configures", out)
        rc, out = run(zig, work, base_env())
        expect(rc != 0 and "needs an activated Emscripten SDK" in out, "no EMSDK: compiling fails with the actionable message", out)
        rc, out = run(zig, work, base_env(), "-l", "-Dweb_storage_sysroot=" + os.path.join(tmp, "any"))
        expect(rc == 0 and bridges(out) == 1, "-Dweb_storage_sysroot overrides EMSDK", out)
        rc, out = run(zig, work, base_env(), "-l", "-Drenderer_copy=true")
        expect(rc == 0 and bridges(out) == 1, "renderer copy present: no EMSDK needed", out)
        rc, out = run(zig, work, base_env(), "-l", "-Drenderer_copy=true", "-Dweb_storage_sysroot=" + os.path.join(tmp, "any"))
        expect(rc == 0 and bridges(out) == 1, "-Dweb_storage_sysroot is accepted when the bridge is skipped", out)
        rc, out = run(zig, work, base_env(), "-l", "-Dnative=true", "-Dweb_storage_sysroot=" + os.path.join(tmp, "any"))
        expect(rc == 0 and bridges(out) == 0, "-Dweb_storage_sysroot is accepted on a native build", out)

        # link (labelle-web#61).
        rc, out = run(zig, work, env, "-l", "-Demcc_steps=1", "-Dweb_js=true")
        expect(rc == 0 and emcc_lines(out) == [emcc(0)], "link: plugin JS goes to the (renamed) emcc step, in order", out)
        expect(emcc_lines(out, "decoy") == [DECOY], "link: a step whose name only starts with emcc gets nothing", out)
        rc, out = run(zig, work, env, "-l", "-Demcc_steps=2", "-Dweb_js=true")
        expect(rc == 0 and emcc_lines(out) == [emcc(0), emcc(1)], "link: every emcc step gets the JS", out)
        rc, out = run(zig, work, env, "-l", "-Demcc_steps=1")
        expect(rc == 0 and emcc_lines(out) == [emcc(0, js=False)], "link: no plugin JS leaves the emcc step as it was", out)
        rc, out = run(zig, work, env, "-l", "-Demcc_steps=1", "-Dweb_js=true", "-Dnative=true")
        expect(rc == 0 and emcc_lines(out) == [emcc(0, js=False)], "link: ignored off wasm", out)
        rc, out = run(zig, work, env, "-Dno_lib=true")
        expect(rc == 0, "link: no plugin JS and no emcc step builds", out)
        rc, out = run(zig, work, env, "-l", "-Dweb_js=true")
        expect(rc == 0, "link: JS without an emcc step still configures", out)
        rc, out = run(zig, work, env, "-Dweb_js=true", "-Dnative=true", "-Dno_lib=true")
        expect(rc == 0, "link: JS on a native build is ignored, even without an emcc step", out)
        rc, out = run(zig, work, env, "-Dweb_js=true", "-Dno_lib=true")
        expect(rc != 0 and 'no Emscripten link step named "emcc"' in out, "link: JS without an emcc step fails the build, not silently", out)
        rc, out = run(zig, work, env, "run", "-Dweb_js=true", "-Dno_lib=true")
        expect(rc != 0 and 'no Emscripten link step named "emcc"' in out, "link: other top-level steps (run) fail too", out)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def real_mode(zig):
    expect(bool(os.environ.get("EMSDK")), "EMSDK is set")
    tmp = tempfile.mkdtemp(dir=os.path.dirname(ROOT))
    try:
        work = os.path.join(tmp, "game")
        os.makedirs(work)
        stage(work)
        rc, out = run(zig, work, dict(os.environ))
        lib = os.path.join(work, "zig-out", "lib", "libgame.a")
        expect(rc == 0 and os.path.exists(lib), "web_storage.c compiles into the game against the EMSDK sysroot", out)

        # link (labelle-web#61): a real emcc link with plugin JS, run in node.
        link = os.path.join(tmp, "link")
        os.makedirs(os.path.join(link, "web"))
        shutil.copy(os.path.join(ROOT, "platform.hook.zig"), os.path.join(link, "platform.hook.zig"))
        with open(os.path.join(link, "build.zig"), "w") as f:
            f.write(LINK_BUILD)
        with open(os.path.join(link, "link_game.zig"), "w") as f:
            f.write(LINK_GAME_ZIG)
        for name, body in LINK_JS.items():
            with open(os.path.join(link, "web", name), "w") as f:
                f.write(body)
        with open(os.path.join(link, "build.zig.zon"), "w") as f:
            f.write(LINK_ZON % ((zlib.crc32(b"web_link_game") << 32) | 0x5eed1234))
        env = dict(os.environ)
        env["EMCC"] = shutil.which("emcc") or "emcc"
        rc, out = run(zig, link, env)
        game_js = os.path.join(link, "zig-out", "game.js")
        expect(rc == 0 and os.path.exists(game_js), "link: the emcc step links the plugin's --js-library and --pre-js", out)
        p = subprocess.run(["node", game_js], capture_output=True, text=True)
        expect(p.returncode == 0 and "probe=42" in p.stdout, "link: Zig calls the --js-library function, which sees the --pre-js flag", p.stdout + p.stderr)
        fixture_out = os.environ.get("PLUGIN_JS_FIXTURE_OUT")
        if fixture_out:
            os.makedirs(fixture_out, exist_ok=True)
            for name in ("game.js", "game.wasm"):
                shutil.copy(os.path.join(link, "zig-out", name), os.path.join(fixture_out, name))
            print("ok: plugin-JS fixture copied to " + fixture_out)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--zig", default="zig")
    ap.add_argument("--real-emsdk", action="store_true")
    a = ap.parse_args()
    (real_mode if a.real_emsdk else fake_mode)(a.zig)


if __name__ == "__main__":
    main()

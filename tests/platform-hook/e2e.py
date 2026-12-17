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
--real-emsdk (CI emcc job, EMSDK activated): compiles the game library, so
web_storage.c really builds against the provider-resolved sysroot, and the
game imports both the plugin module and the provider module (`storage`, as
`platform_provider`) without web_storage.zig landing in two modules.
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
    b.installArtifact(lib);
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


def stage(work):
    shutil.copy(os.path.join(ROOT, "platform.hook.zig"), os.path.join(work, "platform.hook.zig"))
    with open(os.path.join(work, "build.zig"), "w") as f:
        f.write(GAME_BUILD)
    with open(os.path.join(work, "renderer.zig"), "w") as f:
        f.write("pub const name = \"renderer\";\n")
    with open(os.path.join(work, "game.zig"), "w") as f:
        f.write(GAME_ZIG)
    rel = os.path.relpath(ROOT, work).replace(os.sep, "/")
    with open(os.path.join(work, "build.zig.zon"), "w") as f:
        f.write(ZON % ((zlib.crc32(b"web_hook_game") << 32) | 0x5eed1234, rel))


def run(zig, work, env, *args):
    cache = os.path.join(work, ".zig-cache-%d" % len(os.listdir(work)))
    p = subprocess.run([zig, "build", *args, "--cache-dir", cache], cwd=work, env=env, capture_output=True, text=True)
    return p.returncode, p.stdout + p.stderr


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

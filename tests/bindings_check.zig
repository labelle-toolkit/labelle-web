//! Compile check for the storage bindings on wasm32-emscripten. Nothing runs
//! here: tests/wasm-boundary exercises the linked EM_JS entry points.
const storage = @import("storage");

export fn labelle_web_bindings_check(id: u32, buf: [*]u8, len: usize) i32 {
    const bytes = buf[0..len];
    const handle = storage.begin("check", 1, "a.json", bytes, len);
    _ = storage.length(id);
    storage.release(handle);
    return storage.status(id) + @intFromBool(storage.copy(id, bytes));
}

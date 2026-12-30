// node load.mjs library.wasm: loads the output of
//   sig build-lib -dynamic -target wasm32-freestanding library.sig
// the way that a program does, at an address that is not zero.
import { readFileSync } from "node:fs";
import assert from "node:assert/strict";

const module = new WebAssembly.Module(readFileSync(process.argv[2]));
assert.equal(WebAssembly.Module.customSections(module, "dylink.0").length, 1);

const memory = new WebAssembly.Memory({ initial: 8 });
const table = new WebAssembly.Table({ initial: 64, element: "anyfunc" });
const memoryBase = 0x20000;
const tableBase = 17;
const view = new DataView(memory.buffer);
const i32 = (value) => new WebAssembly.Global({ value: "i32", mutable: true }, value);

// (module (func (export "f") (param i32) (result i32) local.get 0 i32.const 1 i32.shl))
const twice = new WebAssembly.Instance(new WebAssembly.Module(new Uint8Array([
  0, 97, 115, 109, 1, 0, 0, 0, 1, 6, 1, 96, 1, 127, 1, 127, 3, 2, 1, 0,
  7, 5, 1, 1, 102, 0, 0, 10, 9, 1, 7, 0, 32, 0, 65, 1, 116, 11,
]))).exports.f;
table.set(1, twice);
view.setInt32(64, 100, true);

const base = (value) => new WebAssembly.Global({ value: "i32", mutable: false }, value);
const env = {
  memory,
  __indirect_function_table: table,
  __stack_pointer: i32(0x10000),
  __memory_base: base(memoryBase),
  __table_base: base(tableBase),
  twice,
};
const imports = { env, "GOT.mem": { outside: i32(64) }, "GOT.func": { twice: i32(1) } };
const { exports } = new WebAssembly.Instance(module, imports);
exports.__wasm_apply_data_relocs?.();
exports.__wasm_call_ctors?.();

assert.equal(exports.sum(), 106);
assert.equal(exports.sum(), 107);
// What is exported as data is relative to `__memory_base`.
assert.equal(view.getInt32(memoryBase + exports.counter.value, true), 7);
assert.equal(view.getInt32(memoryBase + exports.to_counter.value, true), memoryBase + exports.counter.value);
assert.equal(exports.call(0, 10), 5);
assert.equal(exports.call(1, 10), 20);
assert.equal(exports.callPicked(9), 4);
assert.equal(exports.callBack(1, 21), 43);
const text = (n, at) => new TextDecoder().decode(new Uint8Array(memory.buffer, at, n));
["red", "green", "blue"].forEach((name, k) => assert.equal(text(exports.name(128, k), 128), name));
console.log("ok");

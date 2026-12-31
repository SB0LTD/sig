// node program.mjs program.wasm: checks and runs the output of
//   sig build-exe -target wasm32-freestanding -fno-entry -OReleaseSmall program.c \
//     --export=double_it --export=shared --export=__heap_base --export=__stack_pointer \
//     --export=__indirect_function_table --initial-memory=2097152 --max-memory=4194304
import { readFileSync } from "node:fs";
import assert from "node:assert/strict";

const module = new WebAssembly.Module(readFileSync(process.argv[2]));
assert.deepEqual(WebAssembly.Module.imports(module), []);
const kinds = Object.fromEntries(WebAssembly.Module.exports(module).map(({ name, kind }) => [name, kind]));
assert.deepEqual(kinds, {
  "add-things": "function",
  ready: "function",
  double_it: "function",
  memory: "memory",
  shared: "global",
  __heap_base: "global",
  __stack_pointer: "global",
  __indirect_function_table: "table",
});

const { exports } = new WebAssembly.Instance(module);
const view = new DataView(exports.memory.buffer);
assert.equal(exports.memory.buffer.byteLength, 2097152);
assert.throws(() => exports.memory.grow(33), RangeError);
assert.equal(view.getInt32(exports.shared.value + 8, true), 3);
assert.ok(exports.__heap_base.value >= exports.shared.value + 16);
assert.equal(exports.__heap_base.value % 16, 0);
assert.ok(exports.__stack_pointer.value <= exports.shared.value); // the stack comes first
// Nothing in the module calls the constructors, so that each call from outside does.
assert.equal(exports.ready(), 1);
assert.equal(exports["add-things"](10, 3), 23 + 2);
assert.equal(exports.double_it(21), 42);
console.log("ok");

// Run after building the native and WebAssembly targets. No npm dependencies.
import assert from 'node:assert/strict';
import {readFileSync, writeFileSync} from 'node:fs';

const [wasm, nativePart, nativeFull, output] = process.argv.slice(2);
const {instance, module} = await WebAssembly.instantiate(readFileSync(wasm), {});
assert.deepEqual(WebAssembly.Module.imports(module), []);
const w = instance.exports;
const cell = (x, z) => z * w.map_width() + x;
function bytes() {
    const n = w.checkpoint();
    assert.ok(n > 0 && n <= w.io_capacity());
    return Buffer.from(new Uint8Array(w.memory.buffer, w.io_buffer(), n));
}
function restore(data) {
    new Uint8Array(w.memory.buffer, w.io_buffer(), data.length).set(data);
    return w.restore(data.length);
}
function errorName() {
    const text = new Uint8Array(w.memory.buffer, w.message(), 128);
    return new TextDecoder().decode(text.subarray(0, text.indexOf(0)));
}

assert.equal(w.start(), 0);
assert.equal(w.map_width(), 40);
assert.equal(w.map_depth(), 32);
const initial = bytes();
const trail = [1, cell(22, 17), cell(22, 20)];
const lookout = [3, cell(22, 21), cell(22, 21)];
assert.equal(w.edit(...lookout, 1), -1);
assert.equal(errorName(), 'NeedsTrail');
assert.equal(w.edit(...trail, 0), 15);
assert.deepEqual(bytes(), initial);
assert.equal(w.edit(...trail, 1), 15);
assert.equal(w.undo(), 15);
assert.deepEqual(bytes(), initial);
assert.equal(w.edit(...trail, 1), 15);
assert.equal(w.edit(...lookout, 1), 95);
assert.equal(w.funds(), 370);
assert.equal(w.lookouts(), 3);
for (let i = 0; i < 311; ++i) assert.equal(w.step(), 0);
const part = bytes();
assert.deepEqual(part, readFileSync(nativePart));
if (output) writeFileSync(output, part);

const damaged = Buffer.from(part);
damaged[48] ^= 1;
assert.equal(restore(damaged), -1);
assert.deepEqual(bytes(), part);
assert.equal(w.start(), 0);
assert.equal(restore(readFileSync(nativePart)), 0);
assert.equal(w.undos(), 0);
assert.equal(w.speed(0), 0);
assert.equal(w.advance(1_000_000_000), 0);
assert.equal(w.ticks(), 311);
assert.equal(w.speed(1), 0);
for (let i = 0; i < 589; ++i) assert.equal(w.step(), 0);
assert.deepEqual(bytes(), readFileSync(nativeFull));

for (const yaw of [0, 0.57, 3, 5]) {
    for (const i of [cell(22, 21), cell(17, 17), cell(16, 18)]) {
        assert.ok(w.view(i % 40 + .5, Math.max(0, w.elevation(i)), Math.floor(i / 40) + .5, yaw, .8, 18, 1.6));
        assert.equal(w.pick(0, 0), i);
    }
}
// Check borrowed arrays after the first frame grows linear memory.
const state = bytes();
const ptr = w.frame();
assert.ok(ptr);
const descriptors = new Uint32Array(w.memory.buffer, ptr, 5 * w.batch_count());
let triangles = 0;
for (let i = 0; i < descriptors.length; i += 5) {
    const [vertices, count, instances, copies] = descriptors.subarray(i, i + 5);
    assert.equal(count % 3, 0);
    assert.ok(vertices + count * 28 <= w.memory.buffer.byteLength);
    assert.ok(instances + copies * 52 <= w.memory.buffer.byteLength);
    triangles += count * copies / 3;
}
assert.ok(triangles > 0);
const total = descriptors.slice();
const visible = w.cull();
assert.ok(visible);
const lists = new Uint32Array(w.memory.buffer, visible, w.static_count() * 5);
let hidden = 0;
for (let i = 0; i < lists.length; i += 5) {
    const count = lists[i + 3];
    assert.ok(count <= total[i + 3]);
    assert.ok(lists[i + 2] + count * 52 <= w.memory.buffer.byteLength);
    hidden += total[i + 3] - count;
}
assert.ok(hidden > 0);
assert.deepEqual(bytes(), state);
console.log('Native and WebAssembly snapshots match at ticks 311 and 900.');

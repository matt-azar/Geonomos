// Run after building the native and WebAssembly targets. No npm dependencies.
import assert from 'node:assert/strict';
import {readFileSync, writeFileSync} from 'node:fs';
import {crc32} from 'node:zlib';

const [wasm, nativePart, nativeFull, output, nativeReplay, outputReplay] = process.argv.slice(2);
const {instance, module} = await WebAssembly.instantiate(readFileSync(wasm), {});
assert.deepEqual(WebAssembly.Module.imports(module), []);
const w = instance.exports;
const cell = (x, z) => z * w.map_width() + x;
function bytes(replay = false) {
    const n = replay ? w.recording_file() : w.checkpoint();
    assert.ok(n > 0 && n <= w.io_capacity());
    return Buffer.from(new Uint8Array(w.memory.buffer, w.io_buffer(), n));
}
function restore(data, replay = false) {
    new Uint8Array(w.memory.buffer, w.io_buffer(), data.length).set(data);
    return replay ? w.open_replay(data.length) : w.restore(data.length);
}
function errorName() {
    const text = new Uint8Array(w.memory.buffer, w.message(), 128);
    return new TextDecoder().decode(text.subarray(0, text.indexOf(0)));
}

// Rewrite the outer CRC so the semantic checks see the modified payload.
// GEO1 has a 20-byte header. ALDR and ARPL v1 use a 29-byte clock.
const clockBytes = 2 + 2 + 1 + 8 * 3;
function rewrite(input, edit) {
    const changed = Buffer.from(input);
    edit(changed);
    const header = crc32(changed.subarray(0, 16));
    changed.writeUInt32LE(crc32(changed.subarray(20), header), 16);
    return changed;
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
assert.equal(errorName(), 'BadChecksum');
for (const [edit, reason] of [
    [b => b.writeUInt16LE(0, 20), 'InvalidClock'],
    [b => b.writeUInt16LE(4001, 22), 'InvalidReserve'],
    [b => b.writeUInt8(2, 24), 'InvalidValue'],
    [b => b.writeBigUInt64LE(121n, 33), 'InvalidReserve'],
    [b => b.writeFloatLE(NaN, 20 + clockBytes + 8), 'InvalidReserve'],
    [b => b.writeUInt8(255, 20 + clockBytes + 8 + 41 * 33 * 4), 'InvalidValue'],
]) {
    assert.equal(restore(rewrite(part, edit)), -1);
    assert.equal(errorName(), reason);
    assert.deepEqual(bytes(), part);
}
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

assert.equal(w.start(), 0);
assert.equal(w.edit(...lookout, 1), -1);
assert.equal(w.edit(...trail, 0), 15);
assert.equal(w.edit(...trail, 1), 15);
assert.equal(w.edit(...lookout, 1), 95);
for (let i = 0; i < 900; ++i) assert.equal(w.step(), 0);
const replay = bytes(true);
if (nativeReplay) assert.deepEqual(replay, readFileSync(nativeReplay));
assert.equal(w.start(), 0);
assert.equal(w.speed(2), 0);
assert.equal(w.advance(135000000), 0);
assert.equal(w.speed(0), 0);
const original = bytes();
const corrupt = Buffer.from(replay);
corrupt[80] ^= 1;
assert.equal(restore(corrupt, true), -1);
assert.equal(w.replay_status(), 0);
assert.deepEqual(bytes(), original);
const finalClock = 32 + replay.readUInt32LE(28);
const finalDigest = finalClock + clockBytes;
const commandCount = finalDigest + 8;
assert.equal(replay.readUInt32LE(commandCount), 2);
for (const [edit, reason] of [
    [b => b.writeBigUInt64LE(1n, 20), 'TickOrder'],
    [b => b.writeUInt32LE(32769, commandCount), 'TooLarge'],
    [b => b.writeUInt8(0, commandCount + 4 + 8 + 1), 'InvalidReplay'],
    [b => b.writeUInt8(255, commandCount + 4 + 8 + 1), 'InvalidValue'],
    [b => { b[b.length - 1] ^= 1; }, 'ReplayDiverged'],
]) {
    assert.equal(restore(rewrite(replay, edit), true), -1);
    assert.equal(errorName(), reason);
    assert.equal(w.replay_status(), 0);
    assert.deepEqual(bytes(), original);
}
// The final fingerprint can only be checked after both edits and 900 ticks.
// Discard the candidate, including all timing changes and construction.
const diverged = rewrite(replay, b => { b[finalDigest] ^= 1; });
assert.equal(restore(diverged, true), 0);
assert.equal(w.fast_forward(), 0);
assert.equal(w.ticks(), 600);
assert.equal(w.fast_forward(), -1);
assert.equal(errorName(), 'ReplayDiverged');
assert.equal(w.replay_status(), 0);
assert.deepEqual(bytes(), original);
assert.equal(w.undos(), 0);
assert.equal(restore(replay, true), 0);
assert.equal(w.replay_status(), 1);
assert.equal(w.replay_progress(), 0);
assert.equal(w.edit(...lookout, 1), -1);
assert.equal(w.undo(), -1);
assert.equal(w.start(), -1);
assert.equal(restore(original), -1);
assert.equal(w.checkpoint(), -1);
assert.equal(w.recording_file(), -1);
assert.equal(w.close_replay(1), -1);
assert.equal(w.speed(4), 0);
assert.equal(w.advance(1_000_000_000), 0);
assert.equal(w.ticks(), 60);
assert.equal(w.close_replay(0), 0);
assert.deepEqual(bytes(), original);
assert.equal(w.resume_clock(), 0);
assert.equal(w.time_scale(), 2);
assert.equal(restore(nativeReplay ? readFileSync(nativeReplay) : replay, true), 0);
assert.equal(w.fast_forward(), 0);
assert.equal(w.replay_status(), 1);
assert.equal(w.fast_forward(), 0);
assert.equal(w.replay_status(), 2);
assert.equal(w.replay_progress(), 1);
assert.equal(w.time_scale(), 0);
assert.deepEqual(bytes(), state);
assert.equal(w.close_replay(1), 0);
assert.equal(w.undos(), 2);
assert.deepEqual(bytes(true), replay);
assert.deepEqual(bytes(), state);

// Send a distinct recording back to the native CLI, including same-tick
// undo and a final command after the last simulated tick.
assert.equal(w.start(), 0);
assert.equal(w.edit(...trail, 1), 15);
assert.equal(w.undo(), 15);
for (let i = 0; i < 320; ++i) assert.equal(w.step(), 0);
assert.equal(w.edit(...trail, 1), 15);
assert.equal(w.edit(...lookout, 1), 95);
assert.equal(w.speed(4), 0);
assert.equal(w.advance(456_789_123), 0);
assert.equal(w.speed(0), 0);
assert.equal(w.edit(4, cell(23, 20), cell(23, 20), 1), 8);
if (outputReplay) {
    writeFileSync(outputReplay, bytes(true));
    writeFileSync(outputReplay + '.geo', bytes());
}
console.log('Replay files, cancellation, bounded playback and verified continuation passed.');

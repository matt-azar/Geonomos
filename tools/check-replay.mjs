// Run with zig build check-replay. These fixtures are independent of
// build mode. A deliberate format or simulation change needs a review of
// compatibility and the resulting saves before editing these digests.
import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {createHash} from 'node:crypto';
import {mkdirSync, mkdtempSync, readFileSync, rmSync} from 'node:fs';
import {resolve} from 'node:path';
import {parseArgs} from 'node:util';

const {values} = parseArgs({options: {
    orchard: {type: 'string'}, valley: {type: 'string'},
    check: {type: 'string'}, wasm: {type: 'string'},
}});
const digests = {
    'full.geo': '994c793afb64a230ea2e058099f35303ab7eb7a7ae375d0ef96aa0c4436e5614',
    'valley-part.geo': 'd92fda195556cfc3ec5796ffd221877437a716e4a301e9b1ec92e20945db8dae',
    'valley.geo': 'f8baa762a2f60a2456b1e6de2dffd8c9a86497575d6c7601a027fe2f9e08721c',
    'valley.geor': '9b1cfa633bdb04e9582739eaf68a9ffa05f3600fed2e42ceb12868cf6cae4e45',
    'web.geor': '6542cd9bb26d7bd309f34ff9d6767daa671765e4c188b0630f5239813274504c',
    'web.geor.geo': 'd7739e7e3502632257fa62b3fa200fa34f6cf3736e4f958fe686200a99331925',
};

mkdirSync('.zig-cache', {recursive: true});
const cwd = mkdtempSync(resolve('.zig-cache/replay-'));
function run(command, ...args) {
    execFileSync(resolve(command), args, {cwd, stdio: 'inherit'});
}
const orchard = (...args) => run(values.orchard, ...args);
const valley = (...args) => run(values.valley, ...args);
const bytes = name => readFileSync(resolve(cwd, name));
function compare(a, b) {
    assert.ok(bytes(a).equals(bytes(b)), a + ' differs from ' + b);
}
try {
    orchard('--ticks', '600', '--workers', '1', '--save', 'full.geo');
    orchard('--ticks', '237', '--workers', '4', '--save', 'part.geo');
    orchard('--load', 'part.geo', '--ticks', '363', '--workers', '2', '--save', 'resumed.geo');
    compare('full.geo', 'resumed.geo');
    valley('--expand', '--ticks', '900', '--save', 'valley.geo', '--record', 'valley.geor');
    valley('--replay', 'valley.geor', '--save', 'replayed.geo');
    compare('valley.geo', 'replayed.geo');
    valley('--expand', '--ticks', '311', '--save', 'valley-part.geo');
    valley('--load', 'valley-part.geo', '--ticks', '589', '--save', 'valley-resumed.geo');
    compare('valley.geo', 'valley-resumed.geo');

    run(process.execPath, resolve(values.check), resolve(values.wasm), 'valley-part.geo', 'valley.geo',
        'web.geo', 'valley.geor', 'web.geor');
    valley('--replay', 'web.geor', '--save', 'from-web-replay.geo');
    compare('web.geor.geo', 'from-web-replay.geo');
    valley('--load', 'web.geo', '--ticks', '589', '--save', 'from-web.geo');
    compare('valley.geo', 'from-web.geo');
    for (const [name, hash] of Object.entries(digests)) {
        assert.equal(createHash('sha256').update(bytes(name)).digest('hex'), hash, 'Changed reference output ' + name);
    }
    console.log('All six reference hashes matched across native and WebAssembly runs.');
} finally {
    rmSync(cwd, {recursive: true, force: true});
}

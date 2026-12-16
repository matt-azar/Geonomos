// The Zig simulation owns all prices and construction decisions. This file
// maps pointer input and visible feedback onto its command interface.
const el = id => document.getElementById(id);
const scene = el('scene');
const names = ['Inspect','Trail','Bridge','Lookout','Tree','Raise','Lower','Clear'];
const hints = [
    '', 'Drag to lay a trail · $5 per cell',
    'Select water to span both banks · $18 per section plus trails',
    'Place beside a connected trail · $95',
    'Plant trees to attract deer · $8 per tree',
    'Lift the ground around a cell · $12',
    'Lower the ground around a cell · $12',
    'Drag to clear trees, trails or buildings · Free',
];
const reasons = {
    NeedsTrail:'Keep every lookout connected to the lodge',
    InUse:'A guest is using this route',
    NeedsBridge:'Use a bridge to cross water',
    NoChange:'Nothing to change here',
    TooExpensive:'Insufficient funds',
    Entrance:'The lodge must stay open',
    Occupied:'Choose an open cell',
    OnWater:'Choose dry ground',
    TooSteep:'Choose gentler terrain',
    Foundation:'Move away from foundations and bridges',
    Wildlife:'A deer needs dry ground here',
    BrokenBridge:'Clear the bridge before its approaches',
    LastTower:'Keep at least one lookout',
    TowerLimit:'The reserve can hold eight lookouts',
    SelectRiver:'Select a river cell',
    NoBank:'Select water between two banks',
    TooWide:'Choose a narrower crossing',
    Flooded:'Keep trees and paths on dry ground',
    EmptyHistory:'No construction to undo',
};
const dollars = n => '$' + (n >>> 0).toLocaleString('en-US');
const icon = name => '<svg aria-hidden="true"><use href="#i-' + name + '"/></svg>';
let w, orbit, renderer, camera, audio, stream;
let tool = 0, origin = -1, inspected = -1, lastPreview = '';
let pointer = null, undoButton, toastTimer, confirmAction, wasComplete;
let changed = true, lost = false, live = false, sound = false;
let lastSpeed = 1, nextBird = 0;
const slot = 'geonomos.alder-reach.1';
const mobile = () => matchMedia('(max-width:615px)').matches;
const modal = () => !!document.querySelector('dialog[open]');
const enabled = () => live && !lost && !modal();

function text(id, value) {
    const target = el(id);
    if (target.textContent !== String(value)) target.textContent = value;
}
function toast(s, bad = false) {
    const t = el('toast');
    text('toast', s);
    t.hidden = false;
    t.classList.toggle('bad', bad);
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => { t.hidden = true; }, 2400);
}
function errorName() {
    const p = w.message();
    const s = new Uint8Array(w.memory.buffer, p, Math.min(w.memory.buffer.byteLength - p, 128));
    return new TextDecoder().decode(s.subarray(0, s.indexOf(0)));
}
function reason() { return reasons[errorName()] || 'Could not apply that change'; }

function startRenderer() {
    const p = w.view(20, 1, 16, -1.03, .91, 60, 1);
    const sun = new Float32Array(w.memory.buffer, p, 14).slice();
    renderer = new GeoRenderer(scene, valleyMaterials, {camera:sun, range:65}, mobile() ? 1024 : 2048);
    orbit.dirty = true;
    resize();
}
function resize() {
    const pixels = scene.clientWidth * scene.clientHeight;
    const scale = Math.min(2, devicePixelRatio, Math.sqrt(3100000 / Math.max(1, pixels)));
    scene.width = Math.max(1, Math.round(scene.clientWidth * scale));
    scene.height = Math.max(1, Math.round(scene.clientHeight * scale));
    orbit.dirty = changed = true;
}
function syncCamera() {
    if (!orbit.dirty) return;
    const p = w.view(...orbit.params());
    if (!p) throw Error('Invalid camera parameters');
    camera = new Float32Array(w.memory.buffer, p, 14).slice();
    el('needle').style.transform = 'rotate(' + orbit.yaw + 'rad)';
    orbit.dirty = false;
    changed = true;
}
function pick(x, y, object = false) {
    syncCamera();
    const rect = scene.getBoundingClientRect();
    const u = (x - rect.left) / rect.width, v = (y - rect.top) / rect.height;
    if (u < 0 || u > 1 || v < 0 || v > 1) return -1;
    return (object ? w.inspect : w.pick)(u * 2 - 1, 1 - v * 2);
}

function leave() {
    pointer = null;
    origin = -1;
    lastPreview = '';
    el('price').hidden = true;
    w.select(0, -1, -1);
    changed = true;
}
function endpoints(cell) {
    return [tool, origin >= 0 && [1,4,7].includes(tool) ? origin : cell, cell];
}
function hover(x, y, force = false) {
    pointer = {x, y};
    if (!tool) return;
    const cell = pick(x, y);
    const args = endpoints(cell);
    const key = args.join('/');
    const price = el('price');
    if (force || key !== lastPreview) {
        lastPreview = key;
        const quote = w.select(...args);
        changed = true;
        price.hidden = cell < 0;
        price.classList.toggle('bad', quote < 0);
        if (cell >= 0) text('price', quote < 0 ? reason() : (quote ? dollars(quote) : 'Clear'));
    }
    if (!price.hidden) {
        price.style.left = Math.max(6, Math.min(x + 17, innerWidth - price.offsetWidth - 8)) + 'px';
        price.style.top = Math.max(5, Math.min(y - price.offsetHeight - 13, innerHeight - 60)) + 'px';
    }
}
function place(x, y) {
    const cell = pick(x, y);
    if (origin < 0 || cell < 0) { leave(); return; }
    const cost = w.edit(...endpoints(cell), 1);
    if (cost < 0) toast(reason(), true);
    else {
        toast(cost ? names[tool] + '  −' + dollars(cost) : 'Cleared');
        chime(x);
    }
    leave();
    refresh();
}
function undo() {
    leave();
    closeDetails();
    const value = w.undo();
    if (value < 0) toast(reason(), true);
    else { toast('Undone' + (value ? '  +' + dollars(value) : '')); chime(innerWidth / 2); }
    refresh();
}
function closeDetails() {
    inspected = -1;
    el('details').hidden = true;
    if (tool === 0) leave();
}
function inspect(x, y) {
    const i = pick(x, y, true);
    closeDetails();
    if (i < 0) return;
    inspected = i;
    w.select(0, i, i);
    changed = true;
    el('details').hidden = false;
    details();
}
function details() {
    if (inspected < 0) return;
    const n = w.deer_near(inspected), tile = w.tile(inspected);
    const kind = ['Meadow', 'Woodland', 'Walking trail', 'Footbridge', 'Lookout', 'Ranger lodge'][tile];
    text('place-name', (tile === 0 && w.wet(inspected) ? 'River' : kind) + '  ·  ' +
        (inspected % w.map_width() + 1) + ', ' + (Math.floor(inspected / w.map_width()) + 1));
    const note = [
        w.wet(inspected) ? 'Use Bridge for a crossing.' : 'Plant trees or lay a trail here.',
        'Deer favor wooded cells.', 'Connect lookouts to the lodge.',
        'Guests can cross the river here.', 'A visit now earns ' + (n ? '$12.' : '$5.'),
        (w.visits() >>> 0) + ' completed visits. Capacity for ' + (4 + 4 * w.lookouts()) + ' guests.',
    ][tile];
    text('place-info', n + ' deer nearby. ' + note);
}
function choose(index) {
    orbit.cancel();
    closeDetails();
    tool = index;
    for (const btn of document.querySelectorAll('[data-tool]')) btn.setAttribute('aria-pressed', String(+btn.dataset.tool === tool));
    scene.classList.toggle('edit', !!tool);
    el('hint').hidden = !tool;
    text('hint', hints[tool]);
}
function toolbar() {
    const tools = el('tools');
    for (const [i, name] of [...names, 'Undo'].entries()) {
        if ([1,5,7].includes(i)) {
            const divider = document.createElement('span');
            divider.className = 'divider';
            tools.append(divider);
        }
        const btn = document.createElement('button');
        btn.innerHTML = icon(name.toLowerCase()) + '<span>' + name + '</span>';
        btn.setAttribute('aria-label', name);
        if (i < names.length) {
            btn.dataset.tool = i;
            btn.title = (hints[i] || 'Inspect a cell or drag to pan') + ' (' + (i+1) + ')';
            btn.onclick = () => choose(tool === i ? 0 : i);
        } else {
            btn.className = 'undo';
            btn.title = 'Undo construction (Ctrl Z)';
            btn.onclick = undo;
            undoButton = btn;
        }
        tools.append(btn);
    }
    choose(0);
}

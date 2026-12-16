let skipping = false;
const compact = new Intl.NumberFormat('en-US', {notation:'compact', maximumSignificantDigits:3});
function total(id, value, prefix = '') {
    const full = prefix + value.toLocaleString('en-US');
    const field = el(id);
    text(id, value > 99999 ? prefix + compact.format(value) : full);
    if (field.title !== full) field.title = full;
}
function refresh() {
    const replay = w.replay_status();
    el('tools').hidden = !!replay;
    el('menu').disabled = !!replay;
    el('replay').hidden = !replay;
    if (replay) {
        el('progress').value = w.replay_progress();
        el('adopt').hidden = replay !== 2;
        el('skip').hidden = replay === 2;
        el('skip').disabled = skipping;
        text('replay-state', replay === 2 ? 'Replay verified' : skipping ? 'Checking replay…' : 'Watching replay');
    }
    const towers = w.lookouts(), seen = w.sightings() >>> 0;
    total('cash', w.funds() >>> 0, '$');
    text('guests', w.guests());
    total('sightings', seen);
    total('day', 1 + Math.floor(w.ticks() / 1800), 'Day ');
    text('lookouts', towers + ' / 3');
    text('score', Math.min(seen, 25) + ' / 25');
    el('tower-goal').classList.toggle('done', towers >= 3);
    el('deer-goal').classList.toggle('done', seen >= 25);
    const complete = towers >= 3 && seen >= 25;
    text('goal-title', complete ? 'Goals met' : 'Reserve goals');
    if (!replay && complete && wasComplete === false) {
        toast('Both goals met! Keep building your reserve.');
        if (sound) [523,659,784,1046].forEach((frequency,i) => audio.play({frequency, delay:i*.11, duration:.48}));
    }
    wasComplete = complete;
    undoButton.disabled = !w.undos();
    const factor = w.time_scale();
    for (const b of document.querySelectorAll('[data-speed]')) {
        b.disabled = replay === 2 || skipping;
        const selected = String(+b.dataset.speed === factor);
        if (b.getAttribute('aria-pressed') !== selected) b.setAttribute('aria-pressed', selected);
    }
    const play = factor ? '#i-pause' : '#i-play';
    const use = el('speeds').querySelector('use');
    if (use.getAttribute('href') !== play) {
        use.setAttribute('href', play);
        use.closest('button').title = (factor ? 'Pause' : 'Resume') + ' (Space)';
        use.closest('button').setAttribute('aria-label', factor ? 'Pause simulation' : 'Resume simulation');
    }
    details();
}
function setSpeed(factor) {
    if (skipping || w.replay_status() === 2) return;
    if ((factor == null ? w.resume_clock() : w.speed(factor)) < 0) toast(reason(), true);
    refresh();
    changed = true;
}
function pause() { setSpeed(w.time_scale() ? 0 : null); }

async function toggleSound() {
    try {
        if (!audio) {
            audio = new GeoAudio();
            stream = audio.play({frequency:0, loop:true, level:.115, cutoff:1030});
            audio.play({frequency:0, loop:true, level:.16, cutoff:270});
        }
        if (sound) await audio.suspend();
        else await audio.resume();
        sound = !sound;
        const b = el('sound');
        b.setAttribute('aria-pressed', String(sound));
        b.title = (sound ? 'Mute' : 'Enable sound') + ' (M)';
        b.setAttribute('aria-label', b.title);
        b.querySelector('use').setAttribute('href', sound ? '#i-sound' : '#i-muted');
        if (sound) chime(innerWidth / 2);
    } catch {
        toast('Audio is unavailable in this browser', true);
    }
}
function chime(x) {
    if (!sound) return;
    const pan = x / innerWidth * 2 - 1;
    audio.play({frequency:0, duration:.13, level:.5, cutoff:1240, pan});
    audio.play({frequency:460, end:250, duration:.11, level:.19, pan});
    audio.play({frequency:692, end:645, delay:.075, duration:.21, level:.115, pan});
}
function ambience() {
    const t = audio.ctx.currentTime;
    stream.pan.setTargetAtTime(Math.sin(orbit.yaw + 1.57) * Math.tanh((18-orbit.x)/6), t, .16);
    if (t < nextBird || !w.time_scale()) return;
    nextBird = t + 4 + 10 * Math.random();
    const pan = 1.8 * Math.random() - .9;
    const pitch = 1460 + 630 * Math.random();
    for (let i = 0; i < 3; ++i) {
        audio.play({frequency:pitch * (1+i*.11), end:pitch*1.56, pan,
                    delay:i*.125, duration:.17, level:.037});
    }
}

function show(id) {
    orbit.cancel();
    closeDetails();
    const open = document.querySelector('dialog[open]');
    if (open) open.close();
    el('toast').hidden = true;
    el(id).showModal();
}
function menu() {
    text('report', (w.visits() >>> 0) + ' completed visits  ·  ' + dollars(w.funds()) + ' available');
    try { el('reload').disabled = !localStorage.getItem(slot); }
    catch { el('reload').disabled = true; }
    show('options');
}
function ask(title, action) {
    confirmAction = action;
    text('question', title);
    show('confirm');
}
function snapshot(replay = false) {
    const size = replay ? w.recording_file() : w.checkpoint();
    if (size <= 0) throw Error('Save failed');
    return new Uint8Array(w.memory.buffer, w.io_buffer(), size).slice();
}
function restore(bytes, replay = false) {
    if (bytes.length > w.io_capacity()) throw Error('File too large');
    new Uint8Array(w.memory.buffer, w.io_buffer(), bytes.length).set(bytes);
    if (replay) {
        if (w.open_replay(bytes.length) < 0) throw Error('Invalid replay');
    } else if (w.restore(bytes.length) < 0) throw Error('Invalid save');
    resetView();
    if (!replay) toast('Reserve restored');
}
function resetView() {
    previous = undefined;
    skipping = false;
    wasComplete = undefined;
    choose(0);
    orbit.reset();
    refresh();
}
function exitReplay(adopt = false) {
    if (w.close_replay(Number(adopt)) < 0) throw Error('Replay incomplete');
    resetView();
    toast(adopt ? 'Continuing from replay' : 'Returned to your reserve');
}
function saveFile(replay = false) {
    const url = URL.createObjectURL(new Blob([snapshot(replay)], {type:'application/octet-stream'}));
    const link = document.createElement('a');
    link.download = 'alder-reach-' + w.ticks() + (replay ? '.geor' : '.geo');
    link.href = url;
    document.body.append(link);
    link.click();
    link.remove();
    setTimeout(() => URL.revokeObjectURL(url), 2000);
}
function wireMenus() {
    el('guide').onclick = el('help').onclick = () => show('manual');
    el('menu').onclick = menu;
    el('sound').onclick = toggleSound;
    for (const close of document.querySelectorAll('dialog .close, #resume, #cancel')) {
        close.onclick = () => close.closest('dialog').close();
    }
    el('details').querySelector('.close').onclick = closeDetails;
    el('follow').onclick = () => setFollow(!following);
    el('accept').onclick = async () => {
        el('confirm').close();
        try { await confirmAction(); }
        catch { toast('Could not open this reserve. Your current reserve is intact.', true); }
    };
    el('reset').onclick = () => ask('Start a new reserve?', () => {
        if (w.start() < 0) throw Error(errorName());
        resetView();
        toast('New reserve started');
    });
    el('export').onclick = () => {
        el('options').close();
        try { saveFile(); } catch { toast('Could not download the save', true); }
    };
    el('record').onclick = () => {
        el('options').close();
        try { saveFile(true); }
        catch { toast('Replay unavailable. Download a save to keep this reserve.', true); }
    };
    el('leave-replay').onclick = () => exitReplay();
    el('skip').onclick = () => { skipping = true; refresh(); };
    el('adopt').onclick = () => ask('Continue from this replay?', () => exitReplay(true));
    el('save').onclick = () => {
        el('options').close();
        try {
            localStorage.setItem(slot, btoa(String.fromCharCode(...snapshot())));
            toast('Quick save stored in this browser');
        } catch { toast('Browser storage is unavailable. Choose Download save instead.', true); }
    };
    el('reload').onclick = () => ask('Restore quick save?', () => {
        restore(Uint8Array.from(atob(localStorage.getItem(slot)), c => c.charCodeAt(0)));
    });
    el('import').onclick = () => el('file').click();
    el('file').onchange = async () => {
        const file = el('file').files[0];
        el('file').value = '';
        if (!file) return;
        try {
            if (file.size > w.io_capacity()) throw Error('File too large');
            const bytes = new Uint8Array(await file.arrayBuffer());
            if (/\.geor$/i.test(file.name) || new TextDecoder().decode(bytes.subarray(4,8)) === 'ARPL') {
                el('options').close();
                restore(bytes, true);
            } else ask('Open this reserve?', () => restore(bytes));
        } catch {
            el('options').close();
            toast('Could not open this file. Your current reserve is intact.', true);
        }
    };
}

function shortcuts(e) {
    if (!enabled() || e.altKey) return;
    const replay = w.replay_status();
    if (e.metaKey || e.ctrlKey) {
        if (e.code === 'KeyZ' && !e.shiftKey) { e.preventDefault(); if (!replay) undo(); }
        if (e.code === 'KeyS') { e.preventDefault(); if (!replay) saveFile(); }
        return;
    }
    if (e.repeat && e.code !== 'Equal' && e.code !== 'Minus') return;
    if (!replay && /^Digit[1-8]$/.test(e.code)) return choose(Number(e.code.slice(-1)) - 1);
    switch (e.code) {
        case 'Space': e.preventDefault(); pause(); break;
        case 'Escape': if (replay) exitReplay(); else choose(0); break;
        case 'Home': e.preventDefault(); home(); break;
        case 'KeyV': nextActor(false); break;
        case 'KeyB': nextActor(true); break;
        case 'KeyF': if (observing) setFollow(!following); break;
        case 'Equal': case 'NumpadAdd': orbit.zoom(.8); break;
        case 'Minus': case 'NumpadSubtract': orbit.zoom(1.25); break;
        case 'KeyM': toggleSound(); break;
        case 'KeyH': show('manual'); break;
    }
}

let previous, lastRefresh = 0, wasPreview = false, slowHost = false;
function draw(t) {
    const dt = previous === undefined ? 0 : Math.max(0, Math.min(1, (t - previous) / 1000));
    previous = t;
    if (!enabled() || document.hidden) return;
    orbit.tick(dt);
    const active = skipping || w.time_scale() !== 0;
    if (active) {
        const watching = w.replay_status() === 1;
        const result = skipping ? w.fast_forward() : w.advance(Math.round(dt * 1e9));
        if (result < 0) {
            if (!watching || w.replay_status()) throw Error(errorName());
            resetView();
            toast('Replay did not match. Returned to your reserve.', true);
            return;
        }
        if (watching && w.replay_status() === 2) {
            skipping = false;
            refresh();
        }
    }
    const target = observing && observeFrame();
    const moved = orbit.dirty;
    syncCamera();
    if (target) movePin(target);
    const update = t - lastRefresh >= 190;
    if (tool && pointer && (moved || update && active)) hover(pointer.x, pointer.y, update);
    if (update) {
        if (active) refresh();
        if (sound) ambience();
        lastRefresh = t;
    }
    if (dt > .09 && !moved && !wasPreview) slowHost = true;
    if (active || changed || wasPreview) {
        const ptr = w.frame();
        if (!ptr) throw Error(errorName());
        const version = w.map_version();
        const recull = renderer.version !== version || camera !== renderer.currentCamera;
        renderer.upload(w.memory.buffer, ptr, w.batch_count(), version);
        if (recull) {
            const list = w.cull();
            if (!list) throw Error(errorName());
            renderer.restrict(w.memory.buffer, list, w.static_count());
            renderer.currentCamera = camera;
        }
        wasPreview = slowHost && moved && renderer.cachedView !== undefined && orbit.mode !== 'edit';
        renderer.draw(camera, w.sim_seconds(), wasPreview, following ? 1.08 : 0);
        changed = false;
    }
}
function loop(t) {
    try { draw(t); }
    catch (error) { fatal(error); return; }
    requestAnimationFrame(loop);
}
function fatal(error) {
    live = false;
    el('loading').hidden = false;
    el('loading').querySelector('p').textContent = error.message || String(error);
    console.error(error);
}
async function start() {
    w = (await WebAssembly.instantiate(Uint8Array.from(atob(binary), c => c.charCodeAt(0)), {})).instance.exports;
    if (w.start() < 0) throw Error(errorName());
    orbit = new GeoOrbit(scene, {
        home: aspect => ({
            x:17.25, y:1.18, z:14.8, pitch:.71, yaw:.48,
            span:aspect < .8 ? 22 : Math.max(18.1, 22 / aspect),
        }),
        minSpan:4, maxSpan:36, width:w.map_width(), depth:w.map_depth(), enabled,
        editing:() => tool !== 0, hover, leave,
        onPan:() => { if (following) setFollow(false); },
        begin:(x, y) => { origin = pick(x,y); hover(x,y); },
        drag:hover, end:place, tap:inspect,
    });
    toolbar();
    wireMenus();
    for (const b of document.querySelectorAll('[data-speed]')) b.onclick = () => {
        if (b.dataset.speed === '0') pause();
        else setSpeed(Number(b.dataset.speed));
    };
    el('closer').onclick = () => orbit.zoom(.8);
    el('farther').onclick = () => orbit.zoom(1.25);
    el('north').onclick = () => { orbit.yaw = 0; orbit.clamp(); };
    el('home').onclick = home;
    window.addEventListener('keydown', shortcuts);
    window.addEventListener('resize', resize);
    document.addEventListener('visibilitychange', () => {
        previous = undefined;
        if (sound) document.hidden ? audio.suspend() : audio.resume();
    });
    scene.addEventListener('webglcontextlost', event => {
        event.preventDefault();
        lost = true;
        toast('Waiting for the graphics device…');
    });
    scene.addEventListener('webglcontextrestored', () => {
        try { startRenderer(); lost = false; toast('Graphics restored'); }
        catch (e) { fatal(e); }
    });
    startRenderer();
    refresh();
    live = true;
    draw(performance.now());
    previous = undefined;
    el('loading').hidden = true;
    requestAnimationFrame(loop);
}
start().catch(fatal);

// Optional end-to-end check. Set CHROME_BIN to a Chromium executable and
// make playwright-core available to Node. No server or external page needed.
const assert = require('node:assert/strict');
const {chromium} = require('playwright-core');

const documentPath = 'zig-out/web/alder-reach.html';
const errors = [];
async function open(browser, width, height, touch = false) {
    const page = await browser.newPage({
        viewport: {width, height}, hasTouch: touch, offline: true, acceptDownloads: true,
    });
    page.on('pageerror', e => errors.push(e.message));
    page.on('console', m => { if (m.type() === 'error') errors.push(m.text()); });
    const url = 'http://localhost/alder-reach.html';
    await page.route('**/*', route => {
        if (route.request().url() === url) return route.fulfill({path: documentPath, contentType:'text/html'});
        errors.push('Unexpected request ' + route.request().url());
        return route.abort();
    });
    await page.goto(url);
    await page.waitForSelector('#loading[hidden]', {state:'attached'});
    await page.keyboard.press('Space');
    assert.equal(await page.evaluate(() => w.time_scale()), 0);
    return page;
}

// Project through the actual host camera and operate the canvas at that
// position. An overlapping control or mismatched ray will fail the test.
async function point(page, x, z, height = 0) {
    return page.evaluate(([x,z,height]) => {
        syncCamera();
        const c = camera, i = z * w.map_width() + x;
        const pos = [x+.5-c[0], Math.max(w.elevation(i), 0)+height-c[1], z+.5-c[2]];
        const dot = off => pos.reduce((sum,n,k) => sum+n*c[off+k], 0);
        const px = (1 + dot(3)/c[12]) * scene.clientWidth/2;
        const py = (1 - dot(6)/c[13]) * scene.clientHeight/2;
        if (document.elementFromPoint(px,py) !== scene) throw Error('Obscured cell ' + i);
        return [px,py];
    }, [x,z,height]);
}

async function documentation(browser) {
    const page = await browser.newPage({offline:true});
    const files = new Map([
        ['index.html','text/html'], ['main.js','text/javascript'],
        ['main.wasm','application/wasm'], ['sources.tar','application/x-tar'],
    ]);
    page.on('pageerror', e => errors.push(e.message));
    page.on('console', m => { if (m.type() === 'error') errors.push(m.text()); });
    await page.route('**/*', route => {
        const url = new URL(route.request().url());
        const name = url.pathname.slice(1);
        if (url.origin !== 'http://localhost' || !files.has(name)) {
            errors.push('Unexpected documentation request ' + url.href);
            return route.abort();
        }
        return route.fulfill({path:'zig-out/docs/' + name, contentType:files.get(name)});
    });
    await page.goto('http://localhost/index.html');
    await page.locator('a[href="#geonomos.surface"]').click();
    await page.getByRole('link', {name:'Patch', exact:true}).first().click();
    await page.waitForFunction(() => document.body.innerText.includes('update('));
    await page.locator('#search').fill('Neighborhoods');
    await page.waitForFunction(() => document.querySelector('#listSearchResults').textContent.includes('geonomos.spatial.Neighborhoods'));
    console.log('API reference navigation and search passed.');
    await page.close();
}

async function tracking(p, touch) {
    // Freeze the initial visitor on the bridge so these are actual taps on
    // the model at a reproducible location even on a slow graphics device.
    const reset = () => p.evaluate(() => {
        if (w.start() !== 0) throw Error(errorName());
        resetView();
        setSpeed(0);
        return Array.from(snapshot());
    });
    const initial = await reset();
    const at = await point(p,18,17,.38);
    if (touch) await p.touchscreen.tap(...at);
    else await p.mouse.click(...at);
    await p.locator('#follow').waitFor({timeout:5000});
    assert.match(await p.locator('#place-name').textContent(), /Guest/);
    assert.match(await p.locator('#place-info').textContent(), /Lookout 26, 13 in \d+ s/);
    if (touch) await p.tap('#follow');
    else await p.keyboard.press('f');
    await p.waitForFunction(() => following && renderer.cachedRadius > 0);
    assert.ok(await p.locator('#pin').isVisible());
    assert.ok(await p.evaluate(() => orbit.span <= 8));
    const start = await p.evaluate(() => orbit.x);
    assert.deepEqual(await p.evaluate(() => Array.from(snapshot())), initial);
    await p.evaluate(() => {
        for (let i = 0; i < 20; ++i) if (w.step() !== 0) throw Error(errorName());
        changed = true;
        refresh();
    });
    await p.waitForFunction(x => following && orbit.x !== x, start);
    await p.locator('#follow').click();
    await p.waitForFunction(() => !following && renderer.cachedRadius === 0);
    if (!touch) {
        const before = await p.evaluate(() => Array.from(snapshot()));
        await p.keyboard.press('b');
        await p.keyboard.press('b');
        assert.match(await p.locator('#place-name').textContent(), /Deer/);
        await p.locator('#follow').click();
        await p.waitForFunction(() => following && renderer.cachedRadius > 0);
        await p.mouse.move(620,390);
        await p.mouse.down();
        await p.mouse.move(685,410,{steps:3});
        await p.mouse.up();
        assert.equal(await p.evaluate(() => following), false);
        assert.deepEqual(await p.evaluate(() => Array.from(snapshot())), before);
        await p.keyboard.press('v');
        await p.keyboard.press('f');
        assert.ok(await p.evaluate(() => following));
        await p.evaluate(() => {
            for (let i = 0; i < 900; ++i) if (w.step() !== 0) throw Error(errorName());
            changed = true;
        });
        await p.waitForFunction(() => !following && !observing && el('details').hidden);
        assert.equal(await p.evaluate(() => w.observe()), 0);
    }
    await reset();
    console.log((touch ? 'Touch' : 'Desktop') + ' visitor inspection, route and camera tracking passed.');
}

async function desktop(browser) {
    const p = await open(browser, 1280, 800);
    await tracking(p, false);
    const click = id => p.locator('#' + id).click();
    const tool = id => p.locator('[data-tool="' + id + '"]').click();
    const cell = async (x,z,h) => p.mouse.click(...await point(p,x,z,h));
    const data = () => p.evaluate(() => [w.funds(), w.lookouts(), w.undos()]);
    const checksum = () => p.evaluate(() => Array.from(snapshot().slice(16,20)));

    assert.equal(await p.evaluate(() => {
        const start = w.ticks();
        setSpeed(1);
        previous = 100;
        draw(99);
        setSpeed(0);
        return w.ticks() - start;
    }), 0, 'An early animation callback must not create elapsed time');
    const funds = (await data())[0];
    await tool(4);
    await cell(23,20);
    await p.locator('#tools .undo').click();
    assert.deepEqual(await data(), [funds,2,0]);
    await p.keyboard.press('Escape');
    await cell(25,12,1);
    assert.match(await p.locator('#place-name').textContent(), /Lookout/);
    await tool(3);
    await cell(22,21);
    assert.match(await p.locator('#toast').textContent(), /connected/);
    assert.deepEqual(await data(), [funds, 2, 0]);
    await tool(1);
    await p.mouse.move(...await point(p,22,17));
    await p.mouse.down();
    await p.mouse.move(...await point(p,22,20), {steps:4});
    assert.equal(await p.locator('#price').textContent(), '$15');
    await p.mouse.up();
    await tool(3);
    await cell(22,21);
    assert.deepEqual(await data(), [funds-110,3,2]);
    // Advance on the simulation thread while paused, keeping this fixture
    // long enough to exercise skipping on fast and slow renderers alike.
    await p.evaluate(() => {
        for (let i = 0; i < 900; ++i) if (w.step() !== 0) throw Error(errorName());
        refresh();
    });
    const expanded = await data();
    const full = await checksum();
    await click('menu');
    const recording = p.waitForEvent('download');
    await click('record');
    const replay = await recording;
    assert.match(replay.suggestedFilename(), /^alder-reach-\d+\.geor$/);
    const replayChunks = [];
    for await (const chunk of await replay.createReadStream()) replayChunks.push(chunk);
    const log = Buffer.concat(replayChunks);
    assert.equal(log.toString('ascii',4,8), 'ARPL');
    const watch = async buffer => {
        await click('menu');
        await p.locator('#file').setInputFiles({name:'walk.geor',mimeType:'application/octet-stream',buffer});
    };
    await click('menu');
    await click('reset');
    await click('accept');
    await p.keyboard.press('Space');
    const empty = await checksum();
    const corrupt = Buffer.from(log);
    corrupt[40] ^= 1;
    await watch(corrupt);
    await p.locator('#toast').filter({hasText:'intact'}).waitFor();
    assert.deepEqual(await checksum(), empty);
    await watch(log);
    await p.locator('#skip').waitFor();
    await p.waitForFunction(() => w.undos() === 2);
    await p.keyboard.press('Space');
    await p.keyboard.press('Digit2');
    await p.keyboard.press('Control+z');
    assert.deepEqual(await p.evaluate(() => [w.time_scale(),tool,w.undos()]), [0,0,2]);
    assert.ok(await p.locator('#tools').isHidden());
    await click('leave-replay');
    assert.deepEqual(await checksum(), empty);
    await watch(log);
    await click('skip');
    await p.locator('#adopt').waitFor();
    assert.match(await p.locator('#replay-state').textContent(), /verified/);
    await click('adopt');
    await click('cancel');
    assert.equal(await p.evaluate(() => w.replay_status()), 2);
    await click('adopt');
    await click('accept');
    assert.deepEqual(await checksum(), full);
    assert.deepEqual(await data(), expanded);
    console.log('Replay download, import, cancellation, skip and verified continuation passed.');
    await click('menu');
    await click('save');
    await click('menu');
    await click('reset');
    await click('accept');
    assert.deepEqual((await data()).slice(1), [2,0]);
    await click('menu');
    await click('reload');
    await click('accept');
    assert.deepEqual(await checksum(), full);
    assert.deepEqual(await data(), [expanded[0],3,0]);

    await click('menu');
    const file = p.waitForEvent('download');
    await click('export');
    const download = await file;
    assert.match(download.suggestedFilename(), /^alder-reach-\d+\.geo$/);
    const chunks = [];
    for await (const chunk of await download.createReadStream()) chunks.push(chunk);
    const bytes = Buffer.concat(chunks);
    assert.equal(bytes.toString('ascii',0,4), 'GEO1');
    assert.deepEqual([...bytes.subarray(16,20)], full);
    const upload = async buffer => {
        await click('menu');
        await p.locator('#file').setInputFiles({name:'check.geo',mimeType:'application/octet-stream',buffer});
        await click('accept');
    };
    const broken = Buffer.from(bytes);
    broken[80] ^= 1;
    await upload(broken);
    assert.match(await p.locator('#toast').textContent(), /intact/);
    assert.deepEqual(await checksum(), full);
    await tool(2);
    await cell(17,18);
    assert.equal(await p.evaluate(() => w.tile(18*40+17)), 3);
    await upload(bytes);
    assert.deepEqual(await checksum(), full);
    assert.equal(await p.evaluate(() => w.tile(18*40+17)), 0);
    for (const id of [4,5,6]) {
        await tool(id);
        if (id === 4) await cell(23,20); else await cell(8,15);
        assert.equal((await data())[2], 1, ("tool " + id + " ") + (await p.locator("#toast").textContent()));
        await p.keyboard.press('Control+z');
        assert.deepEqual(await checksum(), full);
    }
    await tool(7);
    await cell(16,17);
    assert.deepEqual(await checksum(), full);

    await p.keyboard.press('Escape');
    await p.mouse.move(620,385);
    await p.mouse.down({button:'right'});
    await p.mouse.move(710,401,{steps:3});
    await p.mouse.up({button:'right'});
    assert.notEqual(await p.evaluate(()=>orbit.yaw), .48);
    await click('home');
    const span = await p.evaluate(()=>orbit.span);
    await click('closer');
    assert.ok(await p.evaluate(()=>orbit.span)<span);
    await click('farther');
    assert.equal(await p.evaluate(()=>orbit.span), span);
    await click('sound');
    await p.waitForFunction(() => sound && audio.ctx.state === 'running');
    await click('sound');
    await p.waitForFunction(() => !sound && audio.ctx.state === 'suspended');
    await click('guide');
    await p.keyboard.press('Escape');
    assert.equal(await p.evaluate(()=>renderer.gl.getError()), 0);
    assert.deepEqual(await checksum(), full);
    console.log('Desktop construction, undo, inspection, saves, audio and camera passed.');
    await layout(p);
    await p.close();
}

async function layout(p) {
    await p.locator('#menu').click();
    for (const [width,height] of [
        [320,568],[360,780],[390,844],[450,800],[615,812],[616,375],[689,380],[700,380],[716,380],
        [790,600],[791,375],[812,375],[921,674],[940,740],[1010,720],[1011,768],[1181,800],[1301,800],[1440,900],
    ]) {
        await p.setViewportSize({width,height});
        const issues = await p.evaluate(() => {
            const problems = [];
            refresh();
            for (const n of [0,99999,4294967295]) {
                if (n) {
                    total('cash', n, '$');
                    total('sightings', n);
                    total('day', n, 'Day ');
                    text('guests', 36);
                }
                const boxes = ['.brand','#ledger','.right','.goals','#tools','.view-tools'].map(s => [s,document.querySelector(s).getBoundingClientRect()]);
                for (const [s,a] of boxes) {
                    if (a.left < 0 || a.right > innerWidth || a.top < 0 || a.bottom > innerHeight) problems.push(n + ' ' + s + ' outside viewport');
                    for (const [t,b] of boxes) {
                        if (s<t && a.left<b.right && a.right>b.left && a.top<b.bottom && a.bottom>b.top) problems.push(n + ' ' + s + ' overlaps ' + t);
                    }
                }
            }
            refresh();
            for (const s of ['h1','.brand span','.goal-title','#tools button']) {
                for (const e of document.querySelectorAll(s)) {
                    const a=e.getBoundingClientRect(), b=e.parentNode.getBoundingClientRect();
                    if (a.top < b.top || a.bottom > b.bottom || a.left < b.left || a.right > b.right) problems.push(s+' overflow');
                }
            }
            return problems;
        });
        assert.deepEqual(issues, [], width + 'px layout ' + issues.join(', '));
    }
    console.log('Checked 19 desktop, tablet and phone layouts with early and late game totals.');
}

async function phone(browser) {
    const p = await open(browser, 390, 844, true);
    await tracking(p, true);
    await p.tap('[data-tool="2"]');
    await p.touchscreen.tap(...await point(p,17,18));
    assert.equal(await p.evaluate(()=>w.tile(18*40+17)), 3);
    await p.tap('#tools .undo');
    assert.equal(await p.evaluate(()=>w.tile(18*40+17)), 0);
    await p.tap('[data-tool="1"]');
    const cdp = await p.context().newCDPSession(p);
    const touch = (type, points) => cdp.send('Input.dispatchTouchEvent', {
        type, touchPoints:points.map(([x,y],id)=>({x,y,id})),
    });
    const span = await p.evaluate(()=>orbit.span);
    await touch('touchStart', [[130,440]]);
    await touch('touchStart', [[130,440],[260,440]]);
    await touch('touchMove', [[100,440],[290,440]]);
    await touch('touchEnd', []);
    assert.ok(await p.evaluate(()=>orbit.span)<span);
    assert.equal(await p.evaluate(()=>w.undos()), 0);
    console.log('Touch placement, undo and pinch cancellation passed.');
    await p.close();
}

(async () => {
    const browser = await chromium.launch({
        executablePath:process.env.CHROME_BIN || '/usr/bin/chromium',
        headless:true, args:['--enable-unsafe-swiftshader','--use-angle=swiftshader'],
    });
    try {
        if (process.argv.includes('--docs') || process.argv.includes('--docs-only')) await documentation(browser);
        if (!process.argv.includes('--docs-only')) {
            await desktop(browser);
            await phone(browser);
        }
        assert.deepEqual(errors, []);
    } finally {
        await browser.close();
    }
})().catch(e => {
    console.error(e, errors);
    process.exitCode = 1;
});

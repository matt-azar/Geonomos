// Optional asset build. The Zig target embeds the result and does not run
// this tool or require an installed font, browser, image codec or network.
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const zlib = require('node:zlib');
const {execFileSync} = require('node:child_process');
const {chromium} = require('playwright-core');

const root = 'examples/valley/';
const directory = process.argv[2] || '/usr/share/fonts/truetype/liberation';
const fonts = [
    ['body', 'LiberationSans-Regular', 'bade59d822652f76e6941aa87b40a87c13d1cc70db98ededb5011127efafd1d3'],
    ['bold', 'LiberationSans-Bold', '1b5f2da6f4cadce4c05b9ecebe3a6fcd374eb95ae443605e799f4c3287978939'],
    ['title', 'LiberationSerif-Bold', '443a4dbd694b6e4689925947b456e0532e10b19c90fa32eb39ea6c2cd9db9ebd'],
];

async function main() {
    const faces = fonts.map(([name, file, digest]) => {
        const data = fs.readFileSync(path.join(directory, file + '.ttf'));
        if (crypto.createHash('sha256').update(data).digest('hex') !== digest)
            throw Error('Unexpected font source ' + file);
        return [name, data.toString('base64')];
    });
    const svg = fs.readFileSync(root + 'web/icons.svg', 'utf8');
    const browser = await chromium.launch({executablePath: process.env.CHROME_BIN || '/usr/bin/chromium', headless:true});
    try {
        const page = await browser.newPage({offline:true});
        const {pixels, lines} = await page.evaluate(async ({faces, svg}) => {
            const canvas = document.createElement('canvas');
            canvas.width = canvas.height = 1024;
            const ctx = canvas.getContext('2d', {willReadFrequently:true});
            const lines = [
                '//! Generated with tools/bake-ui.cjs. See FONT-LICENSE.txt for the glyphs.',
                'const ui = @import("geonomos_desktop").ui;',
                'pub const side = 1024;',
                'pub const pixels = @embedFile("atlas.rgba.z");',
            ];
            let row = 0;
            for (const [name, bytes] of faces) {
                const face = new FontFace(name, 'url(data:font/ttf;base64,' + bytes + ')');
                document.fonts.add(await face.load());
                ctx.font = '32px ' + name;
                ctx.textBaseline = 'alphabetic';
                ctx.fillStyle = 'white';
                const advances = [];
                for (let i = 0; i < 95; ++i) {
                    const char = String.fromCharCode(i + 32);
                    ctx.fillText(char, (i % 24) * 42 + 5, row + Math.floor(i / 24) * 48 + 34);
                    advances.push(Math.round(ctx.measureText(char).width * 64));
                }
                lines.push('pub const ' + name + ' = ui.Font{.row=' + row +
                    ',.columns=24,.cell=.{42,48},.pad=5,.baseline=34,.em=32,.advance=.{' + advances.join(',') + ',}};');
                row += 4 * 48;
            }
            const xml = new DOMParser().parseFromString(svg, 'image/svg+xml');
            const names = [];
            for (const symbol of xml.querySelectorAll('symbol')) {
                const name = symbol.id.slice(2);
                const index = names.length;
                names.push(name);
                const color = name === 'crest' ? 'none' : 'currentColor';
                const source = '<svg xmlns="http://www.w3.org/2000/svg" width="88" height="88" viewBox="' +
                    symbol.getAttribute('viewBox') + '" color="#173e33" stroke="' + color +
                    '" stroke-linejoin="round" stroke-linecap="round" stroke-width="1.85" fill="none">' +
                    symbol.innerHTML + '</svg>';
                const image = new Image();
                image.src = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(source);
                await image.decode();
                ctx.drawImage(image, index % 10 * 100 + 6, row + Math.floor(index / 10) * 100 + 6);
            }
            if (row + Math.ceil(names.length / 10) * 100 > canvas.height) throw Error('Atlas full');
            lines.push('pub const Icon = enum(u8) { ' + names.join(',') + ',');
            lines.push('pub fn rect(self:Icon) ui.Rect { const i = @intFromEnum(self); return ui.Rect.init(@floatFromInt(@as(u16,i%10)*100+6),@floatFromInt('+
                row + '+@as(u16,i/10)*100+6),88,88); } };');
            const data = ctx.getImageData(0,0,canvas.width,canvas.height).data;
            // Premultiplied channels keep transparent edges clean in mipmaps.
            for (let i = 0; i < data.length; i += 4) {
                for (let n = 0; n < 3; n++) data[i+n] *= data[i+3] / 255;
            }
            let raw = '';
            for (let p = 0; p < data.length; p += 8192) raw += String.fromCharCode(...data.subarray(p,p+8192));
            return {pixels:btoa(raw), lines};
        }, {faces, svg});
        const file = root + 'atlas.zig';
        fs.writeFileSync(file, lines.join('\n') + '\n');
        fs.writeFileSync(root + 'atlas.rgba.z', zlib.deflateSync(Buffer.from(pixels, 'base64'), {level:9}));
        execFileSync('zig', ['fmt',file]);
    } finally {
        await browser.close();
    }
}
main().catch(err => { console.error(err); process.exitCode = 1; });

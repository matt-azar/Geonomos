// Orbit a Y-up orthographic camera. The host owns map picking and decides
// when a primary drag edits content instead of panning.
class GeoOrbit {
    constructor(canvas, options) {
        this.canvas = canvas;
        this.options = options;
        this.keys = new Set();
        this.points = new Map();
        this.events = new AbortController();
        this.reset();
        const on = (target, name, fn) => target.addEventListener(name, fn, {
            passive: false, signal: this.events.signal,
        });
        on(canvas, 'contextmenu', e => e.preventDefault());
        on(canvas, 'pointerdown', e => this.down(e));
        on(canvas, 'pointermove', e => this.move(e));
        on(canvas, 'pointerup', e => this.up(e));
        on(canvas, 'pointercancel', () => this.cancel());
        on(canvas, 'lostpointercapture', e => {
            if (this.points.has(e.pointerId)) this.cancel();
        });
        on(canvas, 'pointerleave', () => {
            if (!this.points.size) options.leave();
        });
        on(canvas, 'wheel', e => {
            e.preventDefault();
            const unit = e.deltaMode === 1 ? 18 : e.deltaMode === 2 ? canvas.clientHeight : 1;
            this.zoom(Math.exp(Math.min(.47, Math.max(-.47, e.deltaY * unit * .0013))), e.clientX, e.clientY);
        });
        on(window, 'keydown', e => {
            if (e.metaKey || e.ctrlKey || e.altKey || !options.enabled()) return;
            if (['KeyW','KeyA','KeyS','KeyD','KeyQ','KeyE','ArrowLeft','ArrowRight','ArrowUp','ArrowDown'].includes(e.code)) {
                e.preventDefault();
                this.keys.add(e.code);
            }
        });
        on(window, 'keyup', e => this.keys.delete(e.code));
        on(window, 'blur', () => this.cancel());
    }

    reset() {
        Object.assign(this, this.options.home(this.canvas.clientWidth / this.canvas.clientHeight));
        this.clamp();
    }

    clamp() {
        const {width, depth, minSpan, maxSpan} = this.options;
        this.x = Math.max(0, Math.min(width, this.x));
        this.z = Math.max(0, Math.min(depth, this.z));
        this.span = Math.max(minSpan, Math.min(maxSpan, this.span));
        this.pitch = Math.max(.38, Math.min(1.41, this.pitch));
        this.yaw %= Math.PI * 2;
        this.dirty = true;
    }

    params() {
        return [this.x, this.y, this.z, this.yaw, this.pitch, this.span,
            this.canvas.clientWidth / this.canvas.clientHeight];
    }

    pan(dx, dy, manual = true) {
        if (manual && (dx || dy)) this.options.onPan?.();
        const k = this.span / this.canvas.clientHeight;
        const c = Math.cos(this.yaw), s = Math.sin(this.yaw);
        const depth = dy / Math.sin(this.pitch);
        this.x -= (c * dx + s * depth) * k;
        this.z -= (-s * dx + c * depth) * k;
        this.clamp();
    }

    zoom(factor, x, y) {
        const before = this.span;
        this.span *= factor;
        this.clamp();
        if (x === undefined) return;
        const rect = this.canvas.getBoundingClientRect();
        const d = 1 - before / this.span;
        this.pan((x - rect.left - rect.width / 2) * d, (y - rect.top - rect.height / 2) * d, false);
    }

    tick(dt) {
        if (!this.keys.size || !this.options.enabled()) return;
        const held = (...codes) => +codes.some(code => this.keys.has(code));
        const dx = held('KeyA','ArrowLeft') - held('KeyD','ArrowRight');
        const dy = held('KeyW','ArrowUp') - held('KeyS','ArrowDown');
        this.yaw += (held('KeyE') - held('KeyQ')) * dt * 1.6;
        const speed = dt * this.canvas.clientHeight * .63;
        this.pan(dx * speed, dy * speed);
    }

    down(e) {
        if (!this.options.enabled() || e.button > 2) return;
        e.preventDefault();
        this.canvas.setPointerCapture(e.pointerId);
        this.points.set(e.pointerId, [e.clientX, e.clientY]);
        if (this.points.size > 1) {
            this.mode = 'gesture';
            this.options.leave();
            return;
        }
        this.anchor = [e.clientX, e.clientY];
        this.mode = e.button === 2 ? 'orbit' : e.button === 1 || e.shiftKey ? 'pan' :
            this.options.editing() ? 'edit' : 'tap';
        if (this.mode === 'edit') this.options.begin(...this.anchor);
        if (this.mode === 'pan' || this.mode === 'orbit') this.options.leave();
    }

    move(e) {
        if (!this.options.enabled()) return;
        const x = e.clientX, y = e.clientY;
        const prev = this.points.get(e.pointerId);
        if (!prev) {
            if (!this.points.size && e.pointerType !== 'touch') this.options.hover(x, y);
            return;
        }
        this.points.set(e.pointerId, [x, y]);
        const dx = x - prev[0], dy = y - prev[1];
        if (this.points.size === 2) {
            const [u, v] = [...this.points].find(([id]) => id !== e.pointerId)[1];
            const dist = Math.hypot(x - u, y - v);
            const old = Math.hypot(prev[0] - u, prev[1] - v);
            this.pan(dx * .5, dy * .5);
            if (Math.min(dist, old) > 12) {
                this.yaw -= Math.atan2(y - v, x - u) - Math.atan2(prev[1] - v, prev[0] - u);
                this.zoom(old / dist, (x + u) / 2, (y + v) / 2);
            }
            return;
        }
        if (this.mode === 'tap' && Math.hypot(x - this.anchor[0], y - this.anchor[1]) > 5) {
            this.mode = 'pan';
            this.options.leave();
        }
        if (this.mode === 'edit') this.options.drag(x, y);
        if (this.mode === 'pan') this.pan(dx, dy);
        if (this.mode === 'orbit') {
            this.yaw -= dx * .006;
            this.pitch += dy * .005;
            this.clamp();
        }
    }

    up(e) {
        if (!this.points.delete(e.pointerId)) return;
        if (this.points.size || !this.options.enabled()) return;
        if (this.mode === 'tap') this.options.tap(e.clientX, e.clientY);
        if (this.mode === 'edit') this.options.end(e.clientX, e.clientY);
        this.mode = '';
        if (e.pointerType === 'touch') this.options.leave();
    }

    cancel() {
        this.keys.clear();
        this.points.clear();
        this.mode = '';
        this.options.leave();
    }

    dispose() {
        this.cancel();
        this.events.abort();
    }
}

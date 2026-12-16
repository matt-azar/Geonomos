// Small optional Web Audio mixer. Construct inside a user gesture. The
// simulation never depends on the audio clock or the availability of sound.
class GeoAudio {
    constructor() {
        const ctx = this.ctx = new AudioContext();
        this.master = ctx.createGain();
        this.master.gain.value = .48;
        this.master.connect(ctx.destination);
        this.noise = ctx.createBuffer(1, ctx.sampleRate * 3, ctx.sampleRate);
        const samples = this.noise.getChannelData(0);
        for (let i = 0; i < samples.length; ++i) samples[i] = 2 * Math.random() - 1;
        this.voices = new Set();
    }

    // Tone in hertz, delay and duration in seconds. A zero frequency
    // selects filtered noise. Pan goes from -1 (left) to 1 (right).
    play({frequency = 440, end = frequency, type = 'sine', level = .15, delay = 0,
          duration = .16, pan = 0, cutoff = 1200, loop = false} = {}) {
        const ctx = this.ctx;
        const start = ctx.currentTime + delay;
        const stop = start + duration;
        const gain = ctx.createGain();
        const source = frequency > 0 ? ctx.createOscillator() : ctx.createBufferSource();
        const balance = ctx.createStereoPanner();
        balance.pan.value = Math.max(-1, Math.min(1, pan));
        if (frequency > 0) {
            source.type = type;
            source.frequency.setValueAtTime(frequency, start);
            if (end > 0) source.frequency.exponentialRampToValueAtTime(end, stop);
            source.connect(gain);
        } else {
            source.buffer = this.noise;
            source.loop = loop;
            const filter = ctx.createBiquadFilter();
            filter.type = 'lowpass';
            filter.frequency.value = cutoff;
            source.connect(filter).connect(gain);
        }
        gain.gain.setValueAtTime(0, start);
        gain.gain.linearRampToValueAtTime(level, start + (loop ? .65 : Math.min(.013, duration / 4)));
        if (!loop) gain.gain.exponentialRampToValueAtTime(.0001, stop);
        gain.connect(balance).connect(this.master);
        this.voices.add(source);
        source.onended = () => {
            this.voices.delete(source);
            source.disconnect();
            balance.disconnect();
            gain.disconnect();
        };
        source.start(start);
        if (!loop) source.stop(stop);
        return {source, pan: balance.pan, volume: gain.gain};
    }

    resume() { return this.ctx.resume(); }
    suspend() { return this.ctx.suspend(); }

    dispose() {
        for (const voice of this.voices) voice.stop();
        this.voices.clear();
        return this.ctx.close();
    }
}

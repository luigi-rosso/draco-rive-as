// Loads the driver, compares its results with Google's, and runs Google's decoder on many files at once.

import { spawnSync } from 'child_process';
import { readFileSync, readdirSync } from 'fs';
import { dirname, join } from 'path';
import { fileURLToPath } from 'url';

export const HERE = dirname(fileURLToPath(import.meta.url));
export const ASSETS = join(HERE, '..', 'assets');

// The .drc files of the assets and of the folders that DRACO_EXTRA names.
export function files() {
    const folders = [ASSETS, ...(process.env.DRACO_EXTRA ?? '').split(':').filter(Boolean)];
    return folders.flatMap(d => readdirSync(d).filter(f => f.endsWith('.drc')).sort().map(f => join(d, f)));
}

const imports = new Proxy({}, { get: () => new Proxy({}, { get: () => () => 0 }) });

// With CORES in the environment, large meshes decode on that many threads.
export class Driver {
    static async open(file) {
        const driver = new Driver();
        driver.bytes = readFileSync(file);
        await driver.restart();
        return driver;
    }

    async restart() {
        const cores = +(process.env.CORES ?? 1);
        if (cores > 1) {
            const { openOnCores } = await import('./cores.mjs');
            this.close?.();
            [this.e, this.close] = await openOnCores(this.bytes, cores, imports);
        } else {
            this.e = new WebAssembly.Instance(new WebAssembly.Module(this.bytes), imports).exports;
        }
    }

    load(bytes) {
        const at = this.e.alloc(bytes.length);
        new Uint8Array(this.e.memory.buffer, at, bytes.length).set(bytes);
    }

    // Whether the file was read.
    decode(bytes) {
        this.load(bytes);
        return this.e.decode() !== 0;
    }

    error() {
        return Buffer.from(this.e.memory.buffer, this.e.errorPtr(), this.e.errorLength() * 2).toString('utf16le');
    }

    // What differs from Google's result, or '' if nothing does.
    difference(want) {
        const e = this.e;
        const memory = Buffer.from(e.memory.buffer);
        const word = i => want.readUInt32LE(i * 4);
        const counts = [e.numPoints(), e.numFaces(), e.numAttributes(), e.numEntries()];
        const wanted = [0, 1, 2, 3].map(word);
        if (counts.join() !== wanted.join()) return `counts ${counts}, not ${wanted}`;
        let at = 16;
        const faces = e.numFaces() * 12;
        if (!memory.subarray(e.facesPtr(), e.facesPtr() + faces).equals(want.subarray(at, at + faces))) return 'faces differ';
        at += faces;
        for (let i = 0; i < counts[2]; i++) {
            const got = [0, 1, 2, 3, 4, 5].map(k => e.attribute(i, k) >>> 0);
            const head = [0, 1, 2, 3, 4, 5].map(k => want.readUInt32LE(at + k * 4));
            if (got.join() !== head.join()) return `attribute ${i} is ${got}, not ${head}`;
            at += 24;
            const p = e.attribute(i, 6);
            if (!memory.subarray(p, p + head[5]).equals(want.subarray(at, at + head[5]))) return `attribute ${i} differs`;
            at += head[5];
        }
        return '';
    }
}

// Google's results for buffers, null for each that it refuses and undefined for one that crashes it or keeps it busy.
export function google(buffers) {
    const out = [];
    while (out.length < buffers.length) {
        const part = buffers.slice(out.length, out.length + 100);
        const input = part.flatMap(b => {
            const size = Buffer.alloc(4);
            size.writeUInt32LE(b.length);
            return [size, b];
        });
        const run = spawnSync(join(HERE, 'cppref', 'dump'), { input: Buffer.concat(input), maxBuffer: 2 ** 31 });
        for (let at = 0; at < run.stdout.length;) {
            const size = run.stdout.readUInt32LE(at);
            out.push(size ? run.stdout.subarray(at + 4, at + 4 + size) : null);
            at += 4 + size;
        }
        if (run.status !== 0) out.push(undefined);
    }
    return out;
}

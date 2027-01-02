// Damages the assets in ways that repeat from run to run. No case may trap or grow the memory past MAX_MB, and a
// file that both decoders read has to come out the same. Files made to be slow have to be read in MAX_MS.
// Usage: node fuzz.mjs driver.wasm [part of parts]

import { readFileSync, readdirSync } from 'fs';
import { basename, join } from 'path';
import { ASSETS, Driver, google } from './driver.mjs';

const MAX_MB = 256;
const MAX_MS = 2000;
const MAX_SEED_BYTES = 80000;
const part = +(process.argv[3] ?? 0);
const parts = +(process.argv[4] ?? 1);

const HUGE = [0xFFFFFFFF, 0x7FFFFFFF, 0x55555555, 0x40000000, 0x10000000, 0x01000000,
    0x00200000, 0x0001FFFF, 0x10000, 0xFFFF, 0x100, 0xFF, 0];

function rng(seed) {
    let s = seed >>> 0 || 1;
    return () => { s ^= s << 13; s >>>= 0; s ^= s >> 17; s ^= s << 5; s >>>= 0; return s / 4294967296; };
}

function varint(v) {
    const out = [];
    v = BigInt(v);
    do { let b = Number(v & 0x7fn); v >>= 7n; if (v) b |= 0x80; out.push(b); } while (v);
    return out;
}

function varintEnd(buf, off) {
    while (off < buf.length && (buf[off++] & 0x80)) {}
    return off;
}

// Byte spans of the connectivity header counts, for targeted corruption.
function headerFields(buf) {
    const spans = [];
    if (buf.length < 12 || (buf[10] & 0x80)) {
        return spans;
    }
    // Sequential: num_faces, num_points. Edgebreaker: a traversal byte,
    // num_encoded_vertices, num_faces, an attribute data byte, then the
    // symbol and split symbol counts.
    const edgebreaker = buf[8] !== 0;
    let off = edgebreaker ? 12 : 11;
    for (let i = 0; i < (edgebreaker ? 4 : 2); i++) {
        if (edgebreaker && i === 2) {
            off++;
        }
        const end = varintEnd(buf, off);
        spans.push([off, end]);
        off = end;
    }
    return spans;
}

function* mutations(buf, seedIndex) {
    const n = buf.length;
    for (let i = 0; i < 64; i++) {
        const at = Math.floor(i * n / 64);
        yield [buf.subarray(0, at), `trunc@${at}`];
    }
    for (const [s, e] of headerFields(buf)) {
        for (const v of HUGE) {
            yield [Buffer.concat([buf.subarray(0, s), Buffer.from(varint(v)), buf.subarray(e)]), `count@${s}=${v.toString(16)}`];
        }
    }
    const r = rng(seedIndex * 104729 + 17);
    for (let i = 0; i < 150; i++) {
        const out = Buffer.from(buf);
        const desc = [];
        for (let k = 1 + Math.floor(r() * 3); k > 0; k--) {
            const at = 11 + Math.floor(r() * (n - 11));
            out[at] = Math.floor(r() * 256);
            desc.push(at);
        }
        yield [out, `flip@${desc.join(',')}`];
    }
    for (let i = 0; i < 100; i++) {
        const at = 11 + Math.floor(r() * Math.min(n - 11, 400));
        const v = HUGE[Math.floor(r() * 9)];
        const enc = r() < 0.5 ? varint(v) : [v & 255, (v >>> 8) & 255, (v >>> 16) & 255, v >>> 24];
        const out = Buffer.from(buf);
        enc.forEach((b, j) => { if (at + j < n) out[at + j] = b; });
        yield [out, `over@${at}=${v.toString(16)}`];
    }
}

function patch(name, edits) {
    const out = Buffer.from(readFileSync(join(ASSETS, name + '.drc')));
    for (const [at, bytes] of edits) {
        bytes.forEach((b, j) => { out[at + j] = b; });
    }
    return out;
}

function splice(name, at, len, bytes) {
    const buf = readFileSync(join(ASSETS, name + '.drc'));
    return Buffer.concat([buf.subarray(0, at), Buffer.from(bytes), buf.subarray(at + len)]);
}

const word = v => [v & 255, (v >>> 8) & 255, (v >>> 16) & 255, v >>> 24];

const head = (kind, method) => [0x44, 0x52, 0x41, 0x43, 0x4F, 2, kind ? 2 : 3, kind, method, 0, 0];

// Range coded answers, where no is the chance of a no in 256.
function answers(list, no) {
    const out = [];
    let state = 4096;
    for (let i = list.length - 1; i >= 0; i--) {
        const share = list[i] ? 256 - no : no;
        if (state >= share << 12) {
            out.push(state & 255);
            state >>= 8;
        }
        state = (Math.floor(state / share) << 8) + state % share + (list[i] ? 0 : 256 - no);
    }
    state -= 4096;
    out.push(state & 255, (state >> 8) & 255, (state >> 16) | 0x80);
    return [no, ...varint(out.length), ...out];
}

// Triangles that wait, and then all join at one vertex.
function fan(triangles) {
    const E = 7, S = 1, C = 0;
    const steps = [E];
    for (let i = 0; i < triangles; i++) steps.push(E);
    for (let i = 0; i < triangles; i++) steps.push(S, C, C);
    const bits = steps.flatMap(s => s === C ? [0] : [s & 1, (s >> 1) & 1, s >> 2]);
    const bytes = new Uint8Array((bits.length + 7) >> 3);
    bits.forEach((b, i) => { bytes[i >> 3] |= b << (i & 7); });
    return Buffer.from([...head(1, 1), 0, ...varint(steps.length * 2), ...varint(steps.length), 0,
        ...varint(steps.length), ...varint(triangles), 0, ...varint(bytes.length), ...bytes,
        ...answers([false], 255), 0]);
}

// Points of 255 numbers per attribute, in threes that a k-d tree halves all the way without splitting them.
function threes(groups, attributes) {
    const length = 32;
    const halvings = attributes * 255 * length;
    const coders = Array.from({ length: 33 }, () => []);
    const walk = (points, left) => {
        if (points === 3) {
            for (let i = 0; i < left; i++) coders[0].push(true);
            return;
        }
        const wide = 31 - Math.clz32(points);
        for (let i = 0; i < wide; i++) coders[i].push(false);
        walk(points / 2, left - 1);
        walk(points / 2, left - 1);
    };
    walk(3 * groups, halvings);
    const words = [...word(groups * 4), ...new Uint8Array(groups * 4)];
    return Buffer.from([...head(0, 1), ...word(3 * groups), 1, ...varint(attributes),
        ...Array.from({ length: attributes }, (_, i) => [4, 6, 255, 0, ...varint(i)]).flat(),
        6, ...word(length), ...word(3 * groups), ...coders.flatMap(c => answers(c, 1)), ...words, ...words, ...words]);
}

// Review repros: [description, bytes, expect] where expect is 'fail', 'read' or 'any'.
const REPROS = [
    ['sequential num_points 0x10000000', splice('seq_ico_compressed', 13, 2, varint(0x10000000)), 'fail'],
    ['sequential num_points 0x01000000', splice('seq_ico_compressed', 13, 2, varint(0x01000000)), 'fail'],
    ['tex coord orientations count', patch('cube_att_cl10', [[137, [0x32]], [181, [0x12]]]), 'any'],
    ['rans state with too few bytes', patch('tetra', [[45, varint(0xFFFFFFFF)]]), 'fail'],
    ['overlong varint index', patch('seq_sparse_varint', [[191, [0x80, 0x80, 0x80, 0x80, 0x01]]]), 'fail'],
    ['fan that both read', fan(3000), 'read'],
    ['points in threes that both read', threes(4, 1), 'read'],
];

// Google's decoder takes too long for these.
const SLOW = [
    ['fan', fan(40000)],
    ['points in threes', threes(2048, 2)],
];

const driver = await Driver.open(process.argv[2]);
const cases = part === 0 ? REPROS.map(([name, bytes, expect]) => ({ name, bytes, expect })) : [];
readdirSync(ASSETS).filter(f => f.endsWith('.drc')).sort().forEach((file, i) => {
    const seed = readFileSync(join(ASSETS, file));
    if (seed.length > MAX_SEED_BYTES || i % parts !== part) return;
    for (const [bytes, what] of mutations(seed, i)) cases.push({ name: `${basename(file, '.drc')} ${what}`, bytes });
});
const wanted = google(cases.map(c => c.bytes));

let bad = 0;
let most = 0;
const counts = { same: 0, refused: 0, 'only ours reads': 0, 'only Google reads': 0, 'stops Google': 0 };
const why = {};
for (const [i, { name, bytes, expect }] of cases.entries()) {
    let failure = '';
    try {
        const read = driver.decode(bytes);
        const want = wanted[i];
        if (read && expect === 'fail') failure = 'read, but has to be refused';
        else if (expect === 'read' && !(read && want)) failure = 'has to be read by both';
        else if (read && want) { failure = driver.difference(want); counts.same++; }
        else if (want === undefined) counts['stops Google']++;
        else if (read) { counts['only ours reads']++; if (process.env.SHOW) console.log('ours', name); }
        else if (want) { counts['only Google reads']++; const e = driver.error(); why[e] = (why[e] ?? 0) + 1; if (process.env.SHOW) console.log('google', name, e); }
        else counts.refused++;
    } catch (x) {
        failure = `trap: ${x.message}`;
        await driver.restart();
    }
    const mb = driver.e.memory.buffer.byteLength / 1048576;
    most = Math.max(most, mb);
    if (mb > MAX_MB) { failure ||= `${mb} MB of memory`; await driver.restart(); }
    if (failure && ++bad <= 30) console.log(`FAIL ${name}: ${failure}`);
}
if (part === 0) SLOW.forEach(([name, bytes]) => {
    const start = performance.now();
    const read = driver.decode(bytes);
    const ms = performance.now() - start;
    if (!read || ms > MAX_MS) {
        bad++;
        console.log(`FAIL slow ${name}: ${read ? `${Math.round(ms)} ms` : driver.error()}`);
    }
});
console.log(`fuzz: ${cases.length} cases, ${bad} failures, ${Object.entries(counts).map(c => c.reverse().join(' ')).join(', ')}, ${most} MB at most`);
if (process.env.SHOW) console.log(why);
process.exit(bad ? 1 : 0);

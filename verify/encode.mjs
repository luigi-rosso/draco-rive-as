// Encodes what the assets hold and reads it back. Google's decoder has to read every file to the same bytes as ours,
// and the triangles or points have to be those of a file that keeps the order. Usage: node encode.mjs driver.wasm

import { readFileSync } from 'fs';
import { basename } from 'path';
import { Driver, files, google } from './driver.mjs';

const driver = await Driver.open(process.argv[2]);
const paths = files();

// Bits for positions, normals, texture coordinates and the rest. 0 keeps floats.
const BITS = [[14, 10, 12, 8], [11, 8, 10, 8], [20, 14, 16, 12], [0, 0, 0, 0], [1, 2, 1, 1]];

// What a decoded file holds, corner by corner, as sorted text.
function contents() {
    const e = driver.e;
    const memory = Buffer.from(e.memory.buffer);
    const parts = [];
    for (let i = 0; i < e.numAttributes(); i++) {
        parts.push([e.attribute(i, 0), e.attribute(i, 6), e.attribute(i, 5) / Math.max(e.numPoints(), 1), e.attribute(i, 1)]);
    }
    parts.sort((a, b) => a[0] - b[0]);
    const point = p => parts.map(([, at, size]) => memory.toString('latin1', at + p * size, at + (p + 1) * size)).join('|');
    const place = parts.find(a => a[3] === 0);
    const placeOf = p => memory.toString('latin1', place[1] + p * place[2], place[1] + (p + 1) * place[2]);
    const out = [];
    if (e.numFaces() === 0) {
        for (let p = 0; p < e.numPoints(); p++) out.push(point(p));
        return { all: out.sort(), flat: 0 };
    }
    const faces = new Uint32Array(e.memory.buffer, e.facesPtr(), e.numFaces() * 3);
    let flat = 0;
    for (let f = 0; f < faces.length; f += 3) {
        const [a, b, c] = [placeOf(faces[f]), placeOf(faces[f + 1]), placeOf(faces[f + 2])];
        // Welding leaves out triangles that are flat, but not all that rounding makes flat.
        if (a === b || b === c || a === c) { flat++; continue; }
        const [x, y, z] = [point(faces[f]), point(faces[f + 1]), point(faces[f + 2])];
        out.push([x + y + z, y + z + x, z + x + y].sort()[0]);
    }
    return { all: out.sort(), flat };
}

function text(at, length) {
    return Buffer.from(driver.e.memory.buffer, at, length * 2).toString('utf16le');
}

let bad = 0;
const made = [];
for (const file of paths) {
    const source = readFileSync(file);
    for (const [k, bits] of BITS.entries()) {
        const name = `${basename(file, '.drc')} at ${bits}`;
        try {
            const pair = [1, 0].map(keep => {
                if (!driver.decode(source)) return null;
                if (!driver.e.encode(...bits, keep, k & 1)) throw new Error(text(driver.e.fileErrorPtr(), driver.e.fileErrorLength()));
                return Buffer.from(new Uint8Array(driver.e.memory.buffer, driver.e.filePtr(), driver.e.fileSize()));
            });
            if (!pair[0]) continue;
            const [kept, small] = pair.map(b => {
                if (!driver.decode(b)) throw new Error(`not read back: ${driver.error()}`);
                return contents();
            });
            if (kept.all.length !== small.all.length || kept.all.some((x, i) => x !== small.all[i])) throw new Error('triangles changed');
            made.push({ name, kept: pair[0], small: pair[1], bits: k, old: source.length });
        } catch (x) {
            bad++;
            console.log(`FAIL ${name}: ${x.message}`);
            await driver.restart();
        }
    }
}
for (const which of ['kept', 'small']) {
    const wanted = google(made.map(m => m[which]));
    made.forEach((m, i) => {
        driver.decode(m[which]);
        const why = wanted[i] ? driver.difference(wanted[i]) : "Google's decoder refuses it";
        if (why) { bad++; console.log(`FAIL ${m.name} ${which}: ${why}`); }
    });
}
if (process.env.SHOW) made.filter(m => m.bits < 2).forEach(m => console.log(m.name.padEnd(40), m.old, m.kept.length, m.small.length));
console.log(`encode: ${made.length * 2} files, ${bad} failures`);
process.exit(bad ? 1 : 0);

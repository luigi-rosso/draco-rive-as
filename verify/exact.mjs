// Every file has to come out byte for byte as from Google's decoder, or be refused by both. DRACO_EXTRA names more
// folders of .drc files, separated by colons. Usage: node exact.mjs driver.wasm

import { readFileSync } from 'fs';
import { basename } from 'path';
import { Driver, files, google } from './driver.mjs';

const driver = await Driver.open(process.argv[2]);
const paths = files();
const buffers = paths.map(f => readFileSync(f));
const wanted = google(buffers);

let bad = 0;
let refused = 0;
let old = 0;
const kinds = {};
paths.forEach((file, i) => {
    const b = buffers[i];
    // Bitstreams from before Draco 1.0 are not supported.
    if (b[5] < 2 || b[6] < 2) {
        if (driver.decode(b)) { bad++; console.log(`${basename(file)}: read an old bitstream`); }
        old++;
        return;
    }
    const read = driver.decode(b);
    const why = !wanted[i] ? (read ? 'read, but Google refuses it' : '') : read ? driver.difference(wanted[i]) : driver.error();
    if (why) { bad++; console.log(`${basename(file)}: ${why}`); return; }
    if (!wanted[i]) { refused++; return; }
    const kind = ['cloud', 'mesh'][b[7]] + ' ' + [['listed', 'tree'], ['listed', 'walked']][b[7]][b[8]];
    kinds[kind] = (kinds[kind] ?? 0) + 1;
});
console.log(`exact: ${paths.length - bad} of ${paths.length} right: ${Object.entries(kinds).map(k => k.join(' ')).join(', ')}, ` +
    `${refused} refused by both, ${old} old bitstreams refused`);
process.exit(bad ? 1 : 0);

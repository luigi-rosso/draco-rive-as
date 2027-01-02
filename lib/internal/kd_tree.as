/// @internal

// Point clouds that a k-d tree was built over, which gives up the order of the points for size.

import { BitCoder } from "./entropy";
import { Arena, NONE, Reader, get32, set32 } from "./memory";
import { Answers, WordWriter, Writer } from "./writer";

// Bits kept in 32 bit words, first one on top.
class WordBits {
    at: usize = 0;
    end: usize = 0;
    used: u32 = 0;
    bad: bool = false;

    open(r: Reader): void {
        let size = r.u32();
        if (size == 0 || (size & 3) != 0) {
            r.bad = true;
        }
        this.at = r.skip(size);
        this.end = r.at;
    }

    // From 1 to 32 bits.
    take(bits: u32): u32 {
        if (this.at >= this.end) {
            this.bad = true;
            return 0;
        }
        let used = <i32>this.used;
        let word = <u64>load<u32>(this.at) << 32;
        if (used + <i32>bits > 32) {
            if (this.at + 4 >= this.end) {
                this.bad = true;
                return 0;
            }
            word |= <u64>load<u32>(this.at, 4);
        }
        this.at += <usize>((used + <i32>bits) >> 5) << 2;
        this.used = (used + bits) & 31;
        return <u32>((word << <u64>used) >> <u64>(64 - bits));
    }
}

// How the sizes of the halves are written: plain, with one range coder, or with one for each bit.
class Numbers {
    words: WordBits = new WordBits();
    coders: Array<BitCoder> = [];

    constructor(public level: u32) {}

    open(r: Reader): void {
        if (this.level < 2) {
            this.words.open(r);
            return;
        }
        // The folded coder ends with one that sizes never use.
        let count = this.level < 4 ? 1 : 33;
        for (let i = 0; i < count; i++) {
            let coder = new BitCoder();
            coder.open(r);
            this.coders.push(coder);
        }
    }

    take(bits: u32): u32 {
        if (this.level < 2) {
            return this.words.take(bits);
        }
        let v: u32 = 0;
        for (let i: u32 = 0; i < bits; i++) {
            v = (v << 1) | <u32>this.coders[this.level < 4 ? 0 : i].next();
        }
        return v;
    }
}

// The first of the axes that were halved the least. If that is least times, it comes at from or later.
function leastHalved(halved: usize, size: u32, least: u32, from: u32): u32 {
    for (let k = from; k < size; k++) {
        if (get32(halved, k) == least) {
            return k;
        }
    }
    let axis: u32 = 0;
    for (let k: u32 = 1; k < size; k++) {
        if (get32(halved, axis) > get32(halved, k)) {
            axis = k;
        }
    }
    return axis;
}

// Fills out with points of size unsigned numbers each. False for a damaged file.
export function readTree(r: Reader, arena: Arena, size: u32, points: u32, out: usize): bool {
    let level = r.u8();
    let length = r.u32();
    let total = r.u32();
    if (r.bad || level > 6 || length > 32 || total != points) {
        return false;
    }
    if (points == 0) {
        return true;
    }
    let numbers = new Numbers(level);
    let rest = new WordBits();
    let axes = new WordBits();
    let halves = new WordBits();
    numbers.open(r);
    rest.open(r);
    axes.open(r);
    halves.open(r);
    let depth = size * 32 + 2;
    let row = <usize>size * 4;
    if (r.bad || !arena.book(<u64>depth * (<u64>row * 2 + 16))) {
        return false;
    }
    // Per depth: the cell's corner, and how many times each axis was halved.
    let corners = arena.filled(<usize>depth * row, 0);
    let halvings = arena.filled(<usize>depth * row, 0);
    // Cells to go: how many points, the last axis, the depth, and how often the last axis had been halved or NONE. The
    // last one saves looking at all axes for each of the many halvings that leave a half empty.
    let cells = arena.take(<usize>depth * 16);
    let cellCount: u32 = 1;
    store<u32>(cells, points);
    store<u32>(cells, 0, 4);
    store<u32>(cells, 0, 8);
    store<u32>(cells, NONE, 12);
    let made: u32 = 0;
    while (cellCount > 0) {
        let cell = cells + <usize>--cellCount * 16;
        let count = load<u32>(cell);
        let axis = load<u32>(cell, 4);
        let at = load<u32>(cell, 8);
        let corner = corners + <usize>at * row;
        let halved = halvings + <usize>at * row;
        if (count > <u32>(points - made)) {
            return false;
        }
        if (level < 6) {
            axis = <u32>(axis + 1) == size ? 0 : <u32>(axis + 1);
        } else if (count < 64) {
            axis = leastHalved(halved, size, load<u32>(cell, 12), axis + 1);
        } else {
            axis = axes.take(4);
        }
        if (axis >= size || axes.bad) {
            return false;
        }
        let done = get32(halved, axis);
        if (done == length) {
            for (let i: u32 = 0; i < count; i++) {
                memory.copy(out, corner, row);
                out += row;
            }
            made += count;
            continue;
        }
        if (count <= 2) {
            for (let i: u32 = 0; i < count; i++) {
                let k = axis;
                for (let j: u32 = 0; j < size; j++) {
                    let bits = length - get32(halved, k);
                    set32(out, k, get32(corner, k) | (bits == 0 ? 0 : rest.take(bits)));
                    k = <u32>(k + 1) == size ? 0 : <u32>(k + 1);
                }
                out += row;
            }
            if (rest.bad) {
                return false;
            }
            made += count;
            continue;
        }
        let less = numbers.take(31 - clz<u32>(count));
        let near = count >> 1;
        if (near < less || numbers.words.bad) {
            return false;
        }
        near -= less;
        let far = count - near;
        if (near != far && halves.take(1) == 0) {
            let other = near;
            near = far;
            far = other;
        }
        set32(halved, axis, done + 1);
        let middle = get32(corner, axis) + ((<u32>1) << (length - done - 1));
        if (near == 0 || far == 0) {
            if (near == 0) {
                set32(corner, axis, middle);
            }
            store<u32>(cell, axis, 4);
            store<u32>(cell, done, 12);
            cellCount++;
            continue;
        }
        if (<u32>(at + 1) >= depth || <u32>(cellCount + 2) > depth) {
            return false;
        }
        memory.copy(corner + row, corner, row);
        set32(corner + row, axis, middle);
        memory.copy(halved + row, halved, row);
        store<u32>(cell, near);
        store<u32>(cell, axis, 4);
        store<u32>(cell, NONE, 12);
        store<u32>(cell, far, 16);
        store<u32>(cell, axis, 20);
        store<u32>(cell, at + 1, 24);
        store<u32>(cell, NONE, 28);
        cellCount += 2;
    }
    return made == points;
}

// Writes points of size unsigned numbers each, at level 6. Moves the rows of table around.
export function writeTree(w: Writer, arena: Arena, size: u32, points: u32, table: usize): void {
    let row = <usize>size << 2;
    let all: u32 = 1;
    for (let i: u32 = 0; i < <u32>(points * size); i++) {
        all |= get32(table, i);
    }
    let length = 32 - clz<u32>(all);
    let numbers: Array<Answers> = [];
    for (let i = 0; i < 33; i++) {
        numbers.push(new Answers());
    }
    let rest = new WordWriter();
    let axes = new WordWriter();
    let halves = new WordWriter();
    let depth = size * 32 + 2;
    let halvings = arena.filled(<usize>depth * row, 0);
    // Cells to go: where they begin, how many points they have, and their depth.
    let cells = arena.take(<usize>depth * 12);
    let spare = arena.take(row);
    store<u32>(cells, 0);
    store<u32>(cells, points, 4);
    store<u32>(cells, 0, 8);
    let cellCount: u32 = points > 0 ? 1 : 0;
    while (cellCount > 0) {
        let cell = cells + <usize>--cellCount * 12;
        let from = load<u32>(cell);
        let count = load<u32>(cell, 4);
        let at = load<u32>(cell, 8);
        let first = table + <usize>from * row;
        let halved = halvings + <usize>at * row;
        let axis: u32 = 0;
        if (count < 64) {
            for (let k: u32 = 1; k < size; k++) {
                axis = get32(halved, axis) > get32(halved, k) ? k : axis;
            }
        } else {
            axis = lopsided(first, size, count, halved, length);
            axes.put(axis, 4);
        }
        let done = get32(halved, axis);
        if (done == length) {
            continue;
        }
        if (count <= 2) {
            for (let i: u32 = 0; i < count; i++) {
                let k = axis;
                for (let j: u32 = 0; j < size; j++) {
                    let bits = length - get32(halved, k);
                    if (bits > 0) {
                        rest.put(get32(first + <usize>i * row, k) & (0xffffffff >>> (32 - bits)), bits);
                    }
                    k = <u32>(k + 1) == size ? 0 : <u32>(k + 1);
                }
            }
            continue;
        }
        let bit = length - done - 1;
        let low = first;
        let high = first + <usize>count * row;
        while (low < high) {
            if (((get32(low, axis) >> bit) & 1) == 0) {
                low += row;
            } else {
                high -= row;
                memory.copy(spare, low, row);
                memory.copy(low, high, row);
                memory.copy(high, spare, row);
            }
        }
        let near = <u32>((low - first) / row);
        let far = count - near;
        let wide: u32 = 31 - clz<u32>(count);
        let less = (count >> 1) - min(near, far);
        for (let i: u32 = 0; i < wide; i++) {
            numbers[i].push(((less >> (wide - 1 - i)) & 1) != 0);
        }
        if (near != far) {
            halves.put(<u32>(near < far), 1);
        }
        set32(halved, axis, done + 1);
        memory.copy(halved + row, halved, row);
        if (near > 0) {
            store<u32>(cell, from);
            store<u32>(cell, near, 4);
            store<u32>(cell, at, 8);
            cell += 12;
            cellCount++;
        }
        if (far > 0) {
            store<u32>(cell, from + near);
            store<u32>(cell, far, 4);
            store<u32>(cell, at + 1, 8);
            cellCount++;
        }
    }
    w.u8(6);
    w.u32(length);
    w.u32(points);
    if (points == 0) {
        return;
    }
    for (let i = 0; i < 33; i++) {
        numbers[i].write(w, arena);
    }
    rest.write(w);
    axes.write(w);
    halves.write(w);
}

// The axis whose halves differ the most, which takes the fewest bits to tell.
function lopsided(first: usize, size: u32, count: u32, halved: usize, length: u32): u32 {
    let best: u32 = 0;
    let most: u32 = 0;
    for (let k: u32 = 0; k < size; k++) {
        let done = get32(halved, k);
        if (done == length) {
            continue;
        }
        let bit = length - done - 1;
        let ones: u32 = 0;
        for (let i: u32 = 0; i < count; i++) {
            ones += (get32(first, i * size + k) >> bit) & 1;
        }
        let larger = max(ones, count - ones);
        if (larger > most) {
            most = larger;
            best = k;
        }
    }
    return best;
}

/// @internal

// What an encoder writes: plain values, bits, and range coded answers and symbols.

import { Arena, get32, set32 } from "./memory";

export class Writer {
    size: i32 = 0;
    private data: ArrayBuffer = new ArrayBuffer(256);
    private word: u64 = 0;
    private held: u32 = 0;

    // Where the next bytes go. The pointer holds until the next call.
    room(bytes: i32): usize {
        let size = this.size + bytes;
        if (size > this.data.byteLength) {
            let more = new ArrayBuffer(max(size, this.data.byteLength << 1));
            memory.copy(changetype<usize>(more), changetype<usize>(this.data), <usize>this.size);
            this.data = more;
        }
        let p = changetype<usize>(this.data) + <usize>this.size;
        this.size = size;
        return p;
    }

    u8(v: u32): void {
        store<u8>(this.room(1), <u8>v);
    }

    u16(v: u32): void {
        store<u16>(this.room(2), <u16>v);
    }

    u32(v: u32): void {
        store<u32>(this.room(4), v);
    }

    f32(v: f32): void {
        store<f32>(this.room(4), v);
    }

    varint(v: u32): void {
        while (v >= 128) {
            this.u8((v & 127) | 128);
            v >>= 7;
        }
        this.u8(v);
    }

    bytes(from: usize, count: i32): void {
        memory.copy(this.room(count), from, <usize>count);
    }

    add(other: Writer): void {
        this.bytes(changetype<usize>(other.data), other.size);
    }

    // The lowest bits of v, which has none above them. The lowest one comes first.
    bits(v: u32, count: u32): void {
        this.word |= <u64>v << <u64>this.held;
        this.held += count;
        if (this.held >= 32) {
            this.u32(<u32>this.word);
            this.word >>= 32;
            this.held -= 32;
        }
    }

    endBits(): void {
        for (; this.held > 0; this.held -= min<u32>(this.held, 8)) {
            this.u8(<u32>this.word & 255);
            this.word >>= 8;
        }
    }

    finish(): ArrayBuffer {
        return this.data.slice(0, this.size);
    }
}

// Bits that fill words from the top.
export class WordWriter {
    private words: Writer = new Writer();
    private word: u32 = 0;
    private free: u32 = 32;

    put(v: u32, count: u32): void {
        if (count <= this.free) {
            this.free -= count;
            this.word |= v << this.free;
            // A full word waits, as the last one is written even if it is empty.
            return;
        }
        let over = count - this.free;
        // Shifts wrap at 32, so a full word is told apart.
        this.words.u32(this.word | (over < 32 ? v >> over : 0));
        this.free = 32 - over;
        this.word = v << this.free;
    }

    write(w: Writer): void {
        this.words.u32(this.word);
        w.u32(this.words.size);
        w.add(this.words);
    }
}

// The last state of a coder, with how many bytes it takes in its top two bits.
function putState(p: usize, state: u32): usize {
    if (state < 1 << 6) {
        store<u8>(p, <u8>state);
        return p + 1;
    }
    if (state < 1 << 14) {
        store<u16>(p, <u16>(state | 0x4000));
        return p + 2;
    }
    if (state < 1 << 22) {
        store<u16>(p, <u16>state);
        store<u8>(p, <u8>((state >> 16) | 0x80), 2);
        return p + 3;
    }
    store<u32>(p, state | 0xc0000000);
    return p + 4;
}

// Yes and no answers, in the order in which a BitCoder gives them back.
export class Answers {
    private list: Array<bool> = [];
    private no: i32 = 0;

    get count(): i32 {
        return this.list.length;
    }

    push(yes: bool): void {
        this.list.push(yes);
        this.no += <i32>!yes;
    }

    write(w: Writer, arena: Arena): void {
        let count = this.list.length;
        let total = max(count, 1);
        let no = <u32>min<i64>(max<i64>((<i64>this.no * 512 + total) / (<i64>total << 1), 1), 255);
        let yes: u32 = 256 - no;
        let body = arena.take(<usize>count + 8);
        let p = body;
        let state: u32 = 4096;
        for (let i = count - 1; i >= 0; i--) {
            let share = this.list[i] ? yes : no;
            if (state >= <u32>(share << 12)) {
                store<u8>(p++, <u8>state);
                state >>= 8;
            }
            state = ((state / share) << 8) + state % share + (this.list[i] ? 0 : yes);
        }
        p = putState(p, state - 4096);
        w.u8(no);
        w.varint(<u32>(p - body));
        w.bytes(body, <i32>(p - body));
    }
}

// Scales counts to shares that add up to 1 << bits and writes them. No count above 0 gets a share of 0.
function putShares(w: Writer, counts: usize, kinds: u32, total: u32, bits: u32, shares: usize): void {
    let full: i64 = (<i64>1) << <i64>bits;
    let sum: i64 = 0;
    let most: u32 = 0;
    for (let i: u32 = 0; i < kinds; i++) {
        let n = get32(counts, i);
        let share = n == 0 ? 0 : max<i64>((<i64>n * full * 2 + total) / (<i64>total * 2), 1);
        set32(shares, i, <u32>share);
        sum += share;
        most = n > get32(counts, most) ? i : most;
    }
    if (sum < full) {
        set32(shares, most, get32(shares, most) + <u32>(full - sum));
    }
    while (sum > full) {
        // What is too much comes off in proportion.
        let over = sum - full;
        let spare: i64 = 0;
        for (let i: u32 = 0; i < kinds; i++) {
            spare += max<i64>(<i64>get32(shares, i) - 1, 0);
        }
        for (let i: u32 = 0; i < kinds && sum > full; i++) {
            let share = <i64>get32(shares, i);
            if (share > 1) {
                let cut = min<i64>(((share - 1) * over + spare - 1) / spare, sum - full);
                set32(shares, i, <u32>(share - cut));
                sum -= cut;
            }
        }
    }
    w.varint(kinds);
    for (let i: u32 = 0; i < kinds; i++) {
        let share = get32(shares, i);
        if (share == 0) {
            let more: u32 = 0;
            while (more < 63 && get32(shares, i + more + 1) == 0) {
                more++;
            }
            w.u8((more << 2) | 3);
            i += more;
        } else if (share < 1 << 6) {
            w.u8(share << 2);
        } else if (share < 1 << 14) {
            w.u16((share << 2) | 1);
        } else {
            w.u16(((share << 2) & 0xffff) | 2);
            w.u8(share >> 14);
        }
    }
}

// Range codes symbols below kinds, whose last one is there.
function putCoded(w: Writer, arena: Arena, symbols: usize, count: u32, counts: usize, kinds: u32, bits: u32): void {
    let shares = arena.take(<usize>kinds << 2);
    putShares(w, counts, kinds, count, bits, shares);
    let starts = arena.take(<usize>kinds << 2);
    let sum: u32 = 0;
    for (let i: u32 = 0; i < kinds; i++) {
        set32(starts, i, sum);
        sum += get32(shares, i);
    }
    let base: u32 = (<u32>4) << bits;
    let body = arena.take((<usize>count << 2) + 8);
    let p = body;
    let state = base;
    for (let i = <i32>count - 1; i >= 0; i--) {
        let s = get32(symbols, i);
        let share = get32(shares, s);
        while (<u64>state >= <u64>share << 10) {
            store<u8>(p++, <u8>state);
            state >>= 8;
        }
        state = ((state / share) << bits) + state % share + get32(starts, s);
    }
    p = putState(p, state - base);
    w.varint(<u32>(p - body));
    w.bytes(body, <i32>(p - body));
}

// The bits that symbols with these counts take, and about what their shares take.
function costOf(counts: usize, kinds: u32, total: u32): f64 {
    let bits: f64 = 0;
    let all = Math.log2(<f64>total);
    for (let i: u32 = 0; i < kinds; i++) {
        let n = get32(counts, i);
        bits += n == 0 ? 0.2 : <f64>n * (all - Math.log2(<f64>n)) + 12;
    }
    return bits;
}

@inline function widthOfSymbol(x: u32): u32 {
    return 32 - clz<u32>(x);
}

// Symbols in groups of size: each by how often it comes, or as plain bits after how many bits its group takes.
export function putSymbols(w: Writer, arena: Arena, symbols: usize, count: u32, size: u32): void {
    if (count == 0) {
        return;
    }
    let groups = count / size;
    let widths = arena.take(<usize>groups << 2);
    let widthCounts = arena.filled(33 << 2, 0);
    let most: u32 = 0;
    let plain: f64 = 0;
    for (let g: u32 = 0; g < groups; g++) {
        let all: u32 = 1;
        for (let k: u32 = 0; k < size; k++) {
            let x = get32(symbols, g * size + k);
            all |= x;
            most = max(most, x);
        }
        let wide = widthOfSymbol(all);
        set32(widths, g, wide);
        set32(widthCounts, wide, get32(widthCounts, wide) + 1);
        plain += <f64>wide * size;
    }
    let widthKinds = max(widthOfSymbol(most), 1) + 1;
    if (most < 1 << 18) {
        let kinds: u32 = most + 1;
        let counts = arena.filled(<usize>kinds << 2, 0);
        for (let i: u32 = 0; i < count; i++) {
            let x = get32(symbols, i);
            set32(counts, x, get32(counts, x) + 1);
        }
        if (costOf(counts, kinds, count) <= costOf(widthCounts, widthKinds, groups) + plain) {
            let used: u32 = 0;
            for (let i: u32 = 0; i < kinds; i++) {
                used += <u32>(get32(counts, i) > 0);
            }
            let deep = min<u32>(widthOfSymbol(used), 18);
            w.u8(1);
            w.u8(deep);
            putCoded(w, arena, symbols, count, counts, kinds, min<u32>(max<u32>(deep * 3 / 2, 12), 20));
            return;
        }
    }
    w.u8(0);
    putCoded(w, arena, widths, groups, widthCounts, widthKinds, 12);
    for (let g: u32 = 0; g < groups; g++) {
        for (let k: u32 = 0; k < size; k++) {
            w.bits(get32(symbols, g * size + k), get32(widths, g));
        }
    }
    w.endBits();
}

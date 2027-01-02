/// @internal

// Range coded bits and symbols. Reading several symbol runs at once follows blood-3d-formats by Needle Tools.

import { Parallel } from "rive/parallel";

import { Arena, Reader, bitsAt, set32, zigzag } from "./memory";

// Yes and no answers. The coder's bytes are read from the last one down to low.
export class BitCoder {
    low: usize = 0;
    at: usize = 0;
    state: u32 = 4096;
    chance: u32 = 0;

    open(r: Reader): void {
        // Draco keeps the chance in eight bits.
        this.chance = (256 - r.u8()) & 255;
        let size = r.varint();
        this.low = r.at;
        let end = r.skip(size) + (r.bad ? 0 : size);
        this.state = startState(r, this.low, end, 4096);
        let bytes = stateBytes(this.low, end);
        this.at = end - bytes;
        if (bytes == 4) {
            r.bad = true;
        }
    }

    @inline next(): bool {
        let state = this.state;
        if (state < 4096 && this.at > this.low) {
            this.at--;
            state = (state << 8) | <u32>load<u8>(this.at);
        }
        let chance = this.chance;
        let part = (state >> 8) * chance;
        let rest = state & 255;
        let yes = rest < chance;
        this.state = yes ? part + rest : state - part - chance;
        return yes;
    }
}

// How many of a coder's last bytes hold its first state.
function stateBytes(low: usize, end: usize): u32 {
    return end == low ? 0 : (<u32>load<u8>(end - 1) >> 6) + 1;
}

function startState(r: Reader, low: usize, end: usize, base: u32): u32 {
    let bytes = r.bad ? 0 : stateBytes(low, end);
    if (bytes == 0 || bytes > <u32>(end - low)) {
        r.bad = true;
        return base;
    }
    let state: u32 = 0;
    for (let i: u32 = 0; i < bytes; i++) {
        state |= <u32>load<u8>(end - bytes + i) << (i << 3);
    }
    state = (state & (0xffffffff >>> (34 - (bytes << 3)))) + base;
    if (<u64>state >= <u64>base << 8) {
        r.bad = true;
    }
    return state;
}

// A symbol is its number, where its share of the remainders starts, and the share, in 23, 20 and 21 bits.
const SHARE: u64 = 0x1fffff;
const START: u64 = 0xfffff;

// Below this many numbers, or above this many bits, a table costs more to fill than it saves.
const FEW: u32 = 700;
const TABLE_BITS: u32 = 14;

// Numbers that are still to be read. The state sits on top of x with the coming bytes below it.
export class Run {
    bits: u32 = 0;
    symbols: usize = 0;
    kinds: u32 = 0;
    to: usize = 0;
    count: u32 = 0;
    x: u64 = 0;
    at: usize = 0;
    // Where its bytes begin. Only a damaged file reads past them.
    low: usize = 0;
    table: usize = 0;
    shift: u32 = 0;
    listed: bool = false;
    // How many numbers are there for other cores to go on with.
    made: u32 = 0;
}

// So many pairs wait before other cores hear of them, in bytes.
const TELL: usize = 4096 << 3;

function openRun(r: Reader, arena: Arena, bits: u32, signed: bool, to: usize, count: u32): Run {
    let run = new Run();
    run.bits = bits;
    run.to = to;
    run.count = count;
    readShares(r, arena, run, signed);
    let size = r.varint();
    let low = r.at;
    run.low = low;
    let end = r.skip(size) + (r.bad ? 0 : size);
    let state = startState(r, low, end, <u32>4 << bits);
    // The file's header comes before any coder, so 8 bytes are always there to read.
    run.at = max(end - (r.bad ? 0 : stateBytes(low, end)), changetype<usize>(r.data) + 8);
    let up = <u64>(54 - bits);
    run.x = (<u64>state << up) | (load<u64>(run.at - 8) >> (64 - up));
    return run;
}

function readShares(r: Reader, arena: Arena, run: Run, signed: bool): void {
    let n = r.varint();
    if (r.bad || n == 0 || n > 1 << 20 || n >> 6 > <u32>r.left()) {
        r.bad = true;
        return;
    }
    let full: u32 = 1 << run.bits;
    if (!arena.book(<u64>min(n, full) << 3)) {
        r.bad = true;
        return;
    }
    let out = arena.take(<usize>min(n, full) << 3);
    let kinds: u32 = 0;
    let sum: u32 = 0;
    let i: u32 = 0;
    while (i < n) {
        let b = r.u8();
        let more = b & 3;
        if (more == 3) {
            i += (b >> 2) + 1;
            continue;
        }
        let share = b >> 2;
        for (let k: u32 = 0; k < more; k++) {
            share |= r.u8() << ((k << 3) + 6);
        }
        if (r.bad || share > <u32>(full - sum)) {
            r.bad = true;
            return;
        }
        if (share > 0) {
            let value: u64 = signed ? <u64><i64>zigzag(i) : <u64>i;
            store<u64>(out + (<usize>kinds << 3), (value << 41) | (<u64>sum << 21) | <u64>share);
            kinds++;
        }
        sum += share;
        i++;
    }
    if (sum != full || i != n) {
        r.bad = true;
    }
    run.symbols = out;
    run.kinds = kinds;
}

// One entry per remainder, with how far into the share it lies in place of the share's start.
function fillTable(run: Run, table: usize): void {
    run.table = table;
    let p = table;
    let s = run.symbols;
    for (let end = s + (<usize>run.kinds << 3); s < end; s += 8) {
        let e = load<u64>(s);
        let share = <usize>(e & SHARE);
        e &= ~(START << 21);
        // Four at a time, so up to three entries past the share are written over later.
        let stop = p + (share << 3);
        for (let q = p; q < stop; q += 32) {
            store<u64>(q, e);
            store<u64>(q, e + (1 << 21), 8);
            store<u64>(q, e + (2 << 21), 16);
            store<u64>(q, e + (3 << 21), 24);
            e += 4 << 21;
        }
        p = stop;
    }
}

// The first symbol of every group of remainders, to go on from.
function fillList(run: Run, list: usize, listBits: u32): void {
    run.table = list;
    run.shift = run.bits - listBits;
    let size: u32 = 1 << listBits;
    let k: u32 = 0;
    for (let i: u32 = 0; i < run.kinds; i++) {
        let e = load<u64>(run.symbols + (<usize>i << 3));
        let end = <u32>((e >> 21) & START) + <u32>(e & SHARE);
        while (k < size && k << run.shift < end) {
            set32(list, k++, i);
        }
    }
}

@inline function entryOf(x: u64, up: u64, mask: u64, table: usize, symbols: usize, shift: u64, listed: bool): u64 {
    let rest = (x >> up) & mask;
    if (!listed) {
        return load<u64>(table + <usize>(rest << 3));
    }
    let s = symbols + (<usize>load<u32>(table + <usize>((rest >> shift) << 2)) << 3);
    let e = load<u64>(s);
    let far = rest - ((e >> 21) & START);
    while (far >= (e & SHARE)) {
        s += 8;
        e = load<u64>(s);
        far = rest - ((e >> 21) & START);
    }
    return (e & ~(START << 21)) | (far << 21);
}

@inline function after(x: u64, e: u64, up: u64, low: u64): u64 {
    return (((x >> 54) * (e & SHARE) + ((e >> 21) & START)) << up) | (x & low);
}

@inline function refilled(x: u64, at: usize, up: u64, low: u64): u64 {
    return (x & ~low) | (load<u64>(at - 8) >> (64 - up));
}

// Reads pairs of numbers from one to three runs. Each number waits for the one before it in its run, so
// one run alone leaves the processor idle.
@inline function readPairs(a: Run, b: Run, c: Run, floor: usize, pairs: u32, lanes: i32, listed: bool, wide: bool): void {
    let xa = a.x, xb = b.x, xc = c.x;
    let pa = a.at, pb = b.at, pc = c.at;
    let oa = a.to, ob = b.to, oc = c.to;
    let ta = a.table, tb = b.table, tc = c.table;
    let sa = a.symbols, sb = b.symbols, sc = c.symbols;
    let ha = <u64>a.shift, hb = <u64>b.shift, hc = <u64>c.shift;
    let ua = <u64>(54 - a.bits), ub = <u64>(54 - b.bits), uc = <u64>(54 - c.bits);
    let ma = ((<u64>1) << <u64>a.bits) - 1, mb = ((<u64>1) << <u64>b.bits) - 1, mc = ((<u64>1) << <u64>c.bits) - 1;
    let la = ((<u64>1) << ua) - 1, lb = ((<u64>1) << ub) - 1, lc = ((<u64>1) << uc) - 1;
    let ka: u64 = 0, kb: u64 = 0, kc: u64 = 0;
    let na: u64 = 0, nb: u64 = 0, nc: u64 = 0;
    let ea: u64 = 0, eb: u64 = 0, ec: u64 = 0;
    let start = oa;
    for (let stop = oa + (<usize>pairs << 3); oa < stop; oa += 8) {
        if (Parallel.inPart() && ((oa - start) & (TELL - 1)) == 0) {
            atomic.store<u32>(changetype<usize>(a) + offsetof<Run>("made"), <u32>((oa - start) >> 2));
        }
        // As many whole bytes are missing from the state as are 0 on top.
        ka = clz(xa) & 56;
        xa <<= ka;
        ea = entryOf(xa, ua, ma, ta, sa, ha, listed);
        store<i32>(oa, <i32>(<i64>ea >> 41));
        xa = after(xa, ea, ua, la);
        if (lanes > 1) {
            kb = clz(xb) & 56;
            xb <<= kb;
            eb = entryOf(xb, ub, mb, tb, sb, hb, listed);
            store<i32>(ob, <i32>(<i64>eb >> 41));
            xb = after(xb, eb, ub, lb);
        }
        if (lanes > 2) {
            kc = clz(xc) & 56;
            xc <<= kc;
            ec = entryOf(xc, uc, mc, tc, sc, hc, listed);
            store<i32>(oc, <i32>(<i64>ec >> 41));
            xc = after(xc, ec, uc, lc);
        }
        if (wide) {
            // Above 16 bits a number can take 3 bytes, too many for two in a row.
            pa = max(pa - <usize>(ka >> 3), floor);
            xa = refilled(xa, pa, ua, la);
            ka = 0;
            if (lanes > 1) {
                pb = max(pb - <usize>(kb >> 3), floor);
                xb = refilled(xb, pb, ub, lb);
                kb = 0;
            }
            if (lanes > 2) {
                pc = max(pc - <usize>(kc >> 3), floor);
                xc = refilled(xc, pc, uc, lc);
                kc = 0;
            }
        }
        na = clz(xa) & 56;
        xa <<= na;
        ea = entryOf(xa, ua, ma, ta, sa, ha, listed);
        store<i32>(oa, <i32>(<i64>ea >> 41), 4);
        pa = max(pa - <usize>((ka + na) >> 3), floor);
        xa = refilled(after(xa, ea, ua, la), pa, ua, la);
        if (lanes > 1) {
            nb = clz(xb) & 56;
            xb <<= nb;
            eb = entryOf(xb, ub, mb, tb, sb, hb, listed);
            store<i32>(ob, <i32>(<i64>eb >> 41), 4);
            pb = max(pb - <usize>((kb + nb) >> 3), floor);
            xb = refilled(after(xb, eb, ub, lb), pb, ub, lb);
            ob += 8;
        }
        if (lanes > 2) {
            nc = clz(xc) & 56;
            xc <<= nc;
            ec = entryOf(xc, uc, mc, tc, sc, hc, listed);
            store<i32>(oc, <i32>(<i64>ec >> 41), 4);
            pc = max(pc - <usize>((kc + nc) >> 3), floor);
            xc = refilled(after(xc, ec, uc, lc), pc, uc, lc);
            oc += 8;
        }
    }
    a.x = xa;
    a.at = pa;
    if (lanes > 1) {
        b.x = xb;
        b.at = pb;
    }
    if (lanes > 2) {
        c.x = xc;
        c.at = pc;
    }
}

function read3(a: Run, b: Run, c: Run, floor: usize, pairs: u32): void {
    readPairs(a, b, c, floor, pairs, 3, false, false);
}

function read2(a: Run, b: Run, floor: usize, pairs: u32): void {
    readPairs(a, b, b, floor, pairs, 2, false, false);
}

function read1(a: Run, floor: usize, pairs: u32): void {
    readPairs(a, a, a, floor, pairs, 1, false, false);
}

function list3(a: Run, b: Run, c: Run, floor: usize, pairs: u32): void {
    readPairs(a, b, c, floor, pairs, 3, true, true);
}

function list2(a: Run, b: Run, floor: usize, pairs: u32): void {
    readPairs(a, b, b, floor, pairs, 2, true, true);
}

function list1(a: Run, floor: usize, pairs: u32): void {
    readPairs(a, a, a, floor, pairs, 1, true, true);
}

function readOne(run: Run, floor: usize, listed: bool): i32 {
    let up = <u64>(54 - run.bits);
    let low = ((<u64>1) << up) - 1;
    let k = clz(run.x) & 56;
    let x = run.x << k;
    let e = entryOf(x, up, ((<u64>1) << <u64>run.bits) - 1, run.table, run.symbols, <u64>run.shift, listed);
    run.at = max(run.at - <usize>(k >> 3), floor);
    run.x = refilled(after(x, e, up, low), run.at, up, low);
    return <i32>(<i64>e >> 41);
}

function repeatOne(run: Run): void {
    let v = <u32>(<i64>load<u64>(run.symbols) >> 41);
    for (let k: u32 = 0; k < run.count; k++) {
        set32(run.to, k, v);
    }
}

// Memory to read a run on its own. False if there is none left.
export function roomForRun(run: Run, arena: Arena): bool {
    run.listed = run.bits > TABLE_BITS || run.count < FEW;
    let room: usize = run.listed ? 4 << 12 : ((<usize>1 << run.bits) + 4) << 3;
    run.table = arena.take(room);
    return arena.book(room);
}

// Reads one run. False for a damaged file.
export function readRun(run: Run, floor: usize): bool {
    if (run.kinds == 1) {
        repeatOne(run);
        return true;
    }
    if (run.listed) {
        fillList(run, run.table, 12);
        list1(run, floor, run.count >> 1);
    } else {
        fillTable(run, run.table);
        read1(run, floor, run.count >> 1);
    }
    if ((run.count & 1) != 0) {
        store<i32>(run.to + (<usize>(run.count - 1) << 2), readOne(run, floor, run.listed));
    }
    return run.at >= run.low;
}

// Reads every run, long ones first so that little is left to read alone.
export function readRuns(r: Reader, arena: Arena, runs: Array<Run>): void {
    let floor = changetype<usize>(r.data) + 8;
    let turn: Array<Run> = [];
    let bits: u32 = 12;
    let most: u32 = 0;
    for (let i = 0; i < runs.length; i++) {
        let run = runs[i];
        if (run.kinds == 1) {
            repeatOne(run);
        } else if (run.count > 0) {
            turn.push(run);
            bits = max(bits, run.bits);
            most = max(most, run.count);
        }
    }
    if (turn.length == 0) {
        return;
    }
    turn.sort((a, b) => <i32>(b.count > a.count) - <i32>(b.count < a.count));
    let listed = bits > TABLE_BITS || most < FEW;
    let listBits: u32 = most < FEW ? 8 : 12;
    let room: usize = listed ? <usize>4 << listBits : ((<usize>1 << bits) + 4) << 3;
    let spare = [arena.take(room), arena.take(room), arena.take(room)];
    let on: Array<Run> = [];
    let next = 0;
    while (true) {
        while (on.length < 3 && next < turn.length) {
            let run = turn[next++];
            if (listed) {
                fillList(run, spare.pop(), listBits);
            } else {
                fillTable(run, spare.pop());
            }
            on.push(run);
        }
        let lanes = on.length;
        if (lanes == 0) {
            return;
        }
        let pairs = on[0].count >> 1;
        for (let i = 1; i < lanes; i++) {
            pairs = min(pairs, on[i].count >> 1);
        }
        if (lanes == 3) {
            if (listed) list3(on[0], on[1], on[2], floor, pairs);
            else read3(on[0], on[1], on[2], floor, pairs);
        } else if (lanes == 2) {
            if (listed) list2(on[0], on[1], floor, pairs);
            else read2(on[0], on[1], floor, pairs);
        } else if (listed) {
            list1(on[0], floor, pairs);
        } else {
            read1(on[0], floor, pairs);
        }
        for (let i = lanes - 1; i >= 0; i--) {
            let run = on[i];
            run.to += <usize>pairs << 3;
            run.count -= pairs << 1;
            if (run.count > 1) {
                continue;
            }
            if (run.count == 1) {
                store<i32>(run.to, readOne(run, floor, listed));
            }
            if (run.at < run.low) {
                r.bad = true;
            }
            spare.push(run.table);
            on.splice(i, 1);
        }
    }
}

// Groups of size numbers that take as many bits as the group's symbol says.
function readGroups(r: Reader, arena: Arena, size: u32, signed: bool, to: usize, count: u32): void {
    let run = openRun(r, arena, 12, false, 0, 0);
    if (r.bad) {
        return;
    }
    let groups = count / size;
    let listed = groups < FEW;
    if (listed) {
        fillList(run, arena.take(4 << 8), 8);
    } else {
        fillTable(run, arena.take((4096 + 4) << 3));
    }
    let floor = changetype<usize>(r.data) + 8;
    let start = r.at;
    let end = r.end;
    let bit: u32 = 0;
    let room = <u64>(end - start) << 3;
    for (let g: u32 = 0; g < groups; g++) {
        let wide = <u32>readOne(run, floor, listed);
        if (wide > 32 || <u64>bit + <u64>(wide * size) > room) {
            r.bad = true;
            return;
        }
        let mask = ((<u64>1) << <u64>wide) - 1;
        if (<u32>(wide * size) <= 57) {
            let v = bitsAt(start, end, bit);
            for (let k: u32 = 0; k < size; k++) {
                let x = <u32>(v & mask);
                store<i32>(to, signed ? zigzag(x) : <i32>x);
                to += 4;
                v >>= <u64>wide;
            }
            bit += wide * size;
        } else {
            for (let k: u32 = 0; k < size; k++) {
                let x = <u32>(bitsAt(start, end, bit) & mask);
                store<i32>(to, signed ? zigzag(x) : <i32>x);
                to += 4;
                bit += wide;
            }
        }
    }
    if (run.at < run.low) {
        r.bad = true;
    }
    r.at = start + <usize>((bit + 7) >> 3);
}

// Count numbers written in groups of size. They are read right away, or wait at the end of runs.
export function takeSymbols(r: Reader, arena: Arena, runs: Array<Run>, size: u32, signed: bool, to: usize, count: u32): void {
    if (count == 0) {
        return;
    }
    let scheme = r.u8();
    if (scheme == 0) {
        readGroups(r, arena, size, signed, to, count);
        return;
    }
    let deep = r.u8();
    if (scheme != 1 || deep == 0 || deep > 18) {
        r.bad = true;
        return;
    }
    let bits = min<u32>(max<u32>(deep * 3 / 2, 12), 20);
    let run = openRun(r, arena, bits, signed, to, count);
    if (!r.bad) {
        runs.push(run);
    }
}


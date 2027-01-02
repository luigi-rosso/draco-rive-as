/// @internal

// Values are guessed from those before them, and files hold the steps. An encoder runs this forward: it writes steps
// gap bytes on. The math in f64 and two sheets in one go follow blood-3d-formats by Needle Tools.

import { Parallel } from "rive/parallel";

import { Net, Order, nextCorner, previousCorner, swingRight } from "./connectivity";
import { BitCoder } from "./entropy";
import { Arena, NONE, get32, set32 } from "./memory";
import { Answers } from "./writer";

// The range that values are wrapped back into.
export class Span {
    low: i32 = 0;
    high: i32 = 0;
    wide: i32 = 0;
}

@inline function get(p: usize, i: u32): i32 {
    return load<i32>(p + (<usize>i << 2));
}

@inline function wrapped(v: i32, low: i32, high: i32, wide: i32): i32 {
    return select<i32>(v - wide, select<i32>(v + wide, v, v < low), v > high);
}

@inline function clamped(v: i32, low: i32, high: i32): i32 {
    let g = select<i32>(high, v, v > high);
    return select<i32>(low, g, g < low);
}

@inline function back(guess: i32, step: i32, low: i32, high: i32, wide: i32): i32 {
    return wrapped(clamped(guess, low, high) + step, low, high, wide);
}

// The step from a guess to a value, as a symbol.
@inline function stepTo(guess: i32, v: i32, low: i32, high: i32, wide: i32): i32 {
    let half = wide >> 1;
    let d = v - clamped(guess, low, high);
    d = select<i32>(d + wide, select<i32>(d - wide, d, d > half - <i32>((wide & 1) == 0)), d < -half);
    return (d << 1) ^ (d >> 31);
}

@inline function settled(guess: i32, x: i32, low: i32, high: i32, wide: i32, forward: bool): i32 {
    return forward ? stepTo(guess, x, low, high, wide) : back(guess, x, low, high, wide);
}

// Each value from the one before. Values take the place of the steps.
export function followValues(span: Span, size: u32, values: usize, rows: u32): void {
    let low = span.low, high = span.high, wide = span.wide;
    let zero = clamped(0, low, high);
    let stride = <usize>size << 2;
    let end = values + <usize>rows * stride;
    if (size == 3) {
        let a = zero, b = zero, c = zero;
        for (let p = values; p < end; p += 12) {
            a = wrapped(a + load<i32>(p), low, high, wide);
            b = wrapped(b + load<i32>(p, 4), low, high, wide);
            c = wrapped(c + load<i32>(p, 8), low, high, wide);
            store<i32>(p, a);
            store<i32>(p, b, 4);
            store<i32>(p, c, 8);
        }
        return;
    }
    for (let k: usize = 0; k < stride; k += 4) {
        let was = zero;
        for (let p = values + k; p < end; p += stride) {
            was = wrapped(was + load<i32>(p), low, high, wide);
            store<i32>(p, was);
        }
    }
}

export function followSteps(span: Span, size: u32, values: usize, rows: u32, gap: usize): void {
    let stride = <usize>size << 2;
    for (let k: usize = 0; k < stride; k += 4) {
        let was: i32 = 0;
        for (let p = values + k, end = values + <usize>rows * stride; p < end; p += stride) {
            store<i32>(p + gap, stepTo(was, load<i32>(p), span.low, span.high, span.wide));
            was = load<i32>(p);
        }
    }
}

// The value that the face across the edge would have here if both lay flat, or else the one before.
@inline function flat(order: Order, span: Span, size: u32, v: usize, from: u32, to: u32, gap: usize, forward: bool): void {
    let low = span.low, high = span.high, wide = span.wide;
    let corners = order.corners;
    let row = order.row;
    let vertex = order.net.vertex;
    let across = order.net.across;
    let stride = <usize>size << 2;
    if (from == 0 && to > 0) {
        for (let k: usize = 0; k < stride; k += 4) {
            store<i32>(v + k + gap, settled(0, load<i32>(v + k), low, high, wide, forward));
        }
    }
    let first = max<u32>(from, 1);
    let out = v + <usize>first * stride;
    for (let p = first; p < to; p++) {
        let o = get32(across, get32(corners, p));
        let a = v, b = v, e = out - stride;
        if (o != NONE) {
            let x = get32(row, get32(vertex, o));
            let y = get32(row, get32(vertex, nextCorner(o)));
            let z = get32(row, get32(vertex, previousCorner(o)));
            if (x < p && y < p && z < p) {
                a = v + <usize>x * stride;
                b = v + <usize>y * stride;
                e = v + <usize>z * stride;
            }
        }
        store<i32>(out + gap, settled(load<i32>(b) + load<i32>(e) - load<i32>(a), load<i32>(out), low, high, wide, forward));
        if (size == 2 || size == 3) {
            store<i32>(out + gap, settled(load<i32>(b, 4) + load<i32>(e, 4) - load<i32>(a, 4), load<i32>(out, 4), low, high, wide, forward), 4);
        }
        if (size == 3) {
            store<i32>(out + gap, settled(load<i32>(b, 8) + load<i32>(e, 8) - load<i32>(a, 8), load<i32>(out, 8), low, high, wide, forward), 8);
        }
        if (size != 2 && size != 3) {
            for (let k: usize = 4; k < stride; k += 4) {
                store<i32>(out + k + gap, settled(load<i32>(b + k) + load<i32>(e + k) - load<i32>(a + k), load<i32>(out + k), low, high, wide, forward));
            }
        }
        out += stride;
    }
}

// Rows from one to another, which need those before them.
export function flatValues(order: Order, span: Span, size: u32, v: usize, from: u32, to: u32): void {
    if (size == 3) {
        flat(order, span, 3, v, from, to, 0, false);
    } else if (size == 2) {
        flat(order, span, 2, v, from, to, 0, false);
    } else {
        flat(order, span, size, v, from, to, 0, false);
    }
}

export function flatSteps(order: Order, span: Span, size: u32, v: usize, gap: usize): void {
    flat(order, span, size, v, 0, order.rows, gap, true);
}

// Notes the rows of one face, and counts them if all three come before row p.
@inline function note(near: usize, found: u32, p: u32, a: u32, b: u32, e: u32): u32 {
    let at = near + (<usize>found << 4);
    store<u32>(at, a);
    store<u32>(at, b, 4);
    store<u32>(at, e, 8);
    return <u32>(max(max(a, b), e) < p);
}

// Which faces to take the mean of, as bits, so that the step to the values at out is small.
function pickFaces(near: usize, found: u32, size: u32, v: usize, out: usize): u32 {
    let best: u32 = 0;
    let least: u32 = 0xffffffff;
    let stride = <usize>size << 2;
    for (let picked: u32 = 0; picked < (<u32>1) << found; picked++) {
        let cost: u32 = 0;
        for (let k: usize = 0; k < stride; k += 4) {
            let sum: i32 = 0;
            for (let i: u32 = 0; i < found; i++) {
                if (((picked >> i) & 1) != 0) {
                    let at = near + (<usize>i << 4);
                    sum += load<i32>(v + <usize>load<u32>(at, 4) * stride + k) +
                        load<i32>(v + <usize>load<u32>(at, 8) * stride + k) - load<i32>(v + <usize>load<u32>(at) * stride + k);
                }
            }
            let guess = picked == 0 ? load<i32>(out + k - stride) : shared(sum, popcnt<i32>(picked));
            cost += (32 - clz<i32>(abs<i32>(load<i32>(out + k) - guess))) * 8;
        }
        // Answers are cheap while most are the same.
        cost += (found - popcnt<u32>(picked)) * 6;
        if (cost < least) {
            least = cost;
            best = picked;
        }
    }
    return best;
}

const noLists: Array<Answers> = [];

// The mean of those of the flat faces around that count. For each number of faces a coder says which do.
@inline function mean(order: Order, room: usize, faces: u32, span: Span, folds: Array<BitCoder>, many: StaticArray<u32>, size: u32, v: usize, gap: usize, notes: Array<Answers>, forward: bool): bool {
    let low = span.low, high = span.high, wide = span.wide;
    let across = order.net.across;
    let bytes = <usize>faces << 4;
    // Per corner: the row there, the row across, and the corner to the left around the same vertex.
    let rows = room;
    let over = rows + bytes;
    let left = over + bytes;
    memory.fill(over, 0xff, bytes << 1);
    for (let c: u32 = 0; c < faces << 2; c++) {
        if ((c & 3) != 3) {
            set32(rows, c, get32(order.row, get32(order.net.vertex, c)));
        }
    }
    for (let c: u32 = 0; c < faces << 2; c++) {
        let o = (c & 3) == 3 ? NONE : get32(across, c);
        if (o != NONE) {
            set32(over, c, get32(rows, o));
            set32(left, previousCorner(c), nextCorner(o));
        }
    }
    // Four faces of three rows each, and one more that does not count.
    let near = left + bytes;
    let sums = near + (5 << 4);
    let stride = <usize>size << 2;
    if (order.rows > 0) {
        for (let k: usize = 0; k < stride; k += 4) {
            store<i32>(v + k + gap, settled(0, load<i32>(v + k), low, high, wide, forward));
        }
    }
    let out = v + stride;
    for (let p: u32 = 1; p < order.rows; p++) {
        let start = get32(order.corners, p);
        let c = start;
        let found: u32 = 0;
        // Two neighbouring faces share a row.
        let b = get32(rows, previousCorner(c));
        let e = get32(rows, nextCorner(c));
        while (true) {
            found += note(near, found, p, get32(over, c), b, e);
            c = get32(left, c);
            if (found == 4 || c == start || c == NONE) {
                break;
            }
            e = b;
            b = get32(rows, previousCorner(c));
        }
        if (c == NONE && found < 4) {
            c = swingRight(across, start);
            while (c != NONE && c != start && found < 4) {
                found += note(near, found, p, get32(over, c), get32(rows, previousCorner(c)), get32(rows, nextCorner(c)));
                c = swingRight(across, c);
            }
        }
        let used: i32 = 0;
        let s0: i32 = 0, s1: i32 = 0, s2: i32 = 0;
        if (size != 3) {
            memory.fill(sums, 0, stride);
        }
        if (found > 0) {
            let answers = many[found - 1];
            if (!forward && answers < found) {
                return false;
            }
            many[found - 1] = answers - found;
            let picked = forward ? pickFaces(near, found, size, v, out) : 0;
            for (let at = near, end = near + (<usize>found << 4); at < end; at += 16) {
                // All bits set if the face counts.
                let m: i32 = (forward ? (picked & 1) == 0 : folds[found - 1].next()) ? 0 : -1;
                if (forward && !Parallel.inPart()) {
                    notes[found - 1].push(m == 0);
                    picked >>= 1;
                }
                used -= m;
                let a = v + <usize>load<u32>(at) * stride;
                let x = v + <usize>load<u32>(at, 4) * stride;
                let y = v + <usize>load<u32>(at, 8) * stride;
                if (size == 3) {
                    s0 += (load<i32>(x) + load<i32>(y) - load<i32>(a)) & m;
                    s1 += (load<i32>(x, 4) + load<i32>(y, 4) - load<i32>(a, 4)) & m;
                    s2 += (load<i32>(x, 8) + load<i32>(y, 8) - load<i32>(a, 8)) & m;
                } else {
                    for (let k: usize = 0; k < stride; k += 4) {
                        store<i32>(sums + k, load<i32>(sums + k) + ((load<i32>(x + k) + load<i32>(y + k) - load<i32>(a + k)) & m));
                    }
                }
            }
        }
        if (used == 0) {
            for (let k: usize = 0; k < stride; k += 4) {
                store<i32>(out + k + gap, settled(load<i32>(out + k - stride), load<i32>(out + k), low, high, wide, forward));
            }
        } else if (size == 3) {
            store<i32>(out + gap, settled(shared(s0, used), load<i32>(out), low, high, wide, forward));
            store<i32>(out + gap, settled(shared(s1, used), load<i32>(out, 4), low, high, wide, forward), 4);
            store<i32>(out + gap, settled(shared(s2, used), load<i32>(out, 8), low, high, wide, forward), 8);
        } else {
            for (let k: usize = 0; k < stride; k += 4) {
                store<i32>(out + k + gap, settled(shared(load<i32>(sums + k), used), load<i32>(out + k), low, high, wide, forward));
            }
        }
        out += stride;
    }
    return true;
}

// sum / by for by from 1 to 4, rounded to 0, without a division.
@inline function shared(sum: i32, by: i32): i32 {
    if (by == 1) {
        return sum;
    }
    if (by == 3) {
        return <i32>((<i64>sum * 0x55555556) >> 32) - (sum >> 31);
    }
    let bits = by >> 1;
    return (sum + ((sum >> 31) & (by - 1))) >> bits;
}

// How many bytes the mean is worked out in.
export function roomForMean(faces: u32, size: u32): usize {
    return <usize>faces * 48 + (5 << 4) + (<usize>size << 2);
}

export function meanValues(order: Order, room: usize, faces: u32, span: Span, folds: Array<BitCoder>, many: StaticArray<u32>, size: u32, v: usize): bool {
    return size == 3
        ? mean(order, room, faces, span, folds, many, 3, v, 0, noLists, false)
        : mean(order, room, faces, span, folds, many, size, v, 0, noLists, false);
}

// Notes takes the answers for each number of faces.
export function meanSteps(order: Order, arena: Arena, faces: u32, span: Span, size: u32, v: usize, gap: usize, notes: Array<Answers>): void {
    mean(order, arena.take(roomForMean(faces, size)), faces, span, [], [0, 0, 0, 0], size, v, gap, notes, true);
}

// The largest whole number whose square is at most v.
@inline function root(v: u64): u64 {
    let r = <u64>sqrt<f64>(<f64>v);
    if (r > 0xffffffff) {
        r = 0xffffffff;
    }
    // v and its root were rounded, by less than one step.
    if (r * r > v) {
        r--;
    } else if (r < 0xffffffff && (r + 1) * (r + 1) <= v) {
        r++;
    }
    return r;
}

// Where vertices are, as whole numbers. They are f64 while that is exact for all that is done with them.
export class Places {
    small: bool = false;
    // Four numbers per vertex of net, the last one unused.
    at: usize = 0;

    constructor(public net: Net) {}
}

export const SMALL_PLACE: u32 = 1 << 17;
const SMALL_OTHER: i32 = 1 << 20;

export function isSmallSpan(span: Span): bool {
    return span.low > -SMALL_OTHER && span.high < SMALL_OTHER;
}

export function isSmallOctahedron(full: i32): bool {
    return full < SMALL_OTHER;
}

// Null if there is no memory for it. Others is what isSmall said for the values that lean on places.
export function placeVertices(order: Order, arena: Arena, values: usize, others: bool): Places? {
    let all: i32 = 0;
    for (let i: u32 = 0; i < <u32>(order.rows * 3); i++) {
        all |= get(values, i);
    }
    let places = new Places(order.net);
    places.small = others && <u32>all < SMALL_PLACE;
    let count = order.net.count;
    let bytes = <u64>count * (places.small ? 32 : 16);
    if (!arena.book(bytes)) {
        return null;
    }
    places.at = arena.take(<usize>bytes);
    fillPlaces(places, order, values);
    return places;
}

export function fillPlaces(places: Places, order: Order, values: usize): void {
    let at = places.at;
    let count = places.net.count;
    // Vertices without a row stay at 0.
    memory.fill(at, 0, <usize>count << (places.small ? 5 : 4));
    for (let v: u32 = 0; v < count; v++) {
        let r = get32(order.row, v);
        if (r < order.rows) {
            let from = values + <usize>(r * 12);
            if (places.small) {
                let to = at + (<usize>v << 5);
                store<f64>(to, <f64>load<i32>(from));
                store<f64>(to, <f64>load<i32>(from, 4), 8);
                store<f64>(to, <f64>load<i32>(from, 8), 16);
            } else {
                memory.copy(at + (<usize>v << 4), from, 12);
            }
        }
    }
}

// One attribute of texture coordinates. Sides are used up from their end.
export class Sheet {
    sides: usize = 0;
    left: i32 = 0;
    notes: Array<bool> = [];

    constructor(public span: Span, public values: usize) {}
}

// How the triangle at a row lies: the square of its base, how far along the base its tip is, and how high.
export const LIE: usize = 32;
const BATCH: u32 = 32;

export function findLies(order: Order, places: Places, from: u32, to: u32, lies: usize): void {
    let vertex = places.net.vertex;
    let at = places.at;
    for (let p = from; p < to; p++) {
        let c = get32(order.corners, p);
        let t = at + (<usize>get32(vertex, c) << 5);
        let q = at + (<usize>get32(vertex, nextCorner(c)) << 5);
        let r = at + (<usize>get32(vertex, previousCorner(c)) << 5);
        let qx = load<f64>(q), qy = load<f64>(q, 8), qz = load<f64>(q, 16);
        let ex = load<f64>(r) - qx, ey = load<f64>(r, 8) - qy, ez = load<f64>(r, 16) - qz;
        let wx = load<f64>(t) - qx, wy = load<f64>(t, 8) - qy, wz = load<f64>(t, 16) - qz;
        let long = ex * ex + ey * ey + ez * ez;
        let along = ex * wx + ey * wy + ez * wz;
        let lie = lies + <usize>(p - from) * LIE;
        if (long == 0) {
            store<i64>(lie, 0);
            continue;
        }
        let kx = wx - trunc<f64>(along * ex / long);
        let ky = wy - trunc<f64>(along * ey / long);
        let kz = wz - trunc<f64>(along * ez / long);
        let l = <i64>long;
        store<i64>(lie, l);
        store<i64>(lie, <i64>along, 8);
        store<i64>(lie, <i64>root(<u64>(kx * kx + ky * ky + kz * kz) * <u64>l), 16);
    }
}

@inline function unfoldRow(p: u32, a: u32, b: u32, lie: usize, sheet: Sheet, low: i32, high: i32, wide: i32, gap: usize, forward: bool): void {
    let v = sheet.values;
    let out = v + (<usize>p << 3);
    let x: i32 = 0;
    let y: i32 = 0;
    let known = false;
    if (a < p && b < p) {
        let from = load<u64>(v + (<usize>a << 3));
        x = <i32>from;
        y = <i32>(from >> 32);
        let to = load<u64>(v + (<usize>b << 3));
        let long = load<i64>(lie);
        known = from == to;
        if (!known && long != 0) {
            let au = <i64>x, av = <i64>y;
            let du = <i64><i32>to - au;
            let dv = (<i64>to >> 32) - av;
            let along = load<i64>(lie, 8);
            let up = load<i64>(lie, 16);
            // With too few sides left stays below 0.
            if (forward && !Parallel.inPart()) {
                // The side that comes closer.
                let far = <i64>load<i32>(out) - au, high = <i64>load<i32>(out, 4) - av;
                let turned = far * dv - high * du < 0;
                sheet.notes.push(turned);
                up = turned ? -up : up;
            } else {
                let side = --sheet.left;
                if (side >= 0 && load<u8>(sheet.sides + <usize>side) == 0) {
                    up = -up;
                }
            }
            x = <i32>((au * long + along * du + dv * up) / long);
            y = <i32>((av * long + along * dv - du * up) / long);
            known = true;
        }
    }
    if (!known && p > 0) {
        let from = v + (<usize>(a < p ? a : p - 1) << 3);
        x = load<i32>(from);
        y = load<i32>(from, 4);
    }
    store<i32>(out + gap, settled(x, load<i32>(out), low, high, wide, forward));
    store<i32>(out + gap, settled(y, load<i32>(out, 4), low, high, wide, forward), 4);
}

// Texture coordinates of one or two attributes, guessed from how each triangle lies in space. How it lies is
// the same for both, and a row of one does not wait for the other's.
@inline function unfoldRows(order: Order, lies: usize, s: Sheet, t: Sheet, both: bool, from: u32, to: u32, gap: usize, forward: bool): void {
    let named = order.net.vertex;
    let row = order.row;
    let sl = s.span.low, sh = s.span.high, sw = s.span.wide;
    let tl = t.span.low, th = t.span.high, tw = t.span.wide;
    let lie = lies;
    for (let p = from; p < to; p++) {
        let c = get32(order.corners, p);
        let a = get32(row, get32(named, nextCorner(c)));
        let b = get32(row, get32(named, previousCorner(c)));
        unfoldRow(p, a, b, lie, s, sl, sh, sw, gap, forward);
        if (both) {
            unfoldRow(p, a, b, lie, t, tl, th, tw, gap, forward);
        }
        lie += LIE;
    }
}

@inline function unfoldSmall(order: Order, places: Places, arena: Arena, s: Sheet, t: Sheet, both: bool, gap: usize, forward: bool): bool {
    let lies = arena.take(<usize>BATCH * LIE);
    for (let from: u32 = 0; from < order.rows; from += BATCH) {
        let to = min(from + BATCH, order.rows);
        // The slow part, where no row has to wait for another.
        findLies(order, places, from, to, lies);
        unfoldRows(order, lies, s, t, both, from, to, gap, forward);
    }
    return s.left >= 0 && (!both || t.left >= 0);
}

// The same for one attribute where all of lies is known.
export function unfoldKnown(order: Order, lies: usize, s: Sheet): bool {
    unfoldRows(order, lies, s, s, false, 0, order.rows, 0, false);
    return s.left >= 0;
}

export function unfoldTwo(order: Order, places: Places, arena: Arena, s: Sheet, t: Sheet): bool {
    return unfoldSmall(order, places, arena, s, t, true, 0, false);
}

function unfoldOne(order: Order, places: Places, arena: Arena, s: Sheet): bool {
    return unfoldSmall(order, places, arena, s, s, false, 0, false);
}

// Notes in the sheet which sides were taken. Places have to be small.
export function unfoldSteps(order: Order, places: Places, arena: Arena, s: Sheet, gap: usize): void {
    unfoldSmall(order, places, arena, s, s, false, gap, true);
}

@inline function size64(v: i64): i64 {
    return v < 0 ? -v : v;
}

// The same for numbers of any size. False where Draco sees an overflow.
function unfoldLarge(order: Order, places: Places, sheet: Sheet): bool {
    let vertex = places.net.vertex;
    let named = order.net.vertex;
    let row = order.row;
    let v = sheet.values;
    let low = sheet.span.low, high = sheet.span.high, wide = sheet.span.wide;
    for (let p: u32 = 0; p < order.rows; p++) {
        let c = get32(order.corners, p);
        let a = get32(row, get32(named, nextCorner(c)));
        let b = get32(row, get32(named, previousCorner(c)));
        let x: i32 = 0;
        let y: i32 = 0;
        let known = false;
        if (a < p && b < p) {
            let au = <i64>get(v, a << 1), av = <i64>get(v, (a << 1) + 1);
            let bu = <i64>get(v, b << 1), bv = <i64>get(v, (b << 1) + 1);
            if (au == bu && av == bv) {
                x = <i32>bu;
                y = <i32>bv;
                known = true;
            } else {
                let t = places.at + (<usize>get32(vertex, c) << 4);
                let q = places.at + (<usize>get32(vertex, nextCorner(c)) << 4);
                let r = places.at + (<usize>get32(vertex, previousCorner(c)) << 4);
                let qx = <i64>load<i32>(q), qy = <i64>load<i32>(q, 4), qz = <i64>load<i32>(q, 8);
                let ex = <i64>load<i32>(r) - qx, ey = <i64>load<i32>(r, 4) - qy, ez = <i64>load<i32>(r, 8) - qz;
                let long = ex * ex + ey * ey + ez * ez;
                if (long < 0) {
                    return false;
                }
                if (long != 0) {
                    let wx = <i64>load<i32>(t) - qx, wy = <i64>load<i32>(t, 4) - qy, wz = <i64>load<i32>(t, 8) - qz;
                    let along = ex * wx + ey * wy + ez * wz;
                    let du = bu - au;
                    let dv = bv - av;
                    let far = max(size64(au), size64(av));
                    let step = max(size64(du), size64(dv));
                    let side = max(max(size64(ex), size64(ey)), size64(ez));
                    if (far > i64.MAX_VALUE / long || size64(along) > i64.MAX_VALUE / step ||
                        size64(along) > i64.MAX_VALUE / side) {
                        return false;
                    }
                    let kx = wx - along * ex / long;
                    let ky = wy - along * ey / long;
                    let kz = wz - along * ez / long;
                    let up = <i64>root(<u64>(kx * kx + ky * ky + kz * kz) * <u64>long);
                    if (sheet.left == 0) {
                        return false;
                    }
                    if (load<u8>(sheet.sides + <usize>--sheet.left) == 0) {
                        up = -up;
                    }
                    x = <i32>((au * long + along * du + dv * up) / long);
                    y = <i32>((av * long + along * dv - du * up) / long);
                    known = true;
                }
            }
        }
        if (!known && p > 0) {
            let from = a < p ? a : p - 1;
            x = get(v, from << 1);
            y = get(v, (from << 1) + 1);
        }
        store<i32>(v + (<usize>p << 3), back(x, get(v, p << 1), low, high, wide));
        store<i32>(v + (<usize>p << 3), back(y, get(v, (p << 1) + 1), low, high, wide), 4);
    }
    return true;
}

export function unfoldValues(order: Order, places: Places, arena: Arena, sheet: Sheet): bool {
    return places.small ? unfoldOne(order, places, arena, sheet) : unfoldLarge(order, places, sheet);
}

// A direction on the folded square, seen from its middle, and the step from there. The guess is packed as
// two halves of a u64, as is the answer.
@inline function pack(x: i32, y: i32): u64 {
    return (<u64><u32>x) | (<u64><u32>y << 32);
}

// Which side of the square's middle x is on, where 0 goes by y.
@inline function sideOf(x: i32, y: i32): i32 {
    return select<i32>(y, x, x == 0) >> 31;
}

// Swaps the inside of the square's diamond with its corners.
@inline function turnedOver(x: i32, y: i32, half: i32): u64 {
    let sx = sideOf(x, y), sy = sideOf(y, x);
    let other = sx ^ sy;
    return pack(((half ^ sx) - sx) - ((other ^ y) - other), ((half ^ sy) - sy) - ((other ^ x) - other));
}

@inline function turnedStep(x: i32, y: i32, ds: i32, dt: i32, full: i32, half: i32): u64 {
    let outside = abs<i32>(x) + abs<i32>(y) > half;
    if (outside) {
        let a = turnedOver(x, y, half);
        x = <i32>a;
        y = <i32>(a >> 32);
    }
    // The step is for the quarter where both are negative. It is turned in place of the guess.
    let mx: i32 = x > 0 || (x == 0 && y < 0) ? -1 : 0;
    let my: i32 = y > 0 || (y == 0 && x > 0) ? -1 : 0;
    let swap = mx != my;
    let p = x + ((select<i32>(dt, ds, swap) ^ mx) - mx);
    let q = y + ((select<i32>(ds, dt, swap) ^ my) - my);
    p = select<i32>(p - full, select<i32>(p + full, p, p < -half), p > half);
    q = select<i32>(q - full, select<i32>(q + full, q, q < -half), q > half);
    if (outside) {
        return turnedOver(p, q, half);
    }
    return pack(p, q);
}

// The step that turnedStep takes to get from one direction to the other.
function stepBetween(x: i32, y: i32, p: i32, q: i32, full: i32, half: i32): u64 {
    if (abs<i32>(x) + abs<i32>(y) > half) {
        let a = turnedOver(x, y, half);
        x = <i32>a;
        y = <i32>(a >> 32);
        a = turnedOver(p, q, half);
        p = <i32>a;
        q = <i32>(a >> 32);
    }
    let mx: i32 = x > 0 || (x == 0 && y < 0) ? -1 : 0;
    let my: i32 = y > 0 || (y == 0 && x > 0) ? -1 : 0;
    let a = ((p - x) ^ mx) - mx;
    let b = ((q - y) ^ my) - my;
    a = a < 0 ? a + full : a;
    b = b < 0 ? b + full : b;
    return mx != my ? pack(b, a) : pack(a, b);
}

// How far a step goes, whichever way around.
function lengthOf(step: u64, full: i32): i32 {
    let a = <i32>step, b = <i32>(step >> 32);
    return min(a, full - a) + min(b, full - b);
}

export function followNormalSteps(full: i32, v: usize, rows: u32, gap: usize): void {
    let half = (full - 1) >> 1;
    let x = -half, y = -half;
    for (let p = v, end = v + (<usize>rows << 3); p < end; p += 8) {
        let a = load<i32>(p) - half, b = load<i32>(p, 4) - half;
        store<u64>(p + gap, stepBetween(x, y, a, b, full, half));
        x = a;
        y = b;
    }
}

// Normals, each from the one before.
export function followNormals(full: i32, v: usize, rows: u32): void {
    let half = (full - 1) >> 1;
    let was = pack(-half, -half);
    for (let p = v, end = v + (<usize>rows << 3); p < end; p += 8) {
        was = turnedStep(<i32>was, <i32>(was >> 32), load<i32>(p), load<i32>(p, 4), full, half);
        store<i32>(p, <i32>was + half);
        store<i32>(p, <i32>(was >> 32) + half, 4);
    }
}

@inline function add3(p: usize, x: f64, y: f64, z: f64): void {
    store<f64>(p, load<f64>(p) + x);
    store<f64>(p, load<f64>(p, 8) + y, 8);
    store<f64>(p, load<f64>(p, 16) + z, 16);
}

// The sum of the normals of the faces around each vertex, as long as the faces are large.
@inline function sum(places: Places, named: usize, faces: u32, out: usize, split: bool, low: u32, high: u32): void {
    let vertex = places.net.vertex;
    let at = places.at;
    let many = high - low;
    for (let f: u32 = 0; f < faces << 2; f += 4) {
        let a = get32(named, f), b = get32(named, f + 1), c = get32(named, f + 2);
        let hasA = !split || <u32>(a - low) < many;
        let hasB = !split || <u32>(b - low) < many;
        let hasC = !split || <u32>(c - low) < many;
        if (split && !hasA && !hasB && !hasC) {
            continue;
        }
        let p = at + (<usize>get32(vertex, f) << 5);
        let q = at + (<usize>get32(vertex, f + 1) << 5);
        let r = at + (<usize>get32(vertex, f + 2) << 5);
        let px = load<f64>(p), py = load<f64>(p, 8), pz = load<f64>(p, 16);
        let ex = load<f64>(q) - px, ey = load<f64>(q, 8) - py, ez = load<f64>(q, 16) - pz;
        let hx = load<f64>(r) - px, hy = load<f64>(r, 8) - py, hz = load<f64>(r, 16) - pz;
        let x = ey * hz - ez * hy;
        let y = ez * hx - ex * hz;
        let z = ex * hy - ey * hx;
        if (hasA) {
            add3(out + (<usize>a << 5), x, y, z);
        }
        if (hasB) {
            add3(out + (<usize>b << 5), x, y, z);
        }
        if (hasC) {
            add3(out + (<usize>c << 5), x, y, z);
        }
    }
}

function sumNormals(places: Places, named: usize, faces: u32, out: usize): void {
    sum(places, named, faces, out, false, 0, 0);
}

// Only for the vertices from low to high.
export function sumSomeNormals(places: Places, named: usize, faces: u32, out: usize, low: u32, high: u32): void {
    memory.fill(out + (<usize>low << 5), 0, <usize>(high - low) << 5);
    sum(places, named, faces, out, true, low, high);
}

@inline function add3Large(p: usize, x: i64, y: i64, z: i64): void {
    store<i64>(p, load<i64>(p) + x);
    store<i64>(p, load<i64>(p, 8) + y, 8);
    store<i64>(p, load<i64>(p, 16) + z, 16);
}

function sumNormalsLarge(places: Places, named: usize, faces: u32, out: usize): void {
    let vertex = places.net.vertex;
    let at = places.at;
    for (let f: u32 = 0; f < faces << 2; f += 4) {
        let p = at + (<usize>get32(vertex, f) << 4);
        let q = at + (<usize>get32(vertex, f + 1) << 4);
        let r = at + (<usize>get32(vertex, f + 2) << 4);
        let px = <i64>load<i32>(p), py = <i64>load<i32>(p, 4), pz = <i64>load<i32>(p, 8);
        let ex = <i64>load<i32>(q) - px, ey = <i64>load<i32>(q, 4) - py, ez = <i64>load<i32>(q, 8) - pz;
        let hx = <i64>load<i32>(r) - px, hy = <i64>load<i32>(r, 4) - py, hz = <i64>load<i32>(r, 8) - pz;
        let x = ey * hz - ez * hy;
        let y = ez * hx - ex * hz;
        let z = ex * hy - ey * hx;
        add3Large(out + (<usize>get32(named, f) << 5), x, y, z);
        add3Large(out + (<usize>get32(named, f + 1) << 5), x, y, z);
        add3Large(out + (<usize>get32(named, f + 2) << 5), x, y, z);
    }
}

const NORMAL_LIMIT: i32 = 1 << 29;

// The direction on the square of a guess given by its first two coordinates and the side of the third.
@inline function leaning(a: i32, b: i32, down: bool, flip: bool, half: i32): u64 {
    let e = half - abs<i32>(a) - abs<i32>(b);
    e = select<i32>(-e, e, down != flip);
    a = select<i32>(-a, a, flip);
    b = select<i32>(-b, b, flip);
    // On the square from its middle: b and e, or the outer triangles if a is negative.
    let x = b;
    let y = e;
    if (a < 0) {
        x = half - abs<i32>(e);
        y = half - abs<i32>(b);
        x = select<i32>(-x, x, b < 0);
        y = select<i32>(-y, y, e < 0);
    }
    // Points on the rim have two names, and one of them is kept.
    let rimX = abs<i32>(x) == half;
    let rimY = abs<i32>(y) == half;
    if (rimX || rimY) {
        if (rimX && rimY) {
            x = half;
            y = half;
        } else if ((x ^ y) < 0) {
            x = select<i32>(-x, x, rimY);
            y = select<i32>(-y, y, rimX);
        }
    }
    return pack(x, y);
}

@inline function stepNormal(p: usize, a: i32, b: i32, down: bool, flip: bool, full: i32, half: i32): void {
    let guess = leaning(a, b, down, flip, half);
    let was = turnedStep(<i32>guess, <i32>(guess >> 32), load<i32>(p), load<i32>(p, 4), full, half);
    store<i32>(p, <i32>was + half);
    store<i32>(p, <i32>(was >> 32) + half, 4);
}

// The step from the better one of a guess and its opposite, and whether that is the opposite.
function leanStep(p: usize, a: i32, b: i32, down: bool, full: i32, half: i32, gap: usize): bool {
    let x = load<i32>(p) - half, y = load<i32>(p, 4) - half;
    let guess = leaning(a, b, down, false, half);
    let step = stepBetween(<i32>guess, <i32>(guess >> 32), x, y, full, half);
    guess = leaning(a, b, down, true, half);
    let other = stepBetween(<i32>guess, <i32>(guess >> 32), x, y, full, half);
    let flip = lengthOf(other, full) < lengthOf(step, full);
    store<u64>(p + gap, flip ? other : step);
    return flip;
}

// Normals, each guessed from the faces around it.
@inline function lean(order: Order, sums: usize, full: i32, flips: BitCoder, turned: usize, v: usize, from: u32, to: u32, gap: usize, notes: Answers, forward: bool): void {
    let named = order.net.vertex;
    let half = (full - 1) >> 1;
    let scale = <f64>half;
    for (let p = from; p < to; p++) {
        let s = sums + (<usize>get32(named, get32(order.corners, p)) << 5);
        let x = load<f64>(s), y = load<f64>(s, 8), z = load<f64>(s, 16);
        let sum = abs<f64>(x) + abs<f64>(y) + abs<f64>(z);
        if (sum > <f64>NORMAL_LIMIT) {
            let q = trunc<f64>(sum / <f64>NORMAL_LIMIT);
            x = trunc<f64>(x / q);
            y = trunc<f64>(y / q);
            z = trunc<f64>(z / q);
            sum = abs<f64>(x) + abs<f64>(y) + abs<f64>(z);
        }
        if (sum == 0) {
            x = 1;
            sum = 1;
        }
        let a = <i32>(x * scale / sum);
        let b = <i32>(y * scale / sum);
        if (forward && !Parallel.inPart()) {
            notes.push(leanStep(v + (<usize>p << 3), a, b, z < 0, full, half, gap));
        } else {
            stepNormal(v + (<usize>p << 3), a, b, z < 0, Parallel.inPart() ? load<u8>(turned + <usize>p) != 0 : flips.next(), full, half);
        }
    }
}

const noAnswers = new Answers();
const noBits = new BitCoder();

function leanSmall(order: Order, sums: usize, full: i32, flips: BitCoder, v: usize): void {
    lean(order, sums, full, flips, 0, v, 0, order.rows, 0, noAnswers, false);
}

// Some rows, where turned says for each whether it takes the opposite of its guess.
export function leanSome(order: Order, sums: usize, full: i32, turned: usize, v: usize, from: u32, to: u32): void {
    lean(order, sums, full, noBits, turned, v, from, to, 0, noAnswers, false);
}

// Places have to be small.
export function leanSteps(order: Order, places: Places, arena: Arena, faces: u32, full: i32, v: usize, gap: usize, notes: Answers): void {
    let sums = arena.filled(<usize>order.net.count << 5, 0);
    sumNormals(places, order.net.vertex, faces, sums);
    lean(order, sums, full, noBits, 0, v, 0, order.rows, gap, notes, true);
}

function leanLarge(order: Order, sums: usize, full: i32, flips: BitCoder, v: usize): void {
    let named = order.net.vertex;
    let half = (full - 1) >> 1;
    for (let p: u32 = 0; p < order.rows; p++) {
        let s = sums + (<usize>get32(named, get32(order.corners, p)) << 5);
        let x = load<i64>(s), y = load<i64>(s, 8), z = load<i64>(s, 16);
        let sum = size64(x) + size64(y) + size64(z);
        if (sum > NORMAL_LIMIT) {
            let q = sum >> 29;
            x /= q;
            y /= q;
            z /= q;
            sum = size64(x) + size64(y) + size64(z);
        }
        let a = half;
        let b: i32 = 0;
        if (sum > 0) {
            a = <i32>(x * half / sum);
            b = <i32>(y * half / sum);
        }
        stepNormal(v + (<usize>p << 3), a, b, z < 0, flips.next(), full, half);
    }
}

export function leanNormals(order: Order, places: Places, arena: Arena, faces: u32, full: i32, flips: BitCoder, v: usize): bool {
    let bytes = <u64>order.net.count * 32;
    if (!arena.book(bytes)) {
        return false;
    }
    let sums = arena.filled(<usize>bytes, 0);
    if (places.small) {
        sumNormals(places, order.net.vertex, faces, sums);
        leanSmall(order, sums, full, flips, v);
    } else {
        sumNormalsLarge(places, order.net.vertex, faces, sums);
        leanLarge(order, sums, full, flips, v);
    }
    return true;
}

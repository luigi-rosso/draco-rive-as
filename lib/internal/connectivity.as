/// @internal

// Edgebreaker connectivity, seams, and the orders that values were written in. Corners are numbered four to a
// face with the last one unused, a layout from blood-3d-formats by Needle Tools.

import { Parallel } from "rive/parallel";

import { BitCoder, Run, readRuns, takeSymbols } from "./entropy";
import { Arena, NONE, Reader, bitsAt, get32, set32 } from "./memory";
import { Outcome, Step, runSteps } from "./steps";

@inline export function nextCorner(c: u32): u32 {
    return select<u32>(c - 2, c + 1, (c & 3) == 2);
}

@inline export function previousCorner(c: u32): u32 {
    return select<u32>(c + 2, c - 1, (c & 3) == 0);
}

@inline export function swingRight(across: usize, c: u32): u32 {
    let o = get32(across, previousCorner(c));
    return o == NONE ? NONE : previousCorner(o);
}

@inline export function swingLeft(across: usize, c: u32): u32 {
    let o = get32(across, nextCorner(c));
    return o == NONE ? NONE : nextCorner(o);
}

@inline function setFace(vertex: usize, a: u32, b: u32, c: u32): void {
    store<u32>(vertex, a);
    store<u32>(vertex, b, 4);
    store<u32>(vertex, c, 8);
}

// Bits of rim: the vertex lies on an open edge, and that edge is a seam.
const OPEN: u32 = 1;
const TORN: u32 = 2;

// Faces and how they hang together. A layer with seams has numbers of its own for the vertices along them.
export class Net {
    // Per corner: its vertex, and the corner across the edge that faces it.
    vertex: usize = 0;
    across: usize = 0;
    // Per vertex.
    rim: usize = 0;
    count: u32 = 0;
}

export class Surface {
    faces: u32 = 0;
    net: Net = new Net();
    // Per vertex: the corner where going around it starts, or NONE for a number without a vertex.
    first: usize = 0;
    // Per attribute layer: the net it is on, which is the base net without seams.
    layers: Array<Net> = [];
    torn: Array<Net> = [];
    // Per point: a corner that has it.
    points: u32 = 0;
    pointCorners: usize = 0;
    // Room for that many of them, and per vertex its point.
    room: u32 = 0;
    named: usize = 0;
}

// What a split takes with its place in every list.
const SPLIT_BYTES: u64 = 64;

class Split {
    constructor(
        // Steps of the decoder: where the split shows up and where its other part goes on.
        public at: u32,
        public to: u32,
        public right: bool) {}
}

// What the steps are read from: bits, or a list per valence that is used up from its end.
class Steps {
    count: u32 = 0;
    limit: u32 = 0;
    start: usize = 0;
    end: usize = 0;
    codes: usize = 0;
    // Six pairs of where a list begins and what is left of it.
    lists: usize = 0;
    splits: Array<Split> = [];
}

// Open edges that wait for their other part, and vertices that turned out to be others.
class Loose {
    active: usize = 0;
    activeCount: u32 = 0;
    lost: usize = 0;
    lostCount: u32 = 0;
    // Corners that were renamed when vertices merged.
    renamed: u32 = 0;
    // Once there were many renames: which vertex a number stands for.
    real: usize = 0;
}

// Renames per step before merging takes the longer way that no file can make slow.
const RENAMES: u32 = 4;

@inline function renameLeft(net: Net, k: u32, to: u32): u32 {
    let n: u32 = 0;
    while (k != NONE) {
        set32(net.vertex, k, to);
        k = swingLeft(net.across, k);
        n++;
    }
    return n;
}

@inline function renameRight(net: Net, k: u32, to: u32): u32 {
    let n: u32 = 0;
    while (k != NONE) {
        set32(net.vertex, k, to);
        k = swingRight(net.across, k);
        n++;
    }
    return n;
}

// Whether there are fewer corners to the right of one than to the left of another.
function isRightShorter(across: usize, left: u32, right: u32): bool {
    while (true) {
        left = swingLeft(across, left);
        if (left == NONE) {
            return false;
        }
        right = swingRight(across, right);
        if (right == NONE) {
            return true;
        }
    }
}

function countUp(arena: Arena, count: u32): usize {
    let list = arena.take(<usize>count << 2);
    for (let i: u32 = 0; i < count; i++) {
        set32(list, i, i);
    }
    return list;
}

function renameAll(vertex: usize, corners: u32, to: usize): void {
    for (let c: u32 = 0; c < corners; c += 4) {
        for (let k: u32 = 0; k < 3; k++) {
            set32(vertex, c + k, get32(to, get32(vertex, c + k)));
        }
    }
}

// Lets a vertex go by the number of its twin from now on. A false answer means the file needs too much memory.
function passOn(net: Net, first: usize, loose: Loose, arena: Arena, limit: u32, v: u32, twin: u32): bool {
    if (loose.real == 0) {
        if (!arena.book(<u64>limit * 9)) {
            return false;
        }
        loose.real = countUp(arena, limit);
    }
    set32(loose.lost, loose.lostCount++, get32(loose.real, twin));
    set32(loose.real, twin, get32(loose.real, v));
    set32(first, twin, get32(first, v));
    store<u8>(net.rim + <usize>twin, load<u8>(net.rim + <usize>v));
    return true;
}

// Gives the vertices that go by the number of another their own back.
function restoreNumbers(net: Net, first: usize, arena: Arena, steps: u32, limit: u32, real: usize): void {
    let bytes = <usize>limit << 2;
    let was = arena.take(bytes);
    memory.copy(was, first, bytes);
    let rim = arena.take(limit);
    memory.copy(rim, net.rim, limit);
    memory.fill(first, 0xff, bytes);
    for (let v: u32 = 0; v < limit; v++) {
        if (get32(was, v) != NONE) {
            set32(first, get32(real, v), get32(was, v));
            store<u8>(net.rim + <usize>get32(real, v), load<u8>(rim + <usize>v));
        }
    }
    renameAll(net.vertex, steps << 2, real);
}

// Edgebreaker's cases as its bits spell them.
export const C: u32 = 0;
export const S: u32 = 1;
export const L: u32 = 3;
export const R: u32 = 5;
export const E: u32 = 7;

// Makes a face per step. Answers how many vertices there are, or -1 for a damaged file. The steps come from bits, or
// from lists by valence. With notes it reads bits and notes what the lists would be.
@inline function grow(s: Steps, arena: Arena, net: Net, first: usize, loose: Loose, valence: usize, notes: Array<Array<u32>>, byValence: bool, noting: bool): i32 {
    let vertex = net.vertex;
    let across = net.across;
    let rim = net.rim;
    let steps = s.count;
    let limit = s.limit;
    let active = loose.active;
    let activeCount: u32 = 0;
    let count: u32 = 0;
    let renamed: u32 = 0;
    let context: u32 = 6;
    let lists = s.lists;
    let bit: u32 = 0;
    let bits = <u32>(s.end - s.start) << 3;
    let word: u64 = 0;
    let ready: u32 = 0;

    // Where split holes go on, by step, with the edge each goes on from.
    let splits = s.splits;
    let splitAt = 0;
    let nextSplit: u32 = splits.length > 0 ? splits[0].at : NONE;
    let later = new StaticArray<u32>(splits.length);
    let edges = new StaticArray<u32>(splits.length);
    for (let i = 0; i < later.length; i++) {
        later[i] = splits[i].to;
        edges[i] = NONE;
    }
    later.sort((a, b) => <i32>(a > b) - <i32>(a < b));
    let soon = 0;

    // The active edge always faces the first corner of the last face, whose vertices these are.
    let v0: u32 = 0;
    let v1: u32 = 0;
    let v2: u32 = 0;
    let top: u32 = NONE;
    let p = vertex;
    for (let step: u32 = 0; step < steps; step++) {
        let c = step << 2;
        let kind: u32 = E;
        if (byValence) {
            if (context < 6) {
                let list = lists + (<usize>context << 3);
                let left = load<u32>(list, 4);
                if (left == load<u32>(list)) {
                    return -1;
                }
                left--;
                store<u32>(list, left, 4);
                let code = get32(s.codes, left);
                if (code > 4) {
                    return -1;
                }
                kind = select<u32>(0, (code << 1) - 1, code == 0);
            }
        } else {
            if (bit >= bits) {
                return -1;
            }
            if (ready < 3) {
                word = bitsAt(s.start, s.end, bit);
                ready = 57;
            }
            // C takes one bit, the others three.
            kind = select<u32>(<u32>word & 7, 0, (<u32>word & 1) != 0);
            let used: u32 = select<u32>(3, 1, kind != 0);
            word >>= <u64>used;
            ready -= used;
            bit += used;
            if (noting && context < 6) {
                notes[context].push((kind + 1) >> 1);
            }
        }
        if (kind == C) {
            if (top == NONE) {
                return -1;
            }
            let x = v1;
            let b = nextCorner(get32(first, x));
            if (top == b || get32(across, top) != NONE || get32(across, b) != NONE) {
                return -1;
            }
            store<u32>(across + (<usize>top << 2), c + 1);
            set32(across, c + 1, top);
            set32(across, b, c + 2);
            set32(across, c + 2, b);
            let q = get32(vertex, nextCorner(b));
            if (x == v2 || x == q) {
                return -1;
            }
            setFace(p, x, q, v2);
            set32(first, v2, c + 2);
            store<u8>(rim + <usize>x, 0);
            v0 = x;
            v1 = q;
        } else if (kind == R || kind == L) {
            if (top == NONE || get32(across, top) != NONE || count >= limit) {
                return -1;
            }
            let v = v2;
            let w = v1;
            if (kind == R) {
                set32(across, c + 2, top);
                set32(across, top, c + 2);
                setFace(p, v, w, count);
                set32(first, count, c + 2);
                set32(first, v, c);
                v0 = v;
                v2 = count;
            } else {
                set32(across, c + 1, top);
                set32(across, top, c + 1);
                setFace(p, w, count, v);
                set32(first, count, c + 1);
                set32(first, v, c + 2);
                v0 = w;
                v1 = count;
            }
            count++;
        } else if (kind == S) {
            let b = top;
            let a: u32 = NONE;
            while (soon < later.length && later[soon] < step) {
                soon++;
            }
            if (soon < later.length && later[soon] == step) {
                a = edges[soon];
            }
            if (a == NONE) {
                if (activeCount == 0) {
                    return -1;
                }
                a = get32(active, --activeCount);
            }
            if (b == NONE || a == b || get32(across, a) != NONE || get32(across, b) != NONE) {
                return -1;
            }
            set32(across, a, c + 2);
            set32(across, c + 2, a);
            set32(across, b, c + 1);
            set32(across, c + 1, b);
            let to = get32(vertex, previousCorner(a));
            let q = get32(vertex, previousCorner(b));
            setFace(p, to, get32(vertex, nextCorner(a)), q);
            set32(first, q, c + 2);
            // Two vertices were the same one all along.
            let k = nextCorner(b);
            let twin = get32(vertex, k);
            if (byValence || noting) {
                set32(valence, to, get32(valence, to) + get32(valence, twin));
            }
            if (twin == to || get32(first, twin) == NONE) {
                return -1;
            }
            set32(first, to, get32(first, twin));
            let gone = twin;
            if (renamed > <u32>(steps * RENAMES) && isRightShorter(across, k, c)) {
                if (!passOn(net, first, loose, arena, limit, to, twin)) {
                    return -1;
                }
                if (byValence || noting) {
                    set32(valence, twin, get32(valence, to));
                }
                renameRight(net, c, twin);
                gone = to;
            } else {
                renamed += renameLeft(net, k, to);
                set32(loose.lost, loose.lostCount++, loose.real == 0 ? twin : get32(loose.real, twin));
            }
            set32(first, gone, NONE);
            v0 = load<u32>(p);
            v1 = load<u32>(p, 4);
            v2 = load<u32>(p, 8);
        } else {
            if (<u32>(count + 3) > limit) {
                return -1;
            }
            v0 = count;
            v1 = count + 1;
            v2 = count + 2;
            setFace(p, v0, v1, v2);
            set32(first, v0, c);
            set32(first, v1, c + 1);
            set32(first, v2, c + 2);
            count += 3;
            if (top != NONE) {
                set32(active, activeCount++, top);
            }
        }
        top = c;
        p += 16;
        if (byValence || noting) {
            set32(valence, v0, get32(valence, v0) + (kind == E ? 2 : <u32>(kind >= L)));
            set32(valence, v2, get32(valence, v2) + (kind >= R ? 2 : 1));
            let has = get32(valence, v1) + (kind == E || kind == L ? 2 : 1);
            set32(valence, v1, has);
            context = has < 2 ? 0 : has > 7 ? 5 : has - 2;
        }
        if (step >= nextSplit && kind >= L) {
            if (step > nextSplit) {
                return -1;
            }
            while (splitAt < splits.length && splits[splitAt].at == step) {
                let split = splits[splitAt++];
                let low = 0;
                let high = later.length;
                while (low < high) {
                    let mid = (low + high) >> 1;
                    if (later[mid] < split.to) {
                        low = mid + 1;
                    } else {
                        high = mid;
                    }
                }
                edges[low] = split.right ? c + 1 : c + 2;
            }
            nextSplit = splitAt < splits.length ? splits[splitAt].at : NONE;
        }
    }
    if (top != NONE) {
        set32(active, activeCount++, top);
    }
    loose.activeCount = activeCount;
    loose.renamed = renamed;
    if (loose.real != 0) {
        restoreNumbers(net, first, arena, steps, limit, loose.real);
    }
    return <i32>count;
}

function growByBits(s: Steps, arena: Arena, net: Net, first: usize, loose: Loose): i32 {
    return grow(s, arena, net, first, loose, 0, [], false, false);
}

function growByValence(s: Steps, arena: Arena, net: Net, first: usize, loose: Loose, valence: usize): i32 {
    return grow(s, arena, net, first, loose, valence, [], true, false);
}

function growWithNotes(s: Steps, arena: Arena, net: Net, first: usize, loose: Loose, valence: usize, notes: Array<Array<u32>>): i32 {
    return grow(s, arena, net, first, loose, valence, notes, false, true);
}

// The faces that close what the steps left open.
function closeHoles(net: Net, first: usize, loose: Loose, inside: BitCoder, made: u32, faces: u32): bool {
    let vertex = net.vertex;
    let across = net.across;
    while (loose.activeCount > 0) {
        let a = get32(loose.active, --loose.activeCount);
        if (!inside.next()) {
            continue;
        }
        if (made >= faces) {
            return false;
        }
        let v = get32(vertex, nextCorner(a));
        if (get32(first, v) == NONE) {
            return false;
        }
        let b = nextCorner(get32(first, v));
        let x = get32(vertex, nextCorner(b));
        if (get32(first, x) == NONE) {
            return false;
        }
        let e = nextCorner(get32(first, x));
        if (a == b || a == e || b == e || get32(across, a) != NONE || get32(across, b) != NONE ||
            get32(across, e) != NONE) {
            return false;
        }
        let c = made << 2;
        let y = get32(vertex, nextCorner(e));
        if (y != get32(vertex, previousCorner(a))) {
            return false;
        }
        set32(across, c, a);
        set32(across, a, c);
        set32(across, c + 1, b);
        set32(across, b, c + 1);
        set32(across, c + 2, e);
        set32(across, e, c + 2);
        setFace(vertex + (<usize>c << 2), x, y, v);
        store<u8>(net.rim + <usize>x, 0);
        store<u8>(net.rim + <usize>y, 0);
        store<u8>(net.rim + <usize>v, 0);
        made++;
    }
    return made == faces;
}

// Moves the last vertices into the gaps that merged ones left. Answers how many there are then, or NONE for a file that
// needs too much memory.
function fillGaps(net: Net, first: usize, loose: Loose, arena: Arena, faces: u32, count: u32): u32 {
    let renamed = loose.renamed;
    // Once there were many renames: which vertex a number will stand for.
    let from: usize = 0;
    let all = count;
    for (let i: u32 = 0; i < loose.lostCount; i++) {
        let gap = get32(loose.lost, i);
        while (count > 0 && get32(first, count - 1) == NONE) {
            count--;
        }
        if (count == 0 || <u32>(count - 1) < gap) {
            continue;
        }
        count--;
        let v = count;
        let start = get32(first, v);
        if (from == 0 && renamed > <u32>(faces * RENAMES)) {
            if (!arena.book(<u64>all * 8)) {
                return NONE;
            }
            from = countUp(arena, all);
        }
        if (from != 0) {
            set32(from, gap, get32(from, v));
        } else {
            let k = start;
            do {
                set32(net.vertex, k, gap);
                k = swingLeft(net.across, k);
                renamed++;
            } while (k != NONE && k != start);
            if (k == NONE) {
                renamed += renameRight(net, swingRight(net.across, start), gap);
            }
        }
        set32(first, gap, start);
        set32(first, v, NONE);
        store<u8>(net.rim + <usize>gap, load<u8>(net.rim + <usize>v));
    }
    if (from != 0) {
        let to = arena.take(<usize>all << 2);
        for (let v: u32 = 0; v < count; v++) {
            set32(to, get32(from, v), v);
        }
        renameAll(net.vertex, faces << 2, to);
    }
    return count;
}

// Every edge with a face on both sides, once.
export function innerEdges(across: usize, faces: u32, out: usize): u32 {
    let n: u32 = 0;
    for (let c: u32 = 0; c < faces << 2; c += 4) {
        for (let k: u32 = 0; k < 3; k++) {
            set32(out, n, c + k);
            // NONE + 1 is 0.
            n += <u32>(<u32>(get32(across, c + k) + 1) > <u32>(c + k + 1));
        }
    }
    return n;
}

// Those of the edges that are seams.
function tornEdges(coder: BitCoder, edges: usize, count: u32, out: usize): u32 {
    let n: u32 = 0;
    let state = coder.state;
    let at = coder.at;
    let low = coder.low;
    let chance = coder.chance;
    for (let i: u32 = 0; i < count; i++) {
        if (state < 4096 && at > low) {
            at--;
            state = (state << 8) | <u32>load<u8>(at);
        }
        let part = (state >> 8) * chance;
        let rest = state & 255;
        if (rest < chance) {
            state = part + rest;
            set32(out, n++, get32(edges, i));
        } else {
            state = state - part - chance;
        }
    }
    return n;
}

// The surface cut open along seams. What is not at a seam keeps its number, new ones follow.
function tear(net: Net, base: Net, first: usize, faces: u32, seams: usize, seamCount: u32): bool {
    let bytes = <usize>faces << 4;
    let across = net.across;
    memory.copy(across, base.across, bytes);
    let vertex = net.vertex;
    memory.copy(vertex, base.vertex, bytes);
    let rim = net.rim;
    memory.copy(rim, base.rim, base.count);
    let count = base.count;
    for (let i: u32 = 0; i < seamCount; i++) {
        let c = get32(seams, i);
        set32(across, get32(base.across, c), NONE);
        set32(across, c, NONE);
    }
    for (let i: u32 = 0; i < seamCount << 1; i++) {
        let seam = get32(seams, i >> 1);
        let v = get32(base.vertex, (i & 1) == 0 ? nextCorner(seam) : previousCorner(seam));
        if ((<u32>load<u8>(rim + <usize>v) & TORN) != 0) {
            continue;
        }
        store<u8>(rim + <usize>v, <u8>(OPEN | TORN));
        let from = get32(first, v);
        if (from == NONE) {
            return false;
        }
        let start = from;
        while (true) {
            let k = swingLeft(across, start);
            if (k == NONE) {
                break;
            }
            if (k == from) {
                return false;
            }
            start = k;
        }
        let id = v;
        let k = swingRight(base.across, start);
        while (k != NONE && k != start) {
            if (get32(across, nextCorner(k)) == NONE) {
                if (count >= <u32>(base.count + (seamCount << 1))) {
                    return false;
                }
                id = count++;
                store<u8>(rim + <usize>id, <u8>OPEN);
            }
            set32(vertex, k, id);
            k = swingRight(base.across, k);
        }
    }
    net.count = count;
    return true;
}

// An empty net with memory for a tear along up to seamCount seams, or null if there is none left.
function roomToTear(arena: Arena, base: Net, faces: u32, seamCount: u32): Net? {
    let rim = <u64>base.count + (<u64>seamCount << 1);
    if (!arena.book(<u64>faces * 32 + rim)) {
        return null;
    }
    let net = new Net();
    net.across = arena.take(<usize>faces << 4);
    net.vertex = arena.take(<usize>faces << 4);
    net.rim = arena.take(<usize>rim);
    return net;
}

// Finds the seams of a layer and cuts along them.
class Cut extends Step {
    private seams: usize;

    constructor(
        private coder: BitCoder,
        private surface: Surface,
        public net: Net,
        arena: Arena,
        private edges: usize,
        private edgeCount: u32) {
        super();
        this.seams = arena.take(<usize>edgeCount << 2);
    }

    override work(piece: u32): Outcome {
        let seamCount = tornEdges(this.coder, this.edges, this.edgeCount, this.seams);
        return tear(this.net, this.surface.net, this.surface.first, this.surface.faces, this.seams, seamCount)
            ? Outcome.Done : Outcome.Damaged;
    }
}

// Every layer with seams on a core of its own. False for a damaged file or one that takes too much memory.
function cutLayers(surface: Surface, arena: Arena, coders: Array<BitCoder>, edges: usize, edgeCount: u32, parts: i32): bool {
    let steps: Array<Step> = [];
    for (let i = 0; i < coders.length; i++) {
        let net = roomToTear(arena, surface.net, surface.faces, edgeCount);
        if (net == null || !arena.book(<u64>edgeCount * 4)) {
            return false;
        }
        surface.layers.push(net);
        surface.torn.push(net);
        steps.push(new Cut(coders[i], surface, net, arena, edges, edgeCount));
    }
    return runSteps(steps, parts);
}

// Reads the surface of an Edgebreaker mesh. Null for a damaged file. For steps in bits, notes takes what they would
// be as six lists by valence.
export function readSurface(r: Reader, arena: Arena, maxFaces: u32, parts: i32, notes: Array<Array<u32>>? = null): Surface? {
    let kind = r.u8();
    let named = r.varint();
    let faces = r.varint();
    let layerCount = r.u8();
    let steps = r.varint();
    let splitSymbols = r.varint();
    if (r.bad || (kind != 0 && kind != 2) || faces > maxFaces || faces > <u32>(0x7fffffff / 16) ||
        <u64>faces > <u64>r.data.byteLength << 15 || <u64>named > <u64>faces * 3 || steps > faces ||
        <u64>faces > <u64>steps + steps / 3 || splitSymbols > steps ||
        <u64>named * (<u64>named - 1) / 2 < <u64>faces * 3 / 2) {
        return null;
    }
    let s = new Steps();
    s.count = steps;
    s.limit = named + splitSymbols;

    let events = r.varint();
    if (r.bad || events > faces || events > <u32>r.left() || !arena.book(<u64>events * SPLIT_BYTES)) {
        return null;
    }
    let last: u32 = 0;
    for (let i: u32 = 0; i < events; i++) {
        last += r.varint();
        let less = r.varint();
        if (r.bad || less > last || last >= steps) {
            return null;
        }
        // The encoder counted steps from the other end.
        s.splits.push(new Split(steps - 1 - last, steps - 1 - (last - less), false));
    }
    let sides = r.skip((<usize>events + 7) >> 3);
    if (r.bad) {
        return null;
    }
    for (let i: u32 = 0; i < events; i++) {
        s.splits[i].right = ((<u32>load<u8>(sides + <usize>(i >> 3)) >> (i & 7)) & 1) != 0;
    }
    s.splits.reverse();

    if (kind == 0) {
        let size = r.varint();
        s.start = r.skip(size);
        s.end = r.at;
        if (r.bad || <u64>steps > <u64>size << 3) {
            return null;
        }
    }
    let inside = new BitCoder();
    inside.open(r);
    let seamCoders: Array<BitCoder> = [];
    for (let i: u32 = 0; i < layerCount; i++) {
        let coder = new BitCoder();
        coder.open(r);
        seamCoders.push(coder);
    }
    // Two words per corner, the indices, and what a vertex, a step and the seams take.
    if (r.bad || !arena.book(<u64>faces * (32 + 12 + 12) + <u64>s.limit * 13 + (layerCount > 0 ? <u64>faces * 18 : 0))) {
        return null;
    }

    if (kind == 2) {
        // The lists have one entry for each step but the first.
        s.codes = arena.take(<usize>steps << 2);
        s.lists = arena.take(6 << 3);
        let runs: Array<Run> = [];
        let sum: u32 = 0;
        for (let i: u32 = 0; i < 6; i++) {
            let n = r.varint();
            if (r.bad || n > <u32>(steps - sum)) {
                return null;
            }
            takeSymbols(r, arena, runs, 1, false, s.codes + (<usize>sum << 2), n);
            if (r.bad) {
                return null;
            }
            set32(s.lists, i << 1, sum);
            sum += n;
            set32(s.lists, (i << 1) + 1, sum);
        }
        readRuns(r, arena, runs);
        if (r.bad) {
            return null;
        }
    }

    let surface = new Surface();
    surface.faces = faces;
    let net = surface.net;
    let bytes = <usize>faces << 4;
    net.vertex = arena.take(bytes);
    net.across = arena.filled(bytes, 0xff);
    net.rim = arena.filled(s.limit, <u8>OPEN);
    let first = arena.filled(<usize>s.limit << 2, 0xff);
    surface.first = first;
    let loose = new Loose();
    loose.active = arena.take((<usize>steps + 1) << 2);
    loose.lost = arena.take(<usize>steps << 2);
    let count = kind == 2
        ? growByValence(s, arena, net, first, loose, arena.filled(<usize>s.limit << 2, 0))
        : notes == null ? growByBits(s, arena, net, first, loose)
        : growWithNotes(s, arena, net, first, loose, arena.filled(<usize>s.limit << 2, 0), notes);
    if (count < 0 || !closeHoles(net, first, loose, inside, steps, faces)) {
        return null;
    }
    net.count = layerCount == 0 ? fillGaps(net, first, loose, arena, faces, <u32>count) : <u32>count;
    if (net.count == NONE) {
        return null;
    }

    if (layerCount > 0) {
        let edges = arena.take((<usize>faces * 3 + 1) << 2);
        let edgeCount = innerEdges(net.across, faces, edges);
        if (parts > 1 && seamCoders.length > 1) {
            return cutLayers(surface, arena, seamCoders, edges, edgeCount, parts) ? surface : null;
        }
        let seams = arena.take(<usize>edgeCount << 2);
        for (let i: u32 = 0; i < layerCount; i++) {
            let seamCount = tornEdges(seamCoders[i], edges, edgeCount, seams);
            if (seamCount == 0) {
                surface.layers.push(net);
                continue;
            }
            let torn = roomToTear(arena, net, faces, seamCount);
            if (torn == null || !tear(torn, net, first, faces, seams, seamCount)) {
                return null;
            }
            surface.layers.push(torn);
            surface.torn.push(torn);
        }
    }
    return surface;
}

// The first corner after c where a layer has another value, c if there is none, NONE for a damaged file.
function firstChange(surface: Surface, c: u32): u32 {
    let torn = surface.torn;
    for (let i = 0; i < torn.length; i++) {
        let vertex = torn[i].vertex;
        let was = get32(vertex, c);
        let k = swingRight(surface.net.across, c);
        while (k != c) {
            if (k == NONE) {
                return NONE;
            }
            if (get32(vertex, k) != was) {
                return k;
            }
            k = swingRight(surface.net.across, k);
        }
    }
    return c;
}

// Memory for namePoints. False if there is none left.
export function roomForPoints(surface: Surface, arena: Arena): bool {
    let count = surface.net.count;
    if (surface.layers.length == 0) {
        surface.room = count;
        surface.pointCorners = surface.first;
        return true;
    }
    let room = surface.torn.length == 0 ? count : surface.faces * 3;
    if (!arena.book(<u64>room * 4 + <u64>count * 4)) {
        return false;
    }
    surface.room = room;
    surface.pointCorners = arena.take(<usize>room << 2);
    surface.named = arena.filled(<usize>count << 2, 0xff);
    return true;
}

// Names the points of all faces. Around a vertex a new one starts where any layer has a new value.
export function nameAll(surface: Surface, indices: usize): bool {
    let net = surface.net;
    let vertex = net.vertex;
    let across = net.across;
    let faces = surface.faces;
    let torn = surface.torn;
    let first = surface.first;
    if (surface.layers.length == 0) {
        for (let v: u32 = 0; v < net.count; v++) {
            if (get32(first, v) == NONE) {
                return false;
            }
        }
        surface.points = net.count;
        for (let f: u32 = 0; f < faces; f++) {
            memory.copy(indices + <usize>(f * 12), vertex + (<usize>f << 4), 12);
        }
        return true;
    }
    let room = surface.room;
    let corners = surface.pointCorners;
    let point = surface.named;
    let n: u32 = 0;
    for (let v: u32 = 0; v < net.count; v++) {
        let c = get32(first, v);
        if (c == NONE) {
            continue;
        }
        let seam: u32 = 0;
        for (let i = 0; i < torn.length; i++) {
            seam |= <u32>load<u8>(torn[i].rim + <usize>v) & TORN;
        }
        if (n >= room) {
            return false;
        }
        if (seam == 0) {
            set32(point, v, n);
            set32(corners, n++, c);
            continue;
        }
        if (load<u8>(net.rim + <usize>v) == 0) {
            c = firstChange(surface, c);
            if (c == NONE) {
                return false;
            }
        }
        set32(indices, c - (c >> 2), n);
        set32(corners, n++, c);
        let last = c;
        let k = swingRight(across, c);
        while (k != NONE && k != c) {
            for (let i = 0; i < torn.length; i++) {
                if (get32(torn[i].vertex, k) != get32(torn[i].vertex, last)) {
                    if (n >= room) {
                        return false;
                    }
                    set32(corners, n++, k);
                    break;
                }
            }
            set32(indices, k - (k >> 2), n - 1);
            last = k;
            k = swingRight(across, k);
        }
    }
    for (let f: u32 = 0; f < faces; f++) {
        let from = vertex + (<usize>f << 4);
        let to = indices + <usize>(f * 12);
        for (let k: usize = 0; k < 12; k += 4) {
            let p = get32(point, load<u32>(from + k));
            if (p != NONE) {
                store<u32>(to + k, p);
            }
        }
    }
    surface.points = n;
    return true;
}

export function namePoints(surface: Surface, arena: Arena, indices: usize): bool {
    return roomForPoints(surface, arena) && nameAll(surface, indices);
}

// The corner that each row of values was written for, and the row that each vertex has.
export class Order {
    rows: u32 = 0;
    corners: usize = 0;
    row: usize = 0;
    // Per point: its row.
    pointRows: usize = 0;
    // How many rows are there for other cores to go on with.
    made: u32 = 0;
    // What the walk works in: which faces are done, and its stacks.
    done: usize = 0;
    pool: usize = 0;

    constructor(public net: Net, public close: bool) {}
}

// So many rows wait before other cores hear of them.
const TELL: u32 = 1024;

// Vertices without a row are NEW or NONE.
const NEW: u32 = 0xfffffffe;

@inline function isDone(done: usize, c: u32): bool {
    return c == NONE ? true : load<u8>(done + <usize>(c >> 2)) != 0;
}

// Depth first. NEW stands for vertices inside the surface. Answers how many rows there are, or NONE.
function deepOrder(order: Order, faces: u32): u32 {
    let net = order.net;
    let row = order.row;
    let out = order.corners;
    let done = order.done;
    let stack = order.pool;
    let told: u32 = 0;
    let vertex = net.vertex;
    let across = net.across;
    let n: u32 = 0;
    let depth: u32 = 0;
    for (let face: u32 = 0; face < faces; face++) {
        if (load<u8>(done + <usize>face) != 0) {
            continue;
        }
        let c = face << 2;
        for (let k = c + 1; k < <u32>(c + 3); k++) {
            let v = get32(vertex, k);
            if (get32(row, v) >= NEW) {
                set32(row, v, n);
                set32(out, n++, k);
            }
        }
        while (true) {
            if (Parallel.inPart() && <u32>(n - told) >= TELL) {
                told = n;
                atomic.store<u32>(changetype<usize>(order) + offsetof<Order>("made"), n);
            }
            store<u8>(done + <usize>(c >> 2), 1);
            let v = get32(vertex, c);
            let right = get32(across, nextCorner(c));
            let r = get32(row, v);
            if (r >= NEW) {
                set32(row, v, n);
                set32(out, n++, c);
                if (r == NEW) {
                    if (right == NONE) {
                        return NONE;
                    }
                    c = right;
                    continue;
                }
            }
            let left = get32(across, previousCorner(c));
            if (!isDone(done, right)) {
                if (!isDone(done, left)) {
                    set32(stack, depth++, left);
                }
                c = right;
                continue;
            }
            if (!isDone(done, left)) {
                c = left;
                continue;
            }
            c = NONE;
            while (depth > 0) {
                let k = get32(stack, --depth);
                if (load<u8>(done + <usize>(k >> 2)) == 0) {
                    c = k;
                    break;
                }
            }
            if (c == NONE) {
                break;
            }
        }
    }
    return n;
}

// How many known neighbours a corner's vertex lacks. Marks it as seen.
@inline function farness(vertex: usize, row: usize, c: u32): u32 {
    let v = get32(vertex, c);
    let r = get32(row, v);
    if (r < NEW) {
        return 0;
    }
    set32(row, v, NONE);
    return r == NEW ? 2 : 1;
}

// The order with the most known neighbours for each vertex. NEW stands for vertices not seen yet, NONE for
// seen ones. The three stacks are lists through pool, pairs of a corner and the entry below.
function closeOrder(order: Order, faces: u32): u32 {
    let net = order.net;
    let row = order.row;
    let out = order.corners;
    let done = order.done;
    let heads = order.pool;
    let pool = heads + 16;
    memory.fill(heads, 0xff, 12);
    let vertex = net.vertex;
    let across = net.across;
    let used: u32 = 0;
    let n: u32 = 0;
    for (let face: u32 = 0; face < faces; face++) {
        if (load<u8>(done + <usize>face) != 0) {
            continue;
        }
        let c = face << 2;
        for (let i: u32 = 0; i < 3; i++) {
            let k = i == 2 ? c : c + i + 1;
            let v = get32(vertex, k);
            if (get32(row, v) >= NEW) {
                set32(row, v, n);
                set32(out, n++, k);
            }
        }
        let best: u32 = 0;
        while (true) {
            while (true) {
                store<u8>(done + <usize>(c >> 2), 1);
                let v = get32(vertex, c);
                if (get32(row, v) >= NEW) {
                    set32(row, v, n);
                    set32(out, n++, c);
                }
                let right = get32(across, nextCorner(c));
                let left = get32(across, previousCorner(c));
                let noRight = isDone(done, right);
                if (!isDone(done, left)) {
                    let far = farness(vertex, row, left);
                    if (noRight && far <= best) {
                        c = left;
                        continue;
                    }
                    set32(pool, used, left);
                    set32(pool, used + 1, get32(heads, far));
                    set32(heads, far, used);
                    used += 2;
                    best = min(best, far);
                }
                if (!noRight) {
                    let far = farness(vertex, row, right);
                    if (far <= best) {
                        c = right;
                        continue;
                    }
                    set32(pool, used, right);
                    set32(pool, used + 1, get32(heads, far));
                    set32(heads, far, used);
                    used += 2;
                    best = min(best, far);
                }
                break;
            }
            c = NONE;
            while (best < 3) {
                let head = get32(heads, best);
                if (head == NONE) {
                    best++;
                    continue;
                }
                set32(heads, best, get32(pool, head + 1));
                let k = get32(pool, head);
                if (load<u8>(done + <usize>(k >> 2)) == 0) {
                    c = k;
                    break;
                }
            }
            if (c == NONE) {
                break;
            }
        }
    }
    return n;
}

// Memory for an order, and for the rows of up to that many points. False if there is none left.
export function roomForOrder(order: Order, arena: Arena, faces: u32, points: u32): bool {
    let count = order.net.count;
    if (!arena.book(<u64>count * 8 + <u64>faces * (order.close ? 17 : 5) + <u64>points * 4)) {
        return false;
    }
    order.row = arena.take(<usize>count << 2);
    order.corners = arena.take(<usize>count << 2);
    order.done = arena.filled(faces, 0);
    order.pool = arena.take(order.close ? (<usize>faces << 4) + 16 : (<usize>faces + count + 1) << 2);
    order.pointRows = arena.take(<usize>points << 2);
    return true;
}

// Answers how many rows an order has, or NONE for a damaged file.
export function walk(order: Order, faces: u32): u32 {
    let net = order.net;
    let count = net.count;
    for (let v: u32 = 0; v < count; v++) {
        set32(order.row, v, order.close || load<u8>(net.rim + <usize>v) == 0 ? NEW : NONE);
    }
    return order.close ? closeOrder(order, faces) : deepOrder(order, faces);
}

// Finds which row each point has. False for a damaged file.
export function findPointRows(order: Order, surface: Surface): bool {
    for (let i: u32 = 0; i < surface.points; i++) {
        let r = get32(order.row, get32(order.net.vertex, get32(surface.pointCorners, i)));
        if (r >= order.rows) {
            return false;
        }
        set32(order.pointRows, i, r);
    }
    return true;
}

// Finds the order of a net's values. False for a damaged file.
export function findOrder(order: Order, surface: Surface, arena: Arena): bool {
    if (!roomForOrder(order, arena, surface.faces, surface.points)) {
        return false;
    }
    order.rows = walk(order, surface.faces);
    return order.rows != NONE && findPointRows(order, surface);
}

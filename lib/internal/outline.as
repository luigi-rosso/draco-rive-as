/// @internal

// Finds the surface that triangles make and writes how it hangs together. Follows the encoder of
// blood-3d-formats by Needle Tools, with seams added. Corners are numbered as in connectivity.

import { C, E, L, Net, R, S, Surface, innerEdges, nextCorner, previousCorner, readSurface, swingLeft, swingRight } from "./connectivity";
import { Arena, NONE, Reader, get32, sameWords, set32 } from "./memory";
import { Answers, Writer, putSymbols } from "./writer";

// A number for each different row of words among those that indices name.
function weld(arena: Arena, words: usize, size: u32, points: u32, indices: usize, count: u32, out: usize): u32 {
    let slots: u32 = 16;
    while (slots < points << 1) {
        slots <<= 1;
    }
    let table = arena.filled(<usize>slots << 2, 0xff);
    let names = arena.filled(<usize>points << 2, 0xff);
    let row = <usize>size << 2;
    let made: u32 = 0;
    let firsts = arena.take(<usize>points << 2);
    for (let i: u32 = 0; i < count; i++) {
        let point = get32(indices, i);
        let name = get32(names, point);
        if (name == NONE) {
            let p = words + <usize>point * row;
            let hash: u64 = 0x9e3779b97f4a7c15;
            for (let k: u32 = 0; k < size; k++) {
                hash = (hash ^ get32(p, k)) * 0xd6e8feb86659fd93;
                hash ^= hash >> 32;
            }
            let slot = <u32>hash & (slots - 1);
            while (true) {
                name = get32(table, slot);
                if (name == NONE) {
                    name = made++;
                    set32(table, slot, name);
                    set32(firsts, name, point);
                    break;
                }
                if (sameWords(p, words + <usize>get32(firsts, name) * row, size)) {
                    break;
                }
                slot = (slot + 1) & (slots - 1);
            }
            set32(names, point, name);
        }
        set32(out, i, name);
    }
    return made;
}

// Joins faces along the edges that they share. An edge has two faces at most, and further ones stay apart.
function join(arena: Arena, net: Net, faces: u32): void {
    let vertex = net.vertex;
    let first = arena.filled((<usize>net.count + 1) << 2, 0);
    for (let c: u32 = 0; c < faces << 2; c++) {
        if ((c & 3) != 3) {
            let v = get32(vertex, c) + 1;
            set32(first, v, get32(first, v) + 1);
        }
    }
    for (let v: u32 = 0; v < net.count; v++) {
        set32(first, v + 1, get32(first, v + 1) + get32(first, v));
    }
    // Edges that still wait for another face, at the vertex they leave: the corner that faces each.
    let open = arena.take(<usize>(faces * 3) << 2);
    let used = arena.filled(<usize>net.count << 2, 0);
    for (let c: u32 = 0; c < faces << 2; c++) {
        if ((c & 3) == 3) {
            continue;
        }
        let from = get32(vertex, nextCorner(c));
        let to = get32(vertex, previousCorner(c));
        let list = open + (<usize>get32(first, to) << 2);
        let n = get32(used, to);
        let k: u32 = 0;
        for (; k < n; k++) {
            let o = get32(list, k);
            // Two sides of one sheet have all three corners in common and stay apart.
            if (get32(vertex, previousCorner(o)) == from && get32(vertex, o) != get32(vertex, c)) {
                set32(net.across, c, o);
                set32(net.across, o, c);
                set32(list, k, get32(list, n - 1));
                set32(used, to, n - 1);
                break;
            }
        }
        if (k == n) {
            let m = get32(used, from);
            set32(open, get32(first, from) + m, c);
            set32(used, from, m + 1);
        }
    }
}

function cut(across: usize, c: u32): void {
    let o = get32(across, c);
    set32(across, c, NONE);
    if (o != NONE) {
        set32(across, o, NONE);
    }
}

// Cuts edges until going around a vertex never meets the same neighbour twice.
function cutFolds(arena: Arena, net: Net, faces: u32): void {
    let vertex = net.vertex;
    let across = net.across;
    let seen = arena.filled(<usize>faces << 2, 0);
    // Per vertex: whose neighbour it was last, and the corner that faces the edge there.
    let metBy = arena.filled(<usize>net.count << 2, 0);
    let metAt = arena.take(<usize>net.count << 2);
    let turn: u32 = 0;
    let changed = true;
    while (changed) {
        changed = false;
        for (let c: u32 = 0; c < faces << 2; c++) {
            if ((c & 3) == 3 || load<u8>(seen + <usize>c) != 0) {
                continue;
            }
            let start = c;
            while (true) {
                let k = swingLeft(across, start);
                if (k == NONE || k == c || load<u8>(seen + <usize>k) != 0) {
                    break;
                }
                start = k;
            }
            turn++;
            let k = start;
            do {
                store<u8>(seen + <usize>k, 1);
                let edge = previousCorner(k);
                let v = get32(vertex, nextCorner(k));
                if (get32(metBy, v) == turn && get32(across, edge) != get32(metAt, v)) {
                    cut(across, edge);
                    cut(across, get32(metAt, v));
                    changed = true;
                    break;
                }
                v = get32(vertex, edge);
                set32(metBy, v, turn);
                set32(metAt, v, nextCorner(k));
                k = swingRight(across, k);
            } while (k != NONE && k != start);
        }
    }
}

// Gives each fan of faces around a vertex a vertex of its own.
function partFans(arena: Arena, net: Net, faces: u32): void {
    let vertex = net.vertex;
    let across = net.across;
    let taken = arena.filled(net.count, 0);
    let seen = arena.filled(<usize>faces << 2, 0);
    for (let c: u32 = 0; c < faces << 2; c++) {
        if ((c & 3) == 3 || load<u8>(seen + <usize>c) != 0) {
            continue;
        }
        let v = get32(vertex, c);
        if (load<u8>(taken + <usize>v) == 0) {
            store<u8>(taken + <usize>v, 1);
        } else {
            v = net.count++;
        }
        let k = c;
        do {
            store<u8>(seen + <usize>k, 1);
            set32(vertex, k, v);
            k = swingLeft(across, k);
        } while (k != NONE && k != c);
        if (k == NONE) {
            k = swingRight(across, c);
            while (k != NONE) {
                store<u8>(seen + <usize>k, 1);
                set32(vertex, k, v);
                k = swingRight(across, k);
            }
        }
    }
}

class SplitNote {
    constructor(public at: u32, public to: u32, public right: bool) {}
}

// Takes faces off one by one, each next to the last. A decoder puts them back in the opposite order.
class Walk {
    symbols: usize;
    count: u32 = 0;
    // The corner that each face was entered at, and the first corners of closed parts.
    corners: usize;
    starts: Array<u32> = [];
    inside: Answers = new Answers();
    splits: Array<SplitNote> = [];
    splitSymbols: u32 = 0;

    private across: usize;
    private vertex: usize;
    private been: usize;
    private known: usize;
    // Per vertex: the hole that it is at the rim of.
    private hole: usize;
    private holesDone: Array<bool> = [];

    constructor(arena: Arena, private net: Net, private faces: u32) {
        this.across = net.across;
        this.vertex = net.vertex;
        this.symbols = arena.take(faces);
        this.corners = arena.take(<usize>faces << 2);
        this.been = arena.filled(faces, 0);
        this.known = arena.filled(net.count, 0);
        this.hole = arena.filled(<usize>net.count << 2, 0xff);
        this.findHoles();
        this.run(arena);
    }

    // The corner facing the next open edge around the hole.
    private along(c: u32): u32 {
        let k = nextCorner(c);
        while (get32(this.across, k) != NONE) {
            k = nextCorner(get32(this.across, k));
        }
        return k;
    }

    private findHoles(): void {
        for (let c: u32 = 0; c < this.faces << 2; c++) {
            if ((c & 3) == 3 || get32(this.across, c) != NONE) {
                continue;
            }
            let k = c;
            let v = get32(this.vertex, nextCorner(k));
            if (get32(this.hole, v) != NONE) {
                continue;
            }
            let id = <u32>this.holesDone.push(false) - 1;
            while (get32(this.hole, v) == NONE) {
                set32(this.hole, v, id);
                k = this.along(k);
                v = get32(this.vertex, nextCorner(k));
            }
        }
    }

    // Marks what is around the hole at start as known.
    private roundHole(start: u32, first: bool): void {
        let c = previousCorner(start);
        while (get32(this.across, c) != NONE) {
            c = nextCorner(get32(this.across, c));
        }
        let v = get32(this.vertex, start);
        if (first) {
            store<u8>(this.known + <usize>v, 1);
        }
        this.holesDone[get32(this.hole, v)] = true;
        let k = get32(this.vertex, previousCorner(c));
        while (k != v) {
            store<u8>(this.known + <usize>k, 1);
            c = this.along(c);
            k = get32(this.vertex, previousCorner(c));
        }
    }

    @inline private isBeen(c: u32): bool {
        return c == NONE ? true : load<u8>(this.been + <usize>(c >> 2)) != 0;
    }

    @inline private note(symbol: u32): void {
        store<u8>(this.symbols + <usize>this.count - 1, <u8>symbol);
    }

    private run(arena: Arena): void {
        let across = this.across;
        let stack = arena.take((<usize>this.faces + 1) << 2);
        let splitAt = arena.filled(<usize>this.faces << 2, 0xff);
        for (let face: u32 = 0; face < this.faces; face++) {
            if (load<u8>(this.been + <usize>face) != 0) {
                continue;
            }
            let start = face << 2;
            let open = false;
            for (let i = 0; i < 3 && !open; i++) {
                if (get32(across, start) == NONE) {
                    open = true;
                } else if (get32(this.hole, get32(this.vertex, start)) != NONE) {
                    let k = start;
                    while (k != NONE) {
                        start = k;
                        k = swingRight(across, k);
                    }
                    start = previousCorner(start);
                    open = true;
                } else {
                    start = nextCorner(start);
                }
            }
            this.inside.push(!open);
            if (open) {
                this.roundHole(nextCorner(start), true);
            } else {
                for (let k: u32 = 0; k < 3; k++) {
                    store<u8>(this.known + <usize>get32(this.vertex, (face << 2) + k), 1);
                }
                store<u8>(this.been + <usize>face, 1);
                this.starts.push(nextCorner(start));
                start = get32(across, nextCorner(start));
                if (this.isBeen(start)) {
                    continue;
                }
            }
            set32(stack, 0, start);
            this.follow(stack, splitAt);
        }
    }

    private follow(stack: usize, splitAt: usize): void {
        let across = this.across;
        let depth: u32 = 1;
        while (depth > 0) {
            let c = get32(stack, depth - 1);
            if (this.isBeen(c)) {
                depth--;
                continue;
            }
            while (true) {
                let id = this.count++;
                store<u8>(this.been + <usize>(c >> 2), 1);
                set32(this.corners, id, c);
                let v = get32(this.vertex, c);
                let hole = get32(this.hole, v);
                let right = get32(across, nextCorner(c));
                if (load<u8>(this.known + <usize>v) == 0) {
                    store<u8>(this.known + <usize>v, 1);
                    if (hole == NONE) {
                        this.note(C);
                        c = right;
                        continue;
                    }
                }
                let left = get32(across, previousCorner(c));
                let noRight = this.isBeen(right);
                let noLeft = this.isBeen(left);
                if (noRight && right != NONE && get32(splitAt, right >> 2) != NONE) {
                    this.splits.push(new SplitNote(id, get32(splitAt, right >> 2), true));
                }
                if (noLeft && left != NONE && get32(splitAt, left >> 2) != NONE) {
                    this.splits.push(new SplitNote(id, get32(splitAt, left >> 2), false));
                }
                if (noRight && noLeft) {
                    this.note(E);
                    depth--;
                    break;
                }
                if (noRight) {
                    this.note(R);
                    c = left;
                    continue;
                }
                if (noLeft) {
                    this.note(L);
                    c = right;
                    continue;
                }
                this.note(S);
                this.splitSymbols++;
                if (hole != NONE && !this.holesDone[hole]) {
                    this.roundHole(c, false);
                }
                set32(splitAt, c >> 2, id);
                set32(stack, depth - 1, left);
                set32(stack, depth++, right);
                break;
            }
        }
    }
}

// A surface as a decoder will see it, and the point that was given for each of its corners.
export class Outline {
    faces: u32 = 0;
    surface: Surface = new Surface();
    points: usize = 0;
    private walk: Walk;
    private vertices: u32;
    private edges: usize = 0;
    private edgeCount: u32 = 0;
    // The steps by the valence of the vertex that each is about, and whether they take less space this way.
    private lists: Writer = new Writer();
    private isListed: bool = false;

    // Words are what makes two points the same place, size of them for each point.
    constructor(private arena: Arena, words: usize, size: u32, points: u32, indices: usize, count: u32) {
        let names = arena.take(<usize>count << 2);
        let net = new Net();
        net.count = weld(arena, words, size, points, indices, count, names);
        let bytes = <usize>(count / 3) << 4;
        net.vertex = arena.take(bytes);
        net.across = arena.filled(bytes, 0xff);
        let given = arena.take(bytes);
        let faces: u32 = 0;
        for (let i: u32 = 0; i < count; i += 3) {
            let a = get32(names, i), b = get32(names, i + 1), c = get32(names, i + 2);
            if (a != b && b != c && a != c) {
                for (let k: u32 = 0; k < 3; k++) {
                    set32(net.vertex, (faces << 2) + k, get32(names, i + k));
                    set32(given, (faces << 2) + k, get32(indices, i + k));
                }
                faces++;
            }
        }
        this.faces = faces;
        if (faces > 0) {
            join(arena, net, faces);
            cutFolds(arena, net, faces);
            partFans(arena, net, faces);
        }
        let walk = new Walk(arena, net, faces);
        this.walk = walk;
        // Fans that lost all their faces to welding have no vertex.
        this.vertices = this.countVertices(net);
        this.points = arena.take(bytes);
        for (let face: u32 = 0; face < faces; face++) {
            let c = face < walk.count ? get32(walk.corners, walk.count - 1 - face) : walk.starts[face - walk.count];
            let to = face << 2;
            set32(this.points, to, get32(given, c));
            set32(this.points, to + 1, get32(given, nextCorner(c)));
            set32(this.points, to + 2, get32(given, previousCorner(c)));
        }
        if (faces > 0) {
            let notes: Array<Array<u32>> = [[], [], [], [], [], []];
            this.surface = this.readBack([], notes);
            this.writeLists(notes);
            this.edges = arena.take((<usize>faces * 3 + 1) << 2);
            this.edgeCount = innerEdges(this.surface.net.across, faces, this.edges);
        }
    }

    private countVertices(net: Net): u32 {
        let used = this.arena.filled(net.count, 0);
        let n: u32 = 0;
        for (let c: u32 = 0; c < this.faces << 2; c++) {
            if ((c & 3) != 3) {
                let p = used + <usize>get32(net.vertex, c);
                n += load<u8>(p) ^ 1;
                store<u8>(p, 1);
            }
        }
        return n;
    }

    private writeLists(notes: Array<Array<u32>>): void {
        for (let i = 0; i < 6; i++) {
            // A decoder uses the lists up from their ends.
            let list = notes[i].reverse();
            this.lists.varint(<u32>list.length);
            putSymbols(this.lists, this.arena, list.dataStart, list.length, 1);
        }
        this.isListed = <u32>this.lists.size < (this.countBits() + 7) >> 3;
    }

    private countBits(): u32 {
        let bits: u32 = 0;
        for (let i: u32 = 0; i < this.walk.count; i++) {
            bits += load<u8>(this.walk.symbols + <usize>i) == 0 ? 1 : 3;
        }
        return bits;
    }

    private readBack(seams: Array<Answers>, notes: Array<Array<u32>>? = null): Surface {
        let w = new Writer();
        this.write(w, seams);
        return readSurface(new Reader(w.finish()), this.arena, this.faces, 1, notes)!;
    }

    // For every inner edge, whether the words on its two sides differ. Null if none do.
    findSeams(words: usize, size: u32): Answers? {
        let answers = new Answers();
        let across = this.surface.net.across;
        let any = false;
        for (let i: u32 = 0; i < this.edgeCount; i++) {
            let c = get32(this.edges, i);
            let o = get32(across, c);
            let seam = this.differ(words, size, nextCorner(c), previousCorner(o)) ||
                this.differ(words, size, previousCorner(c), nextCorner(o));
            answers.push(seam);
            any = any || seam;
        }
        return any ? answers : null;
    }

    private differ(words: usize, size: u32, a: u32, b: u32): bool {
        let row = <usize>size << 2;
        let p = get32(this.points, a), q = get32(this.points, b);
        return p != q && !sameWords(words + <usize>p * row, words + <usize>q * row, size);
    }

    // Cuts the surface along seams, a layer for each.
    addLayers(seams: Array<Answers>): void {
        if (seams.length > 0) {
            this.surface = this.readBack(seams);
        }
    }

    write(w: Writer, seams: Array<Answers>): void {
        let walk = this.walk;
        let count = walk.count;
        w.u8(this.isListed ? 2 : 0);
        w.varint(this.vertices);
        w.varint(this.faces);
        w.u8(<u32>seams.length);
        w.varint(count);
        w.varint(walk.splitSymbols);
        w.varint(<u32>walk.splits.length);
        let last: u32 = 0;
        for (let i = 0; i < walk.splits.length; i++) {
            let split = walk.splits[i];
            w.varint(split.at - last);
            w.varint(split.at - split.to);
            last = split.at;
        }
        for (let i = 0; i < walk.splits.length; i++) {
            w.bits(<u32>walk.splits[i].right, 1);
        }
        w.endBits();
        if (!this.isListed) {
            w.varint((this.countBits() + 7) >> 3);
            for (let i = <i32>count - 1; i >= 0; i--) {
                let symbol = <u32>load<u8>(walk.symbols + <usize>i);
                w.bits(symbol, symbol == 0 ? 1 : 3);
            }
            w.endBits();
        }
        walk.inside.write(w, this.arena);
        for (let i = 0; i < seams.length; i++) {
            seams[i].write(w, this.arena);
        }
        if (this.isListed) {
            w.add(this.lists);
        }
    }
}

/// @internal

// Raw memory helpers, the scratch arena and the input reader.

export const NONE: u32 = 0xffffffff;

@inline export function get32(p: usize, i: u32): u32 {
    return load<u32>(p + (<usize>i << 2));
}

@inline export function set32(p: usize, i: u32, v: u32): void {
    store<u32>(p + (<usize>i << 2), v);
}

// Whether the first size words at p and q are the same.
@inline export function sameWords(p: usize, q: usize, size: u32): bool {
    for (let i: u32 = 0; i < size; i++) {
        if (get32(p, i) != get32(q, i)) {
            return false;
        }
    }
    return true;
}

const BLOCK: usize = 1 << 18;

// Bump allocated scratch. Pointers hold until reset, and only within the frame that took them.
export class Arena {
    private blocks: Array<ArrayBuffer> = [];
    private at: usize = 0;
    private end: usize = 0;
    private used: u64 = 0;
    private booked: u64 = 0;
    private budget: u64 = 0;

    // Keeps one block that fits all of what the last run used.
    reset(budget: u64): void {
        if (this.blocks.length > 1) {
            this.blocks = [new ArrayBuffer(<i32>this.used)];
        }
        if (this.blocks.length == 1) {
            this.open(this.blocks[0]);
        }
        this.used = 0;
        this.booked = 0;
        this.budget = budget;
    }

    private open(block: ArrayBuffer): void {
        this.at = (changetype<usize>(block) + 15) & ~15;
        this.end = changetype<usize>(block) + <usize>block.byteLength;
    }

    // Counts bytes against the budget. A false answer means the file asks for too much.
    book(bytes: u64): bool {
        this.booked += bytes;
        return this.booked <= this.budget;
    }

    // Memory with anything in it.
    take(bytes: usize): usize {
        let size = (bytes + 15) & ~15;
        this.used += size + 16;
        if (size > this.end - this.at || this.at > this.end) {
            let block = new ArrayBuffer(<i32>(max<usize>(size, BLOCK) + 16));
            this.blocks.push(block);
            this.open(block);
        }
        let p = this.at;
        this.at = p + size;
        return p;
    }

    filled(bytes: usize, value: u8): usize {
        let p = this.take(bytes);
        memory.fill(p, value, bytes);
        return p;
    }
}

// Reads little endian values. Past the end everything is 0 and bad stays set.
export class Reader {
    at: usize;
    end: usize;
    bad: bool = false;

    constructor(public data: ArrayBuffer) {
        this.at = changetype<usize>(data);
        this.end = this.at + <usize>data.byteLength;
    }

    @inline left(): usize {
        return this.end - this.at;
    }

    // Steps over bytes and answers where they start.
    skip(bytes: usize): usize {
        if (bytes > this.end - this.at) {
            this.bad = true;
            return this.at;
        }
        let p = this.at;
        this.at = p + bytes;
        return p;
    }

    u8(): u32 {
        if (this.at >= this.end) {
            this.bad = true;
            return 0;
        }
        return load<u8>(this.at++);
    }

    u16(): u32 {
        let p = this.skip(2);
        return this.bad ? 0 : load<u16>(p);
    }

    u32(): u32 {
        let p = this.skip(4);
        return this.bad ? 0 : load<u32>(p);
    }

    f32(): f32 {
        return reinterpret<f32>(this.u32());
    }

    varint(): u32 {
        let v: u32 = 0;
        for (let shift: u32 = 0; shift < 35; shift += 7) {
            let b = this.u8();
            v |= (b & 127) << shift;
            if (b < 128) {
                return v;
            }
        }
        this.bad = true;
        return 0;
    }
}

function lastBytes(p: usize, end: usize): u64 {
    let v: u64 = 0;
    for (let shift: u64 = 0; p < end; p++) {
        v |= <u64>load<u8>(p) << shift;
        shift += 8;
    }
    return v;
}

// At least 57 bits from a bit on, counted from start. Past the end they are 0.
@inline export function bitsAt(start: usize, end: usize, bit: u32): u64 {
    let p = start + <usize>(bit >> 3);
    let v = <usize>(p + 8) <= end ? load<u64>(p) : lastBytes(p, end);
    return v >> <u64>(bit & 7);
}

// An unsigned symbol as the signed number it stands for.
@inline export function zigzag(x: u32): i32 {
    return <i32>((x >> 1) ^ (0 - (x & 1)));
}

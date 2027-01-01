// Names and values that an encoder kept beside the geometry.

import { Arena, Reader } from "./internal/memory";
import { Writer } from "./internal/writer";

/// One named value. Draco stores bytes and not what they are, so read it the way it was written.
export class DracoMetadataEntry {
    constructor(
        public name: string,
        /// The value's bytes, little endian.
        public data: Uint8Array) {}

    /// An entry with text.
    static ofText(name: string, text: string): DracoMetadataEntry {
        return new DracoMetadataEntry(name, Uint8Array.wrap(String.UTF8.encode(text)));
    }

    /// The value as text.
    get text(): string {
        return String.UTF8.decodeUnsafe(this.data.dataStart, this.data.length);
    }

    /// The value as whole numbers, four bytes each.
    get ints(): Int32Array {
        let out = new Int32Array(this.data.length >> 2);
        memory.copy(out.dataStart, this.data.dataStart, out.byteLength);
        return out;
    }

    /// The value as numbers, eight bytes each.
    get doubles(): Float64Array {
        let out = new Float64Array(this.data.length >> 3);
        memory.copy(out.dataStart, this.data.dataStart, out.byteLength);
        return out;
    }
}

/// Metadata of a file or of one attribute: named values, and named groups of more of them.
export class DracoMetadata {
    /// The name of this group. Empty at the top.
    name: string = "";
    /// The values.
    entries: Array<DracoMetadataEntry> = [];
    /// The groups inside this one.
    children: Array<DracoMetadata> = [];

    /// The value with this name, or null.
    find(name: string): DracoMetadataEntry? {
        for (let i = 0; i < this.entries.length; i++) {
            if (this.entries[i].name == name) {
                return this.entries[i];
            }
        }
        return null;
    }

    /// The group with this name, or null.
    child(name: string): DracoMetadata? {
        for (let i = 0; i < this.children.length; i++) {
            if (this.children[i].name == name) {
                return this.children[i];
            }
        }
        return null;
    }
}

const MAX_DEPTH: i32 = 1000;

// About what an entry or a group takes besides its value.
const ITEM_BYTES: u64 = 256;

function readName(r: Reader): string {
    let size = r.u8();
    let p = r.skip(size);
    return r.bad ? "" : String.UTF8.decodeUnsafe(p, size);
}

// Groups that are still to be read, with how deep they are.
class Pending {
    names: Set<string> = new Set<string>();

    constructor(public parent: DracoMetadata, public depth: i32, public count: u32) {}
}

// Null for a damaged file.
/// @internal
export function readMetadata(r: Reader, arena: Arena): DracoMetadata? {
    let top = new DracoMetadata();
    let pending: Array<Pending> = [];
    let group = top;
    let depth = 0;
    while (true) {
        let count = r.varint();
        for (let i: u32 = 0; i < count; i++) {
            let name = readName(r);
            let size = r.varint();
            let p = r.skip(size);
            if (r.bad || size == 0 || !arena.book(ITEM_BYTES + size)) {
                return null;
            }
            let data = new Uint8Array(size);
            memory.copy(data.dataStart, p, size);
            group.entries.push(new DracoMetadataEntry(name, data));
        }
        let groups = r.varint();
        if (r.bad || groups > <u32>r.left()) {
            return null;
        }
        if (groups > 0) {
            pending.push(new Pending(group, depth + 1, groups));
        }
        while (pending.length > 0 && pending[pending.length - 1].count == 0) {
            pending.pop();
        }
        if (pending.length == 0) {
            return top;
        }
        let next = pending[pending.length - 1];
        next.count--;
        depth = next.depth;
        let name = readName(r);
        if (r.bad || depth > MAX_DEPTH || next.names.has(name) || !arena.book(ITEM_BYTES)) {
            return null;
        }
        next.names.add(name);
        group = new DracoMetadata();
        group.name = name;
        next.parent.children.push(group);
    }
}

function putName(w: Writer, name: string): void {
    let bytes = String.UTF8.encode(name);
    w.u8(<u32>bytes.byteLength);
    w.bytes(changetype<usize>(bytes), bytes.byteLength);
}

// Whether Draco can store it: no name twice in a group or longer than 255 bytes, and no empty value.
/// @internal
export function isWritable(metadata: DracoMetadata, depth: i32 = 0): bool {
    let names = new Set<string>();
    for (let i = 0; i < metadata.entries.length; i++) {
        let entry = metadata.entries[i];
        if (names.has(entry.name) || String.UTF8.byteLength(entry.name) > 255 || entry.data.length == 0) {
            return false;
        }
        names.add(entry.name);
    }
    names.clear();
    for (let i = 0; i < metadata.children.length; i++) {
        let child = metadata.children[i];
        if (names.has(child.name) || String.UTF8.byteLength(child.name) > 255 || depth == MAX_DEPTH ||
            !isWritable(child, depth + 1)) {
            return false;
        }
        names.add(child.name);
    }
    return true;
}

/// @internal
export function writeMetadata(w: Writer, metadata: DracoMetadata): void {
    w.varint(<u32>metadata.entries.length);
    for (let i = 0; i < metadata.entries.length; i++) {
        let entry = metadata.entries[i];
        putName(w, entry.name);
        w.varint(<u32>entry.data.length);
        w.bytes(entry.data.dataStart, entry.data.length);
    }
    w.varint(<u32>metadata.children.length);
    for (let i = 0; i < metadata.children.length; i++) {
        putName(w, metadata.children[i].name);
        writeMetadata(w, metadata.children[i]);
    }
}

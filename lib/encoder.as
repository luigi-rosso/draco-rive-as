// Draco files from triangles or points. Any Draco decoder reads them.

import { Order, findOrder, namePoints } from "./internal/connectivity";
import { FLAT, FOLLOW, LEAN, MEAN, NOTHING, UNFOLD } from "./internal/decoder";
import { writeTree } from "./internal/kd_tree";
import { Arena, get32, set32 } from "./internal/memory";
import { Coding } from "./internal/output";
import { Outline } from "./internal/outline";
import { Places, Sheet, Span, flatSteps, followNormalSteps, followSteps, isSmallSpan, leanSteps, meanSteps, placeVertices,
    unfoldSteps } from "./internal/prediction";
import { Answers, Writer, putSymbols } from "./internal/writer";
import { DracoMetadata, isWritable, writeMetadata } from "./metadata";
import { DracoAttributeType, DracoDataType } from "./types";

/// An encoded file. Check `ok` first.
export class DracoFile {
    /// Whether there is a file. If not, `error` says why.
    ok: bool = false;
    /// What is wrong with the input.
    error: string = "";
    /// The file.
    data: ArrayBuffer = new ArrayBuffer(0);
    /// How many points it has. Equal vertices become one, unless the order is kept.
    numPoints: i32 = 0;
    /// How many triangles it has. Those with two corners in one place are left out, unless the order is kept.
    numFaces: i32 = 0;
}

// One attribute that waits to be encoded.
class Source {
    dataType: i32 = DracoDataType.Float32;
    normalized: bool = false;
    bits: i32 = 0;
    coding: i32 = Coding.Quantized;
    // What was given, four bytes for each component.
    words: ArrayBuffer;
    // Whole numbers for every point, size of them each.
    values: usize = 0;
    size: u32 = 0;
    lows: StaticArray<f32> = [];
    range: f32 = 1;
    metadata: DracoMetadata? = null;

    constructor(public attributeType: i32, public components: u32, words: ArrayBuffer) {
        this.words = words;
        this.size = components;
    }

    get points(): i32 {
        return this.words.byteLength / (4 * <i32>this.components);
    }
}

// An order of rows, and the point that was given for each of them.
class Rows {
    constructor(public order: Order?, public count: u32, public points: usize) {}
}

function defaultBits(attributeType: DracoAttributeType): i32 {
    if (attributeType == DracoAttributeType.Position) {
        return 14;
    }
    if (attributeType == DracoAttributeType.Normal) {
        return 10;
    }
    return attributeType == DracoAttributeType.Color ? 8 : 12;
}

/// Encodes triangles or points.
///
/// ```ts
/// let encoder = new DracoEncoder();
/// encoder.add(DracoAttributeType.Position, 3, positions);
/// encoder.add(DracoAttributeType.Normal, 3, normals);
/// let file = encoder.encode(indices);
/// if (file.ok) {
///     save(file.data);
/// }
/// ```
export class DracoEncoder {
    /// Whether points and triangles have to stay in the order they are given in. Such files are larger.
    keepOrder: bool = false;
    /// Metadata for the file, or null.
    metadata: DracoMetadata? = null;
    private sources: Array<Source> = [];
    private arena: Arena = new Arena();

    /// Adds an attribute with floats, `components` of them for each point. They are rounded to `bits` bits, from 1
    /// to 30, along the longest side of their bounding box. Normals are rounded as directions and lose their length.
    /// Points without triangles keep that length unless `keepOrder` is set.
    /// With 0 bits floats stay as they are, but for -0, and take much more space. Without `bits`, positions get 14, normals
    /// 10, colors 8 and everything else 12. Answers the attribute's unique id.
    add(attributeType: DracoAttributeType, components: i32, values: Float32Array, bits: i32 = -1): i32 {
        assert(bits <= 30, "at most 30 bits");
        let words = new ArrayBuffer(values.length << 2);
        for (let i = 0; i < values.length; i++) {
            // Turns -0 into 0, so that both are one place.
            store<f32>(changetype<usize>(words) + (<usize>i << 2), values[i] + <f32>0);
        }
        let source = this.put(attributeType, components, words);
        source.bits = bits < 0 ? defaultBits(attributeType) : bits;
        if (source.bits == 0) {
            source.coding = Coding.Bytes;
        } else if (attributeType == DracoAttributeType.Normal && components == 3) {
            source.bits = max(source.bits, 2);
            source.coding = Coding.Octahedral;
            source.size = 2;
        }
        return this.sources.length - 1;
    }

    /// Adds an attribute with whole numbers, such as joints or colors of four bytes. They stay exactly as they are.
    /// Their type is one of up to 32 bits, which all of them have to fit. Give Uint32 as its bits. Answers the attribute's unique id.
    addIntegers(attributeType: DracoAttributeType, components: i32, values: Int32Array, dataType: DracoDataType,
        normalized: bool = false): i32 {
        assert(dataType >= DracoDataType.Int8 && dataType <= DracoDataType.Uint32, "whole numbers of up to 32 bits");
        let words = new ArrayBuffer(values.length << 2);
        memory.copy(changetype<usize>(words), values.dataStart, <usize>values.length << 2);
        let source = this.put(attributeType, components, words);
        source.dataType = dataType;
        source.normalized = normalized;
        source.coding = Coding.Integer;
        return this.sources.length - 1;
    }

    /// Sets the metadata of the attribute with this id.
    setMetadata(id: i32, metadata: DracoMetadata): void {
        this.sources[id].metadata = metadata;
    }

    private put(attributeType: DracoAttributeType, components: i32, words: ArrayBuffer): Source {
        assert(components > 0 && components < 256, "from 1 to 255 components");
        let source = new Source(attributeType, components, words);
        this.sources.push(source);
        return source;
    }

    /// Encodes triangles, three indices for each.
    encode(indices: Int32Array): DracoFile {
        let out = new DracoFile();
        let points = this.prepare(out);
        if (points < 0) {
            return out;
        }
        for (let i = 0; i < indices.length; i++) {
            if (<u32>indices[i] >= <u32>points) {
                return this.refuse(out, "An index has no point.");
            }
        }
        if (indices.length == 0 || indices.length % 3 != 0) {
            return this.refuse(out, "Triangles have three indices each.");
        }
        let w = this.begin(1, this.keepOrder ? 0 : 1);
        if (this.keepOrder) {
            this.writeList(w, indices, points);
            out.numPoints = points;
            out.numFaces = indices.length / 3;
        } else if (!this.writeSurface(w, indices, points, out)) {
            return out;
        }
        out.ok = true;
        out.data = w.finish();
        return out;
    }

    /// Encodes points without triangles.
    encodePoints(): DracoFile {
        let out = new DracoFile();
        let points = this.prepare(out);
        if (points < 0) {
            return out;
        }
        let size: u32 = 0;
        let exact = false;
        for (let i = 0; i < this.sources.length; i++) {
            size += this.sources[i].components;
            // A tree has no room for signed numbers this far apart.
            exact = exact || this.sources[i].coding == Coding.Bytes ||
                (this.sources[i].coding == Coding.Integer && spanOf(this.sources[i], 0, points).wide == 0);
        }
        // The tree names an axis with four bits.
        let tree = !this.keepOrder && !exact && size < 16;
        let w = this.begin(0, tree ? 1 : 0);
        w.u32(points);
        if (tree) {
            this.writePlaces(w, points, size);
        } else {
            w.u8(1);
            this.writeFields(w, this.sources);
            this.writeCodings(w, this.sources);
            this.writeGroup(w, this.sources, new Rows(null, points, 0), null, 0);
        }
        out.numPoints = points;
        out.ok = true;
        out.data = w.finish();
        return out;
    }

    private refuse(out: DracoFile, error: string): DracoFile {
        out.error = error;
        return out;
    }

    // Turns values into whole numbers. Answers how many points there are, or -1.
    private prepare(out: DracoFile): i32 {
        this.arena.reset(u64.MAX_VALUE);
        if (this.sources.length == 0) {
            this.refuse(out, "There is no attribute.");
            return -1;
        }
        let points = this.sources[0].points;
        if (points == 0) {
            this.refuse(out, "There are no points.");
            return -1;
        }
        let metadata = this.metadata;
        let writable = metadata == null || isWritable(metadata);
        for (let i = 0; i < this.sources.length; i++) {
            let source = this.sources[i];
            if (source.points != points || source.words.byteLength != points * <i32>source.components * 4) {
                this.refuse(out, "Every attribute needs values for every point.");
                return -1;
            }
            let own = source.metadata;
            writable = writable && (own == null || isWritable(own));
            source.size = source.coding == Coding.Octahedral ? 2 : source.components;
            if (source.coding == Coding.Quantized || source.coding == Coding.Octahedral) {
                source.values = this.arena.take(<usize>(<u32>points * source.size) << 2);
                if (!(source.coding == Coding.Quantized ? quantize(source) : fold(source))) {
                    this.refuse(out, "A value is not finite, or values lie too far apart.");
                    return -1;
                }
            } else {
                source.values = changetype<usize>(source.words);
            }
            if (source.coding == Coding.Integer && !fits(source, points)) {
                this.refuse(out, "A whole number does not fit its type.");
                return -1;
            }
        }
        if (!writable) {
            this.refuse(out, "Metadata has a name twice, a name of more than 255 bytes, or an empty value.");
            return -1;
        }
        return points;
    }

    private begin(kind: u32, method: u32): Writer {
        let w = new Writer();
        w.u32(0x43415244);
        w.u8(0x4f);
        w.u8(2);
        w.u8(kind == 1 ? 2 : 3);
        w.u8(kind);
        w.u8(method);
        let metadata = this.metadata;
        let count: u32 = 0;
        for (let i = 0; i < this.sources.length; i++) {
            count += <u32>(this.sources[i].metadata != null);
        }
        w.u16(metadata == null && count == 0 ? 0 : 0x8000);
        if (metadata == null && count == 0) {
            return w;
        }
        w.varint(count);
        for (let i = 0; i < this.sources.length; i++) {
            let own = this.sources[i].metadata;
            if (own != null) {
                w.varint(i);
                writeMetadata(w, own);
            }
        }
        writeMetadata(w, metadata == null ? new DracoMetadata() : metadata);
        return w;
    }

    private writeFields(w: Writer, sources: Array<Source>): void {
        w.varint(<u32>sources.length);
        for (let i = 0; i < sources.length; i++) {
            let source = sources[i];
            w.u8(<u32>source.attributeType);
            w.u8(<u32>source.dataType);
            w.u8(source.components);
            w.u8(<u32>source.normalized);
            w.varint(<u32>this.sources.indexOf(source));
        }
    }

    private writeCodings(w: Writer, sources: Array<Source>): void {
        for (let i = 0; i < sources.length; i++) {
            w.u8(<u32>sources[i].coding);
        }
    }

    private writeList(w: Writer, indices: Int32Array, points: i32): void {
        let count = <u32>indices.length;
        w.varint(count / 3);
        w.varint(points);
        let size = w.size;
        w.u8(0);
        let steps = this.arena.take(<usize>count << 2);
        let last = 0;
        for (let i: u32 = 0; i < count; i++) {
            let step = indices[i] - last;
            last = indices[i];
            set32(steps, i, (<u32>abs<i32>(step) << 1) | <u32>(step < 0));
        }
        putSymbols(w, this.arena, steps, count, 1);
        w.u8(1);
        this.writeFields(w, this.sources);
        this.writeCodings(w, this.sources);
        this.writeGroup(w, this.sources, new Rows(null, points, 0), null, 0);
        // Google's decoder refuses files with fewer than three bytes left for each triangle.
        while (w.size < size + indices.length) {
            w.u8(0);
        }
    }

    private writeSurface(w: Writer, indices: Int32Array, points: i32, out: DracoFile): bool {
        let arena = this.arena;
        let place = this.sources[0];
        for (let i = 1; i < this.sources.length && place.attributeType != DracoAttributeType.Position; i++) {
            place = this.sources[i];
        }
        if (place.attributeType != DracoAttributeType.Position) {
            this.refuse(out, "Triangles need positions.");
            return false;
        }
        let outline = new Outline(arena, changetype<usize>(place.words), place.components, points, indices.dataStart,
            indices.length);
        if (outline.faces == 0) {
            this.refuse(out, "Every triangle has two corners in one place.");
            return false;
        }
        // Everything that never changes at an edge goes with the positions.
        let whole = [place];
        let torn: Array<Source> = [];
        let seams: Array<Answers> = [];
        for (let i = 0; i < this.sources.length; i++) {
            let source = this.sources[i];
            if (source == place) {
                continue;
            }
            let answers = outline.findSeams(source.values, source.size);
            if (answers == null) {
                whole.push(source);
            } else {
                torn.push(source);
                seams.push(answers);
            }
        }
        // Seven bits name a layer.
        if (seams.length > 128) {
            this.refuse(out, "At most 128 attributes may change along an edge.");
            return false;
        }
        outline.addLayers(seams);
        outline.write(w, seams);

        let surface = outline.surface;
        let faces = outline.faces;
        namePoints(surface, arena, arena.take(<usize>(faces * 12)));
        w.u8(<u32>torn.length + 1);
        w.u8(255);
        w.u16(0);
        for (let i = 0; i < torn.length; i++) {
            w.u8(<u32>i);
            w.u8(1);
            w.u8(0);
        }
        let groups: Array<Array<Source>> = [whole];
        for (let i = 0; i < torn.length; i++) {
            groups.push([torn[i]]);
        }
        for (let g = 0; g < groups.length; g++) {
            this.writeFields(w, groups[g]);
            this.writeCodings(w, groups[g]);
        }
        let places: Places? = null;
        for (let g = 0; g < groups.length; g++) {
            let order = new Order(g == 0 ? surface.net : surface.layers[g - 1], false);
            findOrder(order, surface, arena);
            let given = arena.take(<usize>order.rows << 2);
            for (let p: u32 = 0; p < order.rows; p++) {
                set32(given, p, get32(outline.points, get32(order.corners, p)));
            }
            let rows = new Rows(order, order.rows, given);
            if (g == 0 && place.size == 3 && place.coding != Coding.Bytes) {
                places = placeVertices(order, arena, this.gather(place, rows), true);
            }
            this.writeGroup(w, groups[g], rows, places, faces);
        }
        out.numPoints = <i32>surface.points;
        out.numFaces = <i32>faces;
        return true;
    }

    // An attribute's whole numbers row by row.
    private gather(source: Source, rows: Rows): usize {
        if (rows.points == 0) {
            return source.values;
        }
        let row = <usize>source.size << 2;
        let out = this.arena.take(<usize>rows.count * row);
        for (let i: u32 = 0; i < rows.count; i++) {
            memory.copy(out + <usize>i * row, source.values + <usize>get32(rows.points, i) * row, row);
        }
        return out;
    }

    private writeGroup(w: Writer, sources: Array<Source>, rows: Rows, places: Places?, faces: u32): void {
        for (let i = 0; i < sources.length; i++) {
            let source = sources[i];
            let values = this.gather(source, rows);
            if (source.coding == Coding.Bytes) {
                w.bytes(values, <i32>(rows.count * source.size) << 2);
            } else {
                w.add(this.smallest(source, rows, values, places, faces));
            }
        }
        for (let i = 0; i < sources.length; i++) {
            let source = sources[i];
            if (source.coding == Coding.Octahedral) {
                w.u8(source.bits);
            } else if (source.coding == Coding.Quantized) {
                writeScale(w, source);
            }
        }
    }

    // Tries every way to guess the values and takes the one that needs the fewest bytes.
    private smallest(source: Source, rows: Rows, values: usize, places: Places?, faces: u32): Writer {
        let arena = this.arena;
        let count = rows.count;
        let size = source.size;
        let gap = <usize>(count * size) << 2;
        let v = arena.take(gap << 1);
        memory.copy(v, values, gap);
        let order = rows.order;
        let near = places != null && places.small ? places : null;
        if (source.coding == Coding.Octahedral) {
            let full = <i32>(((<u32>1) << source.bits) - 1);
            followNormalSteps(full, v, count, gap);
            let best = this.attempt(FOLLOW, 3, v + gap, count, 2);
            best.u32(full);
            best.u32((full - 1) >> 1);
            if (order != null && near != null) {
                let flips = new Answers();
                leanSteps(order, near, arena, faces, full, v, gap, flips);
                let w = this.attempt(LEAN, 3, v + gap, count, 2);
                w.u32(full);
                w.u32((full - 1) >> 1);
                flips.write(w, arena);
                best = w.size < best.size ? w : best;
            }
            return best;
        }
        let span = spanOf(source, values, count);
        if (span.wide == 0) {
            let w = new Writer();
            w.u8(NOTHING);
            w.u8(1);
            for (let i: u32 = 0; i < <u32>(count * size); i++) {
                let x = get32(v, i);
                set32(v, i, (x << 1) ^ <u32>(<i32>x >> 31));
            }
            putSymbols(w, arena, v, count * size, size);
            return w;
        }
        followSteps(span, size, v, count, gap);
        let best = this.attempt(FOLLOW, 1, v + gap, count, size);
        if (order != null) {
            flatSteps(order, span, size, v, gap);
            let w = this.attempt(FLAT, 1, v + gap, count, size);
            best = w.size < best.size ? w : best;

            let notes = [new Answers(), new Answers(), new Answers(), new Answers()];
            meanSteps(order, arena, faces, span, size, v, gap, notes);
            w = this.attempt(MEAN, 1, v + gap, count, size);
            for (let i = 0; i < 4; i++) {
                w.varint(notes[i].count);
                if (notes[i].count > 0) {
                    notes[i].write(w, arena);
                }
            }
            best = w.size < best.size ? w : best;
        }
        if (order != null && near != null && size == 2 && isSmallSpan(span)) {
            let sheet = new Sheet(span, v);
            unfoldSteps(order, near, arena, sheet, gap);
            let w = this.attempt(UNFOLD, 1, v + gap, count, size);
            // The answers say where the side changes, from the last row to the first.
            let changes = new Answers();
            let was = false;
            for (let i = sheet.notes.length - 1; i >= 0; i--) {
                changes.push(sheet.notes[i] == was);
                was = sheet.notes[i];
            }
            w.u32(changes.count);
            changes.write(w, arena);
            best = w.size < best.size ? w : best;
        }
        best.u32(span.low);
        best.u32(span.high);
        return best;
    }

    private attempt(method: u32, transform: u32, steps: usize, count: u32, size: u32): Writer {
        let w = new Writer();
        w.u8(method);
        w.u8(transform);
        w.u8(1);
        putSymbols(w, this.arena, steps, count * size, size);
        return w;
    }

    private writePlaces(w: Writer, points: u32, size: u32): void {
        w.u8(1);
        this.writeFields(w, this.sources);
        let table = this.arena.take(<usize>(points * size) << 2);
        let lows: Array<i32> = [];
        let column: u32 = 0;
        for (let i = 0; i < this.sources.length; i++) {
            let source = this.sources[i];
            if (source.coding == Coding.Octahedral) {
                source.size = source.components;
                source.values = this.arena.take(<usize>(points * source.size) << 2);
                quantize(source);
            }
            let signed = source.dataType != DracoDataType.Float32 && (source.dataType & 1) == 1;
            for (let k: u32 = 0; k < source.size; k++) {
                let low = i32.MAX_VALUE;
                for (let p: u32 = 0; p < points && signed; p++) {
                    low = min(low, <i32>get32(source.values, p * source.size + k));
                }
                if (signed) {
                    lows.push(low);
                } else {
                    low = 0;
                }
                for (let p: u32 = 0; p < points; p++) {
                    set32(table, p * size + column, get32(source.values, p * source.size + k) - low);
                }
                column++;
            }
        }
        writeTree(w, this.arena, size, points, table);
        for (let i = 0; i < this.sources.length; i++) {
            if (this.sources[i].dataType == DracoDataType.Float32) {
                writeScale(w, this.sources[i]);
            }
        }
        for (let i = 0; i < lows.length; i++) {
            w.varint((<u32>lows[i] << 1) ^ <u32>(lows[i] >> 31));
        }
    }
}

function writeScale(w: Writer, source: Source): void {
    for (let k: u32 = 0; k < source.components; k++) {
        w.f32(source.lows[k]);
    }
    w.f32(source.range);
    w.u8(source.bits);
}

// The range of an attribute's whole numbers, all of them if values is 0. Its width is 0 if a guess and a step from
// it could leave 32 bits.
function spanOf(source: Source, values: usize, points: u32): Span {
    let span = new Span();
    let v = values == 0 ? source.values : values;
    if (points > 0) {
        span.low = load<i32>(v);
        span.high = span.low;
    }
    for (let i: u32 = 0; i < <u32>(points * source.size); i++) {
        let x = <i32>get32(v, i);
        span.low = min(span.low, x);
        span.high = max(span.high, x);
    }
    let wide = <i64>span.high - span.low + 1;
    let half = wide >> 1;
    let safe = <i64>span.high + half <= i32.MAX_VALUE && <i64>span.low - half >= i32.MIN_VALUE;
    span.wide = safe && wide < i32.MAX_VALUE ? <i32>wide : 0;
    return span;
}

// Whether whole numbers are in the range of their type.
function fits(source: Source, points: u32): bool {
    let bits = source.dataType <= DracoDataType.Uint8 ? 8 : source.dataType <= DracoDataType.Uint16 ? 16 : 32;
    if (bits == 32) {
        return true;
    }
    let span = spanOf(source, 0, points);
    let signed = (source.dataType & 1) == 1;
    let low = signed ? -(1 << (bits - 1)) : 0;
    return span.low >= low && span.high < low + (1 << bits);
}

// Rounds floats to a grid over their bounding box. False if one is not finite.
function quantize(source: Source): bool {
    let size = source.components;
    let count = <u32>(source.words.byteLength >> 2);
    let v = changetype<usize>(source.words);
    source.lows = new StaticArray<f32>(size);
    let range: f32 = 0;
    for (let k: u32 = 0; k < size && k < count; k++) {
        let low = load<f32>(v + (<usize>k << 2));
        let high = low;
        for (let i = k; i < count; i += size) {
            let x = load<f32>(v + (<usize>i << 2));
            low = min<f32>(low, x);
            high = max<f32>(high, x);
        }
        source.lows[k] = low;
        range = max<f32>(range, high - low);
    }
    if (!isFinite<f32>(range)) {
        return false;
    }
    source.range = range == 0 ? 1 : range;
    let most = <i32>(((<u32>1) << source.bits) - 1);
    let scale = <f64>most / source.range;
    for (let i: u32 = 0; i < count; i++) {
        let x = (<f64>load<f32>(v + (<usize>i << 2)) - source.lows[i % size]) * scale + 0.5;
        set32(source.values, i, min(<i32>floor<f64>(x), most));
    }
    return true;
}

// Rounds directions to points on an octahedron that is folded into a square. False if one is not finite.
function fold(source: Source): bool {
    let v = changetype<usize>(source.words);
    let most = <i32>(((<u32>1) << source.bits) - 2);
    let half = most >> 1;
    for (let i = 0; i < source.points; i++) {
        let from = v + <usize>(i * 12);
        let x = <f64>load<f32>(from), y = <f64>load<f32>(from, 4), z = <f64>load<f32>(from, 8);
        let sum = abs<f64>(x) + abs<f64>(y) + abs<f64>(z);
        if (!isFinite<f64>(sum)) {
            return false;
        }
        if (sum < 1e-6) {
            x = 1;
            y = 0;
            z = 0;
            sum = 1;
        }
        let a = <i32>floor<f64>(x * half / sum + 0.5);
        let b = <i32>floor<f64>(y * half / sum + 0.5);
        let c = half - abs<i32>(a) - abs<i32>(b);
        if (c < 0) {
            b += b > 0 ? c : -c;
            c = 0;
        }
        c = z < 0 ? -c : c;
        let s = b + half;
        let t = c + half;
        if (a < 0) {
            s = b < 0 ? abs<i32>(c) : most - abs<i32>(c);
            t = c < 0 ? abs<i32>(b) : most - abs<i32>(b);
        }
        // Points on the rim have two names, and Draco keeps one of them.
        if ((s == 0 || s == most) && (t == 0 || t == most) && s + t != most << 1) {
            s = most;
            t = most;
        } else if ((s == 0 && t > half) || (s == most && t < half)) {
            t = most - t;
        } else if ((t == most && s < half) || (t == 0 && s > half)) {
            s = most - s;
        }
        store<i32>(source.values + (<usize>i << 3), s);
        store<i32>(source.values + (<usize>i << 3), t, 4);
    }
    return true;
}

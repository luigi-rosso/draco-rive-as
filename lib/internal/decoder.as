/// @internal

// Reads a whole file. Everything is located first, so that the symbols of all attributes can be read together.

import { DracoMetadata, readMetadata } from "../metadata";
import { DecoderOptions } from "../options";
import { DracoAttributeType, DracoDataType } from "../types";
import { Order, Surface, findOrder, namePoints, readSurface, roomForOrder, roomForPoints } from "./connectivity";
import { BitCoder, Run, readRuns, roomForRun, takeSymbols } from "./entropy";
import { readTree } from "./kd_tree";
import { Arena, NONE, Reader, get32, set32, zigzag } from "./memory";
import { Coding, Field } from "./output";
import { FillPlaces, FindLies, FindPointRows, FlatValues, FollowValues, LeanNormals, MeanValues, NamePoints, ReadFlips, ReadRun,
    SumNormals, Task, UnfoldValues, Walk, readSides } from "./plan";
import { LIE, Places, SMALL_PLACE, Sheet, flatValues, followNormals, followValues, isSmallOctahedron, isSmallSpan, leanNormals,
    meanValues, placeVertices, roomForMean, unfoldTwo, unfoldValues } from "./prediction";
import { Step, runSteps } from "./steps";

const POSITION: i32 = DracoAttributeType.Position;

const INT8: i32 = DracoDataType.Int8;
const INT32: i32 = DracoDataType.Int32;
const UINT32: i32 = DracoDataType.Uint32;
const FLOAT32: i32 = DracoDataType.Float32;

// Prediction methods as the file numbers them.
export const FOLLOW: u32 = 0;
export const FLAT: u32 = 1;
export const MEAN: u32 = 4;
export const UNFOLD: u32 = 5;
export const LEAN: u32 = 6;
export const NOTHING: u32 = 254;

export function widthOf(dataType: i32): u32 {
    if (dataType == INT8 || dataType == DracoDataType.Uint8 || dataType == DracoDataType.Bool) {
        return 1;
    }
    if (dataType == DracoDataType.Int16 || dataType == DracoDataType.Uint16) {
        return 2;
    }
    if (dataType == INT32 || dataType == UINT32 || dataType == FLOAT32) {
        return 4;
    }
    return dataType == DracoDataType.Int64 || dataType == DracoDataType.Uint64 || dataType == DracoDataType.Float64 ? 8 : 0;
}

function isPlace(task: Task): bool {
    return task.order != null && task.size == 3 && task.field.attributeType == POSITION;
}

export class Decoded {
    error: string = "";
    points: u32 = 0;
    faces: u32 = 0;
    isCloud: bool = false;
    indices: Int32Array = new Int32Array(0);
    fields: Array<Field> = [];
    metadata: DracoMetadata? = null;
    // Per attribute that has some: its unique id, and the metadata.
    attributeIds: Array<u32> = [];
    attributeMetadata: Array<DracoMetadata> = [];

    private r: Reader;
    private surface: Surface? = null;
    private orders: Array<Order> = [];

    // On more than one part, a mesh that is damaged or unusual in any way gives an error, and has to be read on one.
    constructor(data: ArrayBuffer, private arena: Arena, private options: DecoderOptions, public parts: i32) {
        this.r = new Reader(data);
        arena.reset(options.maxMemory);
        this.error = this.read();
    }

    // Answers what is wrong with the file, or nothing.
    private read(): string {
        let r = this.r;
        if (r.left() < 11) {
            return "Failed to parse Draco header.";
        }
        if (r.u32() != 0x43415244 || r.u8() != 0x4f) {
            return "Not a Draco file.";
        }
        let major = r.u8();
        let minor = r.u8();
        let kind = r.u8();
        let method = r.u8();
        let flags = r.u16();
        if (kind > 1 || method > 1) {
            return "Unsupported geometry type or encoding method.";
        }
        this.isCloud = kind == 0;
        if (this.isCloud || method == 0) {
            this.parts = 1;
        }
        if (major != 2 || (minor != 2 && !(this.isCloud && minor == 3)) || (this.isCloud && method == 1 && minor == 2)) {
            return "Unsupported bitstream version (only Draco 2.2 meshes and 2.3 point clouds are supported).";
        }
        if ((flags & 0x8000) != 0 && !this.readAllMetadata()) {
            return "Failed to decode metadata.";
        }
        if (this.isCloud) {
            this.points = r.u32();
            if (r.bad || this.points > this.options.maxPoints) {
                return "Failed to decode geometry data.";
            }
        } else if (!(method == 1 ? this.readWalkedFaces() : this.readListedFaces())) {
            return "Failed to decode geometry data.";
        }
        if (!(this.isCloud && method == 1 ? this.readTreeAttributes() : this.readAttributes())) {
            return "Failed to decode point attributes.";
        }
        return "";
    }

    private readAllMetadata(): bool {
        let r = this.r;
        let count = r.varint();
        for (let i: u32 = 0; i < count; i++) {
            let id = r.varint();
            let metadata = readMetadata(r, this.arena);
            if (metadata == null) {
                return false;
            }
            this.attributeIds.push(id);
            this.attributeMetadata.push(metadata);
        }
        this.metadata = readMetadata(r, this.arena);
        return this.metadata != null;
    }

    private readWalkedFaces(): bool {
        let surface = readSurface(this.r, this.arena, this.options.maxFaces, this.parts);
        if (surface == null) {
            return false;
        }
        this.surface = surface;
        this.faces = surface.faces;
        this.indices = new Int32Array(surface.faces * 3);
        if (this.parts > 1) {
            let fine = roomForPoints(surface, this.arena);
            this.points = surface.room;
            return fine;
        }
        if (!namePoints(surface, this.arena, this.indices.dataStart)) {
            return false;
        }
        this.points = surface.points;
        return surface.points <= this.options.maxPoints;
    }

    // Faces as a list of indices, used at compression level 0 and where the order of vertices has to stay.
    private readListedFaces(): bool {
        let r = this.r;
        let faces = r.varint();
        let points = r.varint();
        if (r.bad || faces > this.options.maxFaces || points > this.options.maxPoints || faces > <u32>r.left() / 3 ||
            !this.arena.book(<u64>faces * 12)) {
            return false;
        }
        let packed = r.u8() == 0;
        let count = faces * 3;
        this.points = points;
        this.faces = faces;
        this.indices = new Int32Array(count);
        let out = this.indices.dataStart;
        if (packed) {
            // The difference to the index before, with its sign in the lowest bit.
            let runs: Array<Run> = [];
            takeSymbols(r, this.arena, runs, 1, false, out, count);
            if (r.bad) {
                return false;
            }
            readRuns(r, this.arena, runs);
            let last: i64 = 0;
            for (let i: u32 = 0; i < count; i++) {
                let v = get32(out, i);
                last += (v & 1) != 0 ? -<i64>(v >> 1) : <i64>(v >> 1);
                if (last < 0 || last >= <i64>points) {
                    return false;
                }
                set32(out, i, <u32>last);
            }
            return true;
        }
        for (let i: u32 = 0; i < count; i++) {
            let v = points < 256 ? r.u8() : points < 1 << 16 ? r.u16() : points < 1 << 21 ? r.varint() : r.u32();
            if (r.bad || v >= points) {
                return false;
            }
            set32(out, i, v);
        }
        return !r.bad;
    }

    // What the attributes of one group are. Answers how many there are, or 0 for a damaged file.
    private readFields(order: Order?): i32 {
        let r = this.r;
        let count = r.varint();
        if (r.bad || count == 0 || count > <u32>r.left()) {
            return 0;
        }
        for (let i: u32 = 0; i < count; i++) {
            let field = new Field();
            field.attributeType = <i32>r.u8();
            field.dataType = <i32>r.u8();
            field.components = r.u8();
            field.normalized = r.u8() != 0;
            field.uniqueId = r.varint();
            if (r.bad || field.attributeType > 4 || field.components == 0 || widthOf(field.dataType) == 0) {
                return 0;
            }
            field.rows = order == null ? this.points : order.rows;
            field.pointRows = order == null ? 0 : order.pointRows;
            this.fields.push(field);
        }
        return <i32>count;
    }

    // Memory for a field's values and for writing them once per point.
    private bookField(field: Field): bool {
        return this.arena.book(<u64>field.rows * field.components * 4 +
            <u64>this.points * field.components * widthOf(field.dataType));
    }

    private readOrders(count: u32): Array<Order> {
        let r = this.r;
        let surface = this.surface!;
        let used: Array<Order> = [];
        // Numbers without a vertex. All others get a row, once their order is found.
        let gaps: u32 = 0;
        for (let v: u32 = 0; v < surface.net.count && this.parts > 1; v++) {
            gaps += <u32>(get32(surface.first, v) == NONE);
        }
        for (let i: u32 = 0; i < count; i++) {
            let layer = r.u8();
            let corners = r.u8() != 0;
            let method = r.u8();
            let isBase = layer >= 128;
            if (r.bad || method > 1 || (!isBase && layer >= <u32>surface.layers.length) ||
                (corners && (isBase || method == 1))) {
                r.bad = true;
                return used;
            }
            let net = corners ? surface.layers[layer] : surface.net;
            let order: Order? = null;
            for (let k = 0; k < this.orders.length; k++) {
                if (this.orders[k].net == net && this.orders[k].close == (method == 1)) {
                    order = this.orders[k];
                }
            }
            if (order == null) {
                order = new Order(net, method == 1);
                order.rows = <u32>(net.count - gaps);
                if (!(this.parts > 1 ? roomForOrder(order, this.arena, this.faces, this.points) : findOrder(order, surface, this.arena))) {
                    r.bad = true;
                    return used;
                }
                this.orders.push(order);
            }
            used.push(order);
        }
        return used;
    }

    private readAttributes(): bool {
        let r = this.r;
        let groups = r.u8();
        let orders: Array<Order> = this.surface == null ? [] : this.readOrders(groups);
        let starts: Array<i32> = [0];
        for (let g: u32 = 0; g < groups && !r.bad; g++) {
            let from = this.fields.length;
            if (this.readFields(this.surface == null ? null : orders[g]) == 0) {
                return false;
            }
            for (let i = from; i < this.fields.length; i++) {
                let field = this.fields[i];
                let coding = <i32>r.u8();
                field.coding = coding;
                if (coding > Coding.Octahedral || (coding == Coding.Octahedral && field.components != 3) ||
                    (coding >= Coding.Quantized && field.dataType != FLOAT32) ||
                    (coding == Coding.Integer && field.dataType > UINT32) || !this.bookField(field)) {
                    return false;
                }
            }
            starts.push(this.fields.length);
        }
        if (r.bad) {
            return false;
        }
        let runs: Array<Run> = [];
        let tasks: Array<Task> = [];
        for (let g: u32 = 0; g < groups; g++) {
            for (let i = starts[g]; i < starts[g + 1]; i++) {
                let field = this.fields[i];
                if (field.coding == Coding.Bytes) {
                    let bytes = <u64>field.rows * field.components * widthOf(field.dataType);
                    if (bytes > <u64>r.left()) {
                        return false;
                    }
                    field.values = r.skip(<usize>bytes);
                    continue;
                }
                let task = new Task(field, this.surface == null ? null : orders[g]);
                this.readTask(task, runs);
                if (r.bad) {
                    return false;
                }
                tasks.push(task);
            }
            for (let i = starts[g]; i < starts[g + 1]; i++) {
                if (!this.readScale(this.fields[i])) {
                    return false;
                }
            }
        }
        if (this.parts > 1) {
            return this.finishOnParts(tasks);
        }
        readRuns(r, this.arena, runs);
        return !r.bad && this.finish(tasks);
    }

    private readScale(field: Field): bool {
        let r = this.r;
        if (field.coding < Coding.Quantized) {
            return true;
        }
        if (field.coding == Coding.Octahedral) {
            let bits = r.u8();
            field.scale = <f32>2 / <f32>(((<u32>1) << bits) - 2);
            return !r.bad && bits >= 2 && bits <= 30;
        }
        field.lows = new StaticArray<f32>(<i32>field.components);
        for (let k: u32 = 0; k < field.components; k++) {
            field.lows[k] = r.f32();
        }
        let range = r.f32();
        let bits = r.u8();
        field.scale = range / <f32>(<i32>((<u32>1) << bits) - 1);
        return !r.bad && bits >= 1 && bits <= 30;
    }

    // How an attribute was guessed, and its steps. They wait in runs if they are range coded.
    private readTask(task: Task, runs: Array<Run>): void {
        let r = this.r;
        let field = task.field;
        let normal = field.coding == Coding.Octahedral;
        task.size = normal ? 2 : field.components;
        task.method = r.u8();
        // The transform that goes with the values: steps on the octahedron, or in a range.
        if (task.method != NOTHING && r.u8() != (normal ? 3 : 1)) {
            r.bad = true;
            return;
        }
        let count = field.rows * task.size;
        let signed = !normal || task.method == NOTHING;
        field.values = this.arena.take(<usize>count << 2);
        if (r.u8() > 0) {
            let before = runs.length;
            takeSymbols(r, this.arena, runs, task.size, signed, field.values, count);
            if (runs.length > before) {
                task.run = runs[before];
            }
        } else {
            let wide = r.u8();
            if (wide == 0 || wide > 4 || <u64>count * wide > <u64>r.left()) {
                r.bad = true;
                return;
            }
            for (let i: u32 = 0; i < count; i++) {
                let x: u32 = 0;
                for (let b: u32 = 0; b < wide; b++) {
                    x |= r.u8() << (b << 3);
                }
                set32(field.values, i, signed ? <u32>zigzag(x) : x);
            }
        }
        if (r.bad || task.method == NOTHING) {
            return;
        }
        if (task.order == null) {
            task.method = FOLLOW;
        }
        if (normal) {
            let full = r.u32();
            r.u32();
            let bits = 32 - clz<u32>(full);
            if ((full & 1) == 0 || bits < 2 || bits > 30) {
                r.bad = true;
                return;
            }
            task.full = <i32>(((<u32>1) << bits) - 1);
            if (task.method == LEAN) {
                this.readFold(task);
            } else {
                task.method = FOLLOW;
            }
            return;
        }
        if (task.method == MEAN) {
            for (let i = 0; i < 4; i++) {
                task.many[i] = r.varint();
                if (task.many[i] > 0) {
                    this.readFold(task);
                } else {
                    task.folds.push(new BitCoder());
                }
            }
        } else if (task.method == UNFOLD) {
            task.many[0] = r.u32();
            this.readFold(task);
            if (task.many[0] > field.rows || task.size != 2) {
                r.bad = true;
            }
        } else if (task.method > FLAT) {
            r.bad = true;
        }
        let span = task.span;
        span.low = <i32>r.u32();
        span.high = <i32>r.u32();
        let wide = <i64>span.high - span.low + 1;
        if (wide <= 0 || wide > i32.MAX_VALUE) {
            r.bad = true;
        }
        span.wide = <i32>wide;
    }

    private readFold(task: Task): void {
        let coder = new BitCoder();
        coder.open(this.r);
        task.folds.push(coder);
    }

    // Turns the steps of every attribute into its values.
    private finish(tasks: Array<Task>): bool {
        let spatial = false;
        let small = true;
        for (let i = 0; i < tasks.length; i++) {
            let task = tasks[i];
            if (task.method == LEAN) {
                spatial = true;
                small = small && isSmallOctahedron(task.full);
            } else if (task.method == UNFOLD) {
                spatial = true;
                small = small && isSmallSpan(task.span);
            }
        }
        let places: Places? = null;
        for (let i = 0; i < tasks.length; i++) {
            let task = tasks[i];
            let order = task.order;
            let next = i + 1 < tasks.length ? tasks[i + 1] : null;
            if (order != null && places != null && places.small && task.method == UNFOLD && next != null &&
                next.method == UNFOLD && next.order == order) {
                if (!unfoldTwo(order, places, this.arena, this.sheetOf(task), this.sheetOf(next))) {
                    return false;
                }
                i++;
                continue;
            }
            if (!this.finishOne(task, places)) {
                return false;
            }
            if (spatial && places == null && order != null && isPlace(task)) {
                places = placeVertices(order, this.arena, task.field.values, small);
                if (places == null) {
                    return false;
                }
            }
        }
        return true;
    }

    private finishOne(task: Task, places: Places?): bool {
        let field = task.field;
        let order = task.order;
        if (task.method == NOTHING || field.rows == 0) {
            return true;
        }
        if (task.method == FOLLOW) {
            if (task.full > 0) {
                followNormals(task.full, field.values, field.rows);
            } else {
                followValues(task.span, task.size, field.values, field.rows);
            }
            return true;
        }
        if (order == null) {
            return false;
        }
        if (task.method == FLAT) {
            flatValues(order, task.span, task.size, field.values, 0, order.rows);
            return true;
        }
        if (task.method == MEAN) {
            return this.arena.book(<u64>this.faces * 48) &&
                meanValues(order, this.arena.take(roomForMean(this.faces, task.size)), this.faces, task.span, task.folds, task.many, task.size, field.values);
        }
        if (places == null) {
            return false;
        }
        if (task.method == LEAN) {
            return leanNormals(order, places, this.arena, this.faces, task.full, task.folds[0], field.values);
        }
        return unfoldValues(order, places, this.arena, this.sheetOf(task));
    }

    private sheetOf(task: Task): Sheet {
        let sheet = new Sheet(task.span, task.field.values);
        let count = task.many[0];
        sheet.sides = this.arena.take(count);
        sheet.left = <i32>count;
        if (this.parts == 1) {
            readSides(task.folds[0], count, sheet.sides);
        }
        return sheet;
    }

    // All that is left to do for a mesh, as steps for several cores. The longest chain comes first: where vertices are,
    // which directions and texture coordinates wait for.
    private finishOnParts(tasks: Array<Task>): bool {
        let surface = this.surface!;
        let arena = this.arena;
        let faces = this.faces;
        let walks: Array<Step> = [];
        for (let i = 0; i < this.orders.length; i++) {
            walks.push(new Walk(this.orders[i], faces));
        }
        let lead = -1;
        let spatial = false;
        for (let i = tasks.length - 1; i >= 0; i--) {
            lead = isPlace(tasks[i]) ? i : lead;
            spatial = spatial || tasks[i].method == LEAN || tasks[i].method == UNFOLD;
        }
        let first: Array<Step> = [];
        let then: Array<Step> = [new NamePoints(surface, this.indices.dataStart)];
        let last: Array<Step> = [];
        let named = then[0];
        let places: Places? = null;
        let placed: Step? = null;
        let lies: Array<FindLies> = [];
        for (let i = 0; i < walks.length; i++) {
            let rows = new FindPointRows(this.orders[i], surface);
            rows.needs = [walks[i], named];
            last.push(rows);
        }
        // The one with the places goes first, as the others need its step.
        for (let n = lead < 0 ? 0 : -1; n < tasks.length; n++) {
            if (n == lead) {
                continue;
            }
            let i = n < 0 ? lead : n;
            let task = tasks[i];
            let field = task.field;
            let order = task.order!;
            let walked = walks[this.orders.indexOf(order)];
            let steps = i == lead ? first : then;
            if (!steps.includes(walked) && !first.includes(walked)) {
                steps.push(walked);
            }
            let read: Step? = null;
            let run = task.run;
            if (run != null) {
                if (!roomForRun(run, arena)) {
                    return false;
                }
                read = new ReadRun(run, changetype<usize>(this.r.data) + 8);
                steps.push(read);
            }
            let needs: Array<Step> = read == null ? [walked] : [walked, read];
            let values: Step? = null;
            if (task.method == FLAT) {
                values = new FlatValues(task, walked, read);
            } else if (task.method == FOLLOW) {
                values = new FollowValues(task);
            } else if (task.method == MEAN) {
                if (!arena.book(<u64>faces * 48)) {
                    return false;
                }
                values = new MeanValues(task, arena.take(roomForMean(faces, task.size)), faces);
            } else if (task.method != NOTHING) {
                let count = order.net.count;
                if (places == null || placed == null || lead > i || !arena.book(<u64>count * 64)) {
                    return false;
                }
                needs.push(placed);
                if (task.method == LEAN) {
                    if (!isSmallOctahedron(task.full)) {
                        return false;
                    }
                    let sums = new SumNormals(places, order, faces, arena.take(<usize>count << 5), this.parts);
                    sums.needs = [placed];
                    let flips = new ReadFlips(task.folds[0], order.rows, arena.take(order.rows));
                    last.push(sums);
                    then.push(flips);
                    needs.push(sums);
                    needs.push(flips);
                    values = new LeanNormals(task, sums.sums, flips.turned);
                } else {
                    if (!isSmallSpan(task.span)) {
                        return false;
                    }
                    let found: FindLies? = null;
                    for (let k = 0; k < lies.length; k++) {
                        found = lies[k].order == order ? lies[k] : found;
                    }
                    if (found == null) {
                        found = new FindLies(order, places, arena.take(<usize>order.rows * LIE));
                        found.needs = [walked, placed];
                        last.push(found);
                        lies.push(found);
                    }
                    needs.push(found);
                    values = new UnfoldValues(task, this.sheetOf(task), found.lies);
                }
            }
            if (values != null) {
                values.needs = needs;
                (i == lead ? first : last).push(values);
            }
            if (i == lead && spatial && task.method != NOTHING && task.span.low >= 0 && <u32>task.span.high < SMALL_PLACE) {
                let count = order.net.count;
                if (!arena.book(<u64>count * 32)) {
                    return false;
                }
                places = new Places(order.net);
                places.small = true;
                places.at = arena.take(<usize>count << 5);
                placed = new FillPlaces(places, task);
                placed.needs = [values == null ? walked : values];
                first.push(placed);
            }
        }
        // Attributes that are only bytes still need the rows of points.
        for (let i = 0; i < walks.length; i++) {
            if (!first.includes(walks[i]) && !then.includes(walks[i])) {
                then.push(walks[i]);
            }
        }
        if (!runSteps(first.concat(then).concat(last), this.parts)) {
            return false;
        }
        this.points = surface.points;
        return this.points <= this.options.maxPoints;
    }

    // Every group of a k-d tree cloud is one tree over all of its attributes' components.
    private readTreeAttributes(): bool {
        let r = this.r;
        let groups = r.u8();
        let starts: Array<i32> = [0];
        for (let g: u32 = 0; g < groups; g++) {
            if (this.readFields(null) == 0) {
                return false;
            }
            starts.push(this.fields.length);
        }
        let points = this.points;
        for (let g: u32 = 0; g < groups; g++) {
            let from = starts[g];
            let to = starts[g + 1];
            let size: u32 = 0;
            for (let i = from; i < to; i++) {
                let field = this.fields[i];
                field.coding = field.dataType == FLOAT32 ? Coding.Quantized : Coding.Integer;
                if ((field.dataType > UINT32 && field.dataType != FLOAT32) || !this.bookField(field)) {
                    return false;
                }
                size += field.components;
            }
            if (!this.arena.book(<u64>points * size * 4)) {
                return false;
            }
            let table = this.arena.take(<usize>points * size * 4);
            if (!readTree(r, this.arena, size, points, table)) {
                return false;
            }
            for (let i = from; i < to; i++) {
                if (!this.readScale(this.fields[i])) {
                    return false;
                }
            }
            let column: usize = 0;
            for (let i = from; i < to; i++) {
                let field = this.fields[i];
                let components = field.components;
                let signed = field.dataType >= INT8 && field.dataType <= INT32 && (field.dataType & 1) == 1;
                let values = this.arena.take(<usize>points * components * 4);
                field.values = values;
                for (let k: u32 = 0; k < components; k++) {
                    let low: i32 = signed ? zigzag(r.varint()) : 0;
                    let at = table + column;
                    for (let p: u32 = 0; p < points; p++) {
                        let v = load<i32>(at);
                        if (signed && v < 0) {
                            return false;
                        }
                        set32(values, p * components + k, <u32>(v + low));
                        at += <usize>size << 2;
                    }
                    column += 4;
                }
            }
            if (r.bad) {
                return false;
            }
        }
        return true;
    }
}

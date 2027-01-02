// Draco meshes and point clouds, decoded to exactly the values that Google's decoder gives.

import { Parallel } from "rive/parallel";

import { Decoded, widthOf } from "./internal/decoder";
import { Arena, get32 } from "./internal/memory";
import { Field, writeField } from "./internal/output";
import { PIECE } from "./internal/plan";
import { Outcome, Step, runSteps } from "./internal/steps";
import { DracoMetadata, DracoMetadataEntry } from "./metadata";
import { DracoEncoder, DracoFile } from "./encoder";
import { DecoderOptions } from "./options";
import { DracoAttributeType, DracoDataType } from "./types";

export { DecoderOptions, DracoAttributeType, DracoDataType, DracoEncoder, DracoFile, DracoMetadata, DracoMetadataEntry };

// A component as a number. Whole numbers of a normalized attribute stand for 0 to 1, or -1 to 1.
function component(p: usize, dataType: i32, normalized: bool): f64 {
    let v: f64 = 0;
    let most: f64 = 1;
    if (dataType == DracoDataType.Int8) {
        v = load<i8>(p);
        most = 127;
    } else if (dataType == DracoDataType.Uint8) {
        v = load<u8>(p);
        most = 255;
    } else if (dataType == DracoDataType.Int16) {
        v = load<i16>(p);
        most = 32767;
    } else if (dataType == DracoDataType.Uint16) {
        v = load<u16>(p);
        most = 65535;
    } else if (dataType == DracoDataType.Int32) {
        v = load<i32>(p);
        most = i32.MAX_VALUE;
    } else if (dataType == DracoDataType.Uint32) {
        v = load<u32>(p);
        most = u32.MAX_VALUE;
    } else if (dataType == DracoDataType.Int64) {
        v = <f64>load<i64>(p);
    } else if (dataType == DracoDataType.Uint64) {
        v = <f64>load<u64>(p);
    } else if (dataType == DracoDataType.Float32) {
        v = load<f32>(p);
    } else if (dataType == DracoDataType.Float64) {
        v = load<f64>(p);
    } else if (dataType == DracoDataType.Bool) {
        v = load<u8>(p);
    }
    return normalized ? max<f64>(v / most, -1) : v;
}

/// One decoded attribute: `numPoints * numComponents` values in the type that the file declares.
export class DracoAttribute {
    /// The id that files refer to it by. A glTF primitive's `KHR_draco_mesh_compression` names its attributes this way.
    uniqueId: u32 = 0;
    /// What it is for, a `DracoAttributeType`.
    attributeType: i32 = -1;
    /// The type of its components, a `DracoDataType`.
    dataType: i32 = 0;
    /// How many components each point has.
    numComponents: i32 = 0;
    /// Whether whole numbers stand for fractions, as in colors of four bytes.
    normalized: bool = false;
    /// The values, one point after the other.
    data: ArrayBuffer = new ArrayBuffer(0);
    /// Metadata that belongs to this attribute, or null.
    metadata: DracoMetadata? = null;

    /// The values as floats: a view of `data` if they are floats already, or else a copy. Normalized numbers are
    /// not divided.
    toFloat32(): Float32Array {
        if (this.dataType == DracoDataType.Float32) {
            return Float32Array.wrap(this.data);
        }
        let width = <i32>widthOf(this.dataType);
        let out = new Float32Array(width > 0 ? this.data.byteLength / width : 0);
        let from = changetype<usize>(this.data);
        for (let i = 0; i < out.length; i++) {
            store<f32>(out.dataStart + (<usize>i << 2), <f32>component(from + <usize>(i * width), this.dataType, false));
        }
        return out;
    }
}

/// A decoded mesh or point cloud. Check `ok` first.
export class DracoMesh {
    /// Whether the file was read. If not, `error` says why and everything else is empty.
    ok: bool = false;
    /// What is wrong with the file.
    error: string = "";
    /// How many points, or vertices, there are.
    numPoints: i32 = 0;
    /// How many triangles there are. A point cloud has none.
    numFaces: i32 = 0;
    /// Whether the file holds a point cloud.
    isPointCloud: bool = false;
    /// Three points for each triangle.
    faces: Int32Array = new Int32Array(0);
    /// Every attribute, in the file's order.
    attributes: Array<DracoAttribute> = [];
    /// Metadata of the whole file, or null.
    metadata: DracoMetadata? = null;
    private floats: Map<i32, Float32Array> = new Map<i32, Float32Array>();

    /// Positions, or null. They have three floats for each point unless the attribute says otherwise.
    get positions(): Float32Array? {
        return this.named(DracoAttributeType.Position);
    }

    /// Normals, or null, with three floats for each point as a rule.
    get normals(): Float32Array? {
        return this.named(DracoAttributeType.Normal);
    }

    /// The first texture coordinates, or null, with two floats for each point as a rule.
    get texcoords(): Float32Array? {
        return this.named(DracoAttributeType.TexCoord);
    }

    /// The first colors as floats, or null. Colors of four bytes go from 0 to 255, and only `decodeVertices` divides them.
    get colors(): Float32Array? {
        return this.named(DracoAttributeType.Color);
    }

    /// The attribute that a glTF file refers to by this id, or null.
    attributeById(uniqueId: u32): DracoAttribute? {
        for (let i = 0; i < this.attributes.length; i++) {
            if (this.attributes[i].uniqueId == uniqueId) {
                return this.attributes[i];
            }
        }
        return null;
    }

    /// The first attribute of a type, or null.
    attributeOf(type: DracoAttributeType): DracoAttribute? {
        for (let i = 0; i < this.attributes.length; i++) {
            if (this.attributes[i].attributeType == type) {
                return this.attributes[i];
            }
        }
        return null;
    }

    private named(type: DracoAttributeType): Float32Array? {
        if (this.floats.has(type)) {
            return this.floats.get(type);
        }
        let attribute = this.attributeOf(type);
        if (attribute == null) {
            return null;
        }
        let floats = attribute.toFloat32();
        this.floats.set(type, floats);
        return floats;
    }
}

class LayoutEntry {
    constructor(
        public byId: bool,
        // A unique id or a DracoAttributeType.
        public which: u32,
        public offset: i32,
        public components: i32) {}
}

/// Where the attributes of an interleaved vertex go. Everything in it is a float.
///
/// ```ts
/// let layout = new VertexLayout(32)
///     .add(DracoAttributeType.Position, 0, 3)
///     .add(DracoAttributeType.Normal, 12, 3)
///     .add(DracoAttributeType.TexCoord, 24, 2);
/// ```
export class VertexLayout {
    /// @internal
    entries: Array<LayoutEntry> = [];

    constructor(
        /// The bytes from one vertex to the next, a multiple of 4.
        public readonly stride: i32) {}

    /// Puts the first attribute of a type `offset` bytes into the vertex.
    add(type: DracoAttributeType, offset: i32, components: i32): VertexLayout {
        return this.put(new LayoutEntry(false, <u32>type, offset, components));
    }

    /// Puts the attribute with a unique id `offset` bytes into the vertex.
    addById(uniqueId: u32, offset: i32, components: i32): VertexLayout {
        return this.put(new LayoutEntry(true, uniqueId, offset, components));
    }

    private put(entry: LayoutEntry): VertexLayout {
        assert((this.stride & 3) == 0 && this.stride > 0, "a stride is a multiple of 4");
        assert(entry.offset >= 0 && (entry.offset & 3) == 0 && entry.offset <= this.stride &&
            entry.components > 0 && entry.components <= (this.stride - entry.offset) >> 2, "an attribute has to fit into the vertex");
        this.entries.push(entry);
        return this;
    }
}

/// A mesh as buffers for the GPU. Check `ok` first.
export class DracoVertices {
    /// Whether the file was read. If not, `error` says why.
    ok: bool = false;
    /// What is wrong with the file.
    error: string = "";
    /// How many vertices there are.
    numPoints: i32 = 0;
    /// How many triangles there are.
    numFaces: i32 = 0;
    /// The vertices, laid out as asked. Normalized numbers become fractions, and what the file does not have is 0.
    vertices: ArrayBuffer = new ArrayBuffer(0);
    /// The indices, padded to a multiple of 4 bytes.
    indices: ArrayBuffer = new ArrayBuffer(0);
    /// The bytes of an index: 2 up to 65535 vertices, or else 4.
    indexSize: i32 = 2;
    /// For each attribute of the layout, whether the file has it.
    found: Array<bool> = [];
}

// Writes an attribute for every point, as floats if components says how many of them.
class WriteValues extends Step {
    private width: u32;
    private row: u32;

    constructor(
        private field: Field,
        private points: u32,
        private out: usize,
        private stride: i32,
        private components: u32 = 0,
        private spare: usize = 0) {
        super();
        this.width = widthOf(field.dataType);
        this.row = field.components * this.width;
        this.pieces = (points + PIECE - 1) / PIECE;
    }

    override work(piece: u32): Outcome {
        let field = this.field;
        let from = piece * PIECE;
        let to = min(from + PIECE, this.points);
        let out = this.out + <usize>from * this.stride;
        if (this.components == 0) {
            writeField(field, from, to, out, this.stride, this.width);
            return Outcome.Done;
        }
        let values = this.spare + <usize>from * this.row;
        writeField(field, from, to, values, this.row, this.width);
        let shared = min(this.components, field.components);
        for (let p = from; p < to; p++) {
            for (let k: u32 = 0; k < shared; k++) {
                store<f32>(out + (<usize>k << 2), <f32>component(values + <usize>(k * this.width), field.dataType, field.normalized));
            }
            values += this.row;
            out += this.stride;
        }
        return Outcome.Done;
    }
}

// Smaller files are done before other cores have started.
const FEW_BYTES: i32 = 8192;

/// Decodes one file after the other and keeps its working memory between them. For a single file, `decode` is enough.
export class DracoDecoder {
    private arena: Arena = new Arena();

    constructor(
        /// Limits for every file that this decodes.
        public options: DecoderOptions = new DecoderOptions()) {}

    private read(data: ArrayBuffer): Decoded {
        let parts = data.byteLength < FEW_BYTES ? 1 : max(min(this.options.maxCores, Parallel.size()), 1);
        let read = new Decoded(data, this.arena, this.options, parts);
        return read.parts > 1 && read.error.length > 0 ? new Decoded(data, this.arena, this.options, 1) : read;
    }

    /// Decodes a file into one array for each attribute.
    decode(data: ArrayBuffer): DracoMesh {
        let out = new DracoMesh();
        let read = this.read(data);
        if (read.error.length > 0) {
            out.error = read.error;
            return out;
        }
        out.ok = true;
        out.numPoints = <i32>read.points;
        out.numFaces = <i32>read.faces;
        out.isPointCloud = read.isCloud;
        out.faces = read.indices;
        out.metadata = read.metadata;
        let steps: Array<Step> = [];
        for (let i = 0; i < read.fields.length; i++) {
            let field = read.fields[i];
            let attribute = new DracoAttribute();
            attribute.uniqueId = field.uniqueId;
            attribute.attributeType = field.attributeType;
            attribute.dataType = field.dataType;
            attribute.numComponents = <i32>field.components;
            attribute.normalized = field.normalized;
            let id = read.attributeIds.indexOf(field.uniqueId);
            if (id >= 0) {
                attribute.metadata = read.attributeMetadata[id];
            }
            let stride = field.components * widthOf(field.dataType);
            attribute.data = new ArrayBuffer(<i32>(read.points * stride));
            steps.push(new WriteValues(field, read.points, changetype<usize>(attribute.data), stride));
            out.attributes.push(attribute);
        }
        runSteps(steps, read.parts);
        return out;
    }

    /// Decodes a file straight into one buffer of interleaved vertices and one of indices.
    decodeVertices(data: ArrayBuffer, layout: VertexLayout): DracoVertices {
        let out = new DracoVertices();
        let read = this.read(data);
        let points = read.points;
        if (read.error.length == 0 && !this.arena.book(<u64>points * layout.stride)) {
            read.error = "The vertices take more memory than the options allow.";
        }
        if (read.error.length > 0) {
            out.error = read.error;
            return out;
        }
        out.ok = true;
        out.numPoints = <i32>points;
        out.numFaces = <i32>read.faces;
        out.vertices = new ArrayBuffer(<i32>points * layout.stride);
        let steps: Array<Step> = [];
        for (let i = 0; i < layout.entries.length; i++) {
            let entry = layout.entries[i];
            let field: Field? = null;
            for (let k = 0; k < read.fields.length && field == null; k++) {
                let candidate = read.fields[k];
                if (entry.byId ? candidate.uniqueId == entry.which : <u32>candidate.attributeType == entry.which) {
                    field = candidate;
                }
            }
            out.found.push(field != null);
            if (field != null) {
                let isFloats = field.dataType == DracoDataType.Float32 && <u32>entry.components == field.components;
                let spare = isFloats ? 0 : this.arena.take(<usize>points * field.components * widthOf(field.dataType));
                steps.push(new WriteValues(field, points, changetype<usize>(out.vertices) + <usize>entry.offset, layout.stride,
                    isFloats ? 0 : entry.components, spare));
            }
        }
        runSteps(steps, read.parts);
        let count = read.faces * 3;
        let from = read.indices.dataStart;
        if (points > 0xffff) {
            out.indexSize = 4;
            out.indices = read.indices.buffer;
            return out;
        }
        out.indices = new ArrayBuffer(<i32>(((count << 1) + 3) & ~3));
        let to = changetype<usize>(out.indices);
        for (let i: u32 = 0; i < count; i++) {
            store<u16>(to + (<usize>i << 1), <u16>get32(from, i));
        }
        return out;
    }
}

/// Decodes a Draco file: a `.drc`, or the bytes of a glTF buffer view that `KHR_draco_mesh_compression` names.
///
/// ```ts
/// let mesh = decode(context.blob("bunny")!.toArrayBuffer());
/// if (mesh.ok) {
///     let positions = mesh.positions!;
/// }
/// ```
export function decode(data: ArrayBuffer, options: DecoderOptions = new DecoderOptions()): DracoMesh {
    return new DracoDecoder(options).decode(data);
}

/// Decodes a Draco file straight into buffers for the GPU.
///
/// ```ts
/// let layout = new VertexLayout(24)
///     .add(DracoAttributeType.Position, 0, 3)
///     .add(DracoAttributeType.Normal, 12, 3);
/// let mesh = decodeVertices(bytes, layout);
/// ```
export function decodeVertices(
    data: ArrayBuffer, layout: VertexLayout, options: DecoderOptions = new DecoderOptions()): DracoVertices {
    return new DracoDecoder(options).decodeVertices(data, layout);
}

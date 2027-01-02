// What verify's node scripts call: decode a file from raw memory and look at the result.

import { Parallel } from "rive/parallel";

import { DecoderOptions, DracoAttributeType, DracoDecoder, DracoEncoder, DracoFile, DracoMesh, DracoMetadata, DracoMetadataEntry, DracoVertices, VertexLayout }
    from "../lib/draco";
import { runSteps } from "../lib/internal/steps";

const nothing = new ArrayBuffer(0);
const noMesh = new DracoMesh();
const noVertices = new DracoVertices();
const options = new DecoderOptions();
options.maxMemory = 160 << 20;
let input: ArrayBuffer = nothing;
let mesh: DracoMesh = noMesh;
let vertices: DracoVertices = noVertices;
let mark: usize = 0;

// Memory that stays. Comes before every alloc.
export function keep(size: i32): usize {
    return changetype<usize>(new ArrayBuffer(size));
}

export function setCores(count: i32): void {
    options.maxCores = count;
}

// Makes what parallel calls keep between them, which alloc would give back. Answers how many parts they get.
export function warmUp(): i32 {
    runSteps([], Parallel.size());
    return Parallel.size();
}

// Gives back the memory of the last decode, as a frame's end does.
export function alloc(size: i32): usize {
    if (mark == 0) {
        mark = __mark();
    } else {
        input = nothing;
        mesh = noMesh;
        vertices = noVertices;
        __resetTo(mark);
    }
    input = new ArrayBuffer(size);
    return changetype<usize>(input);
}

export function decode(): i32 {
    mesh = new DracoDecoder(options).decode(input);
    return mesh.ok ? 1 : 0;
}

// Positions, normals and texture coordinates in vertices of 32 bytes.
export function decodeVertices(): i32 {
    let layout = new VertexLayout(32)
        .add(DracoAttributeType.Position, 0, 3)
        .add(DracoAttributeType.Normal, 12, 3)
        .add(DracoAttributeType.TexCoord, 24, 2);
    vertices = new DracoDecoder(options).decodeVertices(input, layout);
    return vertices.ok ? 1 : 0;
}

export function verticesPtr(): usize {
    return changetype<usize>(vertices.vertices);
}

export function indicesPtr(): usize {
    return changetype<usize>(vertices.indices);
}

export function indexSize(): i32 {
    return vertices.indexSize;
}

export function numPoints(): i32 {
    return mesh.numPoints;
}

export function numFaces(): i32 {
    return mesh.numFaces;
}

export function facesPtr(): usize {
    return mesh.faces.dataStart;
}

function countEntries(metadata: DracoMetadata): i32 {
    let n = metadata.entries.length;
    for (let i = 0; i < metadata.children.length; i++) {
        n += countEntries(metadata.children[i]);
    }
    return n;
}

export function numEntries(): i32 {
    let metadata = mesh.metadata;
    return metadata == null ? 0 : countEntries(metadata);
}

export function numAttributes(): i32 {
    return mesh.attributes.length;
}

// Word k of attribute i: id, type, data type, components, normalized, bytes, and where they are.
export function attribute(i: i32, k: i32): u32 {
    let a = mesh.attributes[i];
    if (k == 0) return a.uniqueId;
    if (k == 1) return a.attributeType;
    if (k == 2) return a.dataType;
    if (k == 3) return a.numComponents;
    if (k == 4) return a.normalized ? 1 : 0;
    if (k == 5) return a.data.byteLength;
    return changetype<usize>(a.data);
}

export function errorPtr(): usize {
    return changetype<usize>(mesh.error);
}

export function errorLength(): i32 {
    return mesh.error.length;
}

let file: DracoFile = new DracoFile();

// Encodes the mesh that decode gave, with this many bits for positions, normals, texture coordinates and the rest.
export function encode(position: i32, normal: i32, texcoord: i32, other: i32, keepOrder: i32, metadata: i32): i32 {
    let encoder = new DracoEncoder();
    encoder.keepOrder = keepOrder != 0;
    if (metadata != 0) {
        let note = new DracoMetadata();
        note.entries.push(DracoMetadataEntry.ofText("made by", "draco"));
        let child = new DracoMetadata();
        child.name = "child";
        child.entries.push(DracoMetadataEntry.ofText("k", "v"));
        note.children.push(child);
        encoder.metadata = note;
    }
    for (let i = 0; i < mesh.attributes.length; i++) {
        let a = mesh.attributes[i];
        if (a.dataType == 9) {
            let bits = a.attributeType == 0 ? position : a.attributeType == 1 ? normal : a.attributeType == 3 ? texcoord : other;
            encoder.add(<DracoAttributeType>a.attributeType, a.numComponents, a.toFloat32(), bits);
        } else {
            let floats = a.toFloat32();
            let ints = new Int32Array(floats.length);
            for (let k = 0; k < ints.length; k++) {
                ints[k] = <i32>floats[k];
            }
            encoder.addIntegers(<DracoAttributeType>a.attributeType, a.numComponents, ints, a.dataType, a.normalized);
        }
    }
    file = mesh.isPointCloud ? encoder.encodePoints() : encoder.encode(mesh.faces);
    return file.ok ? 1 : 0;
}

export function filePtr(): usize {
    return changetype<usize>(file.data);
}

export function fileSize(): i32 {
    return file.data.byteLength;
}

export function fileErrorPtr(): usize {
    return changetype<usize>(file.error);
}

export function fileErrorLength(): i32 {
    return file.error.length;
}

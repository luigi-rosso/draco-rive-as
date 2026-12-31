// Encoding: a wavy sheet with normals, texture coordinates and a color for each vertex.

import { DracoAttributeType, DracoDataType, DracoEncoder, DracoFile, DracoMetadata, DracoMetadataEntry } from "../lib/draco";

const SIDE: i32 = 33;

export const SHEET_POINTS: i32 = SIDE * SIDE;
export const SHEET_TRIANGLES: i32 = (SIDE - 1) * (SIDE - 1) * 2;
// What the sheet takes without compression, with indices of two bytes.
export const SHEET_BYTES: i32 = SHEET_POINTS * 36 + SHEET_TRIANGLES * 6;

export class EncodedSheet {
    file: DracoFile = new DracoFile();
    colorId: i32 = 0;
}

export function encodeSheet(positionBits: i32, keepOrder: bool): EncodedSheet {
    let positions = new Float32Array(SHEET_POINTS * 3);
    let normals = new Float32Array(SHEET_POINTS * 3);
    let texcoords = new Float32Array(SHEET_POINTS * 2);
    let colors = new Int32Array(SHEET_POINTS * 4);
    for (let i = 0; i < SHEET_POINTS; i++) {
        let u = <f32>(i % SIDE) / <f32>(SIDE - 1);
        let v = <f32><i32>(i / SIDE) / <f32>(SIDE - 1);
        positions[i * 3] = u;
        positions[i * 3 + 1] = Mathf.sin(u * 6) * <f32>0.1;
        positions[i * 3 + 2] = v;
        let slope = Mathf.cos(u * 6) * <f32>0.6;
        let long = Mathf.sqrt(slope * slope + 1);
        normals[i * 3] = -slope / long;
        normals[i * 3 + 1] = <f32>1 / long;
        texcoords[i * 2] = u;
        texcoords[i * 2 + 1] = v;
        colors[i * 4] = 200;
        colors[i * 4 + 3] = 255;
    }
    let indices = new Int32Array(SHEET_TRIANGLES * 3);
    let at = 0;
    for (let z = 0; z < SIDE - 1; z++) {
        for (let x = 0; x < SIDE - 1; x++) {
            let a = z * SIDE + x;
            let corners: Array<i32> = [a, a + SIDE, a + 1, a + 1, a + SIDE, a + SIDE + 1];
            for (let k = 0; k < 6; k++) {
                indices[at++] = corners[k];
            }
        }
    }

    let encoder = new DracoEncoder();
    encoder.keepOrder = keepOrder;
    encoder.add(DracoAttributeType.Position, 3, positions, positionBits);
    encoder.add(DracoAttributeType.Normal, 3, normals);
    encoder.add(DracoAttributeType.TexCoord, 2, texcoords);
    let result = new EncodedSheet();
    result.colorId = encoder.addIntegers(DracoAttributeType.Color, 4, colors, DracoDataType.Uint8, true);

    let metadata = new DracoMetadata();
    metadata.entries.push(DracoMetadataEntry.ofText("name", "sheet"));
    encoder.metadata = metadata;

    result.file = encoder.encode(indices);
    return result;
}

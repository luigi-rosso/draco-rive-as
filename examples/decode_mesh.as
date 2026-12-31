// Decoding: attributes by what they are for, or by the ids that a glTF file names.

import { DracoAttributeType, DracoMesh, decode } from "../lib/draco";

export class DecodeResult {
    ok: bool = false;
    triangles: i32 = 0;
    // The largest x of all corners.
    right: f32 = 0;
    hasNormals: bool = false;
    colorOfFirst: f32 = 0;
    error: string = "";
}

export function decodeMesh(data: ArrayBuffer, colorId: u32): DecodeResult {
    let result = new DecodeResult();
    let mesh: DracoMesh = decode(data);
    result.ok = mesh.ok;
    if (!mesh.ok) {
        result.error = mesh.error;
        return result;
    }
    result.triangles = mesh.numFaces;
    result.hasNormals = mesh.attributeOf(DracoAttributeType.Normal) != null;

    let positions = mesh.positions!;
    for (let i = 0; i < mesh.faces.length; i++) {
        result.right = Mathf.max(result.right, positions[mesh.faces[i] * 3]);
    }

    // glTF names Draco attributes by id. toFloat32 also takes colors of whole numbers.
    let colors = mesh.attributeById(colorId);
    if (colors != null) {
        result.colorOfFirst = colors.toFloat32()[0];
    }
    return result;
}

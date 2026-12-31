// A point cloud: points without triangles. A k-d tree makes it small and gives up its order.

import { DracoAttributeType, DracoEncoder, DracoFile, DracoMesh, decode } from "../lib/draco";

export const CLOUD_POINTS: i32 = 2000;

export class CloudResult {
    small: DracoFile = new DracoFile();
    ordered: DracoFile = new DracoFile();
    cloud: DracoMesh = new DracoMesh();
    // The largest distance between a point and its copy in the file that keeps the order.
    error: f32 = 0;
}

export function pointCloud(): CloudResult {
    // Points on a ball, along a spiral.
    let positions = new Float32Array(CLOUD_POINTS * 3);
    for (let i = 0; i < CLOUD_POINTS; i++) {
        let y = <f32>1 - <f32>(i * 2 + 1) / <f32>CLOUD_POINTS;
        let r = Mathf.sqrt(<f32>1 - y * y);
        let angle = <f32>i * <f32>2.399963;
        positions[i * 3] = Mathf.cos(angle) * r;
        positions[i * 3 + 1] = y;
        positions[i * 3 + 2] = Mathf.sin(angle) * r;
    }

    let encoder = new DracoEncoder();
    encoder.add(DracoAttributeType.Position, 3, positions, 12);
    let result = new CloudResult();
    result.small = encoder.encodePoints();
    encoder.keepOrder = true;
    result.ordered = encoder.encodePoints();

    result.cloud = decode(result.small.data);
    let copy = decode(result.ordered.data).positions!;
    for (let i = 0; i < copy.length; i++) {
        result.error = Mathf.max(result.error, Mathf.abs(copy[i] - positions[i]));
    }
    return result;
}

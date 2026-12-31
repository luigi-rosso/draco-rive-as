// Straight to the GPU: one buffer of interleaved vertices and one of indices, as a render pipeline takes them.

import { DecoderOptions, DracoAttributeType, DracoDecoder, DracoVertices, VertexLayout } from "../lib/draco";

export function interleaved(files: Array<ArrayBuffer>): Array<DracoVertices> {
    // Position, normal and texture coordinates in 32 bytes.
    let layout = new VertexLayout(32)
        .add(DracoAttributeType.Position, 0, 3)
        .add(DracoAttributeType.Normal, 12, 3)
        .add(DracoAttributeType.TexCoord, 24, 2);

    // A decoder keeps its working memory for the next file, and refuses files past its limits.
    let options = new DecoderOptions();
    options.maxPoints = 100000;
    let decoder = new DracoDecoder(options);

    let out: Array<DracoVertices> = [];
    for (let i = 0; i < files.length; i++) {
        out.push(decoder.decodeVertices(files[i], layout));
    }
    return out;
}

# Draco

Small 3D meshes and point clouds: [Draco](https://github.com/google/draco) files, read and written in AnimaScript.
Every file decodes to exactly the bytes that Google's decoder gives.

![A fish of 3,850 triangles, decoded from 6.5 KB](artboard://Mesh)

- **[Source, examples and checks](https://github.com/luigi-rosso/draco-rive-as)** on GitHub.

## What's in it

- **A decoder** for `.drc` files and the Draco meshes inside glTF: every attribute, every compression level
- **An encoder** for triangles and points, whose files any Draco decoder reads
- **Point clouds**, both ways
- **Buffers for the GPU**: interleaved vertices and indices in one call
- **Several cores** for large meshes, without any setup
- **Metadata**, both ways
- **Limits** on points, faces and memory, so a damaged file gives an error and never a crash

Old files, with a bitstream version below 2.2, are not supported.

## Quick start

Add the library to your project:

```sh
rive library add @rive/draco
```

Then decode a file that is in your project as a blob:

```ts
import { decode } from "lib:draco/draco";

let mesh = decode(context.blob("fish")!.toArrayBuffer());
if (mesh.ok) {
    let positions = mesh.positions!; // three floats for each point
    let faces = mesh.faces;          // three points for each triangle
} else {
    context.log(mesh.error);
}
```

- `normals`, `texcoords` and `colors` work the same way, and are null if the file has none.
- For glTF, pass the bytes of the buffer view that `KHR_draco_mesh_compression` names, and find each attribute by its
  id with `mesh.attributeById(id)`.
- Meshes of more than 8 KB decode on up to four cores where the device and the page allow threads. Set `maxCores` in
  `DecoderOptions` for more or fewer. The result is the same on any number.
- Decode one large file per frame. Working memory is given back when a frame ends.

## Straight to the GPU

```ts
import { DracoAttributeType, VertexLayout, decodeVertices } from "lib:draco/draco";

let layout = new VertexLayout(32)
    .add(DracoAttributeType.Position, 0, 3)
    .add(DracoAttributeType.Normal, 12, 3)
    .add(DracoAttributeType.TexCoord, 24, 2);
let mesh = decodeVertices(bytes, layout);
// mesh.vertices, mesh.indices and mesh.indexSize are ready to upload.
```

## Make files smaller

![The same fish with 4, 5, 6 and 10 bits for each coordinate, and how large each file is](artboard://Bits)

Fewer bits give smaller files and coarser shapes. The fish above is encoded four times when its scene starts.

```ts
import { DracoAttributeType, DracoEncoder } from "lib:draco/draco";

let encoder = new DracoEncoder();
encoder.add(DracoAttributeType.Position, 3, positions, 12); // 12 bits
encoder.add(DracoAttributeType.Normal, 3, normals);
let file = encoder.encode(indices);
if (file.ok) {
    let bytes = file.data;
}
```

- Without a number of bits, positions get 14, normals 10, colors 8 and everything else 12. 0 bits keep floats as they are.
- `addIntegers` takes joints, colors of four bytes and other whole numbers, and never changes them.
- Points and triangles come back in another order. Set `encoder.keepOrder = true` if yours has to stay, at some cost in size.

## Point clouds

![6,000 points scattered over the fish, each with a shade of its own](artboard://Points)

```ts
let encoder = new DracoEncoder();
encoder.add(DracoAttributeType.Position, 3, positions, 11);
let cloud = decode(encoder.encodePoints().data);
```

## License

Apache 2.0, like Draco itself. Draco is copyright The Draco Authors. Parts follow the Draco codec in
[blood-3d-formats](https://github.com/needle-tools/blood-3d-formats) by Needle Tools. The fish is Microsoft's
BarramundiFish from the Khronos glTF sample models, in the public domain (CC0).

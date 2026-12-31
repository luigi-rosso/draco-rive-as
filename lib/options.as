/// Limits for files that you do not trust. A file past any of them is refused. They bound memory and not time: a small
/// file made to be slow can take seconds.
export class DecoderOptions {
    /// The most points, or vertices, that a file may have.
    maxPoints: u32 = 2000000;
    /// The most triangles that a file may have.
    maxFaces: u32 = 4000000;
    /// About the most bytes of memory that decoding may take, with the decoded values.
    maxMemory: u32 = 512 << 20;
}

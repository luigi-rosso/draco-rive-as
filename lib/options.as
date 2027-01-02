/// Limits for files that you do not trust. A file past any of them is refused. A small file can
/// hold anything up to them, so lower limits also bound the time that decoding takes.
export class DecoderOptions {
    /// The most points, or vertices, that a file may have.
    maxPoints: u32 = 2000000;
    /// The most triangles that a file may have.
    maxFaces: u32 = 4000000;
    /// About the most bytes of memory that decoding may take, with the decoded values.
    maxMemory: u32 = 512 << 20;
    /// The most cores that decode a large mesh together. The result is the same on any number of them, and scripts that
    /// run in a job get one.
    maxCores: i32 = 4;
}

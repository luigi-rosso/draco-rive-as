// What attributes are for and what they are made of, as Draco numbers both.

/// What an attribute is for.
export enum DracoAttributeType {
    Position = 0,
    Normal = 1,
    Color = 2,
    TexCoord = 3,
    /// Anything else, such as joints, weights and tangents.
    Generic = 4,
}

/// The type of an attribute's components.
export enum DracoDataType {
    Int8 = 1,
    Uint8 = 2,
    Int16 = 3,
    Uint16 = 4,
    Int32 = 5,
    Uint32 = 6,
    Int64 = 7,
    Uint64 = 8,
    Float32 = 9,
    Float64 = 10,
    Bool = 11,
}

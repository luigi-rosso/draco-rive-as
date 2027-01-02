/// @internal

// Turns decoded integers into the values that they stand for, one element per point.

import { get32 } from "./memory";

// How a field's integers become its values: as they are, scaled, a direction, or not integers but bytes.
export enum Coding {
    Bytes = 0,
    Integer = 1,
    Quantized = 2,
    Octahedral = 3,
}

export class Field {
    uniqueId: u32 = 0;
    attributeType: i32 = 0;
    dataType: i32 = 0;
    components: u32 = 0;
    normalized: bool = false;
    coding: i32 = 0;
    // Rows of 32 bit integers, two to a row for a direction, or the bytes of the file.
    values: usize = 0;
    rows: u32 = 0;
    // Per point: its row. 0 if every point has its own.
    pointRows: usize = 0;
    // Quantized: where the lowest values are kept. Directions use only scale.
    lows: StaticArray<f32> = [];
    scale: f32 = 0;
}

@inline function rowOf(pointRows: usize, p: u32): u32 {
    return pointRows == 0 ? p : get32(pointRows, p);
}

@inline function scaled(field: Field, from: u32, to: u32, out: usize, stride: usize, size: u32): void {
    let values = field.values;
    let pointRows = field.pointRows;
    let scale = field.scale;
    let low0 = field.lows[0];
    let low1 = field.lows[1];
    let low2: f32 = size > 2 ? field.lows[2] : 0;
    for (let p = from; p < to; p++) {
        let v = values + (<usize>(rowOf(pointRows, p) * size) << 2);
        store<f32>(out, <f32>load<i32>(v) * scale + low0);
        store<f32>(out, <f32>load<i32>(v, 4) * scale + low1, 4);
        if (size > 2) {
            store<f32>(out, <f32>load<i32>(v, 8) * scale + low2, 8);
        }
        out += stride;
    }
}

function scaled2(field: Field, from: u32, to: u32, out: usize, stride: usize): void {
    scaled(field, from, to, out, stride, 2);
}

function scaled3(field: Field, from: u32, to: u32, out: usize, stride: usize): void {
    scaled(field, from, to, out, stride, 3);
}

function scaledAny(field: Field, from: u32, to: u32, out: usize, stride: usize): void {
    let size = field.components;
    for (let p = from; p < to; p++) {
        let v = field.values + (<usize>(rowOf(field.pointRows, p) * size) << 2);
        for (let k: u32 = 0; k < size; k++) {
            store<f32>(out + (<usize>k << 2), <f32>load<i32>(v + (<usize>k << 2)) * field.scale + field.lows[k]);
        }
        out += stride;
    }
}

// Just below a millionth, where Draco calls a direction 0.
const TINY: f32 = 1e-6;

@inline function direction(v: usize, scale: f32, out: usize): void {
    let y = <f32>load<i32>(v) * scale - <f32>1;
    let z = <f32>load<i32>(v, 4) * scale - <f32>1;
    let x = <f32>1 - abs<f32>(y) - abs<f32>(z);
    let fold = select<f32>(-x, 0, x < 0);
    y += select<f32>(fold, -fold, y < 0);
    z += select<f32>(fold, -fold, z < 0);
    let long = x * x + y * y + z * z;
    let k = select<f32>(0, <f32>1 / sqrt<f32>(long), long < TINY);
    store<f32>(out, x * k);
    store<f32>(out, y * k, 4);
    store<f32>(out, z * k, 8);
}

function directions(field: Field, from: u32, to: u32, out: usize, stride: usize): void {
    let values = field.values;
    let pointRows = field.pointRows;
    let scale = field.scale;
    for (let p = from; p < to; p++) {
        direction(values + (<usize>rowOf(pointRows, p) << 3), scale, out);
        out += stride;
    }
}

// Integers in their own type, whose low bytes are right for every width.
function integers(field: Field, from: u32, to: u32, out: usize, stride: usize, width: u32): void {
    let size = field.components;
    for (let p = from; p < to; p++) {
        let v = field.values + (<usize>(rowOf(field.pointRows, p) * size) << 2);
        if (width == 4) {
            for (let k: usize = 0; k < <usize>size << 2; k += 4) {
                store<u32>(out + k, load<u32>(v + k));
            }
        } else if (width == 2) {
            for (let k: usize = 0; k < size; k++) {
                store<u16>(out + (k << 1), load<u16>(v + (k << 2)));
            }
        } else {
            for (let k: usize = 0; k < size; k++) {
                store<u8>(out + k, load<u8>(v + (k << 2)));
            }
        }
        out += stride;
    }
}

function bytes(field: Field, from: u32, to: u32, out: usize, stride: usize, width: u32): void {
    let size = <usize>(field.components * width);
    if (field.pointRows == 0 && stride == size) {
        memory.copy(out, field.values + <usize>from * size, <usize>(to - from) * size);
        return;
    }
    for (let p = from; p < to; p++) {
        memory.copy(out, field.values + <usize>rowOf(field.pointRows, p) * size, size);
        out += stride;
    }
}

// Writes a field's values for a range of points in the type that the file gives them, a stride of bytes apart.
export function writeField(field: Field, from: u32, to: u32, out: usize, stride: usize, width: u32): void {
    if (field.coding == Coding.Bytes) {
        bytes(field, from, to, out, stride, width);
    } else if (field.coding == Coding.Integer) {
        integers(field, from, to, out, stride, width);
    } else if (field.coding == Coding.Octahedral) {
        directions(field, from, to, out, stride);
    } else if (field.components == 3) {
        scaled3(field, from, to, out, stride);
    } else if (field.components == 2) {
        scaled2(field, from, to, out, stride);
    } else {
        scaledAny(field, from, to, out, stride);
    }
}

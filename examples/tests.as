// Runs every example and checks that it shows what it says. examples/check.sh runs this suite with rive --test.

import { Tests } from "rive/test";
import { DracoAttributeType, DracoDataType, DracoEncoder, DracoMetadata, DracoMetadataEntry, decode } from "../lib/draco";
import { decodeMesh } from "./decode_mesh";
import { SHEET_BYTES, SHEET_POINTS, SHEET_TRIANGLES, encodeSheet } from "./encode_mesh";
import { interleaved } from "./interleaved";
import { CLOUD_POINTS, pointCloud } from "./point_cloud";

export class ExampleTests extends Tests {
    override run(): void {
        test("encode and decode: the sheet comes back from less than a tenth of its size", (expect) => {
            let sheet = encodeSheet(12, false);
            expect.that(sheet.file.ok).is(true);
            expect.that(sheet.file.numPoints).is(SHEET_POINTS);
            expect.that(sheet.file.data.byteLength * 10).lessThan(SHEET_BYTES);
            let result = decodeMesh(sheet.file.data, sheet.colorId);
            expect.that(result.ok).is(true);
            expect.that(result.triangles).is(SHEET_TRIANGLES);
            expect.that(result.hasNormals).is(true);
            expect.that(Mathf.abs(result.right - 1)).lessThan(0.001);
            expect.that(result.colorOfFirst).is(200);
        });

        test("metadata comes back", (expect) => {
            let mesh = decode(encodeSheet(12, false).file.data);
            expect.that(mesh.metadata!.find("name")!.text).is("sheet");
        });

        test("keepOrder: points and triangles stay where they were", (expect) => {
            let mesh = decode(encodeSheet(12, true).file.data);
            expect.that(mesh.numPoints).is(SHEET_POINTS);
            expect.that(mesh.faces[1]).is(33);
            expect.that(Mathf.abs(mesh.positions![3] - <f32>0.03125)).lessThan(0.001);
        });

        test("0 bits keep positions exactly as they are", (expect) => {
            let mesh = decode(encodeSheet(0, true).file.data);
            expect.that(mesh.positions![3]).is(0.03125);
        });

        test("interleaved: vertices of 32 bytes and indices of 2", (expect) => {
            let sheet = encodeSheet(12, false).file.data;
            let meshes = interleaved([sheet, sheet]);
            for (let i = 0; i < 2; i++) {
                expect.that(meshes[i].ok).is(true);
                expect.that(meshes[i].vertices.byteLength).is(SHEET_POINTS * 32);
                expect.that(meshes[i].indexSize).is(2);
                let floats = Float32Array.wrap(meshes[i].vertices);
                let long = Mathf.sqrt(floats[3] * floats[3] + floats[4] * floats[4] + floats[5] * floats[5]);
                expect.that(Mathf.abs(long - 1)).lessThan(0.001);
            }
        });

        test("point cloud: the tree is smaller than the list, and nothing gets lost", (expect) => {
            let result = pointCloud();
            expect.that(result.cloud.isPointCloud).is(true);
            expect.that(result.cloud.numPoints).is(CLOUD_POINTS);
            expect.that(result.small.data.byteLength).lessThan(result.ordered.data.byteLength);
            expect.that(result.error).lessThan(0.001);
        });

        test("damaged files and bad input are refused with a reason", (expect) => {
            let sheet = encodeSheet(12, false);
            let damaged = decodeMesh(sheet.file.data.slice(0, sheet.file.data.byteLength / 2), 0);
            expect.that(damaged.ok).is(false);
            expect.that(damaged.error.length).greaterThan(0);

            let encoder = new DracoEncoder();
            expect.that(encoder.encode(new Int32Array(3)).ok).is(false);
            let positions = new Float32Array(9);
            encoder.add(DracoAttributeType.Position, 3, positions);
            let indices = new Int32Array(3);
            expect.that(encoder.encode(indices).error).is("Every triangle has two corners in one place.");
            indices[2] = 3;
            expect.that(encoder.encode(indices).error).is("An index has no point.");
        });

        test("whole numbers at the ends of 32 bits stay as they are", (expect) => {
            let values = Int32Array.from([i32.MAX_VALUE, i32.MAX_VALUE - 7, i32.MIN_VALUE, i32.MIN_VALUE + 7, 0]);
            for (let keep = 0; keep < 2; keep++) {
                let encoder = new DracoEncoder();
                encoder.keepOrder = keep == 1;
                encoder.addIntegers(DracoAttributeType.Generic, 1, values, DracoDataType.Int32);
                let back = Int32Array.wrap(decode(encoder.encodePoints().data).attributes[0].data);
                for (let i = 0; i < values.length; i++) {
                    expect.that(back[i]).is(values[i]);
                }
            }
        });

        test("the largest unsigned numbers go into a k-d tree and back", (expect) => {
            let values = Int32Array.from([-1, i32.MIN_VALUE, -7, i32.MIN_VALUE + 9]);
            let encoder = new DracoEncoder();
            encoder.addIntegers(DracoAttributeType.Generic, 2, values, DracoDataType.Uint32);
            let back = Int32Array.wrap(decode(encoder.encodePoints().data).attributes[0].data);
            for (let i = 0; i < values.length; i++) {
                expect.that(back[i]).is(values[i]);
            }
        });

        test("whole numbers past their type are refused", (expect) => {
            let encoder = new DracoEncoder();
            encoder.addIntegers(DracoAttributeType.Color, 1, Int32Array.from([300]), DracoDataType.Uint8);
            expect.that(encoder.encodePoints().ok).is(false);
        });

        test("an encoder can write points and then triangles", (expect) => {
            let encoder = new DracoEncoder();
            encoder.add(DracoAttributeType.Position, 3, Float32Array.from([0, 0, 0, 1, 0, 0, 0, 1, 0]));
            encoder.add(DracoAttributeType.Normal, 3, Float32Array.from([0, 0, 1, 0, 0, 1, 0, 0, 1]));
            encoder.encodePoints();
            let normals = decode(encoder.encode(Int32Array.from([0, 1, 2])).data).normals!;
            for (let i = 2; i < 9; i += 3) {
                expect.that(normals[i]).greaterThan(0.99);
            }
        });

        test("attributes have metadata of their own, and names come once", (expect) => {
            let encoder = new DracoEncoder();
            let id = encoder.add(DracoAttributeType.Position, 3, new Float32Array(3));
            let metadata = new DracoMetadata();
            metadata.entries.push(DracoMetadataEntry.ofText("unit", "m"));
            encoder.setMetadata(id, metadata);
            let mesh = decode(encoder.encodePoints().data);
            expect.that(mesh.attributeById(id)!.metadata!.find("unit")!.text).is("m");
            metadata.entries.push(DracoMetadataEntry.ofText("unit", "cm"));
            expect.that(encoder.encodePoints().ok).is(false);
        });

        test("a value that is not finite is refused", (expect) => {
            let positions = new Float32Array(9);
            positions[4] = NaN;
            let encoder = new DracoEncoder();
            encoder.add(DracoAttributeType.Position, 3, positions);
            expect.that(encoder.encodePoints().ok).is(false);
        });
    }
}

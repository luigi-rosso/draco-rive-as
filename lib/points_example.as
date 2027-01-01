/// @internal

// The README's third example: 6000 points scattered over the fish, with a color each, encoded and decoded as a cloud.

import { Context, Layout } from "rive/host";
import { Renderer } from "rive/renderer";
import { Vector } from "rive/vector";
import { DracoAttributeType, DracoDataType, DracoEncoder, DracoMesh, decode } from "./draco";
import { Brush, Camera, centered, shadeOf } from "./example_view";

const POINTS: i32 = 6000;
const SHADES: i32 = 10;

export class PointsExample extends Layout {
    private places: Float32Array = new Float32Array(0);
    private screen: Float32Array = new Float32Array(0);
    private shades: Int32Array = new Int32Array(0);
    private brush: Brush = new Brush();
    private turn: f32 = 0.9;
    private width: f32 = 640;
    private height: f32 = 360;

    override init(context: Context): bool {
        let blob = context.blob("fish");
        if (blob == null) {
            return false;
        }
        let file = scatter(decode(blob.toArrayBuffer()));
        let cloud = decode(file);
        if (!cloud.ok) {
            context.log(cloud.error);
            return false;
        }
        this.places = centered(cloud.positions!);
        this.screen = new Float32Array(this.places.length);
        let colors = cloud.colors!;
        this.shades = new Int32Array(cloud.numPoints);
        for (let i = 0; i < this.shades.length; i++) {
            this.shades[i] = <i32>colors[i] * SHADES / 256;
        }
        return true;
    }

    override resize(width: f64, height: f64, scale: f64): void {
        this.width = <f32>width;
        this.height = <f32>height;
    }

    override advance(seconds: f64): bool {
        this.turn += <f32>seconds * <f32>0.6;
        return true;
    }

    override draw(renderer: Renderer): void {
        this.brush.begin();
        let scale = Mathf.min(this.width * <f32>0.42, this.height * <f32>0.7);
        let camera = new Camera(this.width * <f32>0.5, this.height * <f32>0.5, scale, this.turn);
        let s = this.screen;
        for (let i = 0; i < s.length; i += 3) {
            camera.project(this.places, i, s);
        }
        for (let shade = 0; shade < SHADES; shade++) {
            let path = this.brush.next(shadeOf(<f32>shade / <f32>(SHADES - 1) * <f32>0.8 + <f32>0.2, 130, 200, 150));
            for (let i = 0; i < this.shades.length; i++) {
                if (this.shades[i] != shade) {
                    continue;
                }
                let x = s[i * 3], y = s[i * 3 + 1];
                let half = <f32>1.0 + s[i * 3 + 2] * <f32>0.5;
                path.moveTo(Vector.xy(x - half, y - half));
                path.lineTo(Vector.xy(x + half, y - half));
                path.lineTo(Vector.xy(x + half, y + half));
                path.lineTo(Vector.xy(x - half, y + half));
                path.close();
            }
        }
        this.brush.draw(renderer);
    }
}

// Spreads points over a mesh by the size of its triangles, lit from above.
function scatter(mesh: DracoMesh): ArrayBuffer {
    let p = mesh.positions!;
    let ends = new Float32Array(mesh.numFaces);
    let lights = new Float32Array(mesh.numFaces);
    let sum: f32 = 0;
    for (let f = 0; f < mesh.numFaces; f++) {
        let a = mesh.faces[f * 3] * 3, b = mesh.faces[f * 3 + 1] * 3, c = mesh.faces[f * 3 + 2] * 3;
        let ex = p[b] - p[a], ey = p[b + 1] - p[a + 1], ez = p[b + 2] - p[a + 2];
        let hx = p[c] - p[a], hy = p[c + 1] - p[a + 1], hz = p[c + 2] - p[a + 2];
        let nx = ey * hz - ez * hy, ny = ez * hx - ex * hz, nz = ex * hy - ey * hx;
        let size = Mathf.sqrt(nx * nx + ny * ny + nz * nz);
        lights[f] = size > 0 ? ny / size * <f32>0.5 + <f32>0.5 : 0;
        sum += size;
        ends[f] = sum;
    }
    let places = new Float32Array(POINTS * 3);
    let colors = new Int32Array(POINTS);
    let f = 0;
    for (let i = 0; i < POINTS; i++) {
        while (f < ends.length - 1 && ends[f] < sum * (<f32>i + <f32>0.5) / <f32>POINTS) {
            f++;
        }
        // Steps of the golden ratio's kin fill a triangle evenly.
        let u = <f32>(<f64>i * 0.7548776662 % 1.0), v = <f32>(<f64>i * 0.5698402910 % 1.0);
        if (u + v > 1) {
            u = <f32>1 - u;
            v = <f32>1 - v;
        }
        for (let k = 0; k < 3; k++) {
            let a = p[mesh.faces[f * 3] * 3 + k], b = p[mesh.faces[f * 3 + 1] * 3 + k], c = p[mesh.faces[f * 3 + 2] * 3 + k];
            places[i * 3 + k] = a + (b - a) * u + (c - a) * v;
        }
        colors[i] = <i32>(lights[f] * <f32>255);
    }
    let encoder = new DracoEncoder();
    encoder.add(DracoAttributeType.Position, 3, places, 11);
    encoder.addIntegers(DracoAttributeType.Color, 1, colors, DracoDataType.Uint8, true);
    return encoder.encodePoints().data;
}

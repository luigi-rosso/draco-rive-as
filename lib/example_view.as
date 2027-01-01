/// @internal

// Draws the README's examples as flat 2D paths, as a GPU canvas does not run inside a page of documentation.

import { Color } from "rive/color";
import { Paint } from "rive/paint";
import { Path } from "rive/path";
import { Renderer } from "rive/renderer";
import { Vector } from "rive/vector";
import { DracoMesh } from "./draco";

const SHADES: i32 = 12;
const SLABS: i32 = 16;
const PITCH: f32 = 0.28;

// Where a turning model lands on the screen.
export class Camera {
    private sin: f32 = 0;
    private cos: f32 = 1;

    constructor(public x: f32, public y: f32, public scale: f32, turn: f32) {
        this.sin = Mathf.sin(turn);
        this.cos = Mathf.cos(turn);
    }

    // The place on the screen, and how near it is, from -1 to 1 for a model of that size.
    project(p: Float32Array, i: i32, out: Float32Array): void {
        let x = p[i] * this.cos + p[i + 2] * this.sin;
        let z = p[i + 2] * this.cos - p[i] * this.sin;
        let y = p[i + 1];
        out[i] = this.x + x * this.scale;
        out[i + 1] = this.y - (y * Mathf.cos(PITCH) - z * Mathf.sin(PITCH)) * this.scale;
        out[i + 2] = z * Mathf.cos(PITCH) + y * Mathf.sin(PITCH);
    }
}

// A path and paint for every color, used again in every frame.
export class Brush {
    private paths: Array<Path> = [];
    private paints: Array<Paint> = [];
    private used: i32 = 0;

    begin(): void {
        this.used = 0;
    }

    next(color: Color): Path {
        if (this.used == this.paths.length) {
            this.paths.push(new Path());
            this.paints.push(new Paint());
        }
        let path = this.paths[this.used];
        path.reset();
        this.paints[this.used].color = color;
        this.used++;
        return path;
    }

    // Draws what every next gave since begin.
    draw(renderer: Renderer): void {
        for (let i = 0; i < this.used; i++) {
            renderer.drawPath(this.paths[i], this.paints[i]);
        }
    }

    box(x: f32, y: f32, width: f32, height: f32, color: Color): void {
        let path = this.next(color);
        path.moveTo(Vector.xy(x, y));
        path.lineTo(Vector.xy(x + width, y));
        path.lineTo(Vector.xy(x + width, y + height));
        path.lineTo(Vector.xy(x, y + height));
        path.close();
    }
}

// Scales positions into a ball around their middle.
export function centered(positions: Float32Array): Float32Array {
    let low: Array<f32> = [f32.MAX_VALUE, f32.MAX_VALUE, f32.MAX_VALUE];
    let high: Array<f32> = [-f32.MAX_VALUE, -f32.MAX_VALUE, -f32.MAX_VALUE];
    for (let i = 0; i < positions.length; i++) {
        low[i % 3] = Mathf.min(low[i % 3], positions[i]);
        high[i % 3] = Mathf.max(high[i % 3], positions[i]);
    }
    let size: f32 = 0;
    for (let k = 0; k < 3; k++) {
        size = Mathf.max(size, (high[k] - low[k]) * <f32>0.5);
    }
    let out = new Float32Array(positions.length);
    for (let i = 0; i < out.length; i++) {
        out[i] = (positions[i] - (low[i % 3] + high[i % 3]) * <f32>0.5) / size;
    }
    return out;
}

// From dark to light through a color.
export function shadeOf(light: f32, red: f32, green: f32, blue: f32): Color {
    let up = Mathf.max(light - <f32>0.7, 0) * <f32>1.6;
    let k = Mathf.min(light * <f32>0.8 + <f32>0.3, <f32>1);
    return Color.rgb(<i32>Mathf.min((red + (<f32>255 - red) * up) * k, 255), <i32>Mathf.min((green + (<f32>255 - green) * up) * k, 255),
        <i32>Mathf.min((blue + (<f32>255 - blue) * up) * k, 255));
}

// A decoded mesh, ready to draw.
export class Model {
    private faces: Int32Array;
    private places: Float32Array;
    private screen: Float32Array;
    // Triangles by how near they are and then by how light, as lists linked through next.
    private heads: Int32Array = new Int32Array(SHADES * SLABS);
    private next: Int32Array;

    constructor(mesh: DracoMesh) {
        this.faces = mesh.faces;
        this.places = centered(mesh.positions!);
        this.screen = new Float32Array(this.places.length);
        this.next = new Int32Array(mesh.numFaces);
    }

    draw(brush: Brush, camera: Camera, red: f32, green: f32, blue: f32): void {
        let s = this.screen;
        for (let i = 0; i < s.length; i += 3) {
            camera.project(this.places, i, s);
        }
        this.heads.fill(-1);
        for (let f = 0; f < this.next.length; f++) {
            let a = this.faces[f * 3] * 3, b = this.faces[f * 3 + 1] * 3, c = this.faces[f * 3 + 2] * 3;
            let ex = s[b] - s[a], ey = s[b + 1] - s[a + 1], ez = (s[b + 2] - s[a + 2]) * camera.scale;
            let hx = s[c] - s[a], hy = s[c + 1] - s[a + 1], hz = (s[c + 2] - s[a + 2]) * camera.scale;
            // Counterclockwise in space is clockwise on a screen whose y goes down, seen from the front.
            let nz = ex * hy - ey * hx;
            if (nz >= 0) {
                continue;
            }
            let nx = ey * hz - ez * hy;
            let ny = ez * hx - ex * hz;
            let light = (nx * <f32>0.35 + ny * <f32>0.65 - nz * <f32>0.67) / Mathf.sqrt(nx * nx + ny * ny + nz * nz);
            let shade = <i32>(Mathf.max(Mathf.min(light, <f32>0.999), 0) * <f32>SHADES);
            let near = (s[a + 2] + s[b + 2] + s[c + 2]) / <f32>6 + <f32>0.5;
            let slab = <i32>(Mathf.max(Mathf.min(near, <f32>0.999), 0) * <f32>SLABS);
            let at = slab * SHADES + shade;
            this.next[f] = this.heads[at];
            this.heads[at] = f;
        }
        for (let i = 0; i < this.heads.length; i++) {
            if (this.heads[i] < 0) {
                continue;
            }
            let path = brush.next(shadeOf(<f32>(i % SHADES) / <f32>(SHADES - 1), red, green, blue));
            for (let f = this.heads[i]; f >= 0; f = this.next[f]) {
                this.addFace(path, f);
            }
        }
    }

    private addFace(path: Path, f: i32): void {
        let s = this.screen;
        let x: f32 = 0, y: f32 = 0;
        for (let k = 0; k < 3; k++) {
            let i = this.faces[f * 3 + k] * 3;
            x += s[i] / <f32>3;
            y += s[i + 1] / <f32>3;
        }
        for (let k = 2; k >= 0; k--) {
            let i = this.faces[f * 3 + k] * 3;
            // A little larger, so that no gap shows between two triangles.
            let dx = s[i] - x, dy = s[i + 1] - y;
            let grow = <f32>0.6 / Mathf.max(Mathf.sqrt(dx * dx + dy * dy), <f32>0.6);
            let corner = Vector.xy(s[i] + dx * grow, s[i + 1] + dy * grow);
            if (k == 2) {
                path.moveTo(corner);
            } else {
                path.lineTo(corner);
            }
        }
        path.close();
    }
}

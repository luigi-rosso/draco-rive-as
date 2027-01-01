/// @internal

// The README's first example: a fish of 6.5 KB, decoded when the scene starts.

import { Context, Layout } from "rive/host";
import { Renderer } from "rive/renderer";
import { decode } from "./draco";
import { Brush, Camera, Model } from "./example_view";

export class MeshExample extends Layout {
    private model: Model? = null;
    private brush: Brush = new Brush();
    private turn: f32 = 0.9;
    private width: f32 = 640;
    private height: f32 = 360;

    override init(context: Context): bool {
        let blob = context.blob("fish");
        if (blob == null) {
            return false;
        }
        let mesh = decode(blob.toArrayBuffer());
        if (!mesh.ok) {
            context.log(mesh.error);
            return false;
        }
        this.model = new Model(mesh);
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
        let model = this.model;
        if (model == null) {
            return;
        }
        this.brush.begin();
        let scale = Mathf.min(this.width * <f32>0.42, this.height * <f32>0.7);
        model.draw(this.brush, new Camera(this.width * <f32>0.5, this.height * <f32>0.5, scale, this.turn), 224, 135, 90);
        this.brush.draw(renderer);
    }
}

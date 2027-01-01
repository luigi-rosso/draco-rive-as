/// @internal

// The README's second example: the same fish, encoded with 4, 5, 6 and 10 bits for each coordinate. The bars show
// how large each file is.

import { Color } from "rive/color";
import { Context, Layout } from "rive/host";
import { Renderer } from "rive/renderer";
import { DracoAttributeType, DracoEncoder, decode } from "./draco";
import { Brush, Camera, Model } from "./example_view";

const BITS: StaticArray<i32> = [4, 5, 6, 10];

export class BitsExample extends Layout {
    private models: Array<Model> = [];
    private sizes: Array<i32> = [];
    private brush: Brush = new Brush();
    private turn: f32 = 0.9;
    private width: f32 = 640;
    private height: f32 = 240;

    override init(context: Context): bool {
        let blob = context.blob("fish");
        if (blob == null) {
            return false;
        }
        let fish = decode(blob.toArrayBuffer());
        for (let i = 0; i < BITS.length; i++) {
            let encoder = new DracoEncoder();
            encoder.add(DracoAttributeType.Position, 3, fish.positions!, BITS[i]);
            let file = encoder.encode(fish.faces);
            if (!file.ok) {
                context.log(file.error);
                return false;
            }
            this.models.push(new Model(decode(file.data)));
            this.sizes.push(file.data.byteLength);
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
        let column = this.width / <f32>BITS.length;
        let scale = Mathf.min(column * <f32>0.46, this.height * <f32>0.4);
        let most = this.sizes[this.sizes.length - 1];
        for (let i = 0; i < this.models.length; i++) {
            let x = (<f32>i + <f32>0.5) * column;
            this.models[i].draw(this.brush, new Camera(x, this.height * <f32>0.44, scale, this.turn), 120, 170, 220);
            let bar = column * <f32>0.7;
            let y = this.height - <f32>22;
            this.brush.box(x - bar * <f32>0.5, y, bar, 6, Color.rgb(43, 41, 38));
            this.brush.box(x - bar * <f32>0.5, y, bar * <f32>this.sizes[i] / <f32>most, 6, Color.rgb(120, 170, 220));
        }
        this.brush.draw(renderer);
    }
}

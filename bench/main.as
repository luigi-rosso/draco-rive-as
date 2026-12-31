// Decodes one model per frame and logs the least milliseconds that each took. bench/run.sh runs it.

import { Context, Layout } from "rive/host";
import { decode } from "./lib/draco";

declare function emscripten_get_now(): f64;

const NAMES: Array<string> = ["avocado", "waterbottle", "sphere_10k", "seq_spherecolor", "corset", "bunny"];
const ROUNDS: i32 = 20;

export class Main extends Layout {
    private context: Context? = null;
    private frame: i32 = 0;
    private best: Float64Array = new Float64Array(NAMES.length).fill(1e9);

    override init(context: Context): bool {
        this.context = context;
        return true;
    }

    override advance(seconds: f64): bool {
        let context = this.context!;
        let i = this.frame % NAMES.length;
        let data = context.blob(NAMES[i])!.toArrayBuffer();
        let start = emscripten_get_now();
        let mesh = decode(data);
        this.best[i] = Math.min(this.best[i], emscripten_get_now() - start);
        this.frame++;
        if (this.frame == NAMES.length * ROUNDS) {
            for (let k = 0; k < NAMES.length; k++) {
                context.log("bench " + NAMES[k] + " " + (Math.round(this.best[k] * 1000) / 1000).toString() + " ms");
            }
        }
        return mesh.ok;
    }
}

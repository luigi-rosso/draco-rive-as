# draco-rive-as

[Draco](https://github.com/google/draco) for [Rive](https://rive.app): a decoder and an encoder for compressed 3D meshes
and point clouds in AnimaScript, published as the library `@rive/draco`. [lib/README.md](lib/README.md) shows how to use it.

## Exact

`verify/run.sh` holds the library against Google's Draco 1.5.7:

- **Decoding**: every asset comes out byte for byte as from Google's decoder.
- **Damage**: about 7,800 damaged files never trap or run away with memory, and come out the same wherever both decoders
  read them. Ours also refuses files whose triangles name points that do not exist, or whose data ends too early.
- **Encoding**: Google's decoder reads every file that our encoder writes, to the same bytes as ours, with every
  triangle and point there.
- **Cores**: the first two hold on several threads too.

## Fast

Milliseconds to decode on an M5 Max, with the wasm builds in V8 (node 26). Rive interprets scripts where it cannot compile
them, and AOT is `rive --aot`.

| Model | Triangles | Google | Needle | Ours | Ours in Rive, AOT | Ours in Rive, interpreted |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| avocado | 682 | 0.15 | 0.05 | 0.05 | 0.05 | 0.5 |
| waterbottle | 4,510 | 1.00 | 0.32 | 0.31 | 0.28 | 3.0 |
| corset | 18,324 | 4.34 | 1.48 | 1.48 | 1.25 | 14.3 |
| sphere_10k | 20,480 | 0.85 | 0.41 | 0.35 | 0.31 | 2.7 |
| bunny | 69,451 | 3.30 | 2.01 | 1.77 | 1.51 | 14.1 |

Needle is [blood-3d-formats](https://github.com/needle-tools/blood-3d-formats), whose design our decoder follows.

Files of more than 8 KB decode on up to four cores, or as many as `maxCores` says. The same models on threads in V8, and a
bumpy torus with normals and texture coordinates:

| Model | Triangles | 1 core | 2 | 4 | 8 |
| --- | ---: | ---: | ---: | ---: | ---: |
| waterbottle | 4,510 | 0.32 | 0.25 | 0.20 | 0.20 |
| corset | 18,324 | 1.59 | 1.08 | 0.82 | 0.82 |
| bunny | 69,451 | 1.98 | 1.40 | 1.37 | 1.39 |
| torus | 245,000 | 22.9 | 13.6 | 8.8 | 7.6 |

The bunny has only positions, where each waits for the one before. Point clouds and meshes that are not Edgebreaker use one
core.

At 14, 10 and 12 bits for positions, normals and texture coordinates, files from our encoder are on average 6% smaller than
Google's at its default level 7, and 3% smaller than at level 10, over 13 models.

The columns for Google and Needle and the sizes were measured by hand on 2026-12-31. `bench/run.sh` measures the last
two, on one core with `--parallel-safe`.

## Layout

- `lib/`: the library, its page and the artboards on it
- `examples/`: one short file for each part of the API. `examples/check.sh` runs them as tests.
- `verify/`: the comparison with Google's code
- `bench/`: decoding times inside the Rive runtime

## License

Apache 2.0, see [LICENSE](LICENSE). What it is based on is in [lib/LICENSE.md](lib/LICENSE.md).

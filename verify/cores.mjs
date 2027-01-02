// Runs the driver's parallel calls on threads, with the code that Rive uses for it on a page. RIVE_WEB names its folder.

import { join } from 'path';
import { pathToFileURL } from 'url';
import { Worker, isMainThread, parentPort } from 'worker_threads';

const from = file => import(pathToFileURL(join(process.env.RIVE_WEB, file)));
const { createParallel } = await from('rive_parallel.mjs');

if (!isMainThread) {
    const thread = createParallel({ can: () => false, start: () => null });
    parentPort.on('message', data => thread.message(data));
}

// Answers the module's exports, and what ends its threads.
export async function openOnCores(bytes, cores, others) {
    const { importMemory, passiveData } = await from('rive_script_runner.mjs');
    const workers = [];
    const team = createParallel({
        can: () => true,
        start: () => {
            const worker = new Worker(new URL(import.meta.url));
            worker.unref();
            workers.push(worker);
            return worker;
        },
    });
    const shared = importMemory(bytes);
    const entry = { memory: shared.memory };
    let members = null;
    const calls = {
        memory: shared.memory,
        size: () => cores,
        run: control => team.run(entry, members, control >>> 0, { thrown() {}, budget() {} }),
        waiting: team.waiting,
    };
    const imports = new Proxy(others, { get: (_, name) => name === 'rive_parallel_v1' ? calls : others[name] });
    const { exports } = new WebAssembly.Instance(new WebAssembly.Module(shared.bytes), imports);
    entry.instance = { exports: { ...exports, __riveRawAlloc: exports.keep } };
    members = team.setUp(entry, passiveData(shared.bytes), cores);
    await team.ready(members);
    if (members.ready.some(state => state !== 1)) throw new Error('a thread did not start');
    exports.warmUp();
    return [{ ...exports, memory: shared.memory }, () => workers.forEach(worker => worker.terminate())];
}

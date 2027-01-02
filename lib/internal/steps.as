/// @internal

// Work for several cores: steps that need others first, in pieces that any core can take.

import { Parallel, Part } from "rive/parallel";

export enum Outcome {
    Damaged,
    Done,
    // The step has to wait for more, and goes on later.
    Again,
}

export abstract class Step {
    pieces: u32 = 1;
    needs: Array<Step> = [];
    private taken: u32 = 0;
    private finished: u32 = 0;

    // Cores take the first step that is ready, and none of what a step can reach may be made or dropped.
    abstract work(piece: u32): Outcome;

    isReady(): bool {
        for (let i = 0; i < this.needs.length; i++) {
            if (!this.needs[i].isDone()) {
                return false;
            }
        }
        return true;
    }

    isDone(): bool {
        return atomic.load<u32>(changetype<usize>(this) + offsetof<Step>("finished")) == this.pieces;
    }

    isTaken(): bool {
        return atomic.load<u32>(changetype<usize>(this) + offsetof<Step>("taken")) == this.pieces;
    }

    // The piece that this core may do now, or pieces if there is none.
    take(): u32 {
        let at = changetype<usize>(this) + offsetof<Step>("taken");
        let piece = atomic.load<u32>(at);
        return piece < this.pieces && this.isReady() && atomic.cmpxchg<u32>(at, piece, piece + 1) == piece ? piece : this.pieces;
    }

    finish(): void {
        atomic.add<u32>(changetype<usize>(this) + offsetof<Step>("finished"), 1);
    }

    putBack(): void {
        atomic.sub<u32>(changetype<usize>(this) + offsetof<Step>("taken"), 1);
    }
}

class Team {
    damaged: u32 = 0;
}

// A page's own thread asks the host whether to stop, which costs more than looking for work.
const POLLS: u32 = 1 << 12;

@parallel.inplace export function help(part: Part, steps: Array<Step>, team: Team): void {
    let damaged = changetype<usize>(team) + offsetof<Team>("damaged");
    let polls: u32 = 0;
    while (atomic.load<u32>(damaged) == 0) {
        let left = false;
        let worked = false;
        for (let i = 0; i < steps.length && !worked; i++) {
            let step = steps[i];
            if (step.isTaken()) {
                continue;
            }
            left = true;
            let piece = step.take();
            if (piece == step.pieces) {
                continue;
            }
            let outcome = step.work(piece);
            if (outcome == Outcome.Damaged) {
                atomic.store<u32>(damaged, 1);
            } else if (outcome == Outcome.Again) {
                step.putBack();
            } else {
                step.finish();
            }
            worked = true;
        }
        if (!left || (!worked && (++polls & (POLLS - 1)) == 0 && part.stopping())) {
            return;
        }
    }
}

// Does all steps, which are sorted by how soon they should start. False if one finds damage.
export function runSteps(steps: Array<Step>, parts: i32): bool {
    if (parts > 1) {
        let team = new Team();
        Parallel.runUpTo(parts, help, steps, team);
        return team.damaged == 0;
    }
    for (let i = 0; i < steps.length; i++) {
        for (let piece: u32 = 0; piece < steps[i].pieces; piece++) {
            if (steps[i].work(piece) == Outcome.Damaged) {
                return false;
            }
        }
    }
    return true;
}

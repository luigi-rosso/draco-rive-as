/// @internal

// The steps that decode a mesh on several cores.

import { Order, Surface, findPointRows, nameAll, walk } from "./connectivity";
import { BitCoder, Run, readRun } from "./entropy";
import { Field } from "./output";
import { LIE, Places, Sheet, Span, fillPlaces, findLies, flatValues, followNormals, followValues, leanSome, meanValues,
    sumSomeNormals, unfoldKnown } from "./prediction";
import { Outcome, Step } from "./steps";

// Rows, or points, that a core does in one go.
export const PIECE: u32 = 8192;

// What is known about an attribute's values before they are read.
export class Task {
    method: u32 = 0;
    size: u32 = 0;
    span: Span = new Span();
    // The side of the square that directions are folded onto.
    full: i32 = 0;
    folds: Array<BitCoder> = [];
    many: StaticArray<u32> = [0, 0, 0, 0];
    // Null if its steps are there already.
    run: Run? = null;

    constructor(public field: Field, public order: Order?) {}
}

// Which way each triangle of a sheet of texture coordinates is turned.
export function readSides(coder: BitCoder, count: u32, out: usize): void {
    let side: u32 = 1;
    for (let i: u32 = 0; i < count; i++) {
        side ^= <u32>!coder.next();
        store<u8>(out + <usize>i, <u8>side);
    }
}

function outcome(fine: bool): Outcome {
    return fine ? Outcome.Done : Outcome.Damaged;
}

export class Walk extends Step {
    constructor(public order: Order, private faces: u32) {
        super();
    }

    override work(piece: u32): Outcome {
        return outcome(walk(this.order, this.faces) == this.order.rows);
    }
}

export class NamePoints extends Step {
    constructor(private surface: Surface, private indices: usize) {
        super();
    }

    override work(piece: u32): Outcome {
        return outcome(nameAll(this.surface, this.indices));
    }
}

export class FindPointRows extends Step {
    constructor(private order: Order, private surface: Surface) {
        super();
    }

    override work(piece: u32): Outcome {
        return outcome(findPointRows(this.order, this.surface));
    }
}

export class ReadRun extends Step {
    constructor(public run: Run, private floor: usize) {
        super();
    }

    override work(piece: u32): Outcome {
        return outcome(readRun(this.run, this.floor));
    }
}

// Follows right behind the order and the numbers that it needs.
export class FlatValues extends Step {
    private from: u32 = 0;

    constructor(private task: Task, private walked: Step, private read: Step?) {
        super();
    }

    private ready(): u32 {
        let order = this.task.order!;
        let rows = this.walked.isDone()
            ? order.rows : min(order.rows, atomic.load<u32>(changetype<usize>(order) + offsetof<Order>("made")));
        let read = this.read;
        return read == null || read.isDone()
            ? rows : min(rows, atomic.load<u32>(changetype<usize>(this.task.run!) + offsetof<Run>("made")) / this.task.size);
    }

    override isReady(): bool {
        let rows = this.ready();
        return rows == this.task.order!.rows || rows >= <u32>(this.from + PIECE);
    }

    override work(piece: u32): Outcome {
        let task = this.task;
        let order = task.order!;
        let to = this.ready();
        flatValues(order, task.span, task.size, task.field.values, this.from, to);
        this.from = to;
        return to == order.rows ? Outcome.Done : Outcome.Again;
    }
}

export class FollowValues extends Step {
    constructor(private task: Task) {
        super();
    }

    override work(piece: u32): Outcome {
        let task = this.task;
        if (task.full > 0) {
            followNormals(task.full, task.field.values, task.field.rows);
        } else {
            followValues(task.span, task.size, task.field.values, task.field.rows);
        }
        return Outcome.Done;
    }
}

export class MeanValues extends Step {
    constructor(private task: Task, private room: usize, private faces: u32) {
        super();
    }

    override work(piece: u32): Outcome {
        let task = this.task;
        return outcome(meanValues(task.order!, this.room, this.faces, task.span, task.folds, task.many, task.size, task.field.values));
    }
}

export class FillPlaces extends Step {
    constructor(private places: Places, private task: Task) {
        super();
    }

    override work(piece: u32): Outcome {
        fillPlaces(this.places, this.task.order!, this.task.field.values);
        return Outcome.Done;
    }
}

export class ReadFlips extends Step {
    constructor(private coder: BitCoder, private count: u32, public turned: usize) {
        super();
    }

    override work(piece: u32): Outcome {
        for (let i: u32 = 0; i < this.count; i++) {
            store<u8>(this.turned + <usize>i, <u8>this.coder.next());
        }
        return Outcome.Done;
    }
}

export class SumNormals extends Step {
    constructor(private places: Places, private order: Order, private faces: u32, public sums: usize, parts: u32) {
        super();
        this.pieces = parts;
    }

    override work(piece: u32): Outcome {
        let net = this.order.net;
        let low = <u32>(<u64>net.count * piece / this.pieces);
        let high = <u32>(<u64>net.count * (piece + 1) / this.pieces);
        sumSomeNormals(this.places, net.vertex, this.faces, this.sums, low, high);
        return Outcome.Done;
    }
}

export class LeanNormals extends Step {
    constructor(private task: Task, private sums: usize, private turned: usize) {
        super();
        this.pieces = (task.field.rows + PIECE - 1) / PIECE;
    }

    override work(piece: u32): Outcome {
        let task = this.task;
        let from = piece * PIECE;
        leanSome(task.order!, this.sums, task.full, this.turned, task.field.values, from, min(from + PIECE, task.field.rows));
        return Outcome.Done;
    }
}

export class FindLies extends Step {
    constructor(public order: Order, private places: Places, public lies: usize) {
        super();
        this.pieces = (order.rows + PIECE - 1) / PIECE;
    }

    override work(piece: u32): Outcome {
        let from = piece * PIECE;
        findLies(this.order, this.places, from, min(from + PIECE, this.order.rows), this.lies + <usize>from * LIE);
        return Outcome.Done;
    }
}

export class UnfoldValues extends Step {
    constructor(private task: Task, private sheet: Sheet, private lies: usize) {
        super();
    }

    override work(piece: u32): Outcome {
        readSides(this.task.folds[0], this.task.many[0], this.sheet.sides);
        return outcome(unfoldKnown(this.task.order!, this.lies, this.sheet));
    }
}

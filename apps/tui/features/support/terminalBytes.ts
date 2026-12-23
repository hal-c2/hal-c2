import * as NodeStream from "node:stream";

/** A terminal that keeps what is written to it: a `testQml` renderer's `stdout`. */
export class TerminalBytes extends NodeStream.Writable {
  readonly isTTY = true;
  readonly columns: number;
  readonly rows: number;
  /** Everything written so far, the renderer's own sequences included. */
  written = "";

  constructor(columns: number, rows: number) {
    super();
    this.columns = columns;
    this.rows = rows;
  }

  getColorDepth(): number {
    return 24;
  }

  override _write(chunk: Uint8Array, _encoding: string, done: () => void): void {
    this.written += Buffer.from(chunk).toString("utf8");
    done();
  }
}

// @effect-diagnostics globalFetch:off
import * as NodePath from "node:path";

import { PROVIDER_SEND_TURN_MAX_FILE_BYTES } from "@hal-c2/contracts";

import { pathLine, printableSource } from "../../controlCharacters.ts";
import { askForUrl } from "../attachmentPreviews.ts";
import { type SentAttachment, sentName } from "../sentAttachments.ts";
import { errorText, payloadField, type Feature, type FeatureKit } from "./kit.ts";
import { writeNewFile } from "./plans.ts";

/** How much of a file the viewer reads, as of a project's own file. */
const PREVIEW_BYTES = 1024 * 1024;

export interface AttachmentsOptions {
  /** Where a download goes on this machine. */
  readonly downloadsDir: string;
}

/** The first `max` bytes at `url`; the rest is not fetched. */
async function fetchStart(url: string, max: number) {
  const response = await globalThis.fetch(url, { signal: AbortSignal.timeout(60_000) });
  if (!response.ok) throw new Error(`the server answered ${response.status}`);
  const chunks: Uint8Array[] = [];
  let length = 0;
  for await (const chunk of response.body ?? []) {
    chunks.push(chunk);
    length += chunk.byteLength;
    if (length > max) break;
  }
  return { bytes: Buffer.concat(chunks).subarray(0, max), truncated: length > max };
}

/** The bytes as text, or null when they are none; a character cut off at the end is let go. */
function textOf(bytes: Uint8Array, truncated: boolean): string | null {
  if (bytes.includes(0)) return null;
  try {
    return new TextDecoder("utf-8", { fatal: true }).decode(bytes, { stream: truncated });
  } catch {
    return null;
  }
}

/** A name to write the file under: the sender's, never a path and never a hidden file. */
const downloadName = (name: string) =>
  NodePath.win32.basename(pathLine(name)).replace(/^\.+/, "") || "attachment";

/** The files sent in the open thread: read in the file viewer, or saved on this machine. */
export function createAttachmentsFeature(kit: FeatureKit, options: AttachmentsOptions): Feature {
  /** The latest one asked to open: an answer for an earlier one is dropped. */
  let opening = 0;
  const thread = () => kit.store.getState().detail;
  /** Newest first. Only files are read here: an image has its own viewer. */
  const sent = (images: boolean): SentAttachment[] =>
    (thread()?.messages ?? [])
      .flatMap(({ attachments = [] }) => attachments as ReadonlyArray<SentAttachment>)
      .filter(({ type }) => type === "file" || (images && type === "image"))
      .toReversed();

  /** Asked of the thread's own machine, before anything else can change which that is. */
  const fetchFile = async (file: SentAttachment, max: number) => {
    const { id, name, mimeType = "application/octet-stream" } = file;
    const url = await askForUrl(kit.client, id, { name, mimeType });
    if (url === null) throw new Error("the machine that has it did not give it out");
    return fetchStart(url, max);
  };

  const open = async (file: SentAttachment) => {
    const token = ++opening;
    const threadId = thread()?.id;
    const wanted = () => token === opening && thread()?.id === threadId;
    const name = sentName(file);
    kit.status(`Opening ${name}…`, "busy");
    try {
      const { bytes, truncated } = await fetchFile(file, PREVIEW_BYTES);
      if (!wanted()) return;
      const text = textOf(bytes, truncated);
      const shown =
        text === null
          ? { note: "This file is no text, which is all a terminal can show. Download it instead." }
          : { text: printableSource(text), truncated };
      kit.dispatch("files.document", { name, ...shown });
      if (truncated && text !== null)
        kit.status(`Only the first 1 MB of ${name} is shown. Download it to read all.`, "warning");
      else kit.status("");
    } catch (error) {
      if (wanted()) kit.status(`Could not open ${name}: ${errorText(error)}`, "error");
    }
  };

  const download = async (file: SentAttachment) => {
    const name = sentName(file);
    kit.status(`Downloading ${name}…`, "busy");
    try {
      const { bytes, truncated } = await fetchFile(file, PROVIDER_SEND_TURN_MAX_FILE_BYTES);
      if (truncated) throw new Error("it is larger than a sent file can be");
      const path = writeNewFile(options.downloadsDir, downloadName(file.name), bytes);
      kit.status(`Downloaded to ${path}.`, "success");
    } catch (error) {
      kit.status(`Could not download ${name}: ${errorText(error)}`, "error");
    }
  };

  const actions = { "attachment.open": open, "attachment.download": download };
  const choose = (action: keyof typeof actions) => {
    const files = sent(action === "attachment.download");
    if (files.length === 0) return kit.status("This thread has no sent files.", "warning");
    kit.menu({
      title: action === "attachment.open" ? "open an attachment" : "download an attachment",
      options: files.map((file) => ({ value: file.id, label: sentName(file) })),
      searchable: true,
      onChoose: (id) =>
        run(
          action,
          files.find((file) => file.id === id)!,
        ),
    });
  };
  const run = (action: keyof typeof actions, file: SentAttachment) =>
    void kit.track(actions[action](file));

  return {
    commands: () =>
      [
        { action: "attachment.open", title: "Open an attachment…", keywords: "file preview view" },
        { action: "attachment.download", title: "Download an attachment…", keywords: "file save" },
      ]
        .filter(({ action }) => sent(action === "attachment.download").length > 0)
        .map((command) => ({ id: command.action, ...command })),
    dispatch: (action, payload) => {
      if (action !== "attachment.open" && action !== "attachment.download") return false;
      const id = payloadField(payload, "id");
      const file = sent(true).find((one) => one.id === id);
      if (file) run(action, file);
      else choose(action);
      return true;
    },
  };
}

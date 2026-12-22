import { isPreviewUrlNormalizationError, normalizePreviewUrl } from "@hal-c2/shared/preview";

import { errorText } from "./kit.ts";

/**
 * Why a typed browser-tab address cannot be opened, worded for the status line,
 * or undefined when it can. Each normalization reason gets its own message so
 * an unparseable host is not reported as a scheme problem.
 */
export function previewAddressProblem(typed: string): string | undefined {
  try {
    normalizePreviewUrl(typed);
    return undefined;
  } catch (error) {
    if (!isPreviewUrlNormalizationError(error)) {
      return `That address cannot be opened: ${errorText(error)}`;
    }
    switch (error.reason) {
      case "empty":
        return "Type an address to open in a browser tab.";
      case "parse":
        return "That address cannot be opened: it is not a valid address.";
      case "unsupported-protocol":
        return "That address cannot be opened: only http and https pages open in a browser tab.";
    }
  }
}

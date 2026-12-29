/** How long the MC may take to answer for a message before the user gets it back. */
export const SEND_TIMEOUT_MS = 60_000;

/** The MC never answered: it may have the message, so only a repeat of the same command is safe. */
export class SendUnanswered extends Error {
  constructor() {
    super("The MC did not answer for 60 seconds. Send it again to ask once more.");
  }
}

/** `answer`, or `SendUnanswered` once the MC took too long; `late` hears one that came after all. */
export const answerInTime = <T>(
  after: (ms: number, run: () => void) => () => void,
  answer: Promise<T>,
  late?: (taken: boolean) => void,
): Promise<T> =>
  new Promise((resolve, reject) => {
    let over = false;
    const stop = after(SEND_TIMEOUT_MS, () => {
      over = true;
      reject(new SendUnanswered());
    });
    const settle = (taken: boolean, tell: () => void) => {
      if (over) return late?.(taken);
      stop();
      tell();
    };
    answer.then(
      (value) => settle(true, () => resolve(value)),
      (error: unknown) => settle(false, () => reject(error)),
    );
  });

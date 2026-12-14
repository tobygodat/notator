// These functions run in the isolated world of the tab the user selected.
export async function findPairing(url) {
  if (location.href !== url) return;
  const text = (document.querySelector("main") ?? document.body).innerText;
  const matches = [...text.matchAll(/https:\/\/[\w.-]+\.ts\.net:\d{1,5}\/?#([a-f0-9]{64})\b/g)];
  const pin = matches.at(-1)?.[1];
  if (!pin) return;
  const nonce = crypto.randomUUID().replaceAll("-", "");
  async function hash(side) {
    const input = new TextEncoder().encode(side + ":" + nonce + ":" + pin);
    const digest = await crypto.subtle.digest("SHA-256", input);
    return [...new Uint8Array(digest)].map((x) => x.toString(16).padStart(2, "0")).join("");
  }
  return { request: nonce + ":" + (await hash("tab")), receipt: await hash("bridge") };
}

export async function sendCheck(url, event) {
  const chatGPT = location.hostname === "chatgpt.com";
  const box = document.querySelector(
    chatGPT
      ? "#prompt-textarea"
      : '[data-testid="chat-input"][contenteditable="true"],div.ProseMirror[contenteditable="true"]',
  );
  const busy = () =>
    document.querySelector(
      '[data-testid="stop-button"],button[aria-label^="Stop" i],[data-testid="composer-stop-button"]',
    );
  const button = () =>
    document.querySelector(
      chatGPT
        ? 'button[data-testid="send-button"],button#composer-submit-button[aria-label^="Send" i]'
        : 'button[data-testid="send-button"],button[aria-label="Send message"]',
    );
  const composer = box?.closest("form") ?? box?.parentElement?.parentElement;
  const text = () => (box.value ?? box.innerText).trim();
  const safe = () =>
    location.href === url &&
    box?.isConnected &&
    box.getClientRects().length > 0 &&
    !busy() &&
    !Array.from(document.querySelectorAll('input[type="file"]')).some((input) => input.files?.length) &&
    !composer?.querySelector(
      '[data-testid="file-thumbnail"],[data-testid*="attachment" i]:not(button),[data-testid="composer-file-preview"],[aria-label^="Remove file" i],[aria-label^="Remove image" i],[aria-label^="Remove attachment" i]',
    );
  if (!safe() || text() || !Number.isSafeInteger(event)) return false;
  const message =
    "Check my Notator answer for event " +
    event +
    ". Read the paired session and only assess the matching checked image.";
  if (box instanceof HTMLTextAreaElement) {
    Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, "value").set.call(box, message);
    box.dispatchEvent(new Event("input", { bubbles: true }));
  } else if (box.isContentEditable) {
    box.focus({ preventScroll: true });
    if (!safe() || text() || document.activeElement !== box) return false;
    const selection = window.getSelection();
    selection.selectAllChildren(box);
    selection.collapseToEnd();
    if (!document.execCommand("insertText", false, message)) return false;
  } else return false;
  for (let i = 0; i < 20; i++) {
    await new Promise((resolve) => setTimeout(resolve, 75));
    if (!safe() || text() !== message) return false;
    const send = button();
    if (
      send &&
      !send.disabled &&
      send.getAttribute("aria-disabled") !== "true" &&
      send.getClientRects().length
    ) {
      send.click();
      return true;
    }
  }
  return false;
}

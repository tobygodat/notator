import { findPairing, sendCheck } from "./chat.js";

let link;
let status = "";
const supported = (url) =>
  /^https:\/\/(chatgpt\.com\/(?:g\/[^/]+\/)?c|claude\.ai\/chat)\/[\w-]+\/?(?:[?#].*)?$/.test(url);
function badge(text) {
  chrome.action.setBadgeBackgroundColor({ color: text === "!" ? "#b0462a" : "#52664d" });
  chrome.action.setBadgeText({ text });
}
function unlink(note = "") {
  const previous = link;
  link = undefined;
  clearInterval(previous?.timer);
  previous?.socket?.close();
  previous?.done?.();
  status = note;
  badge(note ? "!" : "");
}
async function execute(target, func, ...args) {
  const [answer] = await chrome.scripting.executeScript({ target, func, args });
  return answer;
}
async function start(tab) {
  if (link || !supported(tab.url)) return;
  status = "";
  const current = (link = { id: tab.id, url: tab.url, after: 0 });
  try {
    const { result, documentId } = await execute({ tabId: tab.id }, findPairing, tab.url);
    if (current !== link) return;
    if (!result || !documentId) return unlink("Show the latest pairing link in this chat, then try again.");
    const socket = (current.socket = new WebSocket("ws://127.0.0.1:8789/checks"));
    await new Promise((resolve) => {
      current.done = resolve;
      const timeout = setTimeout(() => {
        if (current === link && !current.ready) unlink("Mac bridge unavailable.");
      }, 5000);
      socket.onopen = () => socket.send(result.request);
      socket.onclose = ({ code }) => {
        clearTimeout(timeout);
        if (current === link)
          unlink(
            current.ready && code === 1000
              ? ""
              : code === 1008
                ? "Pair again or unlink the other tab."
                : "Mac bridge unavailable. Link again.",
          );
      };
      socket.onmessage = async ({ data }) => {
        if (current !== link) return;
        if (!current.ready) {
          if (data !== result.receipt) return unlink("Couldn’t verify the Mac bridge.");
          clearTimeout(timeout);
          current.ready = true;
          current.timer = setInterval(() => {
            if (socket.readyState === WebSocket.OPEN) socket.send("ping");
          }, 20000);
          badge("ON");
          resolve();
          return;
        }
        if (data === "pong") return;
        const event = Number(data);
        if (!Number.isSafeInteger(event) || event <= current.after) return;
        current.after = event;
        if (current.sending) return;
        current.sending = true;
        try {
          const response = await execute(
            { tabId: tab.id, documentIds: [documentId] },
            sendCheck,
            tab.url,
            event,
          );
          if (link === current) {
            status = response.result
              ? ""
              : "Check skipped. Clear drafts or attachments and wait for the tutor to finish.";
            badge(response.result ? "ON" : "!");
          }
        } catch {
          if (link === current) unlink("Reopen the conversation and link again.");
        } finally {
          current.sending = false;
        }
      };
    });
  } catch {
    if (link === current) unlink("Open the conversation and try again.");
  }
}
chrome.tabs.onRemoved.addListener((id) => {
  if (id === link?.id) unlink();
});
chrome.tabs.onUpdated.addListener((id, change) => {
  if (id === link?.id && (change.status === "loading" || (change.url && change.url !== link.url))) unlink();
});
chrome.runtime.onMessage.addListener((action, sender, respond) => {
  if (sender.url !== chrome.runtime.getURL("panel.html")) return;
  (async () => {
    const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
    if (action === "unlink") unlink();
    if (action === "link" && tab) await start(tab);
    respond({ status, linked: !!link, here: !!link && tab?.id === link.id, supported: supported(tab?.url) });
  })();
  return true;
});

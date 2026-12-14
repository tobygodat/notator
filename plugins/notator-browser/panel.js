const button = document.querySelector("button");
const caption = document.querySelector("p");
async function update(action) {
  button.disabled = true;
  const { status, linked, here, supported } = await chrome.runtime.sendMessage(action);
  button.dataset.linked = String(linked);
  button.textContent = linked ? "Unlink conversation" : "Link to Notator";
  caption.textContent =
    status ||
    (linked
      ? here
        ? "Linked. Draw a box in Notator to ask this tutor to check your answer."
        : "Another conversation is linked. Unlink it before switching."
      : supported
        ? "Each Check Answer will send a message in this chat. Pair your iPad here first."
        : "Open a ChatGPT or Claude conversation with a Notator pairing link.");
  button.disabled = !linked && !supported;
}
button.onclick = () => update(button.dataset.linked === "true" ? "unlink" : "link");
update("state");

(() => {
  "use strict";

  let pendingText = "";
  let toast = null;

  function decodeBase64Utf8(value) {
    try {
      const binary = atob(value);
      const bytes = new Uint8Array(binary.length);
      for (let i = 0; i < binary.length; i += 1) {
        bytes[i] = binary.charCodeAt(i);
      }
      return new TextDecoder("utf-8").decode(bytes);
    } catch (error) {
      return "";
    }
  }

  function removeToast() {
    if (toast !== null) {
      toast.remove();
      toast = null;
    }
  }

  function legacyCopy(text) {
    const area = document.createElement("textarea");
    area.value = text;
    area.setAttribute("readonly", "");
    area.style.position = "fixed";
    area.style.left = "-9999px";
    area.style.top = "0";
    document.body.appendChild(area);
    area.focus();
    area.select();
    let copied = false;
    try {
      copied = document.execCommand("copy");
    } catch (error) {
      copied = false;
    }
    area.remove();
    return copied;
  }

  function copyFromGesture(text) {
    if (navigator.clipboard && window.isSecureContext) {
      navigator.clipboard.writeText(text).then(removeToast, () => {
        if (legacyCopy(text)) removeToast();
      });
      return;
    }
    if (legacyCopy(text)) removeToast();
  }

  function showToast() {
    if (toast !== null) return;
    toast = document.createElement("div");
    toast.setAttribute("role", "status");
    toast.style.cssText = "position:fixed;right:12px;bottom:12px;z-index:10000;background:#222;color:#fff;padding:10px 12px;border-radius:6px;font:14px monospace;box-shadow:0 2px 12px #0008";

    const label = document.createElement("span");
    label.textContent = "Clipboard access needs a click: ";
    const button = document.createElement("button");
    button.type = "button";
    button.textContent = "Copy selection";
    button.style.cssText = "margin-left:8px;cursor:pointer";
    button.addEventListener("click", () => copyFromGesture(pendingText));

    toast.appendChild(label);
    toast.appendChild(button);
    document.body.appendChild(toast);
  }

  function writeClipboard(text) {
    pendingText = text;
    if (navigator.clipboard && window.isSecureContext) {
      navigator.clipboard.writeText(text).then(removeToast, showToast);
    } else {
      showToast();
    }
  }

  function selectedText() {
    if (window.term && typeof window.term.getSelection === "function") {
      return window.term.getSelection() || pendingText;
    }
    return pendingText;
  }

  document.addEventListener("copy", event => {
    const text = selectedText();
    if (!text || !event.clipboardData) return;
    event.clipboardData.setData("text/plain", text);
    event.preventDefault();
  }, true);

  document.addEventListener("keydown", event => {
    if ((event.ctrlKey || event.metaKey) && event.shiftKey &&
        (event.key === "c" || event.key === "C")) {
      const text = selectedText();
      if (!text) return;
      event.preventDefault();
      event.stopPropagation();
      copyFromGesture(text);
    }
  }, true);

  function setup(term) {
    term.parser.registerOscHandler(52, data => {
      const separator = data.indexOf(";");
      if (separator === -1) return true;
      const payload = data.slice(separator + 1);
      if (payload === "" || payload === "?") return true;
      const text = decodeBase64Utf8(payload);
      if (text !== "") writeClipboard(text);
      return true;
    });
  }

  let attempts = 0;
  function waitForTerminal() {
    if (window.term && window.term.parser) {
      setup(window.term);
      return;
    }
    attempts += 1;
    if (attempts < 200) setTimeout(waitForTerminal, 50);
  }
  waitForTerminal();
})();

/* Explicit native-only command bridge. Never exposes runtime/native APIs to page JS. */
(() => {
  "use strict";
  if (window !== window.top || !/^https?:$/.test(location.protocol)) return;
  const PROTOCOL = "minis-gecko-browser-v1";
  const APP = "minis-browser";
  const REALM = "gecko-content-script";
  const MAX_IDS = 4096;
  const INITIAL_ORIGIN = location.origin;
  const documentId = typeof crypto.randomUUID === "function"
    ? crypto.randomUUID()
    : Array.from(crypto.getRandomValues(new Uint8Array(16)), n => n.toString(16).padStart(2, "0")).join("");
  const active = new Map();
  const seen = new Set();
  let port = null;
  let ended = false;
  let reconnects = 0;
  let reconnectTimer = null;

  function validId(id) {
    return typeof id === "string" && id.length > 0 && id.length <= 160 && !/[\u0000-\u001f\u007f]/.test(id);
  }
  function error(code, message) {
    return Object.assign(new Error(message), { code });
  }
  function wireValue(value) {
    if (value === undefined) return null;
    let text;
    try { text = JSON.stringify(value); }
    catch (_) { throw error("UNSERIALIZABLE_RESULT", "Return a JSON-serializable value from the script."); }
    if (text === undefined) throw error("UNSERIALIZABLE_RESULT", "The script result is not JSON-serializable.");
    if (text.length > 1024 * 1024) throw error("RESULT_TOO_LARGE", "Script result exceeds 1 MiB of JSON characters.");
    return JSON.parse(text);
  }
  function backgroundMessage(type, id, action, args) {
    return browser.runtime.sendMessage({
      protocol: PROTOCOL, type, id, document_id: documentId,
      page_url: location.href, action, args
    });
  }
  function abortRequest(id, request) {
    request.controller.abort();
    active.delete(id);
    if (request.background) {
      // Cancellation is best effort; local receipt suppression is unconditional.
      try { Promise.resolve(backgroundMessage("cancel", id)).catch(() => {}); } catch (_) {}
    }
  }
  function abortAll() {
    for (const [id, request] of active) abortRequest(id, request);
  }
  function post(request, payload) {
    if (ended || request.controller.signal.aborted || port !== request.port ||
        active.get(request.id) !== request || location.origin !== INITIAL_ORIGIN) return;
    // One receipt, including errors. No retry/replay after a failed transport.
    active.delete(request.id);
    try {
      request.port.postMessage({ protocol: PROTOCOL, id: request.id, document_id: documentId, ...payload });
    } catch (_) { /* A disconnected native receiver must not cause a retry. */ }
  }
  async function execute(request, message) {
    const args = message.args === undefined ? {} : message.args;
    try {
      if (!args || typeof args !== "object" || Array.isArray(args)) {
        throw error("INVALID_ARGUMENT", "args must be an object.");
      }
      let result;
      if (message.action === "evaluate") {
        if (typeof args.script !== "string" || args.script.length > 256 * 1024) {
          throw error("INVALID_ARGUMENT", "evaluate requires script, an async function-body of at most 256 KiB.");
        }
        // This is Gecko's isolated content-script global, NOT the page JS global.
        // DOM and explicitly selected window.wrappedJSObject may be used by the script.
        // signal is cooperative: neither native cancellation nor JS can preempt a sync loop.
        const run = globalThis.Function("signal", "args",
          '"use strict"; return (async () => {\n' + args.script + '\n})();');
        const value = await run(request.controller.signal, args);
        if (request.controller.signal.aborted) return;
        result = { realm: REALM, value: wireValue(value) };
      } else if (["get_cookies", "set_cookies", "fetch"].includes(message.action)) {
        request.background = true;
        const response = await backgroundMessage("request", request.id, message.action, args);
        if (request.controller.signal.aborted) return;
        if (!response || response.protocol !== PROTOCOL || response.id !== request.id ||
            response.document_id !== documentId || typeof response.ok !== "boolean") {
          throw error("BACKGROUND_PROTOCOL", "Invalid background reply.");
        }
        if (!response.ok) {
          post(request, { ok: false, result: response.result ?? null,
            error: response.error || { code: "BACKGROUND_ERROR", message: "Background operation failed." } });
          return;
        }
        result = response.result;
      } else {
        throw error("UNSUPPORTED_ACTION", "Unsupported explicit command.");
      }
      post(request, { ok: true, result });
    } catch (err) {
      post(request, { ok: false, result: null,
        error: { code: typeof err?.code === "string" ? err.code : "COMMAND_FAILED",
          message: typeof err?.message === "string" ? err.message.slice(0, 400) : "Command failed." } });
    } finally {
      if (active.get(request.id) === request) active.delete(request.id);
    }
  }
  function receive(message, senderPort) {
    if (ended || port !== senderPort || window !== window.top || location.origin !== INITIAL_ORIGIN ||
        !message || message.protocol !== PROTOCOL || message.document_id !== documentId || !validId(message.id)) return;
    if (message.action === "cancel") {
      const request = active.get(message.id);
      if (request) abortRequest(message.id, request);
      // Mark even a not-yet-started ID. A racing cancelled command can never execute.
      if (seen.size < MAX_IDS) seen.add(message.id);
      else stop();
      return; // No second receipt/ack under the cancelled ID.
    }
    if (seen.has(message.id)) return;
    if (seen.size >= MAX_IDS) {
      try { senderPort.postMessage({ protocol: PROTOCOL, id: message.id, document_id: documentId,
        ok: false, result: null, error: { code: "DOCUMENT_REQUEST_LIMIT", message: "Reload the document before sending more commands." } }); } catch (_) {}
      stop();
      return;
    }
    seen.add(message.id);
    const request = { id: message.id, port: senderPort, controller: new AbortController(), background: false };
    active.set(message.id, request);
    void execute(request, message);
  }
  function reconnect() {
    if (ended || reconnectTimer !== null || reconnects >= 3) return;
    const delay = [150, 600, 1500][reconnects++];
    reconnectTimer = setTimeout(() => { reconnectTimer = null; connect(); }, delay);
  }
  function connect() {
    if (ended || port || location.origin !== INITIAL_ORIGIN) return;
    let current;
    try {
      current = browser.runtime.connectNative(APP);
      port = current;
      current.onMessage.addListener(message => receive(message, current));
      current.onDisconnect.addListener(() => {
        if (port !== current) return;
        port = null;
        abortAll();
        reconnect();
      });
      current.postMessage({ protocol: PROTOCOL, type: "hello", document_id: documentId, url: location.href });
    } catch (_) {
      if (port === current) port = null;
      try { current?.disconnect(); } catch (_) {}
      abortAll();
      reconnect();
    }
  }
  function stop() {
    if (ended) return;
    ended = true;
    if (reconnectTimer !== null) clearTimeout(reconnectTimer);
    reconnectTimer = null;
    abortAll();
    const old = port;
    port = null;
    try { old?.disconnect(); } catch (_) {}
  }
  addEventListener("pagehide", stop, { once: true });
  connect();
})();

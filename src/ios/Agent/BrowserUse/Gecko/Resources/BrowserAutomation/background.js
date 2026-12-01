/* Privileged operations for explicit commands from this extension's top frame. */
(() => {
  "use strict";
  const PROTOCOL = "minis-gecko-browser-v1";
  const EXTENSION_ID = "browser-automation@openminis.local";
  const MAX_BYTES = 16 * 1024 * 1024;
  const operations = new Map();
  const cancelled = new Map();
  const fail = (code, message, result = null) => Object.assign(new Error(message), { code, result, bridgeError: true });
  const own = (o, k) => Object.prototype.hasOwnProperty.call(o, k);
  const validToken = (s, max) => typeof s === "string" && s.length > 0 && s.length <= max && !/[\u0000-\u001f\u007f]/.test(s);
  function httpURL(value, base) {
    let url;
    try { url = new URL(value, base); } catch (_) { throw fail("INVALID_URL", "A valid HTTP(S) URL is required."); }
    if (!/^https?:$/.test(url.protocol) || url.username || url.password) {
      throw fail("INVALID_URL", "Only HTTP(S) URLs without embedded credentials are allowed.");
    }
    return url;
  }
  function senderContext(message, sender) {
    if (browser.runtime.id !== EXTENSION_ID || sender?.id !== EXTENSION_ID || sender.frameId !== 0 ||
        !Number.isInteger(sender.tab?.id) || sender.tab.id < 0 || typeof sender.url !== "string") {
      throw fail("FORBIDDEN_SENDER", "Only this extension's top-level tab content script is allowed.");
    }
    if (!validToken(message.id, 160) || !validToken(message.document_id, 128) || typeof message.page_url !== "string") {
      throw fail("INVALID_ENVELOPE", "Invalid document/request binding.");
    }
    const source = httpURL(sender.url);
    const supplied = httpURL(message.page_url);
    if (source.origin !== supplied.origin || (sender.origin && sender.origin !== source.origin)) {
      throw fail("ORIGIN_MISMATCH", "Content sender origin does not match its document.");
    }
    return { tabId: sender.tab.id, origin: source.origin, url: source, storeId: undefined,
      key: JSON.stringify([sender.tab.id, message.document_id, message.id]) };
  }
  function checkAbort(op) {
    if (op.controller.signal.aborted) throw op.reason || fail(op.timedOut ? "TIMEOUT" : "ABORTED", "Operation was cancelled or timed out.");
  }
  async function current(ctx, op) {
    checkAbort(op);
    let tab;
    try { tab = await browser.tabs.get(ctx.tabId); }
    catch (_) { throw fail("STALE_DOCUMENT", "The sender tab is no longer available."); }
    checkAbort(op);
    if (!tab || tab.id !== ctx.tabId || typeof tab.url !== "string" || httpURL(tab.url).origin !== ctx.origin) {
      throw fail("STALE_DOCUMENT", "The tab navigated away from the sending origin.");
    }
    const storeId = typeof tab.cookieStoreId === "string" ? tab.cookieStoreId : undefined;
    if (ctx.storeBound && (ctx.storeId !== storeId || ctx.incognito !== (tab.incognito === true))) {
      throw fail("STALE_DOCUMENT", "The tab's cookie-store identity changed.");
    }
    ctx.url = httpURL(tab.url);
    ctx.storeId = storeId;
    ctx.incognito = tab.incognito === true;
    ctx.storeBound = true;
    return ctx;
  }
  function cookieOptions(ctx, extra) {
    return { ...extra, ...(ctx.storeId ? { storeId: ctx.storeId } : {}) };
  }
  const coreDomain = domain => typeof domain === "string" ? domain.toLowerCase().replace(/^\./, "") : "";
  const ipHost = host => host.includes(":") || /^\d+(\.\d+){3}$/.test(host);
  function inScope(domain, host, hostOnly) {
    const d = coreDomain(domain);
    host = host.toLowerCase();
    if (!d || d.endsWith(".")) return false;
    if (d === host) return true;
    return hostOnly !== true && !ipHost(host) && d.split(".").length >= 2 && host.endsWith("." + d);
  }
  function cookieWire(cookie) {
    return { name: cookie.name, value: cookie.value, domain: cookie.domain, path: cookie.path,
      secure: cookie.secure === true, http_only: cookie.httpOnly === true,
      expires: typeof cookie.expirationDate === "number" ? cookie.expirationDate : null,
      session: cookie.session === true, host_only: cookie.hostOnly === true,
      sameSite: typeof cookie.sameSite === "string" ? cookie.sameSite : "unspecified" };
  }
  async function getCookies(args, ctx, op) {
    const raw = args.keywords ?? args.keyword;
    let keywords = raw === undefined ? [] : typeof raw === "string" ? raw.split(/\s+/).filter(Boolean) : raw;
    if (!Array.isArray(keywords) || keywords.length > 64 || keywords.some(k => typeof k !== "string" || k.length > 256)) {
      throw fail("INVALID_ARGUMENT", "keywords must be a string or an array of up to 64 strings.");
    }
    keywords = keywords.map(k => k.toLowerCase()).filter(Boolean);
    if (args.fuzzy !== undefined && typeof args.fuzzy !== "boolean") throw fail("INVALID_ARGUMENT", "fuzzy must be boolean.");
    await current(ctx, op);
    // URL filtering is browser-authoritative for domain, path, scheme and HttpOnly.
    // Never enumerate all-site cookies, siblings, or other tabs' stores.
    let list;
    try { list = await browser.cookies.getAll(cookieOptions(ctx, { url: ctx.url.href })); }
    catch (_) { throw fail("COOKIE_READ_FAILED", "The browser could not read cookies for the current URL."); }
    await current(ctx, op);
    const cookies = list.filter(c => inScope(c.domain, ctx.url.hostname, c.hostOnly)).filter(c => {
      const name = c.name.toLowerCase();
      return !keywords.length || (args.fuzzy === false ? keywords.some(k => name === k) : keywords.every(k => name.includes(k)));
    }).map(cookieWire);
    return { cookies };
  }
  function alias(object, first, second) {
    if (own(object, first) && own(object, second) && object[first] !== object[second]) {
      throw fail("INVALID_COOKIE", "Conflicting cookie field aliases.");
    }
    return own(object, first) ? object[first] : object[second];
  }
  function planCookie(input, ctx) {
    if (!input || typeof input !== "object" || Array.isArray(input)) throw fail("INVALID_COOKIE", "Each cookie must be an object.");
    const { name, value } = input;
    if (typeof name !== "string" || !/^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/.test(name) || name.length > 1024 ||
        typeof value !== "string" || /[^\x21\x23-\x2b\x2d-\x3a\x3c-\x5b\x5d-\x7e]/.test(value) || name.length + value.length > 4096) {
      throw fail("INVALID_COOKIE", "Cookie name/value must use valid cookie octets and fit within 4096 characters.");
    }
    const host = ctx.url.hostname.toLowerCase();
    const hasDomain = own(input, "domain");
    let domain = host;
    if (hasDomain) {
      if (typeof input.domain !== "string") throw fail("INVALID_COOKIE_DOMAIN", "Cookie domain must be a string.");
      domain = coreDomain(input.domain);
      if (ipHost(host) || domain.length > 253 || domain.split(".").length < 2 ||
          !domain.split(".").every(label => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label)) ||
          !inScope(domain, host, false)) {
        throw fail("INVALID_COOKIE_DOMAIN", "Domain must be the current hostname or a valid parent with at least two labels.");
      }
      // A two-label suffix may still be public (e.g. co.uk): cookies.set is the
      // authority. No home-made PSL, no fallback broadening, and verify returned domain.
    }
    const path = input.path === undefined ? "/" : input.path;
    if (typeof path !== "string" || !path.startsWith("/") || path.length > 1024 || /[\u0000-\u001f\u007f;]/.test(path)) {
      throw fail("INVALID_COOKIE", "Cookie path must begin with / and contain no controls or semicolons.");
    }
    const httpOnlyRaw = alias(input, "http_only", "httpOnly");
    const secure = input.secure === undefined ? false : input.secure;
    const httpOnly = httpOnlyRaw === undefined ? false : httpOnlyRaw;
    if (typeof secure !== "boolean" || typeof httpOnly !== "boolean") throw fail("INVALID_COOKIE", "secure/http_only must be boolean.");
    if (secure && ctx.url.protocol !== "https:") throw fail("INVALID_COOKIE", "Secure cookies require the current HTTPS origin.");
    if (name.startsWith("__Secure-") && (!secure || ctx.url.protocol !== "https:")) {
      throw fail("INVALID_COOKIE", "__Secure- cookies require secure=true on HTTPS.");
    }
    if (name.startsWith("__Host-") && (!secure || ctx.url.protocol !== "https:" || hasDomain || path !== "/")) {
      throw fail("INVALID_COOKIE", "__Host- cookies require HTTPS, secure=true, path=/, and no domain attribute.");
    }
    const expiry = alias(input, "expires", "expirationDate");
    if (expiry !== undefined && expiry !== null && (typeof expiry !== "number" || !Number.isFinite(expiry) || expiry < 0 || expiry > 253402300799)) {
      throw fail("INVALID_COOKIE", "Expiry must be finite Unix seconds, null, or omitted for a session cookie.");
    }
    let sameSite = alias(input, "sameSite", "same_site");
    if (sameSite === "none" || sameSite === "None") sameSite = "no_restriction";
    if (sameSite !== undefined && !["unspecified", "no_restriction", "lax", "strict"].includes(sameSite)) {
      throw fail("INVALID_COOKIE", "Invalid sameSite policy.");
    }
    if (sameSite === "no_restriction" && !secure) throw fail("INVALID_COOKIE", "SameSite=None requires secure=true.");
    const probe = new URL(ctx.origin + "/");
    probe.pathname = path;
    const details = cookieOptions(ctx, { url: probe.href, name, value, path, secure, httpOnly,
      ...(hasDomain ? { domain } : {}), ...(expiry == null ? {} : { expirationDate: expiry }),
      ...(sameSite === undefined ? {} : { sameSite }) });
    return { details, domain, hostOnly: !hasDomain, probe: probe.href, deleting: expiry != null && expiry <= Date.now() / 1000 };
  }
  function matchesPlan(cookie, plan) {
    const d = plan.details;
    return cookie && cookie.name === d.name && cookie.value === d.value && coreDomain(cookie.domain) === plan.domain &&
      cookie.path === d.path && cookie.secure === d.secure && cookie.httpOnly === d.httpOnly &&
      cookie.hostOnly === plan.hostOnly && (d.sameSite === undefined || cookie.sameSite === d.sameSite) &&
      (d.expirationDate === undefined ? cookie.expirationDate === undefined && cookie.session === true :
        typeof cookie.expirationDate === "number" && Math.abs(cookie.expirationDate - d.expirationDate) <= 1);
  }
  async function setCookies(args, ctx, op) {
    let inputs = args.cookies;
    if (typeof inputs === "string" && inputs.length <= 256 * 1024) {
      try { inputs = JSON.parse(inputs); } catch (_) { throw fail("INVALID_ARGUMENT", "cookies is not valid JSON."); }
    }
    if (!Array.isArray(inputs) || !inputs.length || inputs.length > 64) throw fail("INVALID_ARGUMENT", "cookies must be a nonempty array of at most 64 entries.");
    await current(ctx, op);
    const plans = [];
    // Syntactically validate the WHOLE batch before the first mutation.
    for (let i = 0; i < inputs.length; i++) {
      try { plans.push(planCookie(inputs[i], ctx)); }
      catch (err) { err.result = { total: inputs.length, applied: [], failed_index: i, atomic: false,
        partial: false, mutations_may_have_occurred: false }; throw err; }
    }
    const applied = [];
    for (let i = 0; i < plans.length; i++) {
      const plan = plans[i];
      let attempted = false;
      try {
        await current(ctx, op);
        attempted = true;
        let written;
        try { written = await browser.cookies.set(plan.details); }
        catch (_) { throw fail("COOKIE_SET_REJECTED", "Browser rejected cookie scope, suffix, policy, or attributes."); }
        await current(ctx, op);
        if (!plan.deleting && (!matchesPlan(written, plan) || !inScope(written.domain, ctx.url.hostname, written.hostOnly))) {
          throw fail("COOKIE_VERIFY_FAILED", "Browser write result does not match the requested cookie.");
        }
        let list;
        try { list = await browser.cookies.getAll(cookieOptions(ctx, { url: plan.probe, name: plan.details.name })); }
        catch (_) { throw fail("COOKIE_VERIFY_FAILED", "Cookie write occurred but read-back failed."); }
        await current(ctx, op);
        const read = list.find(c => c.name === plan.details.name && coreDomain(c.domain) === plan.domain &&
          c.path === plan.details.path && c.hostOnly === plan.hostOnly && inScope(c.domain, ctx.url.hostname, c.hostOnly));
        if (plan.deleting ? Boolean(read) : !matchesPlan(read, plan)) {
          throw fail("COOKIE_VERIFY_FAILED", "Cookie read-back does not match the requested state.");
        }
        applied.push({ index: i, deleted: plan.deleting, cookie: read ? cookieWire(read) : null });
      } catch (err) {
        err.result = { total: plans.length, applied, failed_index: i, atomic: false,
          partial: applied.length > 0 || attempted, mutations_may_have_occurred: applied.length > 0 || attempted };
        throw err;
      }
    }
    return { total: plans.length, applied, cookies: applied.filter(a => a.cookie).map(a => a.cookie), atomic: false, partial: false };
  }
  function base64(chunks, total) {
    const bytes = new Uint8Array(total);
    let offset = 0;
    for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.byteLength; }
    const encoded = [];
    // A multiple of three avoids padding between blocks; no stack-sized spread.
    for (let start = 0; start < total; start += 24576) {
      let binary = "";
      const end = Math.min(start + 24576, total);
      for (let i = start; i < end; i++) binary += String.fromCharCode(bytes[i]);
      encoded.push(btoa(binary));
    }
    return encoded.join("");
  }
  function filename(response, url) {
    const header = (response.headers.get("content-disposition") || "").slice(0, 4096);
    let name = "";
    const extended = /filename\*\s*=\s*UTF-8''([^;]+)/i.exec(header);
    const basic = /filename\s*=\s*(?:"([^"]*)"|([^;]*))/i.exec(header);
    try { if (extended) name = decodeURIComponent(extended[1].trim()); } catch (_) {}
    if (!name && basic) name = (basic[1] ?? basic[2]).trim();
    if (!name) {
      try { name = decodeURIComponent(url.pathname.split("/").pop() || ""); } catch (_) {}
    }
    name = name.split(/[\\/]/).pop().replace(/[\u0000-\u001f\u007f<>:"|?*]/g, "_").replace(/^\.+|[. ]+$/g, "").slice(0, 180);
    return name || "download";
  }
  async function fetchFile(args, ctx, op) {
    if (args.url !== undefined && (typeof args.url !== "string" || args.url.length > 8192 || /[\u0000-\u001f\u007f]/.test(args.url))) {
      throw fail("INVALID_ARGUMENT", "fetch url must be a bounded URL string.");
    }
    if ((args.method !== undefined && args.method !== "GET") || own(args, "body") || own(args, "headers")) {
      throw fail("INVALID_ARGUMENT", "Only GET without caller-supplied bodies or headers is supported.");
    }
    await current(ctx, op);
    const url = httpURL(args.url === undefined ? ctx.url.href : args.url, ctx.url.href);
    if (url.origin !== ctx.origin) throw fail("CROSS_ORIGIN", "fetch is restricted to the current page origin.");
    if (ctx.incognito || (ctx.storeId && ctx.storeId !== "firefox-default")) {
      throw fail("FETCH_COOKIE_STORE_UNSUPPORTED", "Background fetch cannot guarantee this private/container tab's cookie store.");
    }
    url.hash = "";
    let response;
    try {
      response = await globalThis.fetch(url.href, { method: "GET", credentials: "include", redirect: "error",
        signal: op.controller.signal, cache: "no-store", referrerPolicy: "same-origin" });
    } catch (_) {
      checkAbort(op);
      throw fail("FETCH_FAILED", "Fetch failed; redirects are not followed.");
    }
    checkAbort(op);
    if (response.redirected || response.type === "opaqueredirect" || (response.url && httpURL(response.url).origin !== ctx.origin)) {
      op.reason = fail("REDIRECT_FORBIDDEN", "Redirects and cross-origin responses are forbidden.");
      op.controller.abort();
      throw op.reason;
    }
    const length = response.headers.get("content-length");
    if (length && /^\d+$/.test(length) && Number(length) > MAX_BYTES) {
      op.controller.abort();
      throw fail("RESPONSE_TOO_LARGE", "Response exceeds 16 MiB.");
    }
    const chunks = [];
    let total = 0;
    if (response.body !== null) {
      if (!response.body || typeof response.body.getReader !== "function") {
        throw fail("STREAM_UNAVAILABLE", "A bounded response stream is required; arrayBuffer fallback is disabled.");
      }
      const reader = response.body.getReader();
      try {
        for (;;) {
          checkAbort(op);
          const { done, value } = await reader.read();
          checkAbort(op);
          if (done) break;
          if (!(value instanceof Uint8Array)) throw fail("INVALID_STREAM", "Response stream did not return bytes.");
          if (total + value.byteLength > MAX_BYTES) throw fail("RESPONSE_TOO_LARGE", "Response exceeds 16 MiB.");
          // Copy views so a reused or very large underlying buffer cannot escape the bound.
          chunks.push(value.slice());
          total += value.byteLength;
        }
      } catch (err) {
        op.controller.abort();
        try { Promise.resolve(reader.cancel()).catch(() => {}); } catch (_) {}
        throw err;
      } finally { try { reader.releaseLock(); } catch (_) {} }
    }
    await current(ctx, op);
    const encoded = base64(chunks, total);
    checkAbort(op);
    const mime = (response.headers.get("content-type") || "application/octet-stream").replace(/[\u0000-\u001f\u007f]/g, "").slice(0, 256);
    return { mime, filename: filename(response, url), status: response.status, bytes: total, base64: encoded, url: url.href };
  }
  function reply(message, ok, result, err) {
    return { protocol: PROTOCOL, id: message.id, document_id: message.document_id, ok, result,
      ...(ok ? {} : { error: { code: err?.bridgeError ? err.code : "OPERATION_FAILED",
        message: err?.bridgeError ? err.message : "Privileged operation failed." } }) };
  }
  async function dispatch(message, sender) {
    let ctx;
    try { ctx = senderContext(message, sender); }
    catch (err) { return reply(message, false, null, err); }
    const now = Date.now();
    for (const [key, expires] of cancelled) if (expires < now) cancelled.delete(key);
    if (message.type === "cancel") {
      const op = operations.get(ctx.key);
      if (op && op.origin === ctx.origin) {
        op.reason = fail("ABORTED", "Operation was cancelled.");
        op.controller.abort();
      }
      if (cancelled.size >= 256) cancelled.delete(cancelled.keys().next().value);
      cancelled.set(ctx.key, now + 60000);
      return reply(message, true, { cancelled: true });
    }
    if (message.type !== "request" || !["get_cookies", "set_cookies", "fetch"].includes(message.action)) {
      return reply(message, false, null, fail("UNSUPPORTED_ACTION", "Unsupported background command."));
    }
    if (cancelled.has(ctx.key)) return reply(message, false, null, fail("ABORTED", "This request ID was cancelled."));
    if (operations.has(ctx.key)) return reply(message, false, null, fail("DUPLICATE_REQUEST", "This request is already running."));
    if (operations.size >= 8) return reply(message, false, null, fail("BUSY", "Too many simultaneous privileged operations."));
    if (!message.args || typeof message.args !== "object" || Array.isArray(message.args)) {
      return reply(message, false, null, fail("INVALID_ARGUMENT", "args must be an object."));
    }
    const op = { controller: new AbortController(), origin: ctx.origin, timedOut: false, reason: null };
    operations.set(ctx.key, op); // Before any await, so a racing cancel can find it.
    let abortListener;
    const aborted = new Promise((_, reject) => {
      abortListener = () => reject(op.reason || fail("ABORTED", "Operation was cancelled."));
      op.controller.signal.addEventListener("abort", abortListener, { once: true });
    });
    const timer = setTimeout(() => {
      op.timedOut = true;
      op.reason = fail("TIMEOUT", "Privileged operation exceeded 30 seconds.");
      op.controller.abort();
    }, 30000);
    try {
      const work = (async () => {
        await current(ctx, op);
        if (message.action === "get_cookies") return getCookies(message.args, ctx, op);
        if (message.action === "set_cookies") return setCookies(message.args, ctx, op);
        return fetchFile(message.args, ctx, op);
      })();
      const result = await Promise.race([work, aborted]);
      checkAbort(op);
      return reply(message, true, result);
    } catch (err) {
      return reply(message, false, err?.result ?? null, err);
    } finally {
      clearTimeout(timer);
      op.controller.signal.removeEventListener("abort", abortListener);
      if (operations.get(ctx.key) === op) operations.delete(ctx.key);
    }
  }
  browser.runtime.onMessage.addListener((message, sender) => {
    if (!message || message.protocol !== PROTOCOL) return undefined;
    return dispatch(message, sender);
  });
})();

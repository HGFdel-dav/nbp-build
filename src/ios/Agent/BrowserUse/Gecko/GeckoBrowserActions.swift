#if MINIS_GECKO_BROWSER
import Foundation
import UIKit
import GeckoView

/// Uses the existing browser_use action schema/DOM algorithms. It never runs
/// remote commands in the WK instance retained for minis:// local previews.
@MainActor
enum GeckoBrowserActions {
    static func execute(_ input: BrowserActionInput, page: GeckoBrowserSession,
                        sessionID: String?) async throws -> BrowserActionResult {
        try Task.checkCancellation()
        switch input.action {
        case .navigate:
            guard let text = input.url else { return .error("navigate requires url") }
            let raw = text.contains("://") ? text : "https://" + text
            guard GeckoBrowserSession.allows(raw) else { return .error("Only HTTP(S) pages are accepted by this engine.") }
            try await page.navigate(raw)
            return BrowserActionResult(text: "Loaded with Gecko: \(page.title)", pageURL: page.url)
        case .screenshot:
            let image = try await page.snapshot(fullPage: input.fullPage ?? false)
            guard let jpeg = image.jpegData(compressionQuality: 0.8) else { return .error("Screenshot encoding failed.") }
            let root = try outputRoot(sessionID: sessionID, folder: "browser")
            let name = "screenshot_" + UUID().uuidString + ".jpg", file = root.appendingPathComponent(name)
            try jpeg.write(to: file, options: .atomic)
            return BrowserActionResult(text: "Engine: Gecko\nViewport: \(Int(image.size.width))x\(Int(image.size.height))\nFull page capped at 32768px.",
                base64Image: jpeg.base64EncodedString(), imageFilePath: file.path, pageURL: page.url)
        case .executeJS:
            guard let script = input.script, !script.isEmpty else { return .error("execute_js requires script") }
            let result = try await page.automation.evaluate(BrowserUseManager.wrapExecuteJSReturn(script), timeout: 45)
            return BrowserActionResult(text: BrowserUseManager.stringifyJSReturn(result), pageURL: page.url)
        case .getCookies:
            var args: [String: Any] = ["fuzzy": input.fuzzy ?? true]
            if let keywords = input.keywords { args["keywords"] = keywords }
            let result = try await page.automation.request("get_cookies", args: args)
            let cookies = (result as? [String: Any])?["cookies"] as? [[String: Any]] ?? []
            return try exportCookies(cookies, pageURL: page.url, sessionID: sessionID)
        case .setCookies:
            guard let cookies = input.cookies, !cookies.isEmpty else { return .error("set_cookies requires a non-empty cookie array") }
            let result = try await page.automation.request("set_cookies", args: ["cookies": cookies])
            let receipt = result as? [String: Any]
            let count = receipt?["total"] as? Int ?? 0
            return BrowserActionResult(text: "Stored and read back \(count) cookie(s) in Gecko for this page only. Batch is not transactional; errors report any partial effects. No raw cookie values are returned.", pageURL: page.url)
        case .fetch:
            let result = try await page.automation.request("fetch", args: ["url": input.url ?? page.url], timeout: 35)
            guard let r = result as? [String: Any], let base64 = r["base64"] as? String,
                  let bytes = r["bytes"] as? Int, bytes <= 16 * 1024 * 1024,
                  let data = Data(base64Encoded: base64), data.count == bytes else { return .error("Invalid bounded download receipt.") }
            let supplied = (r["filename"] as? String ?? "download")
            let filename = safeFilename(supplied)
            return BrowserActionResult(text: "Fetched \(bytes) bytes with the current Gecko site session (HTTP \(r["status"] ?? 0)).",
                                       fetchedFileData: data, fetchedFileName: filename, pageURL: page.url)
        case .waitForDomStable:
            let seconds = max(1, min(input.timeout ?? 10, 60))
            let script = """
            return await new Promise(resolve => {
              let count=0, prior=0, stable=0, ended=false;
              const observer=new MutationObserver(m=>{count+=m.length;});
              observer.observe(document.documentElement,{childList:true,subtree:true,attributes:true});
              const finish=reason=>{if(ended)return;ended=true;observer.disconnect();clearInterval(tick);clearTimeout(timer);resolve({stable:reason==='stable',reason,mutations:count});};
              const tick=setInterval(()=>{const delta=count-prior;prior=count;stable=delta===0?stable+1:0;if(stable>=3)finish('stable');},500);
              const timer=setTimeout(()=>finish('timeout'),\(seconds*1000));
              signal.addEventListener('abort',()=>finish('cancelled'),{once:true});
            });
            """
            let value = try await page.automation.evaluate(script, timeout: Double(seconds) + 2)
            return BrowserActionResult(text: BrowserUseManager.stringifyJSReturn(value), pageURL: page.url)
        case .getText: return try await evaluate(BrowserUseJS.getText(selector: input.selector), page: page)
        case .getReadable: return try await evaluate(BrowserUseJS.getReadable(), page: page)
        case .getPageInfo: return try await evaluate(BrowserUseJS.getPageInfo(), page: page)
        case .getBackbone: return try await evaluate(BrowserUseJS.getBackbone(maxDepth: max(1, min(input.maxDepth ?? 5, 20))), page: page)
        case .findElements:
            guard let selector = input.selector else { return .error("find_elements requires selector") }
            return try await evaluate(BrowserUseJS.findElements(selector: selector), page: page)
        case .click:
            if let selector = input.selector { return try await evaluate(BrowserUseJS.click(selector: selector), page: page) }
            guard let x = input.coordinateX, let y = input.coordinateY else { return .error("click requires selector or coordinates") }
            return try await evaluate(BrowserUseJS.clickCoordinate(x: x, y: y), page: page)
        case .type:
            guard let selector = input.selector, let text = input.text else { return .error("type requires selector and text") }
            return try await evaluate(BrowserUseJS.type(selector: selector, text: text), page: page)
        case .hover:
            guard let selector = input.selector else { return .error("hover requires selector") }
            return try await evaluate(BrowserUseJS.hover(selector: selector), page: page)
        case .scroll:
            return try await evaluate(BrowserUseJS.scroll(direction: input.direction ?? .down,
                amount: max(1, min(input.amount ?? 500, 100000)), selector: input.selector), page: page)
        case .scrollAndCollect:
            return try await evaluate(BrowserUseJS.scrollAndCollect(direction: input.direction ?? .down,
                amount: max(1, min(input.amount ?? 500, 100000)), scrollCount: max(1, min(input.scrollCount ?? 10, 20)),
                selector: input.selector, itemSelector: input.itemSelector), page: page, timeout: 45)
        case .setUserAgent, .setViewport, .newTab, .closeTab, .listTabs:
            return .error("This action must be handled by the owning browser tab pool.")
        }
    }
    private static func evaluate(_ expression: String, page: GeckoBrowserSession, timeout: TimeInterval = 10) async throws -> BrowserActionResult {
        let value = try await page.automation.evaluate("return (" + expression + "\n);", timeout: timeout)
        let text = BrowserUseManager.stringifyJSReturn(value)
        if let raw = text.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
           let error = object["error"] as? String { return .error(error) }
        return BrowserActionResult(text: text, pageURL: page.url)
    }
    static func outputRoot(sessionID: String?, folder: String) throws -> URL {
        guard let sessionID, UUID(uuidString: sessionID) != nil, ["browser", "offloads", "workspace"].contains(folder) else {
            throw GeckoAutomationBridge.failure("A bound chat session is required for browser output.")
        }
        // Resolve directly from the owning chat, never the live mount alias.
        let root: URL
        switch folder {
        case "browser": root = AIChatViewModel.minisBrowserPersistentDir(for: sessionID)
        case "offloads": root = AIChatViewModel.minisOffloadsPersistentDir(for: sessionID)
        default: root = AIChatViewModel.minisWorkspacePersistentDir(for: sessionID)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        return root
    }
    private static func exportCookies(_ cookies: [[String: Any]], pageURL: String,
                                      sessionID: String?) throws -> BrowserActionResult {
        let root = try outputRoot(sessionID: sessionID, folder: "offloads")
        let filename = "env_cookies_gecko_" + UUID().uuidString.replacingOccurrences(of: "-", with: "") + ".sh"
        let file = root.appendingPathComponent(filename)
        func escape(_ s: String) -> String { s.replacingOccurrences(of: "'", with: "'\\''") }
        var lines = ["#!/bin/sh"], summaries: [String] = [], header: [String] = []
        var allocated: Set<String> = []
        for (index, cookie) in cookies.enumerated() {
            guard let name = cookie["name"] as? String, let value = cookie["value"] as? String,
                  !name.contains("\n"), !name.contains("\r"), !value.contains("\u{0000}") else {
                throw GeckoAutomationBridge.failure("Invalid browser cookie receipt.")
            }
            var variable = "COOKIE_" + name.uppercased().map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") ? String($0) : "_" }.joined()
            if allocated.contains(variable) { variable += "_" + String(index) }
            allocated.insert(variable)
            lines.append("export \(variable)='\(escape(value))'")
            header.append(name + "=" + value)
            summaries.append("- \(name): \(variable) (value length \(value.count))")
        }
        lines.append("export BROWSER_COOKIE_HEADER='\(escape(header.joined(separator: "; ")))' ")
        let content = lines.joined(separator: "\n") + "\n"
        try content.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        guard try String(contentsOf: file, encoding: .utf8) == content else { throw GeckoAutomationBridge.failure("Cookie file read-back failed.") }
        let guest = "/var/minis/offloads/" + filename
        return BrowserActionResult(text: "Retrieved \(cookies.count) current-site Gecko cookie(s).\nStored env file: \(guest)\n. \(guest) && command\n" + summaries.joined(separator: "\n") + "\nRaw values are only in the private file, not this response.", pageURL: pageURL)
    }
    static func safeFilename(_ name: String) -> String {
        let leaf = (name as NSString).lastPathComponent
        let safe = leaf.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) || ":\\/".unicodeScalars.contains($0) ? "_" : String($0) }.joined()
        return safe.isEmpty || safe == "." || safe == ".." ? "download" : String(safe.prefix(180))
    }
}
#endif

import SwiftUI
import WebKit
import UniformTypeIdentifiers

/// Entry page web view that can keep the iPhone's Copy / Look Up bar and Writing
/// Tools out of the way while the dictionary card handles selections.
final class ReaderWebView: WKWebView {
    var quietMenu = false
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        quietMenu ? false : super.canPerformAction(action, withSender: sender)
    }
    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard quietMenu else { return }
        builder.remove(menu: .lookup)
        builder.remove(menu: .share)
        builder.remove(menu: .standardEdit)
        builder.remove(menu: .replace)
    }
}

/// Each dictionary remembers its own definition size (two-finger swipe or pinch on
/// its page). Dictionaries without one use the default size from Appearance.
/// Stored as JSON `{code: size}` in one preference.
enum DictionaryTextSizes {
    static let key = "dictionaryTextSizes"
    static let range: ClosedRange<Double> = 14...TextResize.largest

    static func decode(_ raw: String) -> [String: Double] {
        guard let data = raw.data(using: .utf8),
              let map = try? JSONDecoder().decode([String: Double].self, from: data) else { return [:] }
        return map
    }

    static func encode(_ map: [String: Double]) -> String {
        guard !map.isEmpty, let data = try? JSONEncoder().encode(map) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func size(for code: String, in raw: String, fallback: Double) -> Double {
        guard !code.isEmpty, let value = decode(raw)[code] else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// Returns the new stored value after giving `code` its own size.
    static func setting(_ value: Double, for code: String, in raw: String) -> String {
        guard !code.isEmpty else { return raw }
        var map = decode(raw)
        map[code] = min(max(value.rounded(), range.lowerBound), range.upperBound)
        return encode(map)
    }

    /// Returns the new stored value after `code` goes back to the default size.
    static func removing(_ code: String, in raw: String) -> String {
        var map = decode(raw)
        map[code] = nil
        return encode(map)
    }
}

struct DictionaryPage: UIViewRepresentable {
    let html: String
    let root: URL
    let code: String
    var paperRGB: Int? = nil
    var accentRGB: Int? = nil
    /// The 余白 / Fable theme the page is drawn in (nil for the other themes). Passed in by the
    /// screen instead of read from the app-wide `YohakuDesign`, so the page always matches it.
    var themed: ReaderStyle? = nil
    var textSize: Double = 19
    var sansFont = false
    var initialOffset: CGPoint = .zero
    /// Room kept free at the bottom while the dictionary card covers the page.
    var bottomInset: CGFloat = 0
    /// Hide the iPhone Copy / Look Up bar (the dictionary card replaces it).
    var quietMenu = false
    /// Two-finger swipe up / down to change the definition text size.
    var resize: TextResize? = nil
    var margins: PageMargins = .compact
    var saveOffset: ((CGPoint) -> Void)? = nil
    var followLink: ((String) -> Void)? = nil
    /// Double-tap: -1 on the left half of the page, +1 on the right half.
    var doubleTapStep: ((Int) -> Void)? = nil
    /// Text to mark and scroll to once the page loads (a full-text result).
    var highlight: String = ""
    let lookup: (String) -> Void
    static func audioLinks(_ source: String) -> String {
        guard let pattern = try? NSRegularExpression(pattern: "(?is)<a\\b[^>]*href=[\"']sound://([^\"']+)[\"'][^>]*>.*?</a>") else { return source }
        var result = source
        for match in pattern.matches(in: source, range: NSRange(source.startIndex..., in: source)).reversed() {
            guard let range = Range(match.range, in: result), let nameRange = Range(match.range(at: 1), in: source) else { continue }
            let name = String(source[nameRange]).replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
            result.replaceSubrange(range, with: "<audio controls preload=\"none\" src=\"jpread://dictionary/\(encoded)\"></audio>")
        }
        return result
    }
    static func make(body: String, css: String, code: String) -> String {
        // Dictionary-authored JavaScript is disabled; only our isolated selection observer runs.
        // CSP continues to prevent external requests and page scripts.
        let clean = body.replacingOccurrences(of: "(?is)<(script|iframe|object|embed|form|head)\\b[^>]*>.*?</\\1\\s*>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?is)<(base|meta|link)\\b[^>]*>", with: "", options: .regularExpression)
        let safeCSS = css.replacingOccurrences(of: "(?is)</style", with: "", options: .regularExpression)
        let rendered = audioLinks(clean)
        return """
        <!doctype html><html lang="ja"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src jpread: data:; media-src jpread:; font-src jpread:; style-src 'unsafe-inline' jpread:; script-src 'none'; frame-src 'none'; connect-src 'none'; form-action 'none'; base-uri 'none'">
        <style>\(safeCSS)</style><style>\(DictionaryBookStyle.css)</style><style>ddudm,ddudc,ddudt{display:block}img{max-width:100%;height:auto;border-radius:6px}audio{max-width:100%;margin:5px 0}</style></head><body>\(rendered)</body></html>
        """
    }
    static let selectionWorld = WKContentWorld.world(name: "JapaneseReaderSelection")
    static func evaluateSelectionScript(_ script: String, in view: WKWebView, completion: @escaping (Any?, Error?) -> Void) {
        JPReaderEvaluate(view, script, completion)
    }
    /// Posts the selection (with a few neighbouring characters) after it settles, and
    /// exposes `__jpRefine` so the peek card can move the selection by characters.
    static let selectionScript = """
    (() => {
        let pending, previous = "";
        const LIMIT = 12;
        const post = (value) => window.webkit.messageHandlers.readerSelection.postMessage(value);
        const blockOf = (node) => {
            let element = node && node.nodeType === 1 ? node : (node ? node.parentElement : null);
            while (element && element !== document.body) {
                const display = getComputedStyle(element).display || "";
                if (display !== "contents" && !display.startsWith("inline") && display !== "ruby" && display !== "ruby-text") return element;
                element = element.parentElement;
            }
            return document.body;
        };
        const clip = (text, tail) => {
            const lines = text.split(/\\s/);
            let part = tail ? lines[lines.length - 1] : lines[0];
            if (tail) {
                part = part.slice(-LIMIT);
                if (/^[\\uDC00-\\uDFFF]/.test(part)) part = part.slice(1);
            } else {
                part = part.slice(0, LIMIT);
                if (/[\\uD800-\\uDBFF]$/.test(part)) part = part.slice(0, -1);
            }
            return part;
        };
        const context = (range) => {
            try {
                const head = document.createRange();
                head.setStart(blockOf(range.startContainer), 0);
                head.setEnd(range.startContainer, range.startOffset);
                const endBlock = blockOf(range.endContainer);
                const tail = document.createRange();
                tail.setStart(range.endContainer, range.endOffset);
                tail.setEnd(endBlock, endBlock.childNodes.length);
                return { before: clip(head.toString(), true), after: clip(tail.toString(), false) };
            } catch (error) { return { before: "", after: "" }; }
        };
        document.addEventListener("selectionchange", () => {
            clearTimeout(pending);
            const text = window.getSelection()?.toString().trim() || "";
            // Long selections are posted too: the card shows them with Copy / Translate.
            if (!text) { previous = ""; post(""); return; }
            pending = setTimeout(() => {
                const selection = window.getSelection();
                const raw = selection ? selection.toString() : "";
                const current = raw.trim();
                if (current !== text || current === previous) return;
                send(selection, raw, false);
            }, 250);
        });
        const send = (selection, raw, again) => {
            const current = raw.trim();
            previous = current;
            const range = selection.rangeCount ? selection.getRangeAt(0).cloneRange() : null;
            window.__jpLast = range;
            const around = range ? context(range) : { before: "", after: "" };
            const lead = raw.length - raw.trimStart().length, trail = raw.length - raw.trimEnd().length;
            const value = { text: current, before: around.before + raw.slice(0, lead), after: raw.slice(raw.length - trail) + around.after };
            if (again) value.again = true;
            post(value);
        };
        // A tap on text that is still selected (after leaving the page and coming
        // back, or after closing the card) posts it again so the card reopens.
        // x / y are page coordinates of the tap.
        window.__jpRepost = (x, y) => {
            const selection = window.getSelection();
            if (!selection || selection.isCollapsed || !selection.rangeCount) return false;
            const raw = selection.toString();
            if (!raw.trim()) return false;
            const pad = 12, sx = window.scrollX || 0, sy = window.scrollY || 0;
            const rects = Array.from(selection.getRangeAt(0).getClientRects());
            const hit = rects.some((r) => r.width > 0 && x >= r.left + sx - pad && x <= r.right + sx + pad && y >= r.top + sy - pad && y <= r.bottom + sy + pad);
            if (!hit) return false;
            send(selection, raw, true);
            return true;
        };
        const textNodes = () => {
            const nodes = [], walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
            let node;
            while ((node = walker.nextNode())) nodes.push(node);
            return nodes;
        };
        const indexOf = (container, offset) => {
            const range = document.createRange();
            range.setStart(document.body, 0);
            range.setEnd(container, offset);
            return range.toString().length;
        };
        const pointAt = (nodes, target, preferNext) => {
            let total = 0;
            for (const node of nodes) {
                const length = node.data.length;
                if (preferNext ? target < total + length : target <= total + length) return [node, Math.max(0, target - total)];
                total += length;
            }
            const last = nodes[nodes.length - 1];
            return last ? [last, last.data.length] : null;
        };
        // Publishers indent senses and examples generously; scale those indents
        // (kept relative to the text size) so large text does not waste width.
        // Hanging indents (a negative text-indent paired with a left padding, as in
        // Takoboto's senses) are scaled with them, and no first line may start left
        // of the page's own padding, so nothing is cut off at the left edge.
        window.__jpIndent = (scale) => {
            // Undo the last fit first, so every run starts from the publisher's layout.
            for (const [element, property, value, priority] of (window.__jpFitted || []).reverse()) {
                if (value) element.style.setProperty(property, value, priority); else element.style.removeProperty(property);
            }
            const fitted = window.__jpFitted = [];
            window.__jpIndentLast = scale;
            const all = Array.from(document.body.querySelectorAll("*"));
            const hanging = [];
            for (const element of all) {
                let base = element.__jpBase;
                if (!base) {
                    const style = getComputedStyle(element), size = parseFloat(style.fontSize) || 16;
                    base = { margin: (parseFloat(style.marginLeft) || 0) / size, padding: (parseFloat(style.paddingLeft) || 0) / size,
                             indent: (parseFloat(style.textIndent) || 0) / size };
                    element.__jpBase = base;
                }
                if (base.margin > 0.3) element.style.setProperty("margin-left", (base.margin * scale).toFixed(3) + "em", "important");
                if (base.padding > 0.3) element.style.setProperty("padding-left", (base.padding * scale).toFixed(3) + "em", "important");
                if (base.indent < -0.05) {
                    element.style.setProperty("text-indent", (base.indent * scale).toFixed(3) + "em", "important");
                    hanging.push(element);
                }
            }
            // Fit the page by measuring it. Scaling each indent is not enough: publishers
            // nest them (entry > sense > examples > translation) and build them in many
            // ways (margins, padding, wrappers), so with large text the examples end up
            // a third of the way across the screen. Instead of reasoning about the CSS,
            // look at where every block of text actually starts:
            //   1. an entry whose text all starts away from the page edge is moved back
            //      to the edge (the publisher's outer inset is wasted width here);
            //   2. no block of text may start further in than a small share of the page
            //      width; blocks beyond it are pulled back to that line.
            // Left alone: text that sits right of something on the same row (a table
            // cell, a column next to a number), the pieces of a flex or grid row (an
            // accent box with its pitch mark and play button), and blocks whose padding
            // holds a marker (list bullets, a sense number placed with position:absolute).
            const share = scale <= 0.45 ? 0.03 : scale <= 0.75 ? 0.045 : 0.06;
            const budget = Math.max(6, window.innerWidth * share);
            const record = (element, property) => {
                fitted.push([element, property, element.style.getPropertyValue(property), element.style.getPropertyPriority(property)]);
            };
            const holdsMarker = (element, style) => {
                if (style.display === "list-item") return true;
                if ((element.tagName === "UL" || element.tagName === "OL") && style.listStyleType !== "none") return true;
                for (const pseudo of ["::before", "::after"]) {
                    const mark = getComputedStyle(element, pseudo);
                    if (mark.content && mark.content !== "none" && mark.position === "absolute") return true;
                }
                let seen = 0;
                for (const child of element.children) {
                    if (getComputedStyle(child).position === "absolute") return true;
                    if (++seen >= 3) break;
                }
                return false;
            };
            const isBlock = (element) => {
                const display = getComputedStyle(element).display || "";
                return display !== "none" && display !== "contents" && !display.startsWith("inline") && !display.startsWith("ruby");
            };
            const pageEdge = () => document.body.getBoundingClientRect().left + (parseFloat(getComputedStyle(document.body).paddingLeft) || 0);
            // Every block that starts a line of text, in page order.
            const blocks = [];
            {
                const seen = new Set();
                const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
                let node;
                while ((node = walker.nextNode())) {
                    if (!node.data.trim()) continue;
                    let element = node.parentElement;
                    if (!element || element.closest("rt,script,style,svg,details:not([open]) > :not(summary)")) continue;
                    while (element && element !== document.body && !isBlock(element)) element = element.parentElement;
                    if (!element || element === document.body || seen.has(element)) continue;
                    seen.add(element);
                    blocks.push(element);
                }
            }
            // Fixed: beside something on its row, inside a table, or holding a marker
            // (checked up through its ancestors, remembered per element).
            const fixedCache = new Map();
            const fixed = (element) => {
                if (!element || element === document.body) return false;
                if (fixedCache.has(element)) return fixedCache.get(element);
                const style = getComputedStyle(element), display = style.display || "";
                // Pieces of a flex or grid row (the NHK accent box: kana, pitch mark, play
                // button) are placed by that row, not indented; so is anything positioned.
                const row = element.parentElement ? (getComputedStyle(element.parentElement).display || "") : "";
                let result = display.startsWith("table") || style.float === "right" || holdsMarker(element, style)
                    || row.includes("flex") || row.includes("grid") || style.position === "absolute" || style.position === "fixed";
                if (!result) {
                    const box = element.getBoundingClientRect();
                    let sibling = element.previousElementSibling, looked = 0;
                    while (sibling && looked < 4 && !result) {
                        const other = sibling.getBoundingClientRect();
                        if (other.width > 0 && other.height > 0 && other.right <= box.left + 1 && other.bottom > box.top + 1 && other.top < box.bottom - 1) result = true;
                        sibling = sibling.previousElementSibling; looked++;
                    }
                }
                if (!result) result = fixed(element.parentElement);
                fixedCache.set(element, result);
                return result;
            };
            const free = blocks.filter(block => !fixed(block));
            const startOf = (element) => {
                const style = getComputedStyle(element);
                return element.getBoundingClientRect().left + (parseFloat(style.borderLeftWidth) || 0) + (parseFloat(style.paddingLeft) || 0);
            };
            const pull = (element, amount) => {
                const style = getComputedStyle(element);
                const padding = parseFloat(style.paddingLeft) || 0;
                const fromPadding = Math.min(padding, amount);
                if (fromPadding > 0.2) {
                    record(element, "padding-left");
                    element.style.setProperty("padding-left", (padding - fromPadding).toFixed(1) + "px", "important");
                    if ((parseFloat(style.textIndent) || 0) < -(padding - fromPadding)) {
                        record(element, "text-indent");
                        element.style.setProperty("text-indent", (-(padding - fromPadding)).toFixed(1) + "px", "important");
                    }
                    amount -= fromPadding;
                }
                if (amount > 0.2) {
                    record(element, "margin-left");
                    element.style.setProperty("margin-left", ((parseFloat(style.marginLeft) || 0) - amount).toFixed(1) + "px", "important");
                }
            };
            // 1. Each entry (a top-level part of the page) back to the page edge.
            let pageLeft = pageEdge();
            const parts = Array.from(document.body.children).filter(isBlock);
            // Every block counts, also the ones the fit leaves alone (a headword with a
            // drawn rule under it, a flex row): they sit at the page edge while the
            // examples are indented, and moving the entry by the examples' indent would
            // push them off the left side of the screen.
            const freeSet = new Set(free);
            for (const part of parts) {
                let nearest = Infinity;
                for (const block of blocks) {
                    if (part !== block && !part.contains(block)) continue;
                    nearest = Math.min(nearest, (freeSet.has(block) ? startOf(block) : block.getBoundingClientRect().left) - pageLeft);
                }
                if (nearest !== Infinity && nearest > 1) {
                    record(part, "margin-left");
                    part.style.setProperty("margin-left", ((parseFloat(getComputedStyle(part).marginLeft) || 0) - nearest).toFixed(1) + "px", "important");
                }
            }
            // An entry held in place by such a block (a numbered sense at its edge) can
            // still have all its other text inset: that text is moved to the edge by itself.
            pageLeft = pageEdge();
            for (const part of parts) {
                const inside = free.filter(block => part === block || part.contains(block));
                let nearest = Infinity;
                for (const block of inside) nearest = Math.min(nearest, startOf(block) - pageLeft);
                if (nearest === Infinity || nearest <= 1) continue;
                for (const block of inside) {
                    if (inside.some(other => other !== block && other.contains(block))) continue;
                    pull(block, nearest);
                }
            }
            // 2. Nothing starts beyond the budget. Outermost blocks first; what is
            // inside them moves with them and is measured again on the next round.
            for (let round = 0; round < 6; round++) {
                pageLeft = pageEdge();
                const beyond = [];
                for (const block of free) {
                    const excess = startOf(block) - pageLeft - budget;
                    if (excess > 0.5) beyond.push([block, excess]);
                }
                if (!beyond.length) break;
                for (const [block, excess] of beyond) {
                    if (beyond.some(other => other[0] !== block && other[0].contains(block))) continue;
                    pull(block, excess);
                }
            }
            if (!hanging.length) return true;
            const bodyStyle = getComputedStyle(document.body);
            const edge = document.body.getBoundingClientRect().left + (parseFloat(bodyStyle.paddingLeft) || 0);
            for (const element of hanging) {
                const style = getComputedStyle(element);
                if (style.display.startsWith("inline")) continue;
                const size = parseFloat(style.fontSize) || 16, indent = parseFloat(style.textIndent) || 0;
                const left = element.getBoundingClientRect().left + (parseFloat(style.borderLeftWidth) || 0) + (parseFloat(style.paddingLeft) || 0);
                if (left + indent < edge - 0.5) {
                    element.style.setProperty("text-indent", (Math.min(0, edge - left) / size).toFixed(3) + "em", "important");
                }
            }
            return true;
        };
        // Whatever the fit did, no part of an entry may end up left of the page.
        const keepOnPage = () => {
            const edge = document.body.getBoundingClientRect().left;
            for (const part of document.body.children) {
                let left = part.getBoundingClientRect().left;
                for (const element of part.querySelectorAll("*")) {
                    const box = element.getBoundingClientRect();
                    if (box.width > 0 && box.height > 0 && box.left < left) left = box.left;
                }
                if (left < edge - 0.5) {
                    const margin = parseFloat(getComputedStyle(part).marginLeft) || 0;
                    (window.__jpFitted || (window.__jpFitted = [])).push([part, "margin-left", part.style.getPropertyValue("margin-left"), part.style.getPropertyPriority("margin-left")]);
                    part.style.setProperty("margin-left", (margin + edge - left).toFixed(1) + "px", "important");
                }
            }
        };
        // NHK accent boxes (kana with the pitch mark): a reading too long for the page
        // is drawn smaller until it fits, instead of running off the right side.
        window.__jpAccentFit = () => {
            for (const box of document.querySelectorAll("accent")) {
                box.style.removeProperty("font-size");
                for (let pass = 0; pass < 4; pass++) {
                    const room = box.clientWidth, need = box.scrollWidth;
                    if (!room || need <= room + 1) break;
                    const size = parseFloat(getComputedStyle(box).fontSize) || 16;
                    const next = Math.max(11, size * room / need * 0.98);
                    if (next >= size) break;
                    box.style.setProperty("font-size", next.toFixed(2) + "px", "important");
                }
            }
            return true;
        };
        {
            const indent = window.__jpIndent;
            window.__jpIndent = (scale) => {
                const result = indent(scale);
                try { keepOnPage(); } catch (error) {}
                try { window.__jpAccentFit(); } catch (error) {}
                return result;
            };
        }
        // The whole accent box plays its recording: the play control is taken away and
        // a tap anywhere on the box starts the sound (again from the beginning each
        // time). Recordings outside an accent box keep their own control.
        window.__jpSound = () => {
            let bound = 0;
            for (const audio of document.querySelectorAll("audio")) {
                const box = audio.closest("accent") || audio.closest("accent_text");
                if (!box) continue;
                audio.removeAttribute("controls");
                if (box.__jpAudio) continue;
                box.__jpAudio = audio;
                box.classList.add("jp-play");
                box.setAttribute("role", "button");
                box.addEventListener("click", () => {
                    for (const other of document.querySelectorAll("audio")) {
                        if (other !== audio) { try { other.pause(); } catch (error) {} }
                    }
                    for (const lit of document.querySelectorAll(".jp-playing")) lit.classList.remove("jp-playing");
                    const done = () => box.classList.remove("jp-playing");
                    box.classList.add("jp-playing");
                    clearTimeout(box.__jpTimer);
                    box.__jpTimer = setTimeout(done, 9000);
                    audio.onended = done; audio.onpause = done; audio.onerror = done;
                    try { if (audio.currentTime > 0) audio.currentTime = 0; } catch (error) {}
                    let started;
                    try { started = audio.play(); } catch (error) { done(); }
                    // If the phone refuses to start it this way, give the control back.
                    if (started && started.catch) started.catch((error) => {
                        done();
                        if (error && error.name === "NotAllowedError") audio.setAttribute("controls", "");
                    });
                });
                bound++;
            }
            return bound;
        };
        try { window.__jpSound(); } catch (error) {}
        if (typeof window.__jpIndentScale === "number") setTimeout(() => window.__jpIndent(window.__jpIndentScale), 0);
        else setTimeout(() => window.__jpAccentFit(), 0);
        // Theme fonts arrive after the first layout and change every width.
        if (document.fonts && document.fonts.ready) document.fonts.ready.then(() => { try { window.__jpAccentFit(); } catch (error) {} });
        // The page can be laid out before it has its real width (and it changes on
        // rotation): fit it again whenever the width changes.
        {
            let fitWidth = window.innerWidth, fitTimer = 0;
            window.addEventListener("resize", () => {
                if (window.innerWidth === fitWidth) return;
                fitWidth = window.innerWidth;
                clearTimeout(fitTimer);
                fitTimer = setTimeout(() => { if (typeof window.__jpIndentLast === "number") window.__jpIndent(window.__jpIndentLast); else window.__jpAccentFit(); }, 60);
            });
        }
        // Marks each occurrence of a full-text search in the visible text (furigana
        // skipped, matches may cross <b> and other inline tags) and scrolls to the first.
        window.__jpMark = (needle, scroll) => {
            if (!needle) return 0;
            const nodes = [], starts = [];
            let text = "";
            const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
                acceptNode: (node) => node.parentElement && node.parentElement.closest("rt,rp,style,script") ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT
            });
            let node;
            while ((node = walker.nextNode())) { starts.push(text.length); nodes.push(node); text += node.data; }
            const found = [];
            let from = 0;
            while (found.length < 60) {
                const at = text.indexOf(needle, from);
                if (at < 0) break;
                found.push(at);
                from = at + needle.length;
            }
            // Wrap from the end so earlier offsets stay valid.
            for (let k = found.length - 1; k >= 0; k--) {
                const s = found[k], e = s + needle.length;
                for (let i = nodes.length - 1; i >= 0; i--) {
                    const ns = starts[i], ne = ns + nodes[i].data.length;
                    if (ne <= s || ns >= e) continue;
                    try {
                        const range = document.createRange();
                        range.setStart(nodes[i], Math.max(s, ns) - ns);
                        range.setEnd(nodes[i], Math.min(e, ne) - ns);
                        const mark = document.createElement("mark");
                        mark.className = "jp-hit";
                        range.surroundContents(mark);
                    } catch (error) {}
                }
            }
            const first = document.querySelector("mark.jp-hit");
            if (first && scroll) first.scrollIntoView({ block: "center" });
            return found.length;
        };
        window.__jpRefine = (startDelta, endDelta) => {
            const base = window.__jpLast;
            if (!base) return false;
            const nodes = textNodes();
            if (!nodes.length) return false;
            const start = indexOf(base.startContainer, base.startOffset) + startDelta;
            const end = indexOf(base.endContainer, base.endOffset) + endDelta;
            if (start < 0 || end <= start) return false;
            const from = pointAt(nodes, start, true), to = pointAt(nodes, end, false);
            if (!from || !to) return false;
            const range = document.createRange();
            range.setStart(from[0], from[1]);
            range.setEnd(to[0], to[1]);
            const selection = window.getSelection();
            selection.removeAllRanges();
            selection.addRange(range);
            return true;
        };
    })();
    """
    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(root: root, code: code, followLink: followLink, lookup: lookup)
        coordinator.paperRGB = paperRGB
        coordinator.accentRGB = accentRGB
        coordinator.themed = themed
        coordinator.textSize = textSize
        coordinator.margins = margins
        coordinator.sansFont = sansFont
        coordinator.initialOffset = initialOffset
        coordinator.saveOffset = saveOffset
        coordinator.highlight = highlight
        return coordinator
    }
    /// One private, in-memory data store for every entry page, so WebKit can reuse
    /// its web-content process instead of starting a fresh one for each definition.
    static let dataStore = WKWebsiteDataStore.nonPersistent()
    private static var warmView: WKWebView?
    /// Starts WebKit before the first lookup so the first definition opens quickly.
    static func prewarm() {
        guard warmView == nil else { return }
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = dataStore
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 10, height: 10), configuration: configuration)
        view.loadHTMLString("<!doctype html><html><body></body></html>", baseURL: nil)
        warmView = view
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { DictionaryPage.warmView = nil }
    }
    static func makeWebView(html: String, coordinator: Coordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = dataStore
        // The page's own scripts are off; only the reader's script starts a recording
        // (a tap on an accent box), so playback needs no further permission.
        configuration.mediaTypesRequiringUserActionForPlayback = []
        if #available(iOS 18.0, *) { configuration.writingToolsBehavior = UIWritingToolsBehavior.none }
        configuration.setURLSchemeHandler(coordinator, forURLScheme: "jpread")
        configuration.userContentController.add(coordinator, contentWorld: selectionWorld, name: "readerSelection")
        configuration.userContentController.addUserScript(WKUserScript(source: "window.__jpLimit = \(SelectionLimit.current); window.__jpIndentScale = \(coordinator.margins.indentScale);", injectionTime: .atDocumentStart, forMainFrameOnly: true, in: selectionWorld))
        configuration.userContentController.addUserScript(WKUserScript(source: selectionScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: selectionWorld))
        // Entry pages follow the chosen iOS theme through the book stylesheet's
        // --e-* variables: background, readable ink, accent, example colour, type.
        let themeCSS = DictionaryBookStyle.variables(backgroundRGB: coordinator.paperRGB, accentRGB: coordinator.accentRGB,
                                                     size: coordinator.textSize, sans: coordinator.sansFont)
        if !themeCSS.isEmpty {
            let script = "const s=document.createElement('style');s.textContent='\(themeCSS):root{--e-pad:\(coordinator.margins.pagePadding)px}';document.head.appendChild(s);"
            configuration.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: selectionWorld))
        }
        if let yohaku = coordinator.themed {
            // 余白 Yohaku: paper grain, Mincho headwords and examples, brush dividers, Hanken numerals.
            let css = YohakuWeb.fontFaces(scheme: "jpread") + YohakuWeb.dictionaryCSS(yohaku)
            let literal = (try? String(data: JSONEncoder().encode(css), encoding: .utf8)) ?? "\"\""
            let script = "const y=document.createElement('style');y.textContent=\(literal);document.head.appendChild(y);"
            configuration.userContentController.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: selectionWorld))
        }
        let view = ReaderWebView(frame: .zero, configuration: configuration)
        view.scrollView.delegate = coordinator
        view.accessibilityIdentifier = "dictionaryEntryPage"
        view.navigationDelegate = coordinator
        view.isOpaque = false
        view.loadHTMLString(html, baseURL: URL(string: "jpread://dictionary/"))
        coordinator.sizeSwipe.attach(to: view, scrollView: view.scrollView)
        coordinator.reopenTap.attach(to: view)
        coordinator.pageDoubleTap.attach(to: view)
        SelectionBridge.shared.dictionaryView = view
        return view
    }
    func makeUIView(context: Context) -> WKWebView {
        context.coordinator.reopenTap.enabled = quietMenu
        context.coordinator.pageDoubleTap.step = doubleTapStep
        return Self.makeWebView(html: html, coordinator: context.coordinator)
    }
    // Search results update the surrounding SwiftUI view. Never reload the document
    // here: that would discard the native selection handles and scroll position.
    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.lookup = lookup
        context.coordinator.followLink = followLink
        (view as? ReaderWebView)?.quietMenu = quietMenu
        context.coordinator.reopenTap.enabled = quietMenu
        context.coordinator.pageDoubleTap.step = doubleTapStep
        context.coordinator.sizeSwipe.resize = resize
        context.coordinator.sizeSwipe.claimTwoFingers()
        // Size changes restyle the open page in place (no reload, scroll kept).
        if context.coordinator.margins != margins {
            context.coordinator.margins = margins
            Self.evaluateSelectionScript("document.documentElement.style.setProperty('--e-pad', '\(margins.pagePadding)px'); window.__jpIndent && window.__jpIndent(\(margins.indentScale)); true", in: view) { _, _ in }
        }
        if context.coordinator.textSize != textSize {
            context.coordinator.textSize = textSize
            // Indents are in em, so they grow with the text: fit them to the budget again.
            Self.evaluateSelectionScript("document.documentElement.style.setProperty('--e-size', '\(Int(textSize.rounded()))px'); window.__jpIndent && window.__jpIndent(\(margins.indentScale)); true", in: view) { _, _ in }
        }
        view.backgroundColor = paperRGB.map { UIColor(Palette.color($0)) } ?? .systemBackground
        view.scrollView.backgroundColor = view.backgroundColor
        context.coordinator.paperRGB = paperRGB
        context.coordinator.accentRGB = accentRGB
        context.coordinator.saveOffset = saveOffset
        if view.scrollView.contentInset.bottom != bottomInset {
            view.scrollView.contentInset.bottom = bottomInset
            view.scrollView.verticalScrollIndicatorInsets.bottom = bottomInset
            if bottomInset > 0 {
                // Scroll the selected words above the card.
                let script = "(() => { const s = getSelection(); if (!s || !s.rangeCount) return false; const r = s.getRangeAt(0).getBoundingClientRect(); const limit = window.innerHeight - \(Int(bottomInset)); if (r.bottom > limit - 8) window.scrollBy({ top: r.bottom - limit + 28, behavior: 'smooth' }); return true; })()"
                Self.evaluateSelectionScript(script, in: view) { _, _ in }
            }
        }
    }
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "readerSelection", contentWorld: selectionWorld)
        view.stopLoading()
    }
    final class Coordinator: NSObject, WKURLSchemeHandler, WKNavigationDelegate, WKScriptMessageHandler, UIScrollViewDelegate {
        let root: URL
        let code: String
        var lookup: (String) -> Void
        var followLink: ((String) -> Void)?
        var paperRGB: Int?
        var accentRGB: Int?
        var themed: ReaderStyle?
        var textSize: Double = 19
        var margins: PageMargins = .compact
        let sizeSwipe = TextSizeSwipe()
        let reopenTap = SelectionReopenTap()
        let pageDoubleTap = PageDoubleTap()
        var sansFont = false
        let scrollKeeper = ScrollKeeper()
        var initialOffset: CGPoint {
            get { scrollKeeper.target }
            set { scrollKeeper.target = newValue }
        }
        var saveOffset: ((CGPoint) -> Void)? {
            get { scrollKeeper.save }
            set { scrollKeeper.save = newValue }
        }
        func scrollViewDidScroll(_ scrollView: UIScrollView) { scrollKeeper.didScroll(scrollView) }
        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { scrollKeeper.willBeginDragging() }
        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) { if !decelerate { scrollKeeper.settled(scrollView) } }
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { scrollKeeper.settled(scrollView) }
        func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { scrollKeeper.settled(scrollView) }
        var highlight = ""
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            sizeSwipe.claimTwoFingers()
            scrollKeeper.pageLoaded(webView.scrollView)
            NotificationCenter.default.post(name: .readerPageDrawn, object: webView)
            // A full-text result: mark every occurrence; jump to the first one only
            // on a fresh visit (going back keeps the old scroll position).
            if !highlight.isEmpty, let data = try? JSONEncoder().encode(highlight), let text = String(data: data, encoding: .utf8) {
                let scroll = initialOffset == .zero ? "true" : "false"
                DictionaryPage.evaluateSelectionScript("window.__jpMark ? window.__jpMark(\(text), \(scroll)) : 0", in: webView) { _, _ in }
            }
        }
        let queue = DispatchQueue(label: "JapaneseReader.media")
        var cancelled = Set<ObjectIdentifier>()
        init(root: URL, code: String, followLink: ((String) -> Void)? = nil, lookup: @escaping (String) -> Void) { self.root = root; self.code = code; self.lookup = lookup; self.followLink = followLink }
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "readerSelection", message.frameInfo.isMainFrame else { return }
            var context = SelectionContext()
            if let text = message.body as? String {
                context.text = text
            } else if let body = message.body as? [String: Any], let text = body["text"] as? String {
                context.text = text
                context.before = body["before"] as? String ?? ""
                context.after = body["after"] as? String ?? ""
                if body["again"] as? Bool == true { SelectionBridge.shared.reopenText = text.trimmingCharacters(in: .whitespacesAndNewlines) }
            } else { return }
            let word = context.text.trimmingCharacters(in: .whitespacesAndNewlines)
            context.text = word
            SelectionBridge.shared.dictionaryContext = context
            lookup(word)
        }
        func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
            let id = ObjectIdentifier(urlSchemeTask)
            cancelled.remove(id)
            let url = urlSchemeTask.request.url!
            if url.host == "font" {
                // The theme's bundled fonts (jpread://font/<name>.ttf).
                guard let data = YohakuWeb.fontData(named: url.lastPathComponent) else { urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist)); return }
                urlSchemeTask.didReceive(URLResponse(url: url, mimeType: "font/ttf", expectedContentLength: data.count, textEncodingName: nil))
                urlSchemeTask.didReceive(data); urlSchemeTask.didFinish()
                return
            }
            queue.async {
                let result = Result { try DictionaryStore.shared(root: self.root).media(code: self.code, name: url.path) }
                DispatchQueue.main.async {
                    guard !self.cancelled.contains(id) else { self.cancelled.remove(id); return }
                    switch result {
                    case .success(let data):
                        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                        urlSchemeTask.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
                        urlSchemeTask.didReceive(data); urlSchemeTask.didFinish()
                    case .failure(let error): urlSchemeTask.didFailWithError(error)
                    }
                }
            }
        }
        func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) { cancelled.insert(ObjectIdentifier(urlSchemeTask)) }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url else { decisionHandler(.cancel); return }
            if url.scheme == "entry" {
                let value = String(url.absoluteString.dropFirst("entry://".count)).components(separatedBy: "#")[0].removingPercentEncoding ?? ""
                (followLink ?? lookup)(value); decisionHandler(.cancel)
            } else if action.navigationType == .other && (url.scheme == "about" || url.scheme == "jpread") { decisionHandler(.allow) }
            else { decisionHandler(.cancel) }
        }
    }
}

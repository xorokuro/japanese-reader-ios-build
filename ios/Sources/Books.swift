import SwiftUI
import WebKit
import UniformTypeIdentifiers
import zlib

// 書籍 Books: EPUB files imported from Files and read in the app, with the dictionary card on
// any selected word (as on 文法 lessons and 物語).
//
// Import (`BookImporter`): the EPUB (a ZIP file) is unpacked into Application Support/Books/<id>/
// (`EpubZip`, zlib's raw inflate), its package file is read (`EpubPackage`: title, author, the
// reading order and the table of contents), and every chapter is joined into one page body,
// `book.body.html` (`BookHTML.body`). Links, pictures and ids are rewritten to that one page;
// the book's own stylesheets are left out and the reader's theme draws the text, horizontally.
// Furigana is moved into `data-r` (`GrammarLessonHTML.movingReadings`), so a selection holds only
// the word itself. The page is served at jpbook://book/… by `BookPage` (the book's pictures,
// the bundled fonts at jpbook://font/…). Where you are is kept as the number of the first
// paragraph on screen (`__bookPos` in `BookHTML.positionScript`), so it survives a new text size.

// MARK: - ZIP

enum EpubZipError: LocalizedError {
    case notZip, encrypted, unsupported(Int), corrupt
    var errorDescription: String? {
        switch self {
        case .notZip: return "This file isn't an EPUB (it isn't a ZIP archive). · 這不是 EPUB 檔。"
        case .encrypted: return "This EPUB is encrypted (DRM) and can't be opened. · 這本 EPUB 有加密（DRM），無法開啟。"
        case .unsupported(let method): return "This EPUB uses a compression the app can't read (method \(method)). · 不支援的壓縮方式。"
        case .corrupt: return "This EPUB file is damaged. · 檔案已損壞。"
        }
    }
}

enum EpubZip {
    /// Unpacks every file of the ZIP archive `data` into `folder`.
    static func extract(_ data: Data, to folder: URL) throws {
        let bytes = [UInt8](data)
        func u16(_ o: Int) -> Int { Int(bytes[o]) | Int(bytes[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        guard bytes.count >= 22 else { throw EpubZipError.notZip }
        // The end-of-central-directory record, searched for from the end (a comment may follow it).
        var end = -1
        var index = bytes.count - 22
        let floor = max(0, bytes.count - 22 - 65_535)
        while index >= floor {
            if bytes[index] == 0x50, bytes[index + 1] == 0x4B, bytes[index + 2] == 0x05, bytes[index + 3] == 0x06 {
                end = index
                break
            }
            index -= 1
        }
        guard end >= 0 else { throw EpubZipError.notZip }
        let count = u16(end + 10)
        var cursor = u32(end + 16)
        let files = FileManager.default
        for _ in 0..<count {
            guard cursor + 46 <= bytes.count, u32(cursor) == 0x0201_4B50 else { throw EpubZipError.corrupt }
            let flags = u16(cursor + 8)
            let method = u16(cursor + 10)
            let compressed = u32(cursor + 20)
            let size = u32(cursor + 24)
            let nameLength = u16(cursor + 28)
            let extraLength = u16(cursor + 30)
            let commentLength = u16(cursor + 32)
            let local = u32(cursor + 42)
            guard cursor + 46 + nameLength <= bytes.count else { throw EpubZipError.corrupt }
            let nameBytes = Array(bytes[(cursor + 46)..<(cursor + 46 + nameLength)])
            let name = String(bytes: nameBytes, encoding: .utf8) ?? String(bytes: nameBytes, encoding: .isoLatin1) ?? ""
            cursor += 46 + nameLength + extraLength + commentLength
            guard !name.hasSuffix("/"), let relative = EpubPath.safe(name) else { continue }
            if flags & 1 != 0 {
                // Fonts are sometimes obfuscated, which is harmless; encrypted text is not.
                if relative.lowercased().hasSuffix("html") || relative.lowercased().hasSuffix(".opf") { throw EpubZipError.encrypted }
                continue
            }
            guard local + 30 <= bytes.count, u32(local) == 0x0403_4B50 else { throw EpubZipError.corrupt }
            let start = local + 30 + u16(local + 26) + u16(local + 28)
            guard start + compressed <= bytes.count else { throw EpubZipError.corrupt }
            let raw = Data(bytes[start..<(start + compressed)])
            let content: Data
            switch method {
            case 0: content = raw
            case 8: content = try inflateRaw(raw, expected: size)
            default: throw EpubZipError.unsupported(method)
            }
            let target = folder.appendingPathComponent(relative)
            try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: target)
        }
    }

    /// Raw DEFLATE (no zlib header), as ZIP keeps it.
    static func inflateRaw(_ input: Data, expected: Int) throws -> Data {
        if input.isEmpty { return Data() }
        var stream = z_stream()
        guard inflateInit2_(&stream, -15, zlibVersion(), Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw EpubZipError.corrupt }
        defer { inflateEnd(&stream) }
        var output = Data(count: max(expected, 1024))
        var produced = 0
        var status: Int32 = Z_OK
        input.withUnsafeBytes { (source: UnsafeRawBufferPointer) -> Void in
            stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(source.count)
            while status == Z_OK {
                if produced == output.count { output.count *= 2 }
                let room = output.count
                status = output.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) -> Int32 in
                    stream.next_out = target.bindMemory(to: Bytef.self).baseAddress! + produced
                    stream.avail_out = uInt(room - produced)
                    let result = inflate(&stream, Z_NO_FLUSH)
                    produced = room - Int(stream.avail_out)
                    return result
                }
                // Out of room: grow and go on. Out of input before the end: the file is cut short.
                if status == Z_BUF_ERROR && produced == output.count { status = Z_OK }
            }
        }
        guard status == Z_STREAM_END else { throw EpubZipError.corrupt }
        output.count = produced
        return output
    }
}

// MARK: - Paths inside the book

enum EpubPath {
    /// A path inside the archive with no way out of the book's folder (nil: refused).
    static func safe(_ name: String) -> String? {
        var parts: [String] = []
        for part in name.replacingOccurrences(of: "\\", with: "/").split(separator: "/") {
            if part == "." || part.isEmpty { continue }
            if part == ".." { return nil }
            parts.append(String(part))
        }
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }

    /// The folder part of a path ("item/xhtml/p-001.xhtml" → "item/xhtml/").
    static func folder(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[...slash])
    }

    /// `href` (relative, maybe percent-encoded) read from a file in `folder`, as a path from
    /// the book's root, without its #fragment. nil for a web address or a way out of the book.
    static func resolve(_ href: String, from folder: String) -> (path: String, fragment: String)? {
        var link = href.trimmingCharacters(in: .whitespacesAndNewlines)
        if link.range(of: "^[a-zA-Z][a-zA-Z0-9+.-]*:", options: .regularExpression) != nil { return nil }
        var fragment = ""
        if let hash = link.firstIndex(of: "#") {
            fragment = String(link[link.index(after: hash)...])
            link = String(link[..<hash])
        }
        if let query = link.firstIndex(of: "?") { link = String(link[..<query]) }
        link = link.removingPercentEncoding ?? link
        if link.isEmpty { return ("", fragment) }
        var parts: [String] = link.hasPrefix("/") ? [] : folder.split(separator: "/").map(String.init)
        for part in link.split(separator: "/") {
            if part == "." { continue }
            if part == ".." {
                if parts.isEmpty { return nil }
                parts.removeLast()
            } else {
                parts.append(String(part))
            }
        }
        return (parts.joined(separator: "/"), fragment.removingPercentEncoding ?? fragment)
    }

    /// A path from the book's root as it goes into the page (relative to jpbook://book/).
    static func url(_ path: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#")
        return path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
    }
}

// MARK: - XML

/// A small event reader over XMLParser. Element names lose their prefix ("dc:title" → "title");
/// attribute names keep it ("epub:type").
final class EpubXML: NSObject, XMLParserDelegate {
    private let start: (String, [String: String]) -> Void
    private let end: (String) -> Void
    private let text: (String) -> Void

    private init(start: @escaping (String, [String: String]) -> Void, end: @escaping (String) -> Void, text: @escaping (String) -> Void) {
        self.start = start
        self.end = end
        self.text = text
    }

    static func walk(_ data: Data, start: @escaping (String, [String: String]) -> Void,
                     end: @escaping (String) -> Void = { _ in }, text: @escaping (String) -> Void = { _ in }) {
        // HTML entities such as &nbsp; are not XML: as numeric references they parse.
        var data = data
        if let source = String(data: data, encoding: .utf8), source.contains("&nbsp;") {
            data = Data(source.replacingOccurrences(of: "&nbsp;", with: "&#160;").utf8)
        }
        let reader = EpubXML(start: start, end: end, text: text)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        parser.parse()
    }

    static func local(_ name: String) -> String {
        guard let colon = name.lastIndex(of: ":") else { return name.lowercased() }
        return String(name[name.index(after: colon)...]).lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        start(Self.local(elementName), attributeDict)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        end(Self.local(elementName))
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text(string) }
}

// MARK: - Package (OPF)

struct EpubPackage {
    struct Item {
        let path: String
        let type: String
        let properties: String
    }
    var title = ""
    var author = ""
    var items: [String: Item] = [:]
    /// The reading order: paths from the book's root.
    var spine: [String] = []
    var ncxID: String?
    var coverID: String?
    var navPath: String?

    static func read(folder: URL) throws -> EpubPackage {
        guard let container = try? Data(contentsOf: folder.appendingPathComponent("META-INF/container.xml")) else {
            throw BookImportError.notEpub
        }
        var opf: String?
        EpubXML.walk(container, start: { name, attributes in
            if name == "rootfile", opf == nil, let path = attributes["full-path"] { opf = path }
        })
        guard let opf, let opfPath = EpubPath.safe(opf),
              let data = try? Data(contentsOf: folder.appendingPathComponent(opfPath)) else { throw BookImportError.notEpub }
        let base = EpubPath.folder(of: opfPath)
        var package = EpubPackage()
        var spineIDs: [String] = []
        var collecting: String?
        var buffer = ""
        EpubXML.walk(data, start: { name, attributes in
            switch name {
            case "title" where package.title.isEmpty, "creator" where package.author.isEmpty:
                collecting = name
                buffer = ""
            case "meta":
                if attributes["name"] == "cover", let content = attributes["content"] { package.coverID = content }
            case "item":
                guard let id = attributes["id"], let href = attributes["href"],
                      let resolved = EpubPath.resolve(href, from: base) else { return }
                let item = Item(path: resolved.path, type: attributes["media-type"] ?? "", properties: attributes["properties"] ?? "")
                package.items[id] = item
                if item.properties.split(separator: " ").contains("nav") { package.navPath = item.path }
            case "spine":
                package.ncxID = attributes["toc"]
            case "itemref":
                if let id = attributes["idref"], attributes["linear"] != "no" { spineIDs.append(id) }
            default:
                break
            }
        }, end: { name in
            guard name == collecting else { return }
            let value = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if name == "title" { package.title = value } else { package.author = value }
            collecting = nil
        }, text: { string in
            if collecting != nil { buffer += string }
        })
        let items = package.items
        package.spine = spineIDs.compactMap { items[$0] }.filter { $0.type.contains("html") }.map(\.path)
        guard !package.spine.isEmpty else { throw BookImportError.notEpub }
        return package
    }

    /// The cover picture's path, if the package names one.
    var coverPath: String? {
        if let item = items.values.first(where: { $0.properties.split(separator: " ").contains("cover-image") }) { return item.path }
        if let coverID, let item = items[coverID], item.type.hasPrefix("image/") { return item.path }
        return nil
    }

    /// The table of contents: the EPUB 3 navigation document, or the EPUB 2 NCX.
    func contents(folder: URL) -> [(title: String, path: String, fragment: String)] {
        var found: [(title: String, path: String, fragment: String)] = []
        if let navPath, let data = try? Data(contentsOf: folder.appendingPathComponent(navPath)) {
            let base = EpubPath.folder(of: navPath)
            var navDepth = 0, tocDepth = 0, rubyText = 0
            var href: String?
            var title = ""
            EpubXML.walk(data, start: { name, attributes in
                if name == "nav" {
                    navDepth += 1
                    if tocDepth == 0, (attributes["epub:type"] ?? attributes["type"] ?? "").split(separator: " ").contains("toc") { tocDepth = navDepth }
                } else if tocDepth > 0, name == "a" {
                    href = attributes["href"]
                    title = ""
                } else if name == "rt" || name == "rp" {
                    rubyText += 1
                }
            }, end: { name in
                if name == "nav" {
                    if navDepth == tocDepth { tocDepth = 0 }
                    navDepth -= 1
                } else if name == "a", let link = href {
                    let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty, let target = EpubPath.resolve(link, from: base) { found.append((text, target.path, target.fragment)) }
                    href = nil
                } else if name == "rt" || name == "rp" {
                    rubyText -= 1
                }
            }, text: { string in
                if href != nil, rubyText == 0 { title += string }
            })
        }
        if found.isEmpty, let ncxID, let ncx = items[ncxID], let data = try? Data(contentsOf: folder.appendingPathComponent(ncx.path)) {
            let base = EpubPath.folder(of: ncx.path)
            var inLabel = false
            var label = ""
            EpubXML.walk(data, start: { name, attributes in
                if name == "navlabel" {
                    inLabel = true
                    label = ""
                } else if name == "content", let src = attributes["src"], let target = EpubPath.resolve(src, from: base) {
                    let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { found.append((text, target.path, target.fragment)) }
                }
            }, end: { name in
                if name == "navlabel" { inLabel = false }
            }, text: { string in
                if inLabel { label += string }
            })
        }
        return found
    }
}

// MARK: - The book as one page

enum BookHTML {
    private static let htmlTags: Set<String> = ["div", "span", "p", "a", "i", "b", "em", "strong", "section", "article",
                                                "h1", "h2", "h3", "h4", "h5", "h6", "li", "ul", "ol", "td", "th", "tr",
                                                "rt", "rb", "ruby", "small", "sup", "sub", "u", "s", "aside", "header", "footer",
                                                "figure", "figcaption", "blockquote", "table", "tbody", "nav", "title", "iframe"]

    /// Every chapter of the reading order in one body, and the table of contents pointing into it.
    static func body(folder: URL, package: EpubPackage) -> (html: String, toc: [BookTOCItem], cover: String?) {
        var index: [String: Int] = [:]
        for (number, path) in package.spine.enumerated() where index[path] == nil { index[path] = number }
        var sections: [String] = []
        var firstPicture: String?
        for (number, path) in package.spine.enumerated() {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(path)),
                  let source = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .shiftJIS) else { continue }
            let chapter = section(source, number: number, folder: EpubPath.folder(of: path), index: index)
            if firstPicture == nil, let picture = chapter.picture { firstPicture = picture }
            sections.append(chapter.html)
        }
        var toc: [BookTOCItem] = []
        for entry in package.contents(folder: folder) {
            guard let number = index[entry.path] else { continue }
            let target = entry.fragment.isEmpty ? "s\(number)" : "s\(number)-\(entry.fragment)"
            toc.append(BookTOCItem(title: entry.title.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression), target: target))
        }
        return (sections.joined(separator: "\n"), toc, package.coverPath ?? firstPicture)
    }

    /// One chapter file as a <section id="s<number>">.
    static func section(_ source: String, number: Int, folder: String, index: [String: Int]) -> (html: String, picture: String?) {
        var body = source
        var bodyClass = ""
        if let open = source.range(of: "<body[^>]*>", options: [.regularExpression, .caseInsensitive]),
           let close = source.range(of: "</body>", options: [.caseInsensitive, .backwards]),
           open.upperBound <= close.lowerBound {
            body = String(source[open.upperBound..<close.lowerBound])
            let tag = String(source[open])
            if let match = tag.range(of: "class\\s*=\\s*\"[^\"]*\"", options: .regularExpression) {
                bodyClass = String(tag[match]).replacingOccurrences(of: "^class\\s*=\\s*\"|\"$", with: "", options: .regularExpression)
            }
        }
        body = body
            .replacingOccurrences(of: "(?is)<!\\[CDATA\\[.*?\\]\\]>|<!--.*?-->", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?is)<(script|iframe|object|embed|form|style|head|noscript|rp|audio|video)\\b[^>]*>.*?</\\1\\s*>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?is)<(base|meta|link|input|source)\\b[^>]*>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?i)\\son[a-z]+\\s*=\\s*(\"[^\"]*\"|'[^']*')", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?i)\\sstyle\\s*=\\s*(\"[^\"]*\"|'[^']*')", with: "", options: .regularExpression)
        body = closingEmptyTags(body)
        var picture: String?
        body = rewritingAttributes(body, number: number, folder: folder, index: index, picture: &picture)
        body = GrammarLessonHTML.movingReadings(body)
        // A page that is only a picture (the cover, the colour plates, the illustrations).
        let text = body
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&#160;|&nbsp;|&#x3000;|\\s|\u{3000}", with: "", options: .regularExpression)
        let hasPicture = body.range(of: "(?i)<(img|svg|image)\\b", options: .regularExpression) != nil
        let kind = text.isEmpty && hasPicture ? "bk pic" : "bk"
        let classes = (kind + " " + bodyClass).replacingOccurrences(of: "[^A-Za-z0-9_ -]", with: "", options: .regularExpression)
        return ("<section id=\"s\(number)\" class=\"\(classes)\">\(body)</section>", picture)
    }

    /// XHTML's `<div/>` means `<div></div>`; in HTML it would open an element that swallows the rest.
    static func closingEmptyTags(_ html: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "<([a-zA-Z][a-zA-Z0-9]*)(\\s[^<>]*?)?/>") else { return html }
        let text = html as NSString
        var result = ""
        var cursor = 0
        for match in regex.matches(in: html, range: NSRange(location: 0, length: text.length)) {
            let name = text.substring(with: match.range(at: 1))
            guard htmlTags.contains(name.lowercased()) else { continue }
            let attributes = match.range(at: 2).location == NSNotFound ? "" : text.substring(with: match.range(at: 2))
            result += text.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += "<\(name)\(attributes)></\(name)>"
            cursor = match.range.location + match.range.length
        }
        result += text.substring(from: cursor)
        return result
    }

    /// Links, pictures and ids point into the one page: a picture at its path from the book's
    /// root, a link to another chapter at that chapter's section, an id prefixed by its chapter.
    static func rewritingAttributes(_ html: String, number: Int, folder: String, index: [String: Int], picture: inout String?) -> String {
        guard let regex = try? NSRegularExpression(pattern: "(\\s)(src|href|xlink:href|id)\\s*=\\s*(\"[^\"]*\"|'[^']*')", options: [.caseInsensitive]) else { return html }
        let text = html as NSString
        var result = ""
        var cursor = 0
        for match in regex.matches(in: html, range: NSRange(location: 0, length: text.length)) {
            let space = text.substring(with: match.range(at: 1))
            let name = text.substring(with: match.range(at: 2))
            let quoted = text.substring(with: match.range(at: 3))
            let value = unescape(String(quoted.dropFirst().dropLast()))
            let replacement: String
            switch name.lowercased() {
            case "id":
                replacement = "id=\"s\(number)-\(escape(value))\""
            case "href":
                if value.hasPrefix("#") {
                    replacement = "href=\"#s\(number)-\(escape(String(value.dropFirst())))\""
                } else if let target = EpubPath.resolve(value, from: folder) {
                    if let chapter = index[target.path] {
                        replacement = "href=\"#s\(chapter)" + (target.fragment.isEmpty ? "" : "-\(escape(target.fragment))") + "\""
                    } else {
                        replacement = "href=\"\(escape(EpubPath.url(target.path)))\""
                    }
                } else {
                    replacement = "href=\"\(escape(value))\""
                }
            default:
                if let target = EpubPath.resolve(value, from: folder), !target.path.isEmpty {
                    if picture == nil { picture = target.path }
                    replacement = "\(name)=\"\(escape(EpubPath.url(target.path)))\""
                } else {
                    replacement = "\(name)=\"\""
                }
            }
            result += text.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += space + replacement
            cursor = match.range.location + match.range.length
        }
        result += text.substring(from: cursor)
        return result
    }

    private static func unescape(_ value: String) -> String {
        value.replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
    }

    /// The page shown: the joined body under the theme's stylesheet.
    static func page(body: String, css: String) -> String {
        """
        <!doctype html><html lang="ja"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src jpbook: data:; font-src jpbook:; style-src 'unsafe-inline'; script-src 'none'; frame-src 'none'; connect-src 'none'; form-action 'none'; base-uri 'none'">
        <style>\(css)</style></head><body><main id="book">\(body)</main></body></html>
        """
    }

    /// The reader's theme for a book: `GrammarLessonStyle.variables` gives the colours, the size
    /// (--g-size) and the Japanese typeface (--g-jp). Logical properties (inline-start, end) keep
    /// the publishers' indents and alignments right in horizontal text.
    static let css = #"""
@font-face{font-family:"GKlee";src:url("jpbook://font/KleeOne-Regular.ttf") format("truetype");font-weight:400;font-display:swap}
@font-face{font-family:"GKlee";src:url("jpbook://font/KleeOne-SemiBold.ttf") format("truetype");font-weight:600 800;font-display:swap}
*{box-sizing:border-box}
html,body{margin:0;padding:0;background:transparent;color:var(--g-ink);overscroll-behavior:contain;overflow-anchor:none}
body{font:400 var(--g-size)/1.95 var(--g-jp);-webkit-text-size-adjust:none;overflow-wrap:anywhere;line-break:strict;
 -webkit-font-smoothing:antialiased;padding:18px var(--g-pad,14px) 120px;-webkit-user-select:text;user-select:text;font-feature-settings:"palt" 0}
#book{max-width:720px;margin:0 auto}
section.bk{margin:0 0 3.2em}
section.bk+section.bk{padding-top:2.4em;border-top:1px dashed var(--g-hair)}
p{margin:0}
div,p{min-height:0}
h1,h2,h3,h4,h5,h6{font-size:1.15em;line-height:1.6;margin:.8em 0;font-weight:700}
a{color:inherit;text-decoration:none}
section.p-toc a,section.toc a{color:var(--g-accent);text-decoration:underline;text-decoration-thickness:1px;text-underline-offset:3px}
::selection{background:color-mix(in srgb,var(--g-accent) 30%,transparent)}
ruby{ruby-position:over}
rt{font:500 .5em/1 var(--g-jp);color:var(--g-rt);letter-spacing:0;-webkit-user-select:none;user-select:none}
rt::before{content:attr(data-r)}
img{max-width:100%;height:auto}
svg{max-width:100%}
section.pic{text-align:center;border-top:none!important;padding-top:0!important}
section.pic svg,section.pic img{display:block;width:auto;max-width:100%;height:auto;max-height:86vh;margin:0 auto;border-radius:4px}
section.pic svg{width:100%}
img.gaiji,img.gaiji-line,img.gaiji-wide{display:inline;height:1em;width:auto;vertical-align:-.1em;max-height:none}
table{border-collapse:collapse;max-width:100%}
td,th{padding:2px 6px;border:1px solid var(--g-hair)}
hr{border:none;border-top:1px solid var(--g-line);margin:1.4em 0}
.bold,.font-bold,b,strong{font-weight:700}
.gfont{font-family:"Hiragino Sans","PingFang TC",sans-serif}
.mfont{font-family:"Hiragino Mincho ProN","Songti TC",serif}
.align-end,.align-right{text-align:end}
.align-center,.block-align-center{text-align:center}
.em-dot,.em-sesame{-webkit-text-emphasis-style:sesame;text-emphasis-style:sesame;-webkit-text-emphasis-position:over;text-emphasis-position:over}
.em-dot{-webkit-text-emphasis-style:filled dot;text-emphasis-style:filled dot}
.line-through{text-decoration:line-through}
.font-0em50{font-size:.5em}.font-0em62{font-size:.62em}.font-0em75{font-size:.75em}.font-0em80{font-size:.8em}.font-0em90{font-size:.9em}
.font-1em10{font-size:1.1em}.font-1em20{font-size:1.2em}.font-1em30{font-size:1.3em}.font-1em40{font-size:1.4em}.font-1em50{font-size:1.5em}
.font-1em60{font-size:1.6em}.font-1em70{font-size:1.7em}.font-1em80{font-size:1.8em}.font-1em90{font-size:1.9em}.font-2em00{font-size:2em}
.font-2em50{font-size:2.5em}.font-3em00{font-size:3em}
/* At a very large text size on a narrow screen a book's own big type is held to the screen width (never below the
   text around it), so a word with furigana, which cannot break, still fits. */
.font-1em50{font-size:max(1em,min(1.5em,12vw))}.font-1em60{font-size:max(1em,min(1.6em,12vw))}.font-1em70{font-size:max(1em,min(1.7em,12vw))}.font-1em80{font-size:max(1em,min(1.8em,12vw))}.font-1em90{font-size:max(1em,min(1.9em,12vw))}.font-2em00{font-size:max(1em,min(2em,12vw))}.font-2em50{font-size:max(1em,min(2.5em,12vw))}.font-3em00{font-size:max(1em,min(3em,12vw))}
.h-indent-1em{padding-inline-start:1em}.h-indent-2em{padding-inline-start:2em}.h-indent-3em{padding-inline-start:3em}
.h-indent-4em{padding-inline-start:4em}.h-indent-5em{padding-inline-start:5em}.h-indent-6em{padding-inline-start:6em}
.h-indent-7em{padding-inline-start:7em}.h-indent-8em{padding-inline-start:8em}.h-indent-9em{padding-inline-start:9em}.h-indent-10em{padding-inline-start:10em}
.start-1em{padding-inline-start:1em}.start-2em{padding-inline-start:2em}.start-3em{padding-inline-start:3em}
.end-1em{padding-inline-end:1em}.end-2em{padding-inline-end:2em}.end-3em{padding-inline-end:3em}
@media (max-width:430px){.h-indent-4em,.h-indent-5em,.h-indent-6em,.h-indent-7em,.h-indent-8em,.h-indent-9em,.h-indent-10em{padding-inline-start:2em}}
"""#

    /// Where you are: `__bookPos()` gives "<first paragraph on screen>,<fraction read>";
    /// `__bookGo(n)` goes back to paragraph n; `__bookJump(id)` goes to a heading.
    static let positionScript = """
    (() => {
      const list = () => window.__bkList || (window.__bkList = Array.from(document.querySelectorAll(
        '#book p, #book h1, #book h2, #book h3, #book h4, #book h5, #book h6, #book li, #book svg, #book img, #book table, #book blockquote')));
      window.__bookPos = () => {
        const items = list();
        let low = 0, high = items.length - 1, found = 0;
        while (low <= high) {
          const middle = (low + high) >> 1;
          if (items[middle].getBoundingClientRect().bottom <= 2) { low = middle + 1; } else { found = middle; high = middle - 1; }
        }
        const room = Math.max(1, document.documentElement.scrollHeight - innerHeight);
        return found + ',' + Math.min(1, Math.max(0, scrollY / room)).toFixed(4);
      };
      window.__bookGo = (index) => {
        const item = list()[index];
        if (!item) return false;
        item.scrollIntoView({ block: 'start' });
        return true;
      };
      window.__bookJump = (id) => {
        const item = document.getElementById(id);
        if (!item) return '';
        item.scrollIntoView({ block: 'start' });
        return window.__bookPos();
      };
      return true;
    })();
    """
}

// MARK: - Store

struct BookTOCItem: Codable, Hashable {
    var title: String
    /// The element id in the book's page.
    var target: String
}

struct BookRecord: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var author: String
    /// The cover picture, as a path in the book's folder.
    var cover: String?
    var toc: [BookTOCItem]
    var added: Date
    /// The first paragraph on screen when the book was last left.
    var position: Int
    var progress: Double
}

enum BookImportError: LocalizedError {
    case notEpub
    var errorDescription: String? { "This file isn't an EPUB the app can read. · 無法讀取這個 EPUB 檔。" }
}

enum BookImporter {
    static let bodyFile = "book.body.html"

    /// Unpacks and converts one EPUB into `folder` (created here). Runs off the main thread.
    static func run(_ source: URL, into folder: URL, id: String) throws -> BookRecord {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: source)
        let files = FileManager.default
        try? files.removeItem(at: folder)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            try EpubZip.extract(data, to: folder)
            let package = try EpubPackage.read(folder: folder)
            let book = BookHTML.body(folder: folder, package: package)
            try Data(book.html.utf8).write(to: folder.appendingPathComponent(bodyFile))
            let fallback = source.deletingPathExtension().lastPathComponent
            return BookRecord(id: id, title: package.title.isEmpty ? fallback : package.title, author: package.author,
                              cover: book.cover, toc: book.toc, added: Date(), position: 0, progress: 0)
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
    }
}

/// Used on the main thread only (imports finish there).
final class BookStore: ObservableObject {
    static let shared = BookStore()

    @Published private(set) var books: [BookRecord] = []
    @Published private(set) var importing = 0
    @Published var problem: String?

    let root: URL
    private var list: URL { root.appendingPathComponent("books.json") }

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        root = support.appendingPathComponent("Books", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Books can be imported again from Files: they are kept out of iCloud backups.
        var folder = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        if let data = try? Data(contentsOf: list), let saved = try? JSONDecoder().decode([BookRecord].self, from: data) {
            books = saved
        }
    }

    func folder(of book: BookRecord) -> URL { root.appendingPathComponent(book.id, isDirectory: true) }

    func book(id: String) -> BookRecord? { books.first { $0.id == id } }

    func bodyHTML(of book: BookRecord) -> String? {
        try? String(contentsOf: folder(of: book).appendingPathComponent(BookImporter.bodyFile), encoding: .utf8)
    }

    func coverImage(of book: BookRecord) -> UIImage? {
        guard let cover = book.cover else { return nil }
        return UIImage(contentsOfFile: folder(of: book).appendingPathComponent(cover).path)
    }

    /// Imports EPUB files picked in Files. The same book imported again replaces the old copy
    /// and keeps where you were.
    func importBooks(_ urls: [URL]) {
        for url in urls {
            importing += 1
            let id = UUID().uuidString
            let folder = root.appendingPathComponent(id, isDirectory: true)
            DispatchQueue.global(qos: .userInitiated).async {
                let result: Result<BookRecord, Error>
                do { result = .success(try BookImporter.run(url, into: folder, id: id)) } catch { result = .failure(error) }
                DispatchQueue.main.async { self.finish(result, file: url.lastPathComponent) }
            }
        }
    }

    private func finish(_ result: Result<BookRecord, Error>, file: String) {
        importing -= 1
        switch result {
        case .success(var book):
            if let old = books.firstIndex(where: { $0.title == book.title && $0.author == book.author }) {
                let previous = books[old]
                book.position = previous.position
                book.progress = previous.progress
                book.added = previous.added
                try? FileManager.default.removeItem(at: folder(of: previous))
                books[old] = book
            } else {
                books.insert(book, at: 0)
            }
            problem = nil
            save()
        case .failure(let error):
            problem = "「\(file)」: " + ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    func remove(_ book: BookRecord) {
        try? FileManager.default.removeItem(at: folder(of: book))
        books.removeAll { $0.id == book.id }
        save()
    }

    func setPosition(_ id: String, position: Int, progress: Double) {
        guard let index = books.firstIndex(where: { $0.id == id }) else { return }
        guard books[index].position != position || abs(books[index].progress - progress) > 0.0005 else { return }
        books[index].position = position
        books[index].progress = progress
        save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(books) else { return }
        try? data.write(to: list, options: .atomic)
    }
}

// MARK: - Shelf

struct BookShelfPage: View {
    @ObservedObject private var store = BookStore.shared
    let style: ReaderStyle
    let margins: PageMargins
    let quietMenu: Bool
    let active: Bool
    let typeface: ReaderTypeface
    var showSize: (Int) -> Void
    var hideSize: () -> Void

    @State private var picking = false
    @State private var removing: BookRecord?
    @AppStorage("handDrawnPaper") private var handDrawnPaper = true

    var body: some View {
        List {
            Section {
                Button { picking = true } label: {
                    Label("Import an EPUB from Files · 從檔案匯入 EPUB", systemImage: "square.and.arrow.down")
                }
                .accessibilityIdentifier("importBook")
                if store.importing > 0 {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Importing… · 匯入中…").font(.footnote).foregroundStyle(style.secondary)
                    }
                }
                if let problem = store.problem {
                    Text(problem).font(.footnote).foregroundStyle(style.accent)
                }
                Text("Select any word while reading to open the dictionary card. Books without DRM only.")
                    .font(.caption).foregroundStyle(style.secondary)
            }
            if !store.books.isEmpty {
                Section {
                    ForEach(store.books) { book in
                        NavigationLink {
                            LazyPage { AnyView(BookReaderScreen(bookID: book.id, style: style, margins: margins, quietMenu: quietMenu,
                                                                active: active, typeface: typeface,
                                                                showSize: showSize, hideSize: hideSize)) }
                        } label: { row(book) }
                        .swipeActions {
                            Button(role: .destructive) { removing = book } label: { Label("Delete", systemImage: "trash") }
                        }
                    }
                } header: { Text("Books · \(store.books.count)").textCase(nil) }
            }
        }
        .modifier(YohakuList(style: style))
        .scrollContentBackground(.hidden)
        .background(PaperBackground(style: style, texture: handDrawnPaper).equatable())
        .backSwipePage()
        .navigationTitle("書籍 · Books")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.epub], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { store.importBooks(urls) }
        }
        .confirmationDialog("Delete 「\(removing?.title ?? "")」 from this phone?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            Button("Delete · 刪除", role: .destructive) { if let removing { store.remove(removing) }; removing = nil }
            Button("Cancel · 取消", role: .cancel) { removing = nil }
        }
    }

    private func row(_ book: BookRecord) -> some View {
        HStack(spacing: 12) {
            Group {
                if let cover = store.coverImage(of: book) {
                    Image(uiImage: cover).resizable().scaledToFill()
                } else {
                    ZStack {
                        style.accent.opacity(0.12)
                        Image(systemName: "book.closed").foregroundStyle(style.accent)
                    }
                }
            }
            .frame(width: 44, height: 62)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(book.title).font(.headline).foregroundStyle(style.ink).lineLimit(2)
                if !book.author.isEmpty {
                    Text(book.author).font(.caption).foregroundStyle(style.secondary).lineLimit(1)
                }
                Text(book.progress > 0 ? "\(Int((book.progress * 100).rounded()))%" : "Not started · 未讀")
                    .font(.caption2.monospacedDigit()).foregroundStyle(style.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Reader

final class BookPageHandle {
    weak var view: WKWebView?
}

struct BookReaderScreen: View {
    @EnvironmentObject var model: ReaderModel
    @ObservedObject private var store = BookStore.shared
    let bookID: String
    let style: ReaderStyle
    let margins: PageMargins
    let quietMenu: Bool
    let active: Bool
    let typeface: ReaderTypeface
    var showSize: (Int) -> Void
    var hideSize: () -> Void

    @AppStorage("bookTextSize") private var textSize = 19.0
    @AppStorage("handDrawnPaper") private var handDrawnPaper = true
    @State private var html = ""
    @State private var failed = false
    @State private var handle = BookPageHandle()
    @State private var pageFrame = CGRect.zero
    @State private var cardFrame = CGRect.zero
    @ObservedObject private var immersive = ImmersiveController.shared

    private var book: BookRecord? { store.book(id: bookID) }
    private var peekVisible: Bool { active && (model.peek?.inDictionary ?? false) }

    var body: some View {
        ZStack(alignment: .bottom) {
            page
            if active, let peek = model.peek, peek.inDictionary {
                LookupPeekCard(peek: peek, style: style,
                               refine: { model.refinePeek($0) },
                               open: { hit in model.openPeekHit(hit) },
                               showAll: { model.showPeekResults() },
                               copy: { UIPasteboard.general.string = peek.text },
                               close: { model.closePeek() })
                    .background(FrameReader { cardFrame = $0 })
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: peekVisible)
        .background(PaperBackground(style: style, texture: handDrawnPaper).equatable())
        .backSwipePage()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(immersive.on ? .hidden : .automatic, for: .navigationBar, .tabBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(book?.title ?? "")
                        .font(HandFont.title(15))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text("\(Int(((book?.progress ?? 0) * 100).rounded()))%")
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(style.secondary)
                }
            }
            ToolbarItem(placement: .topBarTrailing) { contentsMenu }
        }
        .task(id: bookID) { load() }
        .onChange(of: style.identity) { _, _ in load() }
        .onChange(of: typeface) { _, _ in load() }
        .onDisappear { if model.peek?.inDictionary == true { model.closePeek() } }
    }

    @ViewBuilder private var page: some View {
        if let book, !html.isEmpty {
            BookPage(html: html, folder: store.folder(of: book), textSize: textSize, position: book.position,
                     bottomInset: peekVisible ? FrameReader.cover(of: pageFrame, by: cardFrame, fallback: 300) : 0,
                     quietMenu: quietMenu,
                     resize: TextResize(value: textSize, range: 13...TextResize.largest,
                                        set: { textSize = $0; showSize(Int($0)) },
                                        ended: hideSize),
                     margins: margins,
                     handle: handle,
                     save: { position, progress in store.setPosition(bookID, position: position, progress: progress) }) { word in
                guard active else { return }
                model.select(word, inDictionary: true)
            }
            .id(book.id + style.identity + typeface.rawValue)
            .background(FrameReader { pageFrame = $0 })
        } else if failed {
            EmptyHint(symbol: "book.closed", title: "This book couldn't be opened",
                      detail: "Delete it from the list and import the EPUB again.", style: style)
                .frame(maxHeight: .infinity)
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var contentsMenu: some View {
        Menu {
            if let book, !book.toc.isEmpty {
                Section("目次 · Contents") {
                    ForEach(Array(book.toc.enumerated()), id: \.offset) { _, item in
                        Button(item.title) { jump(to: item.target) }
                    }
                }
            }
            Section {
                Button { jump(to: "s0") } label: { Label("Go to the beginning · 回到開頭", systemImage: "arrow.up.to.line") }
                Button { immersive.set(true) } label: { Label("Full screen · 全螢幕", systemImage: "arrow.up.left.and.arrow.down.right") }
            }
        } label: {
            Image(systemName: "list.bullet")
                .font(.system(size: 17, weight: .semibold))
        }
        .accessibilityLabel("Contents")
        .accessibilityIdentifier("bookContents")
    }

    private func jump(to target: String) {
        guard let view = handle.view else { return }
        model.closePeek()
        let id = target.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        DictionaryPage.evaluateSelectionScript("window.__bookJump ? window.__bookJump('\(id)') : ''", in: view) { value, _ in
            guard let text = value as? String, let place = BookPage.place(text) else { return }
            store.setPosition(bookID, position: place.position, progress: place.progress)
        }
    }

    private func load() {
        guard let book, let body = store.bodyHTML(of: book) else {
            html = ""
            failed = true
            return
        }
        failed = false
        var css = BookHTML.css + GrammarLessonStyle.variables(style: style, size: textSize, typeface: typeface)
        css += YohakuWeb.fontFaces(scheme: "jpbook")
        html = BookHTML.page(body: body, css: css)
    }
}

/// The book's page. Its own scripts never run; the app's selection observer and the place keeper
/// run in the selection world, as on lesson pages.
struct BookPage: UIViewRepresentable {
    let html: String
    let folder: URL
    var textSize: Double
    /// The paragraph to open at.
    var position: Int
    /// Room kept free at the bottom while the dictionary card covers the page.
    var bottomInset: CGFloat = 0
    var quietMenu = false
    var resize: TextResize? = nil
    var margins: PageMargins = .compact
    var handle: BookPageHandle? = nil
    var save: (Int, Double) -> Void
    let lookup: (String) -> Void

    /// "12,0.0345" → paragraph 12, 3.45 % read.
    static func place(_ text: String) -> (position: Int, progress: Double)? {
        let parts = text.split(separator: ",")
        guard parts.count == 2, let position = Int(parts[0]), let progress = Double(parts[1]) else { return nil }
        return (position, progress)
    }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(folder: folder, lookup: lookup, save: save)
        coordinator.textSize = textSize
        coordinator.margins = margins
        coordinator.position = position
        return coordinator
    }

    func makeUIView(context: Context) -> WKWebView {
        let coordinator = context.coordinator
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = DictionaryPage.dataStore
        if #available(iOS 18.0, *) { configuration.writingToolsBehavior = UIWritingToolsBehavior.none }
        configuration.setURLSchemeHandler(coordinator, forURLScheme: "jpbook")
        let scripts = configuration.userContentController
        scripts.add(coordinator, contentWorld: DictionaryPage.selectionWorld, name: "readerSelection")
        scripts.addUserScript(WKUserScript(source: "window.__jpLimit = \(SelectionLimit.current);", injectionTime: .atDocumentStart, forMainFrameOnly: true, in: DictionaryPage.selectionWorld))
        scripts.addUserScript(WKUserScript(source: DictionaryPage.selectionScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: DictionaryPage.selectionWorld))
        scripts.addUserScript(WKUserScript(source: BookHTML.positionScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: DictionaryPage.selectionWorld))
        scripts.addUserScript(WKUserScript(source: "document.documentElement.style.setProperty('--g-pad', '\(margins.pagePadding + 4)px'); true", injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: DictionaryPage.selectionWorld))
        let view = ReaderWebView(frame: .zero, configuration: configuration)
        view.quietMenu = quietMenu
        view.scrollView.delegate = coordinator
        view.accessibilityIdentifier = "bookPage"
        view.navigationDelegate = coordinator
        view.allowsLinkPreview = false
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.loadHTMLString(html, baseURL: URL(string: "jpbook://book/"))
        coordinator.sizeSwipe.attach(to: view, scrollView: view.scrollView)
        coordinator.reopenTap.enabled = quietMenu
        coordinator.reopenTap.attach(to: view)
        coordinator.view = view
        handle?.view = view
        SelectionBridge.shared.dictionaryView = view
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.lookup = lookup
        coordinator.save = save
        (view as? ReaderWebView)?.quietMenu = quietMenu
        coordinator.reopenTap.enabled = quietMenu
        coordinator.sizeSwipe.resize = resize
        coordinator.sizeSwipe.claimTwoFingers()
        // Selections here drive the dictionary card while this page is on screen.
        if view.window != nil {
            SelectionBridge.shared.dictionaryView = view
            if let handle, handle.view !== view { handle.view = view }
        }
        if coordinator.textSize != textSize {
            coordinator.textSize = textSize
            // The same paragraph stays at the top while the text re-wraps.
            let script = "(() => { const at = window.__bookPos ? +window.__bookPos().split(',')[0] : -1; document.documentElement.style.setProperty('--g-size', '\(Int(textSize.rounded()))px'); if (at >= 0) window.__bookGo(at); return window.__bookPos ? window.__bookPos() : ''; })()"
            DictionaryPage.evaluateSelectionScript(script, in: view) { value, _ in coordinator.report(value) }
        }
        if coordinator.margins != margins {
            coordinator.margins = margins
            DictionaryPage.evaluateSelectionScript("document.documentElement.style.setProperty('--g-pad', '\(margins.pagePadding + 4)px'); true", in: view) { _, _ in }
        }
        if view.scrollView.contentInset.bottom != bottomInset {
            view.scrollView.contentInset.bottom = bottomInset
            view.scrollView.verticalScrollIndicatorInsets.bottom = bottomInset
            if bottomInset > 0 {
                let script = "(() => { const s = getSelection(); if (!s || !s.rangeCount) return false; const r = s.getRangeAt(0).getBoundingClientRect(); const limit = window.innerHeight - \(Int(bottomInset)); if (r.bottom > limit - 8) window.scrollBy({ top: r.bottom - limit + 28, behavior: 'smooth' }); return true; })()"
                DictionaryPage.evaluateSelectionScript(script, in: view) { _, _ in }
            }
        }
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.capture()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "readerSelection", contentWorld: DictionaryPage.selectionWorld)
        view.scrollView.delegate = nil
        view.stopLoading()
    }

    final class Coordinator: NSObject, WKURLSchemeHandler, WKNavigationDelegate, WKScriptMessageHandler, UIScrollViewDelegate {
        let folder: URL
        var lookup: (String) -> Void
        var save: (Int, Double) -> Void
        var textSize: Double = 19
        var margins: PageMargins = .compact
        var position = 0
        weak var view: WKWebView?
        let sizeSwipe = TextSizeSwipe()
        let reopenTap = SelectionReopenTap()
        /// The reader moved the page: the opening place is no longer held.
        private var moved = false
        private var cancelled = Set<ObjectIdentifier>()
        private let queue = DispatchQueue(label: "JapaneseReader.bookFiles")

        init(folder: URL, lookup: @escaping (String) -> Void, save: @escaping (Int, Double) -> Void) {
            self.folder = folder
            self.lookup = lookup
            self.save = save
        }

        /// Asks the page where it is and keeps the answer.
        func capture() {
            guard let view else { return }
            DictionaryPage.evaluateSelectionScript("window.__bookPos ? window.__bookPos() : ''", in: view) { [weak self] value, _ in
                self?.report(value)
            }
        }

        func report(_ value: Any?) {
            guard let text = value as? String, let place = BookPage.place(text) else { return }
            position = place.position
            save(place.position, place.progress)
        }

        // The place is asked for once a scroll comes to rest.
        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { moved = true }
        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) { if !decelerate { capture() } }
        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { capture() }
        func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { capture() }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            sizeSwipe.claimTwoFingers()
            NotificationCenter.default.post(name: .readerPageDrawn, object: webView)
            guard position > 0 else { return }
            // Back to the paragraph, again a moment later in case pictures moved the text.
            for delay in [0.0, 0.3, 0.9] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak webView] in
                    guard let self, let webView, !self.moved else { return }
                    DictionaryPage.evaluateSelectionScript("window.__bookGo ? window.__bookGo(\(self.position)) : false", in: webView) { _, _ in }
                }
            }
        }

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

        /// Serves the book's pictures (jpbook://book/<path>) and the bundled fonts (jpbook://font/<file>).
        func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
            let id = ObjectIdentifier(urlSchemeTask)
            cancelled.remove(id)
            guard let url = urlSchemeTask.request.url else { return }
            let host = url.host ?? ""
            let path = url.path
            let folder = self.folder
            queue.async {
                var data: Data?
                if host == "font" {
                    data = YohakuWeb.fontData(named: url.lastPathComponent)
                } else if host == "book", let relative = EpubPath.safe(path) {
                    data = try? Data(contentsOf: folder.appendingPathComponent(relative), options: .mappedIfSafe)
                }
                DispatchQueue.main.async {
                    guard !self.cancelled.contains(id) else { self.cancelled.remove(id); return }
                    guard let data else {
                        urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
                        return
                    }
                    let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                    urlSchemeTask.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
                    urlSchemeTask.didReceive(data)
                    urlSchemeTask.didFinish()
                }
            }
        }

        func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) { cancelled.insert(ObjectIdentifier(urlSchemeTask)) }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url else { decisionHandler(.cancel); return }
            if action.navigationType == .linkActivated {
                // A link inside the book (the contents page, a note) moves within the page.
                if url.scheme == "jpbook", let fragment = url.fragment, !fragment.isEmpty {
                    let id = fragment.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
                    moved = true
                    DictionaryPage.evaluateSelectionScript("window.__bookJump ? window.__bookJump('\(id)') : ''", in: webView) { [weak self] value, _ in
                        self?.report(value)
                    }
                } else if let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" {
                    UIApplication.shared.open(url)
                }
                decisionHandler(.cancel)
                return
            }
            if url.scheme == "about" || (url.scheme == "jpbook" && action.navigationType == .other) {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }
    }
}

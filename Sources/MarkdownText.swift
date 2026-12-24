import SwiftUI
import UIKit

// 助手消息的 Markdown 排版（v1.0.14）：自己写的轻量解析器，
// 支持标题、加粗、斜体、删除线、列表、引用、链接（可点）、行内代码、
// 代码块（等宽深色底 + 一键复制）、表格（横向滑动不撑宽气泡）。
//
// 铁律（v1.0.10 教训）：每块文字都走 SelectableLinkText 的量测宽度，
// UITextView 固有尺寸只报量测值；代码块/表格的横向 ScrollView
// 宽度钳制在气泡最大宽内。375 与 414 两宽度都不溢出。
// 长按选择复制与中文菜单与纯文本一致（同一 SelectableTextView）。
// 用户消息和 progress 消息不走这里，保持纯文本。

extension SelectableLinkText {
    /// 预构建富文本入口（Markdown 各块用）：量测与选择逻辑与纯文本相同。
    init(
        attributed: NSAttributedString,
        maxWidth: CGFloat,
        onCopy: ((Int) -> Void)? = nil
    ) {
        self.text = attributed.string
        self.isUser = false
        self.uiFont = UIFont.preferredFont(forTextStyle: .body)
        self.uiColor = .white
        self.maxWidth = maxWidth
        self.onCopy = onCopy
        self.prebuiltAttributed = attributed
    }
}

struct MarkdownTextView: View {
    let text: String
    var maxWidth: CGFloat
    var onCopySelection: ((Int) -> Void)?
    var onCopyCode: ((Int) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(MarkdownParser.parse(text).enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: maxWidth, alignment: .leading)
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let content):
            SelectableLinkText(
                attributed: MarkdownParser.inline(
                    content,
                    font: UIFont.systemFont(
                        ofSize: level == 1 ? 20 : (level == 2 ? 18 : 16),
                        weight: .semibold),
                    color: .white),
                maxWidth: maxWidth,
                onCopy: onCopySelection)
        case .paragraph(let content):
            SelectableLinkText(
                attributed: MarkdownParser.inline(
                    content,
                    font: UIFont.preferredFont(forTextStyle: .body),
                    color: .white),
                maxWidth: maxWidth,
                onCopy: onCopySelection)
        case .listItem(let marker, let indent, let content):
            HStack(alignment: .top, spacing: 4) {
                Text(marker)
                    .font(.body)
                    .foregroundColor(.brandPink)
                    .frame(width: 24, alignment: .trailing)
                    .lineLimit(1)
                SelectableLinkText(
                    attributed: MarkdownParser.inline(
                        content,
                        font: UIFont.preferredFont(forTextStyle: .body),
                        color: .white),
                    maxWidth: max(80, maxWidth - 28 - CGFloat(indent)),
                    onCopy: onCopySelection)
            }
            .padding(.leading, CGFloat(indent))
        case .quote(let content):
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 2, style: .circular)
                    .fill(Color.brandPink.opacity(0.7))
                    .frame(width: 3)
                SelectableLinkText(
                    attributed: MarkdownParser.inline(
                        content,
                        font: UIFont.preferredFont(forTextStyle: .body),
                        color: UIColor.white.withAlphaComponent(0.8)),
                    maxWidth: max(80, maxWidth - 11),
                    onCopy: onCopySelection)
            }
        case .code(let language, let code):
            CodeBlockView(
                language: language, code: code, maxWidth: maxWidth,
                onCopySelection: onCopySelection, onCopyCode: onCopyCode)
        case .table(let header, let rows):
            MarkdownTableView(header: header, rows: rows, maxWidth: maxWidth)
        case .rule:
            Rectangle()
                .fill(Color.white.opacity(0.25))
                .frame(width: min(maxWidth, 200), height: 1)
                .padding(.vertical, 2)
        }
    }
}

// MARK: - 代码块

private struct CodeBlockView: View {
    let language: String
    let code: String
    var maxWidth: CGFloat
    var onCopySelection: ((Int) -> Void)?
    var onCopyCode: ((Int) -> Void)?

    private var attributed: NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byClipping
        return NSAttributedString(string: code, attributes: [
            .font: UIFont.monospacedSystemFont(ofSize: 13, weight: .regular),
            .foregroundColor: UIColor.white.withAlphaComponent(0.92),
            .paragraphStyle: paragraph,
        ])
    }

    /// 不换行量测：长行靠横向滑动看，绝不撑宽气泡。
    private var measuredSize: CGSize {
        let rect = attributed.boundingRect(
            with: CGSize(width: CGFloat.greatestFiniteMagnitude,
                         height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil)
        return CGSize(
            width: max(40, ceil(rect.width) + 2),
            height: max(18, ceil(rect.height) + 2))
    }

    var body: some View {
        let size = measuredSize
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(language.isEmpty ? "代码" : language)
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.55))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    UIPasteboard.general.string = code
                    onCopyCode?(code.count)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11))
                        Text("复制代码")
                            .font(.caption2)
                    }
                    .foregroundColor(.white.opacity(0.8))
                    .frame(minHeight: 26)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
            }
            ScrollView(.horizontal, showsIndicators: false) {
                SelectableTextView(
                    attributedText: attributed, measuredSize: size,
                    onCopy: onCopySelection)
                    .frame(width: size.width, height: size.height)
            }
            .frame(width: min(maxWidth - 24, size.width), height: size.height)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(width: min(maxWidth, max(size.width + 24, 170)), alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .circular)
                .fill(Color.black.opacity(0.45)))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .circular)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
    }
}

// MARK: - 表格（横向滑动）

private struct MarkdownTableView: View {
    let header: [String]
    let rows: [[String]]
    var maxWidth: CGFloat

    private var columnCount: Int {
        max(header.count, rows.map { $0.count }.max() ?? 0)
    }

    /// 列宽按内容估算并钳制；总宽超过气泡就横向滑动。
    private func columnWidth(_ column: Int) -> CGFloat {
        let font = UIFont.preferredFont(forTextStyle: .footnote)
        var widest: CGFloat = 56
        let cells = [header] + rows
        for row in cells where column < row.count {
            let width = (row[column] as NSString)
                .size(withAttributes: [.font: font]).width
            widest = max(widest, width + 20)
        }
        return min(170, widest)
    }

    var body: some View {
        let widths = (0..<columnCount).map { columnWidth($0) }
        let totalWidth = widths.reduce(0, +)
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                tableRow(header, widths: widths, isHeader: true)
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    tableRow(row, widths: widths, isHeader: false)
                        .background(index % 2 == 0
                            ? Color.white.opacity(0.04)
                            : Color.clear)
                }
            }
            .frame(width: totalWidth, alignment: .leading)
        }
        .frame(width: min(maxWidth, totalWidth), alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .circular)
                .fill(Color.black.opacity(0.30)))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .circular)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
        .clipped()
    }

    private func tableRow(
        _ cells: [String], widths: [CGFloat], isHeader: Bool
    ) -> some View {
        HStack(spacing: 0) {
            ForEach(0..<widths.count, id: \.self) { column in
                Text(cellText(cells, column: column, isHeader: isHeader))
                    .font(.footnote)
                    .foregroundColor(.white.opacity(isHeader ? 1 : 0.88))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: widths[column], alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .overlay(
                        Rectangle()
                            .fill(Color.white.opacity(0.10))
                            .frame(width: 1),
                        alignment: .trailing)
            }
        }
        .background(isHeader ? Color.white.opacity(0.10) : Color.clear)
        .overlay(
            Rectangle()
                .fill(Color.white.opacity(0.14))
                .frame(height: 1),
            alignment: .bottom)
    }

    /// 单元格内联格式转 SwiftUI AttributedString（iOS 15）。
    private func cellText(
        _ cells: [String], column: Int, isHeader: Bool
    ) -> AttributedString {
        let raw = column < cells.count ? cells[column] : ""
        let font = isHeader
            ? UIFont.systemFont(ofSize: 13, weight: .semibold)
            : UIFont.preferredFont(forTextStyle: .footnote)
        return AttributedString(MarkdownParser.inline(
            raw, font: font, color: .white))
    }
}

// MARK: - 解析器

enum MarkdownBlock {
    case heading(level: Int, content: String)
    case paragraph(String)
    case listItem(marker: String, indent: Int, content: String)
    case quote(String)
    case code(language: String, code: String)
    case table(header: [String], rows: [[String]])
    case rule
}

enum MarkdownParser {
    /// 解析结果缓存：同一条消息重绘时不再反复解析整段 Markdown
    /// （滚动翻动卡顿的一部分）。只在主线程的视图 body 里调用。
    private static var parseCache: [String: [MarkdownBlock]] = [:]

    static func parse(_ text: String) -> [MarkdownBlock] {
        if let cached = parseCache[text] { return cached }
        let blocks = parseUncached(text)
        if parseCache.count > 200 { parseCache.removeAll() }
        parseCache[text] = blocks
        return blocks
    }

    private static func parseUncached(_ text: String) -> [MarkdownBlock] {
        let lines = text.components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var index = 0

        func flushParagraph() {
            let content = paragraph.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !content.isEmpty {
                blocks.append(.paragraph(content))
            }
            paragraph = []
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // 代码块围栏
            if trimmed.hasPrefix("```") {
                flushParagraph()
                let language = String(trimmed.dropFirst(3))
                    .trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                index += 1
                while index < lines.count {
                    let codeLine = lines[index]
                    if codeLine.trimmingCharacters(in: .whitespaces)
                        .hasPrefix("```") {
                        break
                    }
                    codeLines.append(codeLine)
                    index += 1
                }
                blocks.append(.code(
                    language: language,
                    code: codeLines.joined(separator: "\n")))
                index += 1
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                index += 1
                continue
            }

            // 表格：本行含 | 且下一行是分隔行（--- | :--- 等）
            if trimmed.contains("|"), index + 1 < lines.count,
               isTableSeparator(lines[index + 1]) {
                flushParagraph()
                let header = splitTableRow(trimmed)
                var rows: [[String]] = []
                index += 2
                while index < lines.count {
                    let rowLine = lines[index]
                        .trimmingCharacters(in: .whitespaces)
                    if rowLine.isEmpty || !rowLine.contains("|") { break }
                    rows.append(splitTableRow(rowLine))
                    index += 1
                }
                blocks.append(.table(header: header, rows: rows))
                continue
            }

            // 标题
            if let heading = parseHeading(trimmed) {
                flushParagraph()
                blocks.append(.heading(level: heading.0, content: heading.1))
                index += 1
                continue
            }

            // 分隔线
            if isRule(trimmed) {
                flushParagraph()
                blocks.append(.rule)
                index += 1
                continue
            }

            // 引用
            if trimmed.hasPrefix(">") {
                flushParagraph()
                var quoteLines: [String] = []
                while index < lines.count {
                    let quoteLine = lines[index]
                        .trimmingCharacters(in: .whitespaces)
                    guard quoteLine.hasPrefix(">") else { break }
                    quoteLines.append(String(quoteLine.dropFirst())
                        .trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                blocks.append(.quote(quoteLines.joined(separator: "\n")))
                continue
            }

            // 列表项
            if let item = parseListItem(line) {
                flushParagraph()
                blocks.append(.listItem(
                    marker: item.0, indent: item.1, content: item.2))
                index += 1
                continue
            }

            paragraph.append(line)
            index += 1
        }
        flushParagraph()
        if blocks.isEmpty {
            blocks = [.paragraph(text)]
        }
        return blocks
    }

    private static func parseHeading(_ trimmed: String) -> (Int, String)? {
        var level = 0
        for character in trimmed {
            if character == "#" { level += 1 } else { break }
        }
        guard level >= 1, level <= 6 else { return nil }
        let rest = trimmed.dropFirst(level)
        guard rest.hasPrefix(" ") || rest.hasPrefix("\t") else { return nil }
        let content = rest.trimmingCharacters(in: .whitespaces)
        // 去掉行尾的闭合 # 号
        var cleaned = content
        while cleaned.hasSuffix("#") { cleaned.removeLast() }
        cleaned = cleaned.trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? nil : (level, cleaned)
    }

    private static func isRule(_ trimmed: String) -> Bool {
        let compact = trimmed.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3 else { return false }
        return compact.allSatisfy { $0 == "-" }
            || compact.allSatisfy { $0 == "*" }
            || compact.allSatisfy { $0 == "_" }
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-"), trimmed.contains("|") || trimmed.hasPrefix("-") else {
            return false
        }
        return trimmed.allSatisfy { "|:- ".contains($0) }
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var value = line.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("|") { value.removeFirst() }
        if value.hasSuffix("|") { value.removeLast() }
        return value.components(separatedBy: "|").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
    }

    /// 返回（标记， 缩进pt， 内容）。无序 •、有序保留数字、任务框 ☐/☑。
    private static func parseListItem(_ line: String) -> (String, Int, String)? {
        var indentSpaces = 0
        for character in line {
            if character == " " { indentSpaces += 1 }
            else if character == "\t" { indentSpaces += 4 }
            else { break }
        }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let indent = min(48, (indentSpaces / 2) * 14)

        for bullet in ["- ", "* ", "+ "] where trimmed.hasPrefix(bullet) {
            var content = String(trimmed.dropFirst(2))
            var marker = "•"
            if content.hasPrefix("[ ] ") {
                marker = "☐"
                content = String(content.dropFirst(4))
            } else if content.hasPrefix("[x] ") || content.hasPrefix("[X] ") {
                marker = "☑"
                content = String(content.dropFirst(4))
            }
            return (marker, indent, content)
        }

        // 有序：数字 + . 或 ) + 空格
        var digits = ""
        for character in trimmed {
            if character.isNumber { digits.append(character) } else { break }
        }
        if !digits.isEmpty, digits.count <= 3 {
            let rest = trimmed.dropFirst(digits.count)
            if rest.hasPrefix(". ") || rest.hasPrefix(") ") {
                return ("\(digits).", indent, String(rest.dropFirst(2)))
            }
        }
        return nil
    }

    // MARK: - 行内格式

    /// 行内解析：**加粗**、*斜体*、`代码`、[文字](链接)、~~删除线~~，
    /// 裸网址自动识别可点。长词在段落样式下到边断行。
    static func inline(
        _ text: String, font: UIFont, color: UIColor
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        appendInline(text, font: font, color: color, into: result)
        applyBareLinkDetection(to: result)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = 2
        result.addAttribute(
            .paragraphStyle, value: paragraph,
            range: NSRange(location: 0, length: result.length))
        return result
    }

    private static func appendInline(
        _ text: String, font: UIFont, color: UIColor,
        into result: NSMutableAttributedString
    ) {
        let chars = Array(text)
        var plain = ""
        var index = 0

        func flushPlain() {
            if !plain.isEmpty {
                result.append(NSAttributedString(string: plain, attributes: [
                    .font: font, .foregroundColor: color,
                ]))
                plain = ""
            }
        }

        func appendStyled(
            _ content: String, font styledFont: UIFont,
            extra: [NSAttributedString.Key: Any] = [:]
        ) {
            flushPlain()
            let inner = NSMutableAttributedString()
            appendInline(content, font: styledFont, color: color, into: inner)
            if !extra.isEmpty, inner.length > 0 {
                inner.addAttributes(
                    extra, range: NSRange(location: 0, length: inner.length))
            }
            result.append(inner)
        }

        while index < chars.count {
            let character = chars[index]

            // 转义：\* \` 等按字面显示
            if character == "\\", index + 1 < chars.count,
               "*_`[]()#\\".contains(chars[index + 1]) {
                plain.append(chars[index + 1])
                index += 2
                continue
            }

            // 行内代码
            if character == "`" {
                if let close = find(chars, "`", from: index + 1), close > index + 1 {
                    flushPlain()
                    let code = String(chars[(index + 1)..<close])
                    result.append(NSAttributedString(string: code, attributes: [
                        .font: UIFont.monospacedSystemFont(
                            ofSize: max(12, font.pointSize - 1), weight: .regular),
                        .foregroundColor: UIColor(
                            red: 1.0, green: 0.80, blue: 0.50, alpha: 1),
                        .backgroundColor: UIColor.white.withAlphaComponent(0.14),
                    ]))
                    index = close + 1
                    continue
                }
            }

            // 链接 [文字](网址)
            if character == "[",
               let closeBracket = find(chars, "]", from: index + 1),
               closeBracket + 1 < chars.count, chars[closeBracket + 1] == "(",
               let closeParen = find(chars, ")", from: closeBracket + 2) {
                let label = String(chars[(index + 1)..<closeBracket])
                let urlText = String(chars[(closeBracket + 2)..<closeParen])
                    .trimmingCharacters(in: .whitespaces)
                if let url = URL(string: urlText),
                   let scheme = url.scheme?.lowercased(),
                   scheme == "http" || scheme == "https" {
                    appendStyled(label.isEmpty ? urlText : label, font: font, extra: [
                        .link: url,
                        .foregroundColor: UIColor.systemCyan,
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                    ])
                    index = closeParen + 1
                    continue
                }
            }

            // 加粗 ** 或 __
            if (character == "*" || character == "_"),
               index + 1 < chars.count, chars[index + 1] == character {
                let marker = String([character, character])
                if let close = find(chars, marker, from: index + 2),
                   close > index + 2 {
                    let content = String(chars[(index + 2)..<close])
                    appendStyled(content, font: boldFont(font))
                    index = close + 2
                    continue
                }
            }

            // 删除线 ~~
            if character == "~", index + 1 < chars.count, chars[index + 1] == "~" {
                if let close = find(chars, "~~", from: index + 2), close > index + 2 {
                    let content = String(chars[(index + 2)..<close])
                    appendStyled(content, font: font, extra: [
                        .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                    ])
                    index = close + 2
                    continue
                }
            }

            // 斜体 * 或 _（_ 要求词边界，避免 snake_case 被误伤）
            if character == "*" || character == "_" {
                let boundaryOK = character == "*"
                    || index == 0
                    || !chars[index - 1].isLetter && !chars[index - 1].isNumber
                if boundaryOK,
                   let close = find(chars, String(character), from: index + 1),
                   close > index + 1 {
                    let content = String(chars[(index + 1)..<close])
                    if !content.hasPrefix(" "), !content.hasSuffix(" ") {
                        appendStyled(content, font: italicFont(font))
                        index = close + 1
                        continue
                    }
                }
            }

            plain.append(character)
            index += 1
        }
        flushPlain()
    }

    private static func find(
        _ chars: [Character], _ target: String, from start: Int
    ) -> Int? {
        let targetChars = Array(target)
        guard start < chars.count, !targetChars.isEmpty else { return nil }
        var index = start
        while index + targetChars.count <= chars.count {
            if Array(chars[index..<(index + targetChars.count)]) == targetChars {
                return index
            }
            index += 1
        }
        return nil
    }

    private static func boldFont(_ font: UIFont) -> UIFont {
        variantFont(font, adding: .traitBold)
            ?? UIFont.boldSystemFont(ofSize: font.pointSize)
    }

    private static func italicFont(_ font: UIFont) -> UIFont {
        variantFont(font, adding: .traitItalic)
            ?? UIFont.italicSystemFont(ofSize: font.pointSize)
    }

    private static func variantFont(
        _ font: UIFont, adding trait: UIFontDescriptor.SymbolicTraits
    ) -> UIFont? {
        let traits = font.fontDescriptor.symbolicTraits.union(trait)
        guard let descriptor = font.fontDescriptor.withSymbolicTraits(traits) else {
            return nil
        }
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }

    /// 裸网址识别：跳过已有链接和行内代码（带背景色）的范围。
    private static func applyBareLinkDetection(to result: NSMutableAttributedString) {
        let text = result.string
        guard let detector = try? NSDataDetector(
            types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return
        }
        let matches = detector.matches(
            in: text, range: NSRange(location: 0, length: (text as NSString).length))
        for match in matches {
            guard match.range.location < result.length,
                  let link = LinkDetection.trimmedLink(
                    in: text as NSString, matchRange: match.range) else {
                continue
            }
            if result.attribute(.link, at: link.range.location, effectiveRange: nil) != nil {
                continue
            }
            if result.attribute(.backgroundColor, at: link.range.location,
                                effectiveRange: nil) != nil {
                continue
            }
            result.addAttributes([
                .link: link.url,
                .foregroundColor: UIColor.systemCyan,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ], range: link.range)
        }
    }
}

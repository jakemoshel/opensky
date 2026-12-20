import SwiftUI

/// Notes in the margin, beside the words they belong to.
enum NoteLayout {
    static let gap: CGFloat = 18
    static let narrowest: CGFloat = 110, widest: CGFloat = 240
    static let maxLines = 4
    static let spacing: CGFloat = 8
    static let padding = CGSize(width: 12, height: 7)

    struct Note: Equatable {
        var frame: CGRect
        /// The short line from the text to the note.
        var from: CGPoint, to: CGPoint
    }

    /// One place per mark, in order; nil when it has no note, no line in view,
    /// or no margin with room. A note never covers the text.
    static func place(_ marks: [(text: String?, shape: TextMark.Shape)]) -> [Note?] {
        var out = [Note?](repeating: nil, count: marks.count)
        var taken: [CGRect] = []
        let order = marks.indices.filter { marks[$0].text != nil && !marks[$0].shape.lines.isEmpty }
            .sorted { marks[$0].shape.lines[0].minY < marks[$1].shape.lines[0].minY }
        for i in order {
            let s = marks[i].shape, line = s.lines[0]
            // Paragraphs of one column share its edges.
            let column = marks.map(\.shape).filter { $0.page == s.page && $0.column.maxX > s.column.minX && $0.column.minX < s.column.maxX }
                .reduce(s.column) { $0.union($1.column) }
            for right in [true, false] {
                let room = (right ? s.page.maxX - column.maxX : column.minX - s.page.minX) - gap - spacing
                guard room >= narrowest else { continue }
                let size = size(of: marks[i].text ?? "", width: min(room, widest))
                let x = right ? column.maxX + gap : column.minX - gap - size.width
                var frame = CGRect(x: x, y: max(s.page.minY + spacing, line.midY - size.height / 2), width: size.width, height: size.height)
                while let hit = taken.first(where: { $0.insetBy(dx: 0, dy: -spacing + 0.5).intersects(frame) }) { frame.origin.y = hit.maxY + spacing }
                guard frame.maxY <= s.page.maxY - spacing else { continue }
                taken.append(frame)
                let edge = right ? column.maxX + 4 : column.minX - 4
                out[i] = Note(frame: frame, from: CGPoint(x: edge, y: line.midY),
                              to: CGPoint(x: right ? frame.minX : frame.maxX, y: min(max(line.midY, frame.minY + 8), frame.maxY - 8)))
                break
            }
        }
        return out
    }

    static func size(of text: String, width: CGFloat) -> CGSize {
        let font = Sky.strongMetrics
        let limit = CGSize(width: width - padding.width * 2, height: .greatestFiniteMagnitude)
        let box = (text as NSString).boundingRect(with: limit, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        let line = NSLayoutManager().defaultLineHeight(for: font)
        return CGSize(width: min(limit.width, box.width.rounded(.up) + 1) + padding.width * 2,
                      height: min(box.height, line * CGFloat(maxLines)).rounded(.up) + padding.height * 2)
    }
}

/// A short, irregular underline that leaves the marked words readable.
struct MarkView: View {
    let lines: [CGRect]
    let color: OverlayColor

    var body: some View {
        Canvas { context, _ in
            for line in lines {
                let y = line.maxY + 1
                let left = line.minX - 2
                let right = line.maxX + 2
                let path = Path { p in
                    p.move(to: CGPoint(x: left, y: y))
                    p.addQuadCurve(to: CGPoint(x: line.midX, y: y - 0.6),
                                   control: CGPoint(x: (left + line.midX) / 2, y: y + 1.6))
                    p.addQuadCurve(to: CGPoint(x: right, y: y + 0.2),
                                   control: CGPoint(x: (right + line.midX) / 2, y: y - 1.5))
                }
                context.stroke(path, with: .color(color.edge),
                               style: StrokeStyle(lineWidth: color.stroke + 2, lineCap: .round))
                context.stroke(path, with: .color(color.color),
                               style: StrokeStyle(lineWidth: color.stroke, lineCap: .round))
            }
        }
    }
}

struct NoteView: View {
    let text: String
    let note: NoteLayout.Note  // screen-local
    let color: OverlayColor
    @State private var shown = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var scale

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Sky.Radius.control, style: .continuous)
        ZStack(alignment: .topLeading) {
            Path { p in
                p.move(to: note.from)
                p.addLine(to: note.to)
            }.stroke(color.color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
            Text(text).font(Sky.strong).foregroundStyle(Sky.noteInk)
                .tracking(-0.1)
                .lineLimit(NoteLayout.maxLines)
                .padding(.horizontal, NoteLayout.padding.width)
                .frame(width: note.frame.width, height: note.frame.height, alignment: .leading)
                .background(shape.fill(Sky.notePanel))
                .overlay(alignment: .leading) { Rectangle().fill(color.color).frame(width: 2) }
                .clipShape(shape)
                .overlay {
                    shape.strokeBorder(Sky.noteInk.opacity(contrast == .increased ? 0.45 : 0.14), lineWidth: 1 / scale)
                }
                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                .position(x: note.frame.midX, y: note.frame.midY)
        }
        .opacity(shown ? 1 : 0)
        .onAppear { withAnimation(.easeOut(duration: 0.2).delay(0.2)) { shown = true } }
    }
}

/// All marks on one screen.
struct MarksView: View {
    let marks: [BuddyModel.Mark]
    let origin: CGPoint
    let color: OverlayColor

    var body: some View {
        let notes = NoteLayout.place(marks.map { ($0.note, $0.shape) })
        ZStack(alignment: .topLeading) {
            ForEach(marks) { m in
                MarkView(lines: m.shape.lines.map { $0.offsetBy(dx: -origin.x, dy: -origin.y) }, color: color).transition(.opacity)
            }
            ForEach(Array(zip(marks, notes)), id: \.0.id) { m, n in
                if let n {
                    NoteView(text: m.note ?? "", note: .init(frame: n.frame.offsetBy(dx: -origin.x, dy: -origin.y),
                                                             from: CGPoint(x: n.from.x - origin.x, y: n.from.y - origin.y),
                                                             to: CGPoint(x: n.to.x - origin.x, y: n.to.y - origin.y)), color: color)
                        .transition(.opacity)
                }
            }
        }
    }
}

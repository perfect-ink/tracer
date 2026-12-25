import AppKit
import SwiftUI
import VoltaNative

/// The traced notes on a piano roll, Melodyne style.
///
/// - Drag a note to move it in time and pitch (snaps to semitones; hold
///   Option for fine pitch). Dragging a selected note moves the whole selection.
/// - Drag a note's left or right edge to stretch it.
/// - Click to select, Shift-click to add to the selection, drag on empty
///   space to select with a box. Double-click a note to split it there.
/// - Delete removes the selected notes; Command-A selects all.
///
/// Each note shows the sung pitch curve as it will play back.
struct PianoRollView: View {
    @ObservedObject var editor: TracerEditor
    @Binding var pointsPerSecond: CGFloat
    let tool: PianoRollTool

    @Environment(\.voltaAccent) private var accent
    @Environment(\.voltaPalette) private var palette

    @State private var drag: DragState?
    @State private var marquee: CGRect?
    /// The last point of a pencil stroke, in seconds and pitch.
    @State private var stroke: (time: Double, pitch: Double)?
    @State private var hoverHandle: PianoRollLayout.Handle?
    /// Where the roll last scrolled itself to, so it can follow the playhead
    /// and show notes as they arrive.
    @State private var followPoint: CGPoint?
    @FocusState private var focused: Bool
    @AppStorage(QuantizeSettings.divisionKey) private var quantizeDivision = QuantizeSettings.defaultDivision

    private struct DragState {
        let handle: PianoRollLayout.Handle
        let origin: [UUID: TracedNote]
    }

    private var layout: PianoRollLayout { PianoRollLayout(pointsPerSecond: pointsPerSecond) }

    private var contentSize: CGSize {
        let lastNote = editor.notes.map(\.end).max() ?? 0
        let lastRegion = (editor.regions.map(\.end) + [editor.liveRegion?.end ?? 0]).max() ?? 0
        return CGSize(width: layout.contentWidth(lastTime: max(lastNote, lastRegion)),
                      height: PianoRollLayout.contentHeight)
    }

    /// Opens the roll on the notes' pitch range (or around C4).
    private var initialAnchor: UnitPoint {
        let range = editor.notes.pitchRange
        let middle = Double(range.lowerBound + range.upperBound) / 2
        let y = layout.y(middle) / PianoRollLayout.contentHeight
        return UnitPoint(x: 0, y: min(1, max(0, y)))
    }

    var body: some View {
        GeometryReader { viewport in
            scrollView
                .background {
                    PlayheadFollower(transport: editor.transport, layout: layout,
                                     viewportWidth: viewport.size.width) { seconds in
                        // While capturing, the fit below takes over once a note arrives.
                        if capturedSpan == nil { follow(seconds: seconds) }
                    }
                }
                .onChange(of: editor.liveRegion?.end) { _, _ in
                    fitCapture(viewport: viewport.size)
                }
        }
        .onChange(of: editor.notes.isEmpty) { _, isEmpty in
            // Notes just arrived (an import, or a take): show the first ones.
            if !isEmpty, !editor.transport.isMoving, let first = editor.notes.min(by: { $0.start < $1.start }) {
                follow(seconds: max(0, first.start - 0.5))
            }
        }
    }

    /// The notes of the take being captured, from the first note's start to
    /// the later of the last note's end and the capture head.
    private var capturedSpan: (start: Double, end: Double, pitch: Double, low: Double, high: Double)? {
        guard let live = editor.liveRegion else { return nil }
        // A loop captures the same stretch again: fit the whole pass from the
        // start, so the zoom doesn't restart each time round. Notes captured
        // elsewhere in the song don't count.
        let last = editor.regions.filter { $0.start <= live.end && $0.end >= live.end }.map(\.end).max() ?? live.end
        let taken = editor.notes.filter { $0.end > live.start && $0.start < last }
        guard let start = taken.map(\.start).min() else { return nil }
        let end = max(live.end, taken.map(\.end).max() ?? live.end)
        let pitches = taken.map(\.pitch)
        let low = pitches.min() ?? 60, high = pitches.max() ?? 60
        return (start, end, (low + high) / 2, low, high)
    }

    /// While capturing, keeps everything from the first captured note to the
    /// capture head in view: it starts at the first note and, when the take
    /// outgrows the view, zooms out in one step with room to spare, so the
    /// view changes rarely instead of creeping every frame. Past the zoom
    /// limit it turns a page when the head nears the right edge, and it only
    /// scrolls up or down when the notes leave the view.
    private func fitCapture(viewport: CGSize) {
        let viewportWidth = viewport.width
        guard let span = capturedSpan, let head = editor.liveRegion?.end, viewportWidth > 0 else { return }
        let margin = 0.25
        let usable = viewportWidth - 24
        var scale = pointsPerSecond
        let needed = max(2, span.end - span.start) + margin * 2
        if Double(usable / scale) < needed {
            // Out of room: zoom out so the take fills about two thirds of the view.
            scale = max(20, usable / CGFloat(needed * 1.5))
            if scale != pointsPerSecond { pointsPerSecond = scale }
        }
        let visible = Double(usable / scale)
        var left = max(0, span.start - margin)
        if head + margin > left + visible {
            // At the zoom limit: page so the head lands a fifth of the way in.
            let page = visible * 0.8
            left += (((head + margin - left - visible) / page).rounded(.up)) * page
        }
        let x = max(0.5, CGFloat(left) * scale)
        var y = followPoint?.y ?? layout.y(span.pitch) + PianoRollLayout.rowHeight / 2
        // The view shows `y` ± half its height (less the bar ruler); recentre
        // only when a captured note falls outside that.
        let half = max(PianoRollLayout.rowHeight, (viewport.height - BarRuler.height) / 2 - PianoRollLayout.rowHeight)
        if layout.y(span.high) < y - half || layout.y(span.low) + PianoRollLayout.rowHeight > y + half {
            y = layout.y(span.pitch) + PianoRollLayout.rowHeight / 2
        }
        let point = CGPoint(x: x, y: y)
        if followPoint.map({ abs($0.x - point.x) > 1 || $0.y != point.y }) ?? true {
            followPoint = point
        }
    }

    /// Scrolls so `seconds` is at the left edge, centred on the latest notes' pitch.
    private func follow(seconds: Double) {
        let recent = editor.notes.max(by: { $0.start < $1.start })?.pitch ?? 60
        followPoint = CGPoint(x: max(0.5, layout.x(seconds)), y: layout.y(recent) + PianoRollLayout.rowHeight / 2)
    }

    private var scrollView: some View {
        ScrollView([.horizontal, .vertical]) {
          // The bar ruler is a pinned header: it scrolls sideways with the
          // notes but stays at the top when they scroll up or down.
          LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
           Section {
            ZStack(alignment: .topLeading) {
                Canvas { context, size in
                    drawGrid(in: &context, size: size)
                    drawRegions(in: &context)
                    drawNotes(in: &context)
                    if let marquee {
                        context.fill(Path(marquee), with: .color(accent.opacity(0.12)))
                        context.stroke(Path(marquee), with: .color(accent.opacity(0.6)), lineWidth: 1)
                    }
                }
                PlayheadView(transport: editor.transport, layout: layout)
            }
            .frame(width: contentSize.width, height: contentSize.height)
            .background { RollScroller(point: followPoint.map { CGPoint(x: $0.x, y: $0.y + BarRuler.height) }) }
            .contentShape(Rectangle())
            .gesture(dragGesture)
            .onTapGesture(count: 2, coordinateSpace: .local) { location in
                if let hit = layout.hit(location, in: editor.notes) {
                    editor.split(hit.note, at: layout.seconds(atX: location.x))
                }
            }
            .onTapGesture(count: 1, coordinateSpace: .local) { location in
                focused = true
                select(at: location, adding: NSEvent.modifierFlags.contains(.shift))
            }
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let location):
                    if tool == .pencil {
                        updateCursor(nil)
                        NSCursor.crosshair.set()
                    } else {
                        updateCursor(layout.hit(location, in: editor.notes)?.handle)
                    }
                case .ended:
                    updateCursor(nil)
                }
            }
           } header: {
            BarRuler(meter: editor.hostMeter, layout: layout)
                .frame(width: contentSize.width, height: BarRuler.height)
           }
          }
        }
        .defaultScrollAnchor(initialAnchor)
        .background(palette.canvas)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(keys: [.delete, .deleteForward]) { _ in
            editor.deleteSelected()
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "a")) { press in
            guard press.modifiers.contains(.command) else { return .ignored }
            editor.selection = Set(editor.notes.map(\.id))
            return .handled
        }
        .overlay {
            if editor.notes.isEmpty && editor.liveRegion == nil {
                VoltaEmptyState(icon: "waveform",
                                title: "No notes yet",
                                subtitle: "Choose Capture and play your vocal track in the host, or use Import Audio. Its notes appear here.")
                    .allowsHitTesting(false)
            }
        }
        .accessibilityLabel("Notes")
    }

    // MARK: - Gestures

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .local)
            .onChanged { value in
                if tool == .pencil {
                    continueStroke(at: value.location)
                    return
                }
                if drag == nil && marquee == nil {
                    beginDrag(at: value.startLocation)
                }
                if drag != nil {
                    continueDrag(value)
                } else {
                    marquee = CGRect(from: value.startLocation, to: value.location)
                    selectInMarquee()
                }
            }
            .onEnded { _ in
                drag = nil
                marquee = nil
                stroke = nil
            }
    }

    /// The pencil: draws the pitch under the pointer onto the note there.
    private func continueStroke(at location: CGPoint) {
        focused = true
        let point = (time: layout.seconds(atX: location.x), pitch: layout.pitch(atY: location.y))
        if stroke == nil {
            editor.checkpoint()
        }
        editor.drawPitch(at: point.time, pitch: point.pitch, from: stroke)
        stroke = point
    }

    private func beginDrag(at location: CGPoint) {
        focused = true
        guard let hit = layout.hit(location, in: editor.notes) else {
            if !NSEvent.modifierFlags.contains(.shift) { editor.selection = [] }
            marquee = CGRect(origin: location, size: .zero)
            return
        }
        let note = hit.note
        let handle = hit.handle
        if !editor.selection.contains(note.id) {
            editor.selection = NSEvent.modifierFlags.contains(.shift) ? editor.selection.union([note.id]) : [note.id]
        }
        // Edges stretch only the note grabbed; the body moves the selection.
        let moving = handle == .body ? editor.selectedNotes : [note]
        editor.checkpoint()
        drag = DragState(handle: handle, origin: Dictionary(uniqueKeysWithValues: moving.map { ($0.id, $0) }))
    }

    private func continueDrag(_ value: DragGesture.Value) {
        guard let drag else { return }
        var seconds = Double(value.translation.width / pointsPerSecond)
        let rows = Double(-value.translation.height / PianoRollLayout.rowHeight)
        let fine = NSEvent.modifierFlags.contains(.option)
        let semitones = fine ? rows : rows.rounded()
        // Command snaps the moved start, or the dragged edge, to the quantize grid.
        let snapping = NSEvent.modifierFlags.contains(.command)
        if snapping {
            switch drag.handle {
            case .body:
                if let earliest = drag.origin.values.map(\.start).min() {
                    seconds = editor.snapTime(earliest + seconds, division: quantizeDivision) - earliest
                }
            case .endEdge, .startEdge:
                if let original = drag.origin.values.first {
                    let edge = drag.handle == .endEdge ? original.end : original.start
                    seconds = editor.snapTime(edge + seconds, division: quantizeDivision) - edge
                }
            }
        }

        editor.notes = editor.notes.map { note in
            guard let original = drag.origin[note.id] else { return note }
            switch drag.handle {
            case .body:
                return original.moved(by: seconds, semitones: semitones)
            case .endEdge:
                return original.withEnd(original.end + seconds)
            case .startEdge:
                return original.withStart(original.start + seconds)
            }
        }
    }

    private func select(at location: CGPoint, adding: Bool) {
        guard let note = layout.hit(location, in: editor.notes)?.note else {
            if !adding { editor.selection = [] }
            return
        }
        if adding {
            editor.selection.formSymmetricDifference([note.id])
        } else {
            editor.selection = [note.id]
        }
    }

    private func selectInMarquee() {
        guard let marquee else { return }
        editor.selection = Set(editor.notes.filter { layout.rect(for: $0).intersects(marquee) }.map(\.id))
    }

    private func updateCursor(_ handle: PianoRollLayout.Handle?) {
        guard handle != hoverHandle else { return }
        hoverHandle = handle
        switch handle {
        case .startEdge, .endEdge: NSCursor.resizeLeftRight.set()
        case .body: NSCursor.openHand.set()
        case nil: NSCursor.arrow.set()
        }
    }

    // MARK: - Drawing

    private func drawGrid(in context: inout GraphicsContext, size: CGSize) {
        // Rows: darker bands for the black keys, a label on every C.
        let blackKeys: Set<Int> = [1, 3, 6, 8, 10]
        for pitch in PianoRollLayout.lowestPitch...PianoRollLayout.highestPitch {
            let row = CGRect(x: 0, y: layout.y(Double(pitch)), width: size.width, height: PianoRollLayout.rowHeight)
            if blackKeys.contains(pitch % 12) {
                context.fill(Path(row), with: .color(palette.text.opacity(0.035)))
            }
            if pitch % 12 == 0 {
                context.fill(Path(CGRect(x: 0, y: row.maxY - 0.5, width: size.width, height: 0.5)),
                             with: .color(palette.text.opacity(0.12)))
                context.draw(Text(TracedNote.name(of: pitch)).font(.system(size: 9)).foregroundStyle(palette.secondary),
                             at: CGPoint(x: 14, y: row.midY), anchor: .leading)
            }
        }

        // Columns: the host's beats, stronger on each bar.
        let meter = editor.hostMeter
        var stride = 1
        while CGFloat(meter.beatSeconds * Double(stride)) * pointsPerSecond < 12 { stride *= 2 }
        let first = meter.firstBeatSeconds
        var index = 0
        while CGFloat(first + Double(index) * meter.beatSeconds) * pointsPerSecond <= size.width {
            let x = layout.x(first + Double(index) * meter.beatSeconds)
            let isBar = meter.isBarStart(beatIndex: index)
            if isBar || index % stride == 0 {
                context.fill(Path(CGRect(x: x, y: 0, width: 0.5, height: size.height)),
                             with: .color(palette.text.opacity(isBar ? 0.12 : 0.05)))
            }
            index += 1
        }
    }

    private func drawRegions(in context: inout GraphicsContext) {
        for region in editor.regions {
            let strip = CGRect(x: layout.x(region.start), y: 0, width: layout.x(region.end) - layout.x(region.start), height: 3)
            context.fill(Path(strip), with: .color(palette.secondary.opacity(0.5)))
        }
        if let live = editor.liveRegion {
            let strip = CGRect(x: layout.x(live.start), y: 0, width: max(1, layout.x(live.end) - layout.x(live.start)), height: 3)
            context.fill(Path(strip), with: .color(Color.red.opacity(0.8)))
        }
    }

    private func drawNotes(in context: inout GraphicsContext) {
        for note in editor.notes {
            let frame = layout.rect(for: note)
            let selected = editor.selection.contains(note.id)
            let shape = Path(roundedRect: frame, cornerRadius: 3)

            // Where it was sung, if it has moved in pitch.
            if abs(note.pitch - note.center.rounded()) > 0.01 {
                var ghost = frame
                ghost.origin.y = layout.y(note.center.rounded())
                context.stroke(Path(roundedRect: ghost, cornerRadius: 3), with: .color(palette.secondary.opacity(0.35)),
                               style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
            }

            context.fill(shape, with: .color(accent.opacity(selected ? 0.75 : 0.35)))
            context.stroke(shape, with: .color(accent.opacity(selected ? 1 : 0.6)), lineWidth: selected ? 1.5 : 1)
            drawCurve(for: note, in: &context, selected: selected)

            if frame.width > 34 {
                context.draw(Text(TracedNote.name(of: Int(note.pitch.rounded())))
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(palette.text),
                             at: CGPoint(x: frame.minX + 4, y: frame.midY), anchor: .leading)
            }
        }
    }

    /// The sung pitch, as it will play back, drawn over the note.
    private func drawCurve(for note: TracedNote, in context: inout GraphicsContext, selected: Bool) {
        let curve = editor.sungCurve(for: note)
        let shapesPitch = note.driftAmount > 0 || note.vibratoAmount != 1
        let slow = shapesPitch ? note.slowCurve(curve.values, firstSeconds: curve.firstSeconds, hopSeconds: curve.hopSeconds) : []
        var path = Path()
        var drawing = false
        for (index, value) in curve.values.enumerated() {
            let source = curve.firstSeconds + Double(index) * curve.hopSeconds
            // While capturing, the live tracer's curve can hold stray guesses far
            // from the note; drawn, they'd be lines up and down the whole roll.
            guard value > 0, abs(Double(value) - note.center) <= 7,
                  source >= note.sourceStart, source <= note.sourceEnd else {
                drawing = false
                continue
            }
            let sourceLength = note.sourceEnd - note.sourceStart
            let fraction = sourceLength > 0 ? (source - note.sourceStart) / sourceLength : 0
            let played = note.drawnOffset(atFraction: fraction).map { note.pitch + $0 }
                ?? note.playedPitch(forSung: Double(value), slow: shapesPitch ? slow[index] : Double(value))
            let point = CGPoint(x: layout.x(note.playbackTime(atSource: source)),
                                y: layout.y(played) + PianoRollLayout.rowHeight / 2)
            if drawing { path.addLine(to: point) } else { path.move(to: point) }
            drawing = true
        }
        context.stroke(path, with: .color(palette.text.opacity(selected ? 0.9 : 0.6)), lineWidth: 1)
    }
}

/*
 Scrolls the roll so `point` is at the left edge, centred vertically, each
 time it changes. It moves the enclosing NSScrollView itself, because
 ScrollViewReader.scrollTo doesn't move a two-axis ScrollView sideways.
 */
private struct RollScroller: NSViewRepresentable {
    let point: CGPoint?

    final class Coordinator { var scrolledTo: CGPoint? }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        guard let point, context.coordinator.scrolledTo != point else { return }
        context.coordinator.scrolledTo = point
        // Once the roll has its new size, so the target isn't clamped to the old one.
        DispatchQueue.main.async { [weak view] in
            guard let scrollView = view?.enclosingScrollView else { return }
            let clip = scrollView.contentView
            let target = CGRect(origin: CGPoint(x: point.x, y: point.y - clip.bounds.height / 2), size: clip.bounds.size)
            clip.scroll(to: clip.constrainBoundsRect(target).origin)
            scrollView.reflectScrolledClipView(clip)
        }
    }
}

/*
 While the host transport runs, keeps the playhead in view by turning the
 page when it nears the right edge, as a DAW does. It watches the transport
 on its own, so the notes don't redraw on every playhead tick.
 */
private struct PlayheadFollower: View {
    @ObservedObject var transport: TracerTransport
    let layout: PianoRollLayout
    let viewportWidth: CGFloat
    let follow: (Double) -> Void
    @State private var page = -1

    private var pageSeconds: Double {
        max(1, Double(viewportWidth * 0.8 / layout.pointsPerSecond))
    }

    var body: some View {
        Color.clear
            .onChange(of: transport.playhead) { _, playhead in
                guard transport.isMoving else { return }
                let current = Int(max(0, playhead) / pageSeconds)
                if current != page {
                    page = current
                    follow(max(0, Double(current) * pageSeconds - 0.1 * pageSeconds))
                }
            }
            .onChange(of: transport.isMoving) { _, moving in
                if !moving { page = -1 }
            }
    }
}

/*
 Bar numbers along the top of the roll, matching the host's: bar 1 starts
 where the host's bar 1 does, at its tempo and time signature.
 */
private struct BarRuler: View {
    static let height: CGFloat = 16
    let meter: HostMeter
    let layout: PianoRollLayout
    @Environment(\.voltaPalette) private var palette

    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(palette.canvas))
            let barWidth = CGFloat(meter.barSeconds) * layout.pointsPerSecond
            var every = 1
            while barWidth * CGFloat(every) < 28 { every *= 2 }
            var bar = meter.barNumber(atSeconds: 0)
            var start = meter.barStartSeconds(bar)
            while layout.x(start) <= size.width {
                if start >= 0, (bar - 1) % every == 0 {
                    let x = layout.x(start)
                    context.fill(Path(CGRect(x: x, y: size.height - 5, width: 0.5, height: 5)),
                                 with: .color(palette.text.opacity(0.3)))
                    context.draw(Text("\(bar)").font(.system(size: 9).monospacedDigit()).foregroundStyle(palette.secondary),
                                 at: CGPoint(x: x + 3, y: size.height / 2 - 1), anchor: .leading)
                }
                bar += 1
                start = meter.barStartSeconds(bar)
            }
            context.fill(Path(CGRect(x: 0, y: size.height - 0.5, width: size.width, height: 0.5)),
                         with: .color(palette.text.opacity(0.12)))
        }
        .accessibilityHidden(true)
    }
}

/// The host playhead, redrawn on its own so notes don't redraw with it.
private struct PlayheadView: View {
    @ObservedObject var transport: TracerTransport
    let layout: PianoRollLayout
    @Environment(\.voltaPalette) private var palette

    var body: some View {
        Rectangle()
            .fill(transport.isRecording ? Color.red : palette.text.opacity(0.7))
            .frame(width: 1)
            .frame(maxHeight: .infinity)
            .offset(x: layout.x(transport.playhead))
            .allowsHitTesting(false)
    }
}

private extension CGRect {
    init(from a: CGPoint, to b: CGPoint) {
        self.init(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
}

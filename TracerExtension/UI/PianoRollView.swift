import AppKit
import Combine
import SwiftUI
import VoltaNative

/// The traced notes on a piano roll, Melodyne style.
///
/// - Drag a note to move it in time and pitch (snaps to semitones; hold
///   Option for fine pitch). A drag that starts up or down changes only the
///   pitch; hold Shift to move in time as well. Dragging a selected note moves
///   the whole selection.
/// - Drag a note's left or right edge to stretch it.
/// - Press to select, Shift-click to add to the selection, drag on empty
///   space to select with a box. Double-click a note to split it there.
/// - The up and down arrow keys move the selected notes a semitone, or an
///   octave with Shift.
/// - Delete removes the selected notes; Command-A selects all.
/// - The - and = keys zoom out and in.
///
/// Each note shows its name and the sung pitch curve as it will play back. A
/// piano keyboard down the left side stays put as the roll scrolls sideways.
struct PianoRollView: View {
    @ObservedObject var editor: TracerEditor
    /// The parameter group with the key and scale.
    let live: ObservableAUParameterGroup
    @Binding var pointsPerSecond: CGFloat
    let tool: PianoRollTool

    @Environment(\.voltaAccent) private var accent
    @Environment(\.voltaPalette) private var palette

    @State private var press: Press?
    /// The last click that could be the first half of a double-click.
    @State private var lastClick: (time: Date, location: CGPoint)?
    /// Goes back to false when a gesture ends or the system cancels it.
    @GestureState private var isPressing = false
    @StateObject private var scroll = RollScroll()
    @State private var drag: DragState?
    @State private var marquee: CGRect?
    /// The last point of a pencil stroke, in seconds and pitch.
    @State private var stroke: (time: Double, pitch: Double)?
    @State private var hoverHandle: PianoRollLayout.Handle?
    /// The playhead is being dragged along the bar ruler.
    @State private var isScrubbing = false
    /// Where the roll last scrolled itself to, so it can follow the playhead
    /// and show notes as they arrive.
    @State private var followPoint: CGPoint?
    /// Goes up to scroll to `followPoint` again when it hasn't changed.
    @State private var scrollRequest = 0
    /// Where the page being played starts, in seconds; nil when stopped.
    @State private var pageStart: Double?
    @FocusState private var focused: Bool
    @AppStorage(QuantizeSettings.divisionKey) private var quantizeDivision = QuantizeSettings.defaultDivision

    /// The mouse button held down on the roll.
    private struct Press {
        let start: CGPoint
        let isDoubleClick: Bool
        /// The note a plain click selects on its own once the button is released.
        let narrowsTo: UUID?
        var moved = false
    }

    private struct DragState {
        let handle: PianoRollLayout.Handle
        let origin: [UUID: TracedNote]
        /// The drag set off up or down, so the notes keep their time. Nil
        /// until it has gone far enough to tell.
        var keepsTime: Bool?
    }

    private var layout: PianoRollLayout { PianoRollLayout(pointsPerSecond: pointsPerSecond) }

    private var contentSize: CGSize {
        let lastNote = editor.notes.map(\.end).max() ?? 0
        let lastRegion = (editor.regions.map(\.end) + [editor.liveRegion?.end ?? 0]).max() ?? 0
        let loopEnd = editor.hostLoop?.upperBound ?? 0
        return CGSize(width: layout.contentWidth(lastTime: max(lastNote, lastRegion, loopEnd)),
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
        HStack(spacing: 0) {
            ScaleKeyboard(live: live, editor: editor, scroll: scroll, layout: layout, isDragging: drag != nil)
                .frame(width: KeyboardView.width)
            roll
        }
    }

    private var roll: some View {
        GeometryReader { viewport in
            scrollView
                .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                    guard !editor.selection.isEmpty else { return .ignored }
                    // Not under a drag, which moves the notes from where it began.
                    if press == nil {
                        let step: Double = key.modifiers.contains(.shift) ? 12 : 1
                        transposeSelected(by: key.key == .upArrow ? step : -step, viewportHeight: viewport.size.height)
                    }
                    return .handled
                }
                .background {
                    PlayheadFollower(transport: editor.transport, layout: layout,
                                     viewportWidth: viewport.size.width, scroll: scroll,
                                     loop: editor.hostLoop, pageStart: $pageStart) { seconds in
                        // While capturing, the fit below takes over once a note arrives.
                        // Nor does the view move under a drag on the ruler.
                        if capturedSpan == nil, !isScrubbing { follow(seconds: seconds) }
                    }
                }
                .onChange(of: editor.liveRegion?.end) { _, _ in
                    fitCapture(viewport: viewport.size)
                }
                .onChange(of: pointsPerSecond) { old, _ in
                    // While capturing, the fit above decides what's in view.
                    if capturedSpan == nil { keepPlace(zoomingFrom: old, viewport: viewport.size) }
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
        let taken = editor.notes.filter { $0.end > editor.captureStart && $0.start < last }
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

    /// After a zoom: centres the host's loop if any of it was in view.
    /// Otherwise the playhead stays where it was, or comes to the middle if it
    /// was out of view.
    private func keepPlace(zoomingFrom oldScale: CGFloat, viewport: CGSize) {
        let left = Double(scroll.left / oldScale)
        let shown = Double(viewport.width / oldScale)
        let time: Double
        var place = 0.5  // across the view
        if let loop = editor.hostLoop, loop.lowerBound < left + shown, loop.upperBound > left {
            time = (loop.lowerBound + loop.upperBound) / 2
        } else {
            time = max(0, editor.transport.playhead)
            if time >= left, time <= left + shown { place = (time - left) / shown }
        }
        let x = max(0.5, layout.x(time) - viewport.width * CGFloat(place))
        followPoint = CGPoint(x: x, y: scroll.top + viewport.height / 2 - BarRuler.height)
        scrollRequest += 1
        // Playback turns the next page from here.
        pageStart = editor.transport.isMoving ? layout.seconds(atX: x) : nil
    }

    /// Moves the selected notes, scrolling up or down just enough to keep them in view.
    private func transposeSelected(by semitones: Double, viewportHeight: CGFloat) {
        editor.transposeSelected(bySemitones: semitones,
                                 within: Double(PianoRollLayout.lowestPitch)...Double(PianoRollLayout.highestPitch))
        // While capturing, the fit decides what's in view.
        let pitches = editor.selectedNotes.map(\.pitch)
        guard capturedSpan == nil, let low = pitches.min(), let high = pitches.max() else { return }
        let shown = viewportHeight - BarRuler.height
        let room = PianoRollLayout.rowHeight
        var top = scroll.top
        if semitones > 0 {
            top = min(top, layout.y(high) - room)
        } else {
            top = max(top, layout.y(low) + PianoRollLayout.rowHeight + room - shown)
        }
        guard top != scroll.top else { return }
        followPoint = CGPoint(x: max(0.5, scroll.left), y: top + (viewportHeight / 2 - BarRuler.height))
        scrollRequest += 1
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
            .background {
                RollScroller(point: followPoint.map { CGPoint(x: $0.x, y: $0.y + BarRuler.height) },
                             request: scrollRequest, scroll: scroll)
            }
            .contentShape(Rectangle())
            .gesture(pressGesture)
            .onChange(of: isPressing) { _, pressing in
                if !pressing { endPress() }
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
            BarRuler(meter: editor.hostMeter, loop: editor.hostLoop, layout: layout, transport: editor.transport,
                     isScrubbing: $isScrubbing)
                .frame(width: contentSize.width, height: BarRuler.height)
           }
          }
        }
        .defaultScrollAnchor(initialAnchor)
        .background(palette.canvas)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        // A Mac's Delete key sends U+007F, which isn't SwiftUI's `.delete` (U+0008).
        .onKeyPress(keys: [.delete, .deleteForward, KeyEquivalent("\u{7F}")]) { _ in
            editor.deleteSelected()
            return .handled
        }
        .onKeyPress(keys: ["-", "=", "+"]) { key in
            guard key.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
            // While a key is held, SwiftUI keeps calling the closure from its first
            // press, where `pointsPerSecond` never changes.
            scroll.scale = key.key == "-" ? PianoRollLayout.zoomedOut(scroll.scale) : PianoRollLayout.zoomedIn(scroll.scale)
            pointsPerSecond = scroll.scale
            return .handled
        }
        .onChange(of: pointsPerSecond, initial: true) { _, scale in scroll.scale = scale }
        .background {
            // A shortcut rather than a key press, because a host's own Select All
            // menu item is offered Command-A before key presses are.
            Button("Select All") { editor.selection = Set(editor.notes.map(\.id)) }
                .keyboardShortcut("a", modifiers: .command)
                .disabled(editor.notes.isEmpty)
                .opacity(0)
                .accessibilityHidden(true)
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

    /*
     One gesture for clicks and drags, starting the moment the button goes
     down. Separate single and double tap gestures would hold every click back
     until a second one could no longer follow.
     */
    private var pressGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .updating($isPressing) { _, pressing, _ in pressing = true }
            .onChanged { value in
                if press == nil { beginPress(at: value.startLocation, time: value.time) }
                if press?.moved == false {
                    guard hypot(value.translation.width, value.translation.height) >= 3 else { return }
                    press?.moved = true
                }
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
            .onEnded { value in
                if let press, !press.moved { click(press, time: value.time) }
                endPress()
            }
    }

    /// The button went down: select what's under it straight away.
    private func beginPress(at location: CGPoint, time: Date) {
        focused = true
        let adding = NSEvent.modifierFlags.contains(.shift)
        let isDoubleClick = !adding && lastClick.map {
            time.timeIntervalSince($0.time) < NSEvent.doubleClickInterval
                && hypot(location.x - $0.location.x, location.y - $0.location.y) < 5
        } ?? false
        let note = layout.hit(location, in: editor.notes)?.note
        // A selected note may be about to drag the whole selection, so
        // changing that waits until the button is released without moving.
        let wasSelected = note.map { editor.selection.contains($0.id) } ?? false
        press = Press(start: location, isDoubleClick: isDoubleClick, narrowsTo: wasSelected ? note?.id : nil)
        if let note {
            if !wasSelected { editor.selection = adding ? editor.selection.union([note.id]) : [note.id] }
        } else if !adding {
            editor.selection = []
        }
    }

    /// The button came up where it went down.
    private func click(_ press: Press, time: Date) {
        if press.isDoubleClick, let hit = layout.hit(press.start, in: editor.notes) {
            lastClick = nil
            editor.split(hit.note, at: layout.seconds(atX: press.start.x))
            return
        }
        lastClick = (time, press.start)
        guard let id = press.narrowsTo else { return }
        if NSEvent.modifierFlags.contains(.shift) {
            editor.selection.remove(id)
        } else {
            editor.selection = [id]
        }
    }

    private func endPress() {
        press = nil
        drag = nil
        marquee = nil
        stroke = nil
    }

    /// The pencil: draws the pitch under the pointer onto the note there.
    private func continueStroke(at location: CGPoint) {
        let point = (time: layout.seconds(atX: location.x), pitch: layout.pitch(atY: location.y))
        if stroke == nil {
            editor.checkpoint()
        }
        editor.drawPitch(at: point.time, pitch: point.pitch, from: stroke)
        stroke = point
    }

    private func beginDrag(at location: CGPoint) {
        guard let hit = layout.hit(location, in: editor.notes) else {
            marquee = CGRect(origin: location, size: .zero)
            return
        }
        let note = hit.note
        let handle = hit.handle
        // Edges stretch only the note grabbed; the body moves the selection.
        let moving = handle == .body ? editor.selectedNotes : [note]
        editor.checkpoint()
        drag = DragState(handle: handle, origin: Dictionary(uniqueKeysWithValues: moving.map { ($0.id, $0) }))
    }

    private func continueDrag(_ value: DragGesture.Value) {
        let (across, down) = (value.translation.width, value.translation.height)
        if drag?.keepsTime == nil, hypot(across, down) >= 6 {
            drag?.keepsTime = abs(down) >= abs(across)
        }
        guard let drag else { return }
        var seconds = Double(across / pointsPerSecond)
        let rows = Double(-down / PianoRollLayout.rowHeight)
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

        if drag.handle == .body, drag.keepsTime ?? true, !NSEvent.modifierFlags.contains(.shift) {
            seconds = 0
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
        // Rows: darker bands for the black keys, a line under every C.
        for pitch in PianoRollLayout.lowestPitch...PianoRollLayout.highestPitch {
            let row = CGRect(x: 0, y: layout.y(Double(pitch)), width: size.width, height: PianoRollLayout.rowHeight)
            if PianoRollLayout.isBlackKey(pitch) {
                context.fill(Path(row), with: .color(palette.text.opacity(0.06)))
            }
            if pitch % 12 == 0 {
                context.fill(Path(CGRect(x: 0, y: row.maxY - 0.5, width: size.width, height: 0.5)),
                             with: .color(palette.text.opacity(0.12)))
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
        if let loop = editor.hostLoop {
            for edge in [loop.lowerBound, loop.upperBound] {
                context.fill(Path(CGRect(x: layout.x(edge) - 0.5, y: 0, width: 1, height: size.height)),
                             with: .color(accent.opacity(0.4)))
            }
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
            let outline = note.isDoubtful ? VoltaTone.warning.color(accent: accent) : accent
            context.stroke(shape, with: .color(outline.opacity(selected ? 1 : 0.6)), lineWidth: selected ? 1.5 : 1)
            drawCurve(for: note, in: &context, selected: selected)
        }
        drawNames(in: &context)
    }

    /// Each note's name: inside the note, or just above one too short to hold
    /// it, with a question mark when it might be an octave off. Where names would overlap, a selected note's wins, then the earlier.
    private func drawNames(in context: inout GraphicsContext) {
        var names: [String: (text: GraphicsContext.ResolvedText, size: CGSize)] = [:]
        var drawn: [CGRect] = []
        let ordered = editor.notes.map { (note: $0, selected: editor.selection.contains($0.id)) }
            .sorted { $0.selected != $1.selected ? $0.selected : $0.note.start < $1.note.start }
        for (note, _) in ordered {
            let title = TracedNote.name(of: Int(note.pitch.rounded())) + (note.isDoubtful ? "?" : "")
            if names[title] == nil {
                let text = context.resolve(Text(title)
                    .font(.system(size: 9, weight: .medium)).foregroundStyle(palette.text))
                names[title] = (text, text.measure(in: CGSize(width: 100, height: 100)))
            }
            guard let name = names[title] else { continue }
            let frame = layout.rect(for: note)
            let fits = frame.width >= name.size.width + 8
            let box = CGRect(origin: fits ? CGPoint(x: frame.minX + 4, y: frame.midY - name.size.height / 2)
                                          : CGPoint(x: frame.minX, y: frame.minY - name.size.height),
                             size: name.size)
            guard !drawn.contains(where: { $0.intersects(box) }) else { continue }
            drawn.append(box)
            context.draw(name.text, in: box)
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
 time it or `request` changes. It moves the enclosing NSScrollView itself, because
 ScrollViewReader.scrollTo doesn't move a two-axis ScrollView sideways. It
 also reports how far the roll has scrolled, for the keyboard beside it.
 */
private struct RollScroller: NSViewRepresentable {
    let point: CGPoint?
    let request: Int
    let scroll: RollScroll

    final class Coordinator {
        var scrolledTo: CGPoint?
        var request = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> ScrollWatcher { ScrollWatcher(scroll: scroll) }

    func updateNSView(_ view: ScrollWatcher, context: Context) {
        let done = context.coordinator
        guard let point, done.scrolledTo != point || done.request != request else { return }
        done.scrolledTo = point
        done.request = request
        // Once the roll has its new size, so the target isn't clamped to the old one.
        DispatchQueue.main.async { [weak view] in view?.show(point) }
    }

    /// Follows the scroll view it's placed in.
    final class ScrollWatcher: NSView {
        private let scroll: RollScroll

        init(scroll: RollScroll) {
            self.scroll = scroll
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        // The host takes the view out of its window and puts it back.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard window != nil, let clip = enclosingScrollView?.contentView else { return }
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                                   name: NSView.boundsDidChangeNotification, object: clip)
            DispatchQueue.main.async { [weak self] in self?.scrolled() }
        }

        /// Where the roll was just scrolled to. SwiftUI moves a scroll view
        /// whose content changes size, so zooming out during a capture would
        /// leave it at the very top; until things settle, it's put back.
        private var holding: CGPoint?
        private var holds = 0

        func show(_ point: CGPoint) {
            holding = point
            holds += 1
            let hold = holds
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                if self?.holds == hold { self?.holding = nil }
            }
            scrollToHeld()
        }

        private func scrollToHeld() {
            guard let point = holding, let scrollView = enclosingScrollView else { return }
            let clip = scrollView.contentView
            let target = CGRect(origin: CGPoint(x: point.x, y: point.y - clip.bounds.height / 2), size: clip.bounds.size)
            let origin = clip.constrainBoundsRect(target).origin
            guard hypot(origin.x - clip.bounds.minX, origin.y - clip.bounds.minY) > 0.5 else { return }
            clip.scroll(to: origin)
            scrollView.reflectScrolledClipView(clip)
        }

        @objc private func scrolled() {
            if holding != nil {
                // Not now: SwiftUI may still be laying the roll out.
                DispatchQueue.main.async { [weak self] in self?.scrollToHeld() }
            }
            guard let shown = enclosingScrollView?.contentView.bounds else { return }
            scroll.left = shown.minX
            if scroll.top != shown.minY { scroll.top = shown.minY }
        }
    }
}

/// How far the roll has scrolled. Kept apart from the roll so scrolling down
/// redraws only the keyboard, and scrolling sideways nothing.
private final class RollScroll: ObservableObject {
    @Published var top: CGFloat = 0
    var left: CGFloat = 0
    /// The points per second last asked for.
    var scale: CGFloat = 120
}

/// The keyboard, kept up to date with the key and scale and the selection.
private struct ScaleKeyboard: View {
    @ObservedObject var key: ObservableAUParameter
    @ObservedObject var scale: ObservableAUParameter
    @ObservedObject var editor: TracerEditor
    let scroll: RollScroll
    let layout: PianoRollLayout
    let isDragging: Bool
    private let scaleNotes: [ObservableAUParameter]
    @State private var allowed: UInt16 = 0x0FFF
    /// Goes up when a Custom note is switched, to read the scale again.
    @State private var customEdits = 0

    @MainActor
    init(live: ObservableAUParameterGroup, editor: TracerEditor, scroll: RollScroll, layout: PianoRollLayout,
         isDragging: Bool) {
        key = live.key
        scale = live.scale
        let notes: ObservableAUParameterGroup = live.scaleNotes
        scaleNotes = (0..<12).map { notes.children[LiveScaleNames.noteIdentifier($0)] as! ObservableAUParameter }
        self.editor = editor
        self.scroll = scroll
        self.layout = layout
        self.isDragging = isDragging
    }

    /// Nil while notes are being dragged or captured: under Auto the key comes
    /// from the notes, and the keys shouldn't flicker as they change.
    private func current(edits _: Int) -> UInt16? {
        guard !isDragging, editor.liveRegion == nil else { return nil }
        return editor.chosenPitchClasses(key: Int(key.value.rounded()), scale: Int(scale.value.rounded()))
    }

    var body: some View {
        KeyboardView(scroll: scroll, layout: layout, allowed: allowed,
                     highlighted: Set(editor.selectedNotes.map { Int($0.pitch.rounded()) }))
            .onChange(of: current(edits: customEdits), initial: true) { _, mask in
                if let mask { allowed = mask }
            }
            .onReceive(Publishers.MergeMany(scaleNotes.map(\.objectWillChange))) { _ in
                // objectWillChange fires before the value changes.
                DispatchQueue.main.async { customEdits += 1 }
            }
    }
}

/*
 The piano keyboard down the left side. Each key lines up with its row in the
 roll and is named, the selected notes' keys are lit, and keys outside the
 chosen key and scale are dimmed. It moves up and down with the roll but not
 sideways.
 */
private struct KeyboardView: View {
    static let width: CGFloat = 52
    @ObservedObject var scroll: RollScroll
    let layout: PianoRollLayout
    /// The pitch classes in the key (bit 0 = C).
    let allowed: UInt16
    let highlighted: Set<Int>
    @Environment(\.voltaAccent) private var accent
    @Environment(\.voltaPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Canvas { context, size in
            // Piano colours in light and dark mode alike, so it reads as a keyboard.
            let white = Color(white: colorScheme == .dark ? 0.78 : 0.99)
            let dimmed = Color(white: colorScheme == .dark ? 0.52 : 0.82)
            let dimmedName = colorScheme == .dark ? 0.8 : 0.6  // both still easy to read
            let line = Color.black.opacity(0.25)
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(white))
            for pitch in PianoRollLayout.lowestPitch...PianoRollLayout.highestPitch {
                let row = CGRect(x: 0, y: layout.y(Double(pitch)) + BarRuler.height - scroll.top,
                                 width: size.width, height: PianoRollLayout.rowHeight)
                guard row.maxY > BarRuler.height, row.minY < size.height else { continue }
                let isLit = highlighted.contains(pitch)
                let isDimmed = !isLit && allowed & (1 << (pitch % 12)) == 0
                if isLit {
                    context.fill(Path(row), with: .color(accent.opacity(0.45)))
                } else if isDimmed {
                    context.fill(Path(row), with: .color(dimmed))
                }
                let isC = pitch % 12 == 0
                if PianoRollLayout.isBlackKey(pitch) {
                    context.fill(Path(CGRect(x: 0, y: row.minY + 1, width: size.width * 0.5, height: row.height - 2)),
                                 with: .color(Color(white: 0.13).opacity(isDimmed ? 0.35 : 1)))
                } else if isC || pitch % 12 == 5 {
                    // C and F have a white key right below them.
                    context.fill(Path(CGRect(x: 0, y: row.maxY - 0.5, width: size.width, height: 0.5)), with: .color(line))
                }
                context.draw(Text(TracedNote.name(of: pitch))
                                .font(.system(size: 9, weight: isC || isLit ? .bold : .regular))
                                .foregroundStyle(Color.black.opacity(isDimmed ? dimmedName : 0.8)),
                             at: CGPoint(x: size.width - 4, y: row.midY), anchor: .trailing)
            }
            // The corner beside the bar numbers, and the edge against the roll.
            context.fill(Path(CGRect(x: 0, y: 0, width: size.width, height: BarRuler.height)), with: .color(palette.canvas))
            context.fill(Path(CGRect(x: 0, y: BarRuler.height - 0.5, width: size.width, height: 0.5)),
                         with: .color(palette.text.opacity(0.12)))
            context.fill(Path(CGRect(x: size.width - 0.5, y: BarRuler.height, width: 0.5, height: size.height)),
                         with: .color(line))
        }
        .accessibilityHidden(true)
    }
}

/*
 While the host transport runs, keeps the playhead in view by turning the
 page when it nears the right edge or jumps back, as a DAW does. A view that
 already shows the playhead stays put. It watches the transport on its own, so
 the notes don't redraw on every playhead tick.
 */
private struct PlayheadFollower: View {
    @ObservedObject var transport: TracerTransport
    let layout: PianoRollLayout
    let viewportWidth: CGFloat
    let scroll: RollScroll
    let loop: Range<Double>?
    /// The time at the left edge of the page being played; nil when stopped.
    @Binding var pageStart: Double?
    let follow: (Double) -> Void

    private var shown: Double { Double(viewportWidth / layout.pointsPerSecond) }

    private func shows(_ time: Double, from start: Double) -> Bool {
        // A loop that fits needs no page turns, right up to its end.
        if let loop, loop.contains(time), loop.lowerBound >= start, loop.upperBound <= start + shown { return true }
        return time >= start && time < start + shown * 0.9
    }

    /// Where the page that shows `time` starts: just before it, or before the
    /// whole loop when that fits, so it doesn't turn again on every pass.
    private func turn(to time: Double) -> Double {
        let lead = shown * 0.1
        guard let loop, loop.contains(time) else { return time - lead }
        let room = shown - (loop.upperBound - loop.lowerBound)
        return room > 0 ? loop.lowerBound - min(lead, room / 2) : time - lead
    }

    var body: some View {
        Color.clear
            .onChange(of: transport.playhead) { _, playhead in
                guard transport.isMoving else { return }
                let time = max(0, playhead)
                let start = pageStart ?? layout.seconds(atX: scroll.left)
                if shows(time, from: start) {
                    if pageStart == nil { pageStart = start }
                } else {
                    let turned = max(0, turn(to: time))
                    pageStart = turned
                    follow(turned)
                }
            }
            .onChange(of: transport.isMoving) { _, moving in
                if !moving { pageStart = nil }
            }
    }
}

/*
 Bar numbers along the top of the roll, matching the host's: bar 1 starts
 where the host's bar 1 does, at its tempo and time signature. The host's loop
 is tinted when it's on. Clicking or dragging along it moves the host's
 playhead, once the host is set up to let it; if the playhead doesn't follow,
 it says how.
 */
private struct BarRuler: View {
    static let height: CGFloat = 16
    let meter: HostMeter
    let loop: Range<Double>?
    let layout: PianoRollLayout
    /// Not observed: only read once a move has had time to arrive.
    let transport: TracerTransport
    @Binding var isScrubbing: Bool
    @GestureState private var isPressed = false
    @State private var isHovering = false
    /// Where the playhead was before the press that's moving it.
    @State private var pressPlayhead: Double?
    @State private var landing: Task<Void, Never>?
    /// Where along the ruler to explain why the playhead didn't move.
    @State private var helpX: CGFloat?
    @Environment(\.voltaAccent) private var accent
    @Environment(\.voltaPalette) private var palette

    private var scrub: some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($isPressed) { _, pressed, _ in pressed = true }
            .onChanged {
                if pressPlayhead == nil {
                    pressPlayhead = transport.playhead
                    landing?.cancel()
                }
                movePlayhead(toX: $0.location.x)
            }
            .onEnded {
                let target = movePlayhead(toX: $0.location.x)
                checkLanding(target: target, from: pressPlayhead ?? transport.playhead, x: $0.location.x)
                pressPlayhead = nil
            }
    }

    @discardableResult
    private func movePlayhead(toX x: CGFloat) -> Double {
        let seconds = max(0, layout.seconds(atX: x))
        PlayheadLink.shared.movePlayhead(toSeconds: seconds, beat: meter.beats(atSeconds: seconds))
        return seconds
    }

    /// Once a move has had time to arrive, corrects one that landed off, or
    /// says how to set up a host that didn't follow.
    private func checkLanding(target: Double, from before: Double, x: CGFloat) {
        landing?.cancel()
        landing = Task {
            // A corrected move is checked again; four covers every guess.
            for attempt in 0..<4 {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                let landed = transport.playhead, isPlaying = transport.isMoving
                // While playing, the playhead moves whether or not the host followed.
                if attempt == 0, !isPlaying, abs(landed - before) <= 1.0e-3 {
                    if abs(target - before) > 0.1, PlayheadLink.shared.playheadStayed() { helpX = x }
                    return
                }
                guard PlayheadLink.shared.playheadLanded(atSeconds: landed, isPlaying: isPlaying) else { return }
            }
        }
    }

    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(palette.canvas))
            if isHovering || isPressed {
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(palette.text.opacity(0.08)))
            }
            if let loop {
                let start = layout.x(loop.lowerBound), end = layout.x(loop.upperBound)
                context.fill(Path(CGRect(x: start, y: 0, width: end - start, height: size.height)),
                             with: .color(accent.opacity(0.25)))
            }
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
        .contentShape(Rectangle())
        .gesture(scrub)
        .onChange(of: isPressed) { _, pressed in
            isScrubbing = pressed
            // A cancelled press never ends.
            if !pressed { pressPlayhead = nil }
        }
        .onContinuousHover { phase in
            switch phase {
            case .active:
                isHovering = true
                NSCursor.pointingHand.set()
            case .ended:
                isHovering = false
                NSCursor.arrow.set()
            }
        }
        .popover(isPresented: Binding { helpX != nil } set: { if !$0 { helpX = nil } },
                 attachmentAnchor: .rect(.rect(CGRect(x: helpX ?? 0, y: 0, width: 1, height: Self.height))),
                 arrowEdge: .bottom) { PlayheadHelpView() }
        .task {
            while !Task.isCancelled {
                PlayheadLink.shared.check()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .accessibilityHidden(true)
    }
}

/// How to let Tracer move the playhead, shown when it didn't follow.
private struct PlayheadHelpView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Playhead didn't move?").font(.headline)
            Text("**Logic Pro:** in Project Settings, Synchronization, MIDI, turn on Listen to MMC Input.")
            Text("**Ableton Live:** choose Tracer as a Control Surface in Live's MIDI settings.")
            Text("**Other DAWs:** turn on MIDI Machine Control (MMC) input, from Tracer Playhead.")
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
        .padding(16)
        .frame(width: 300, alignment: .leading)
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

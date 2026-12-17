---
priority: p2
components: [TracerExtension/Editor/TracerEditor.swift]
---
# Undo and redo for note edits

## Objective
Every note edit (move, stretch, split, merge, delete, knob change, clear) can be undone.

## Requirements
- Snapshot the note list at the start of each gesture or command; register it with the view's `UndoManager` so Command-Z and Shift-Command-Z work in the plugin window.
- Clearing recorded audio asks first (as now) and is not undoable.

## Acceptance criteria
- Moving a note and pressing Command-Z puts it back.

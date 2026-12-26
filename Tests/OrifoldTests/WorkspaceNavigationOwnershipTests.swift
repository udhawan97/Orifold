import AppKit
import Crypto
import Observation
import X509
import PDFKit
import SwiftUI
import XCTest
@testable import Orifold

@MainActor
final class WorkspaceNavigationOwnershipTests: XCTestCase {
    func testForeignAnnotationCallbackCannotReplaceSelectionOrDeleteAnotherWorkspaceNote() throws {
        let (first, firstNote, _) = try makeWorkspace()
        let (second, secondNote, undo) = try makeWorkspace()
        let firstPage = try XCTUnwrap(firstNote.page)
        let secondPage = try XCTUnwrap(secondNote.page)
        let originalModified = first.document.workspace.modifiedAt
        let view = OrifoldPDFView()
        view.document = second.combinedPDF
        let coordinator = PDFViewRepresentable.Coordinator(viewModel: second)
        coordinator.pdfView = view
        second.selectedAnnotation = secondNote

        // The previous broadcast payload must be rejected even through a direct callback.
        coordinator.jumpToAnnotation(Notification(name: .orifoldJumpToAnnotation, object: firstNote))
        XCTAssertTrue(second.selectedAnnotation === secondNote)
        coordinator.jumpToAnnotation(Notification(
            name: .orifoldJumpToAnnotation, object: first, userInfo: ["payload": firstNote]
        ))
        coordinator.jumpToAnnotation(Notification(
            name: .orifoldJumpToAnnotation, object: second, userInfo: ["payload": firstNote]
        ))
        coordinator.editAnnotation(Notification(
            name: .orifoldEditAnnotation, object: second, userInfo: ["payload": firstNote]
        ))
        XCTAssertTrue(second.selectedAnnotation === secondNote)
        undo.beginUndoGrouping()
        second.deleteSelectedAnnotation()
        undo.endUndoGrouping()

        XCTAssertTrue(firstPage.annotations.contains { $0 === firstNote })
        XCTAssertFalse(secondPage.annotations.contains { $0 === secondNote })
        XCTAssertEqual(first.document.workspace.modifiedAt, originalModified)
        undo.undo()
        XCTAssertEqual(secondPage.annotations.filter { $0.contents == "Fictional note" }.count, 1)
        XCTAssertTrue(firstPage.annotations.contains { $0 === firstNote })
    }

    func testForeignSelectionCannotMutateOrRegisterUndoInAnotherWorkspace() throws {
        let (first, note, _) = try makeWorkspace()
        let (second, _, undo) = try makeWorkspace()
        let page = try XCTUnwrap(note.page)
        let firstModified = first.document.workspace.modifiedAt
        let secondModified = second.document.workspace.modifiedAt
        second.selectedAnnotation = note

        let originalUndoAction = undo.undoActionName
        second.deleteSelectedAnnotation()
        XCTAssertEqual(undo.undoActionName, originalUndoAction)

        XCTAssertTrue(page.annotations.contains { $0 === note })
        XCTAssertEqual(first.document.workspace.modifiedAt, firstModified)
        XCTAssertEqual(second.document.workspace.modifiedAt, secondModified)
        XCTAssertNil(second.selectedAnnotation)
        XCTAssertFalse(undo.canUndo)
        XCTAssertFalse(undo.canRedo)
    }

    func testAllForeignNavigationCallbacksLeaveTheReceivingCanvasUnchanged() throws {
        let (first, firstNote, _) = try makeWorkspace()
        let (second, secondNote, _) = try makeWorkspace()
        let view = OrifoldPDFView(frame: CGRect(x: 0, y: 0, width: 600, height: 800))
        view.document = second.combinedPDF
        let coordinator = PDFViewRepresentable.Coordinator(viewModel: second)
        coordinator.pdfView = view
        second.selectedAnnotation = secondNote
        let page = try XCTUnwrap(view.currentPage)
        let selection = PDFSelection(document: second.combinedPDF)
        view.setCurrentSelection(selection, animate: false)
        let currentSelection = view.currentSelection
        let form = PDFFormFieldNavigationTarget(pageIndex: 0, bounds: .zero,
                                                fieldType: PDFAnnotationWidgetSubtype.button.rawValue)
        let callbacks: [(Notification.Name, Any, (Notification) -> Void)] = [
            (.orifoldJumpToSelection, PDFSelection(document: first.combinedPDF), coordinator.jumpToSelection),
            (.orifoldJumpToPageIndex, 0, coordinator.jumpToPageIndex),
            (.orifoldJumpToFormField, form, coordinator.jumpToFormField),
            (.orifoldJumpToAnnotation, firstNote, coordinator.jumpToAnnotation),
            (.orifoldEditAnnotation, firstNote, coordinator.editAnnotation),
        ]
        for (name, payload, callback) in callbacks {
            callback(Notification(name: name, object: first, userInfo: ["payload": payload]))
            XCTAssertTrue(view.currentPage === page, name.rawValue)
            XCTAssertTrue(view.currentSelection === currentSelection, name.rawValue)
            XCTAssertTrue(second.selectedAnnotation === secondNote, name.rawValue)
        }
    }

    func testForeignEditorCannotMutateOrDirtyEitherWorkspaceOrRegisterUndo() throws {
        let (first, note, firstUndo) = try makeWorkspace()
        let (second, _, secondUndo) = try makeWorkspace()
        let firstModified = first.document.workspace.modifiedAt
        let secondModified = second.document.workspace.modifiedAt
        let before = PDFAnnotationEditSnapshot(annotation: note)
        let controller = NoteEditorViewController(
            annotation: note,
            changeHandler: { annotation, snapshot, actionName in
                second.registerAnnotationEdit(annotation, from: snapshot, actionName: actionName)
            },
            canMutate: { second.ownsAnnotation(note) }
        )
        controller.loadViewIfNeeded()
        let textView = try XCTUnwrap(descendant(NSTextView.self, in: controller.view))
        textView.string = "Foreign edit must be rejected"
        controller.viewWillDisappear()
        second.registerAnnotationEdit(note, from: before, actionName: "Foreign edit")
        XCTAssertEqual(note.contents, "Fictional note")
        XCTAssertEqual(first.document.workspace.modifiedAt, firstModified)
        XCTAssertEqual(second.document.workspace.modifiedAt, secondModified)
        XCTAssertFalse(firstUndo.canUndo)
        XCTAssertFalse(secondUndo.canUndo)
        XCTAssertFalse(secondUndo.canRedo)
    }

    func testEditorRechecksOwnershipBeforeDismissalAfterAnnotationDetaches() throws {
        let (workspace, note, undo) = try makeWorkspace()
        let page = try XCTUnwrap(note.page)
        let controller = NoteEditorViewController(
            annotation: note,
            changeHandler: { annotation, snapshot, actionName in
                workspace.registerAnnotationEdit(annotation, from: snapshot, actionName: actionName)
            },
            canMutate: { workspace.ownsAnnotation(note) }
        )
        controller.loadViewIfNeeded()
        let textView = try XCTUnwrap(descendant(NSTextView.self, in: controller.view))
        textView.string = "Stale edit must be rejected"
        page.removeAnnotation(note)
        controller.viewWillDisappear()
        XCTAssertEqual(note.contents, "Fictional note")
        XCTAssertFalse(undo.canUndo)
    }

    func testOwnedNoteEditorSupportsIndependentUndoAndRedo() throws {
        let (first, note, undo) = try makeWorkspace()
        let (second, secondNote, secondUndo) = try makeWorkspace()
        let secondModified = second.document.workspace.modifiedAt
        let controller = NoteEditorViewController(
            annotation: note,
            changeHandler: { annotation, snapshot, actionName in
                first.registerAnnotationEdit(annotation, from: snapshot, actionName: actionName)
            },
            canMutate: { first.ownsAnnotation(note) }
        )
        controller.loadViewIfNeeded()
        let textView = try XCTUnwrap(descendant(NSTextView.self, in: controller.view))
        textView.string = "Edited fictional note"
        undo.beginUndoGrouping()
        controller.viewWillDisappear()
        undo.endUndoGrouping()
        XCTAssertEqual(note.contents, "Edited fictional note")
        undo.undo()
        XCTAssertEqual(note.contents, "Fictional note")
        undo.redo()
        XCTAssertEqual(note.contents, "Edited fictional note")
        XCTAssertEqual(secondNote.contents, "Fictional note")
        XCTAssertEqual(second.document.workspace.modifiedAt, secondModified)
        XCTAssertFalse(secondUndo.canUndo)
    }

    func testInternalStampCannotBeSelectedForUserDeletion() throws {
        let (viewModel, stamp, undo) = try makeWorkspace(type: .freeText)
        let page = try XCTUnwrap(stamp.page)
        stamp.setValue("fixture", forAnnotationKey: PDFAnnotationKey(rawValue: BakeStamp.annotationKey))
        XCTAssertTrue(BakeStamp.isStamp(stamp))
        XCTAssertFalse(viewModel.ownsAnnotation(stamp))
        viewModel.selectedAnnotation = stamp
        let modified = viewModel.document.workspace.modifiedAt
        viewModel.deleteSelectedAnnotation()
        XCTAssertTrue(page.annotations.contains { $0 === stamp })
        XCTAssertNil(viewModel.selectedAnnotation)
        XCTAssertEqual(viewModel.document.workspace.modifiedAt, modified)
        XCTAssertFalse(undo.canUndo)
    }

    func testOwnedAnnotationCallbackSelectsAndDeletesWithIndependentUndo() throws {
        let (first, note, undo) = try makeWorkspace()
        let (second, secondNote, _) = try makeWorkspace()
        let page = try XCTUnwrap(note.page)
        let view = OrifoldPDFView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        let previousResponder = NSTextView(frame: NSRect(x: 0, y: 0, width: 80, height: 25))
        view.addSubview(previousResponder)
        view.document = first.combinedPDF
        let coordinator = PDFViewRepresentable.Coordinator(viewModel: first)
        coordinator.pdfView = view
        second.selectedAnnotation = secondNote
        XCTAssertTrue(window.makeFirstResponder(previousResponder))
        coordinator.jumpToAnnotation(Notification(
            name: .orifoldJumpToAnnotation, object: second, userInfo: ["payload": secondNote]
        ))
        XCTAssertTrue(window.firstResponder === previousResponder)
        let widget = PDFAnnotation(bounds: NSRect(x: 10, y: 70, width: 90, height: 20),
                                   forType: .widget, withProperties: nil)
        widget.widgetFieldType = .text
        page.addAnnotation(widget)
        coordinator.jumpToAnnotation(Notification(
            name: .orifoldJumpToAnnotation, object: first, userInfo: ["payload": widget]
        ))
        XCTAssertTrue(first.selectedAnnotation === widget)
        XCTAssertTrue(window.firstResponder === previousResponder, "Form controls retain keyboard focus")
        coordinator.jumpToAnnotation(Notification(
            name: .orifoldJumpToAnnotation, object: first, userInfo: ["payload": note]
        ))
        XCTAssertTrue(window.firstResponder === view, "Delete must reach the owning PDF canvas")
        XCTAssertTrue(first.selectedAnnotation === note)
        XCTAssertTrue(second.selectedAnnotation === secondNote)
        undo.beginUndoGrouping()
        first.deleteSelectedAnnotation()
        undo.endUndoGrouping()
        XCTAssertFalse(page.annotations.contains { $0 === note })
        undo.undo()
        XCTAssertEqual(page.annotations.filter { $0.contents == "Fictional note" }.count, 1)
        XCTAssertTrue(first.ownsAnnotation(try XCTUnwrap(first.selectedAnnotation)))
        undo.redo()
        XCTAssertFalse(page.annotations.contains { $0.contents == "Fictional note" })
        undo.undo()
        XCTAssertEqual(page.annotations.filter { $0.contents == "Fictional note" }.count, 1)
        XCTAssertTrue(secondNote.page?.annotations.contains { $0 === secondNote } == true)
    }

    func testRecreatingContentViewDoesNotReplaceLiveSaveProviders() throws {
        let (vm, note, undo) = try makeWorkspace(type: .freeText, serializeNote: true)
        vm.selectedAnnotation = note
        undo.beginUndoGrouping()
        vm.deleteSelectedAnnotation()
        undo.endUndoGrouping()
        // A document update can construct a new View value without installing its state.
        let reconciling = ContentView(document: vm.document)
        try withExtendedLifetime(reconciling) {
            let snapshot = try vm.document.snapshot(contentType: .pdf)
            let data = try XCTUnwrap(snapshot.memberPDFData.values.first)
            let pdf = try XCTUnwrap(PDFDocument(data: data))
            XCTAssertTrue(try XCTUnwrap(pdf.page(at: 0)).annotations.isEmpty)
        }
        undo.undo()
        let nextView = ContentView(document: vm.document)
        try withExtendedLifetime(nextView) {
            let snapshot = try vm.document.snapshot(contentType: .pdf)
            let data = try XCTUnwrap(snapshot.memberPDFData.values.first)
            let pdf = try XCTUnwrap(PDFDocument(data: data))
            XCTAssertTrue(try XCTUnwrap(pdf.page(at: 0)).annotations.contains { $0.contents == "Fictional note" })
        }
    }

    func testImportedStickyNoteAndItsPopupStayDeletedAcrossSaveAndExport() throws {
        let pdf = PDFDocument()
        let page = PDFPage()
        pdf.insert(page, at: 0)
        for (x, body) in [(60, "First note"), (245, "Keep me")] {
            let note = PDFAnnotation(bounds: CGRect(x: x, y: 220, width: 30, height: 30), forType: .text, withProperties: nil)
            note.contents = body
            page.addAnnotation(note)
        }
        let wrapper = FileWrapper(regularFileWithContents: try XCTUnwrap(PDFSerializer.data(from: pdf)))
        let doc = try WorkspaceDocument(testingFile: wrapper, contentType: .pdf)
        let vm = WorkspaceViewModel(document: doc)
        let undo = UndoManager()
        undo.groupsByEvent = false
        vm.undoManager = undo
        let loaded = try XCTUnwrap(vm.loadedPDFs.first?.1.page(at: 0))
        let target = try XCTUnwrap(loaded.annotations.first { $0.type == "Text" && $0.contents == "First note" })
        XCTAssertEqual(loaded.annotations.filter { $0.type == "Popup" }.count, 2)
        vm.selectedAnnotation = target
        undo.beginUndoGrouping()
        vm.deleteSelectedAnnotation()
        undo.endUndoGrouping()
        XCTAssertEqual(loaded.annotations.filter { $0.type == "Popup" }.count, 1)
        let firstSave = try doc.savedFileWrapper(from: doc.snapshot(contentType: .pdf))
        let firstReopen = WorkspaceViewModel(document: try WorkspaceDocument(testingFile: firstSave, contentType: .pdf))
        let firstPage = try XCTUnwrap(firstReopen.loadedPDFs.first?.1.page(at: 0))
        XCTAssertFalse(firstPage.annotations.contains { $0.contents == "First note" })
        XCTAssertEqual(firstPage.annotations.filter { $0.type == "Popup" }.count, 1)
        undo.undo()
        XCTAssertEqual(loaded.annotations.filter { $0.type == "Popup" }.count, 2)
        undo.redo()
        let saved = try doc.savedFileWrapper(from: doc.snapshot(contentType: .pdf))
        let reopened = WorkspaceViewModel(document: try WorkspaceDocument(testingFile: saved, contentType: .pdf))
        let exported = try XCTUnwrap(PDFDocument(data: vm.dataForPDFExport()))
        for current in [loaded, try XCTUnwrap(reopened.loadedPDFs.first?.1.page(at: 0)), try XCTUnwrap(exported.page(at: 0))] {
            XCTAssertFalse(current.annotations.contains { $0.contents == "First note" })
            XCTAssertEqual(current.annotations.filter { $0.type == "Popup" }.count, 1)
            XCTAssertEqual(current.annotations.filter { $0.type == "Text" && $0.contents == "Keep me" }.count, 1)
        }
    }

    func testAmbiguousOrMissingPopupNeverDeletesAnotherNotesContent() throws {
        let pdf = PDFDocument()
        let page = PDFPage()
        pdf.insert(page, at: 0)
        let shared = CGRect(x: 300, y: 300, width: 100, height: 80)
        for x in [50, 150] {
            let note = PDFAnnotation(bounds: CGRect(x: x, y: 220, width: 30, height: 30), forType: .text, withProperties: nil)
            note.contents = "Note \(x)"
            note.popup = PDFAnnotation(bounds: shared, forType: .popup, withProperties: nil)
            page.addAnnotation(note)
        }
        let wrapper = FileWrapper(regularFileWithContents: try XCTUnwrap(PDFSerializer.data(from: pdf)))
        let doc = try WorkspaceDocument(testingFile: wrapper, contentType: .pdf)
        let vm = WorkspaceViewModel(document: doc)
        let undo = UndoManager()
        vm.undoManager = undo
        let live = try XCTUnwrap(vm.loadedPDFs.first?.1.page(at: 0))
        let popups = live.annotations.filter { $0.type == "Popup" }
        XCTAssertEqual(popups.count, 2)
        let first = try XCTUnwrap(popups.first)
        let last = try XCTUnwrap(popups.last)
        XCTAssertEqual(first.bounds, last.bounds)
        let target = try XCTUnwrap(live.annotations.first { $0.type == "Text" })
        XCTAssertFalse(vm.ownsAnnotation(first))
        let contents = last.contents
        let key = PDFAnnotationKey(rawValue: "/OrifoldAnnotationID")
        let identity = target.value(forAnnotationKey: key) as? String
        for removeFirst in [false, true] {
            if removeFirst { live.removeAnnotation(first) }
            vm.selectedAnnotation = target
            vm.deleteSelectedAnnotation()
            XCTAssertEqual(target.value(forAnnotationKey: key) as? String, identity)
            XCTAssertTrue(live.annotations.contains { $0 === target })
            XCTAssertTrue(live.annotations.contains { $0 === last })
            XCTAssertEqual(last.contents, contents)
            XCTAssertFalse(undo.canUndo)
        }
    }

    func testAnnotationUndoAvailabilityRefreshesOnlyItsOwnWindow() throws {
        let (vm, note, undo) = try makeWorkspace(type: .freeText)
        let (other, _, otherUndo) = try makeWorkspace()
        func observeHistory(_ model: WorkspaceViewModel) -> XCTestExpectation {
            let changed = XCTestExpectation(description: "Refresh annotation history commands")
            withObservationTracking {
                _ = model.hasUnsavedChanges
            } onChange: {
                changed.fulfill()
            }
            return changed
        }
        let unrelated = observeHistory(other)
        unrelated.isInverted = true
        vm.selectedAnnotation = note
        undo.beginUndoGrouping()
        vm.deleteSelectedAnnotation()
        // A menu read during the edit must refresh when the group actually closes.
        let deleted = observeHistory(vm)
        undo.endUndoGrouping()
        XCTAssertEqual(XCTWaiter.wait(for: [deleted], timeout: 0.1), .completed)
        XCTAssertTrue(vm.hasUnsavedChanges)
        let undone = observeHistory(vm)
        vm.performUndoCommand()
        XCTAssertEqual(XCTWaiter.wait(for: [undone], timeout: 0.1), .completed)
        XCTAssertTrue(undo.canRedo)
        let redone = observeHistory(vm)
        vm.performRedoCommand()
        XCTAssertEqual(XCTWaiter.wait(for: [redone], timeout: 0.1), .completed)
        XCTAssertTrue(undo.canUndo)
        XCTAssertFalse(otherUndo.canUndo)
        XCTAssertEqual(XCTWaiter.wait(for: [unrelated], timeout: 0.01), .completed)
    }

    private var saveFocusedForm: (() -> Void)?

    @objc private func saveFromMenu(_ sender: NSMenuItem) {
        saveFocusedForm?()
    }

    private func key(_ code: UInt16, _ text: String, in window: NSWindow,
                     _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code
        ))
    }

    func testReaderModeTabTypingAndImmediateKeyboardSaveKeepLastKeyAndNote() throws {
        let (model, note, _) = try makeWorkspace()
        let page = try XCTUnwrap(note.page)
        let field = PDFAnnotation(bounds: CGRect(x: 60, y: 320, width: 220, height: 32),
                                  forType: .widget, withProperties: nil)
        field.widgetFieldType = .text
        field.fieldName = "Response"
        field.widgetStringValue = "Initial"
        page.addAnnotation(field)
        model.isReaderMode = true
        model.rebuild()
        let host = NSHostingView(rootView: PDFViewRepresentable(viewModel: model))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 640, height: 780),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil; saveFocusedForm = nil }
        host.layoutSubtreeIfNeeded()
        let canvas = try XCTUnwrap(descendant(OrifoldPDFView.self, in: host))
        canvas.go(to: page)
        XCTAssertTrue(window.makeFirstResponder(canvas))
        model.selectedAnnotation = note
        let menu = NSMenu()
        let item = menu.addItem(withTitle: "Save", action: #selector(saveFromMenu(_:)), keyEquivalent: "s")
        item.target = self
        var saved: FileWrapper?
        saveFocusedForm = {
            do {
                let snapshot = try model.document.snapshot(contentType: .pdf)
                saved = try model.document.savedFileWrapper(from: snapshot)
            } catch { XCTFail(error.localizedDescription) }
        }
        window.sendEvent(try key(48, "\t", in: window))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(editor.isDescendant(of: canvas))
        editor.selectAll(nil)
        window.sendEvent(try key(40, "k", in: window))
        window.sendEvent(try key(6, "z", in: window))
        window.sendEvent(try key(51, "\u{7f}", in: window))
        window.sendEvent(try key(16, "y", in: window))
        XCTAssertTrue(menu.performKeyEquivalent(with: try key(1, "s", in: window, .command)))
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertTrue(page.annotations.contains { $0 === note })
        let bytes = try XCTUnwrap(saved?.regularFileContents)
        let pdf = try XCTUnwrap(PDFDocument(data: bytes))
        XCTAssertEqual(PDFFormSupport.supportedAnswers(in: pdf).first?.stringValue, "ky")
        let release = window.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: false)
        XCTAssertNil(release)
    }

    func testTabToCheckboxThenDeleteLeavesPreviousPageNoteIntact() throws {
        let (model, note, undo) = try makeWorkspace()
        let page = try XCTUnwrap(note.page)
        let second = try XCTUnwrap(model.loadedPDFs.first?.1.page(at: 1))
        let checkbox = PDFAnnotation(bounds: NSRect(x: 24, y: 50, width: 20, height: 20),
                                     forType: .widget, withProperties: nil)
        checkbox.widgetFieldType = .button
        checkbox.widgetControlType = .checkBoxControl
        checkbox.fieldName = "Fictional consent"
        second.addAnnotation(checkbox)
        let text = PDFAnnotation(bounds: CGRect(x: 50, y: 290, width: 160, height: 30),
                                 forType: .widget, withProperties: nil)
        text.widgetFieldType = .text
        text.fieldName = "Comments"
        page.addAnnotation(text)
        model.rebuild()
        XCTAssertTrue(model.hasFillableFormFields)
        let host = NSHostingView(rootView: PDFViewRepresentable(viewModel: model))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let canvas = try XCTUnwrap(descendant(OrifoldPDFView.self, in: host))
        NotificationCenter.default.postWorkspaceCommand(.orifoldJumpToAnnotation, to: model, payload: note)
        XCTAssertTrue(model.selectedAnnotation === note)
        XCTAssertTrue(window.firstResponder === canvas)
        window.sendEvent(try key(48, "\t", in: window))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(window.firstResponder is NSTextView)
        NSApp.sendEvent(try key(48, "\u{19}", in: window, .shift))
        XCTAssertEqual(model.selectedFormFieldIndex, 1)
        XCTAssertNil(model.selectedAnnotation)
        XCTAssertTrue(window.firstResponder === canvas)
        window.sendEvent(try key(49, " ", in: window))
        XCTAssertEqual(checkbox.buttonWidgetState, .onState)
        undo.undo()
        XCTAssertEqual(checkbox.buttonWidgetState, .offState)
        window.sendEvent(try key(51, "\u{7f}", in: window))
        XCTAssertTrue(page.annotations.contains { $0 === note })
        XCTAssertTrue(second.annotations.contains { $0 === checkbox })
    }

    func testOverlappingOrDetachedFormTargetsNeverReceiveDeferredTextFocus() throws {
        let (model, note, _) = try makeWorkspace()
        let page = try XCTUnwrap(note.page)
        let bounds = CGRect(x: 50, y: 290, width: 160, height: 30)
        let fields = ["First", "Second"].map { name in
            let field = PDFAnnotation(bounds: bounds, forType: .widget, withProperties: nil)
            field.widgetFieldType = .text
            field.fieldName = name
            page.addAnnotation(field)
            return field
        }
        model.rebuild()
        let host = NSHostingView(rootView: PDFViewRepresentable(viewModel: model))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let canvas = try XCTUnwrap(descendant(OrifoldPDFView.self, in: host))
        XCTAssertTrue(window.makeFirstResponder(canvas))
        model.selectNextFormField()
        XCTAssertNil(canvas.keyboardWidget)
        page.removeAnnotation(fields[1])
        model.rebuild()
        model.selectNextFormField()
        XCTAssertTrue(canvas.keyboardWidget === fields[0])
        page.removeAnnotation(fields[0])
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(window.firstResponder === canvas)
    }

    func testSelectedNoteDeletionUndoAndRedoResolveCurrentPageAfterEachStructuralRestore() throws {
        for operation in ["move", "delete", "duplicate"] {
            let (workspace, note, undo) = try makeWorkspace(type: .freeText)
            let originalPage = try XCTUnwrap(note.page)
            let ref = try XCTUnwrap(workspace.document.workspace.pageOrder.first)
            workspace.selectedAnnotation = note
            undo.beginUndoGrouping()
            workspace.deleteSelectedAnnotation()
            undo.endUndoGrouping()
            undo.beginUndoGrouping()
            switch operation {
            case "move": XCTAssertTrue(workspace.movePage(ref, toIndex: 2))
            case "delete": workspace.deletePage(try XCTUnwrap(workspace.document.workspace.pageOrder.last))
            default: workspace.duplicatePages([ref])
            }
            undo.endUndoGrouping()
            undo.undo()
            let livePage = try XCTUnwrap(workspace.loadedPDFs.first?.1.page(at: 0))
            XCTAssertFalse(livePage === originalPage, operation)
            XCTAssertFalse(livePage.annotations.contains { $0.contents == "Fictional note" }, operation)
            undo.undo()
            let restored = try XCTUnwrap(livePage.annotations.first { $0.contents == "Fictional note" }, operation)
            XCTAssertTrue(workspace.selectedAnnotation === restored, operation)
            XCTAssertTrue(workspace.ownsAnnotation(restored), operation)
            XCTAssertGreaterThan(try exportedDarkPixelCount(workspace), 0, operation)
            let saved = try workspace.document.savedFileWrapper(from: workspace.document.snapshot(contentType: .pdf))
            let reopened = try WorkspaceDocument(testingFile: saved, contentType: .pdf)
            let savedPage = try XCTUnwrap(PDFDocument(data: try XCTUnwrap(reopened.memberPDFData.values.first))?.page(at: 0))
            XCTAssertEqual(savedPage.annotations.filter { $0.contents == "Fictional note" }.count, 1, operation)
            undo.redo()
            XCTAssertFalse(livePage.annotations.contains { $0.contents == "Fictional note" }, operation)
            XCTAssertEqual(try exportedDarkPixelCount(workspace), 0, operation)
            undo.undo()
            XCTAssertEqual(livePage.annotations.filter { $0.contents == "Fictional note" }.count, 1, operation)
        }
    }

    func testSignatureDeletionRestoresPlacementAnnotationAndCachedIdentityExactlyOnceAfterStructuralUndo() throws {
        let (workspace, note, undo) = try makeWorkspace()
        let page = try XCTUnwrap(note.page)
        page.removeAnnotation(note)
        let image = try SignatureAppearanceRenderer.pngData(
            for: .typedName("Fictional Signer"), size: CGSize(width: 240, height: 80), scale: 2
        )
        workspace.beginCryptographicSignaturePlacement(
            imageData: image, signerName: "Fictional Signer", signerIdentityRef: "fictional identity",
            reason: "Review", location: "Fixture", contactInfo: "fictional@example.invalid",
            timestampRequested: false, identity: try expiredIdentity(), certificateProfileID: nil
        )
        undo.beginUndoGrouping()
        let annotation = try XCTUnwrap(workspace.placeSignature(imageData: image, at: CGPoint(x: 200, y: 200), on: page))
        undo.endUndoGrouping()
        undo.removeAllActions()
        let placement = try XCTUnwrap(workspace.document.workspace.signatures.first)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let expectedPlacement = try encoder.encode(placement)
        undo.beginUndoGrouping()
        workspace.deleteSelectedAnnotation()
        undo.endUndoGrouping()
        XCTAssertTrue(workspace.document.workspace.signatures.isEmpty)
        let annotationID = try XCTUnwrap(annotation.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/OrifoldAnnotationID")) as? String)
        undo.beginUndoGrouping()
        workspace.deletePage(try XCTUnwrap(workspace.document.workspace.pageOrder.last))
        undo.endUndoGrouping()
        undo.undo()
        let livePage = try XCTUnwrap(workspace.loadedPDFs.first?.1.page(at: 0))
        XCTAssertFalse(livePage === page)
        for _ in 0..<2 {
            undo.undo()
            let restored = try XCTUnwrap(livePage.annotations.first { workspace.signaturePlacementID(for: $0) == placement.id })
            XCTAssertFalse(restored === annotation)
            XCTAssertTrue(workspace.selectedAnnotation === restored)
            XCTAssertTrue(workspace.ownsAnnotation(restored))
            XCTAssertEqual(restored.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/OrifoldAnnotationID")) as? String, annotationID)
            XCTAssertEqual(livePage.annotations.filter { workspace.signaturePlacementID(for: $0) == placement.id }.count, 1)
            XCTAssertEqual(workspace.document.workspace.signatures.count, 1)
            XCTAssertEqual(try encoder.encode(try XCTUnwrap(workspace.document.workspace.signatures.first)), expectedPlacement)
            XCTAssertEqual(restored.value(forAnnotationKey: WorkspaceViewModel.signaturePlacementAnnotationKey) as? String,
                           placement.id.uuidString)
            workspace.exportError = nil
            workspace.signAndExportCryptographicPDF(timestampRequested: false)
            XCTAssertEqual(workspace.exportError?.message, L10n.string("error.export.identityExpired"),
                           "the restored in-memory identity must resolve without a Keychain/profile fallback")
            XCTAssertGreaterThan(try exportedDarkPixelCount(workspace), 0)
            undo.redo()
            XCTAssertTrue(workspace.document.workspace.signatures.isEmpty)
            XCTAssertFalse(livePage.annotations.contains { workspace.signaturePlacementID(for: $0) == placement.id })
            XCTAssertEqual(try exportedDarkPixelCount(workspace), 0)
        }
    }

    private struct ExpiredIdentity: SigningIdentity {
        let certificate: Certificate
        let chain: [Certificate] = []
        let signatureAlgorithm: SignatureAlgorithm = .ecdsaP256SHA256
        func sign(_ data: Data) throws -> Data {
            XCTFail("an expired fixture identity must never sign")
            return Data()
        }
    }

    private func expiredIdentity() throws -> ExpiredIdentity {
        let key = Certificate.PrivateKey(P256.Signing.PrivateKey())
        let name = try DistinguishedName { CommonName("Fictional expired fixture") }
        return ExpiredIdentity(certificate: try Certificate(
            version: .v3, serialNumber: .init(), publicKey: key.publicKey,
            notValidBefore: Date().addingTimeInterval(-259200),
            notValidAfter: Date().addingTimeInterval(-86400), issuer: name, subject: name,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true, nonRepudiation: true))
            }, issuerPrivateKey: key
        ))
    }

    private func exportedDarkPixelCount(_ workspace: WorkspaceViewModel) throws -> Int {
        let pdf = try XCTUnwrap(PDFDocument(data: workspace.dataForPDFExport()))
        let page = try XCTUnwrap(pdf.page(at: 0))
        let image = page.thumbnail(of: NSSize(width: 306, height: 396), for: .mediaBox)
        let pixels = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        var count = 0
        for y in 0..<pixels.pixelsHigh {
            for x in 0..<pixels.pixelsWide {
                guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if color.alphaComponent > 0.5, min(color.redComponent, color.greenComponent, color.blueComponent) < 0.5 {
                    count += 1
                }
            }
        }
        return count
    }

    private func descendant<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        return view.subviews.lazy.compactMap { self.descendant(type, in: $0) }.first
    }

    private func makeWorkspace(type: PDFAnnotationSubtype = .text, serializeNote: Bool = false) throws -> (WorkspaceViewModel, PDFAnnotation, UndoManager) {
        let pdf = PDFDocument()
        pdf.insert(PDFPage(), at: 0)
        pdf.insert(PDFPage(), at: 1)
        let note = PDFAnnotation(bounds: CGRect(x: 20, y: 20, width: 24, height: 24),
                                 forType: type, withProperties: nil)
        note.contents = "Fictional note"
        if type == .freeText {
            note.bounds = CGRect(x: 20, y: 20, width: 200, height: 40)
            note.font = .systemFont(ofSize: 18)
            note.fontColor = .black
            note.color = .clear
        }
        if serializeNote { pdf.page(at: 0)?.addAnnotation(note) }
        let wrapper = FileWrapper(regularFileWithContents: try XCTUnwrap(PDFSerializer.data(from: pdf)))
        let document = try WorkspaceDocument(testingFile: wrapper, contentType: .pdf)
        let viewModel = WorkspaceViewModel(document: document)
        let page = try XCTUnwrap(viewModel.loadedPDFs.first?.1.page(at: 0))
        if !serializeNote { page.addAnnotation(note) }
        let liveNote = try XCTUnwrap(page.annotations.first { $0.type == note.type })
        let undo = UndoManager()
        undo.groupsByEvent = false
        viewModel.undoManager = undo
        return (viewModel, liveNote, undo)
    }
}

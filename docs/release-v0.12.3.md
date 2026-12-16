# v0.12.3 — Keep edits with the right document

Release title: `v0.12.3 Orifold — Keep edits with the right document`

## Release Notes

This maintenance update focuses on document safety when you switch windows,
rearrange pages or export a file. Orifold remains a beta for macOS 14 and later.

- Changing a word on a detected, left-aligned horizontal line keeps the first
  letter and baseline in place when Orifold can read the original position.
  This also works when you edit the line again. Moving or resizing a box
  yourself still takes precedence.
- Orifold now rejects SHA-1 for digital signatures. You can still open older
  PDFs. “SHA-1 unsupported” means Orifold cannot verify the signature or
  confirm the signer. It does not establish that someone changed the file.
- Saving an edited or cleared, prefilled text field now checks that the new
  answer survived in the PDF. Locking form answers paints the field once,
  so the previous answer no longer shows through.
- Editing a note, deleting it or undoing a change stays with the owning workspace.
  Undo and Redo follow annotation changes without requiring a window switch.
  Tabbing to a form field clears the previous selection so Delete cannot
  remove a note you left behind.
- Saving keeps deleted notes out of the reopened PDF. Deleting a sticky note
  also removes its linked popup. If the link is ambiguous, Orifold stops the
  deletion. For sensitive information, use redaction and check a separate copy.
- Rich-text export stops if it would restore the old page order. Use PDF to keep
  the visible order, or undo the move before exporting to the original format.
- Deleting a page and duplicating another no longer puts the original source
  back into an editable save just because the page counts match. Export to
  the original source format stops if it would silently flatten the file.
- Save and Export use the same bookmark overrides. Page moves between documents
  stop if forms, committed text edits or an unverified final-page attachment
  catalog would put the content at risk.

## Installation and recovery

Keep a copy of your originals. Follow the [installation guide](https://github.com/udhawan97/Orifold#install)
or use the Mac download attached to the release. Compare the disk image with
its matching SHA-256 file before opening. To roll back, keep documents made with
this version separate and use the [previous build](https://github.com/udhawan97/Orifold/releases/tag/v0.12.2).

## Known limits

Check saved form answers in a second viewer before submission. Visual text
replacement can leave the original searchable. Use the dedicated redaction
tool and inspect sensitive output. Keep source files when moving a document’s
last page. Transfer of all document-level metadata is unverified.

The inspector translates six common annotation types. Other types can still
show their PDF names.

The standard distribution uses ad-hoc signing unless a Developer ID is configured.
macOS may require approval at first launch. A valid local signature alone does
not establish Apple notarization.

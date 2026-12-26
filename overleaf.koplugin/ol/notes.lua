--[[--
Which highlights are notes, and which of them still have to be sent. See
"Stored state" in main.lua for the fields the plugin adds to highlights.

No dependency on KOReader's UI.
]]

local Notes = {}

--- Whether a highlight is a note or suggested edit made on the reader. (Page
-- bookmarks, which can have a note too, have no drawer.)
function Notes.isNote(item)
    return item.drawer and item.text and item.text ~= "" and not item.overleaf_imported
        and (item.overleaf_replacement or (item.note and item.note ~= "")) and true or false
end

--- Splits a comment into the line Feedback:comment() may have put in front of
-- it ("[On: ...]", or "") and the text the user wrote.
function Notes.splitComment(content)
    local prefix = content:match('^%[On: ".-"%]\n') or ""
    return prefix, content:sub(#prefix + 1)
end

--- Whether a note still has to be sent: it never was, or it is a sent
-- comment whose note was changed since.
function Notes.isPending(item)
    if not Notes.isNote(item) then return false end
    if not item.overleaf_sent then return true end
    return item.overleaf_sent_note ~= nil and item.note ~= item.overleaf_sent_note
end

--- Whether it is a highlight without a note, which Overleaf has no use for.
function Notes.isPlainHighlight(item)
    return item.drawer and (item.note or "") == "" and not item.overleaf_replacement
        and not item.overleaf_sent and not item.overleaf_imported and true or false
end

--- The notes that still have to be sent.
function Notes.pendingNotes(annotations)
    local pending = {}
    for _i, item in ipairs(annotations or {}) do
        if Notes.isPending(item) then table.insert(pending, item) end
    end
    return pending
end

--- All notes and suggested edits, sent or not.
function Notes.allNotes(annotations)
    local notes = {}
    for _i, item in ipairs(annotations or {}) do
        if Notes.isNote(item) then table.insert(notes, item) end
    end
    return notes
end

return Notes

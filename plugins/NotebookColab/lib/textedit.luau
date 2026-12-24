--!strict

export type UndoEntry = {
	text: string,
	cursor: number,
	anchor: number,
}

export type EditorState = {
	cursor: number,
	anchor: number,
	undo: { UndoEntry },
	redo: { UndoEntry },
	last_edit_at: number,
}

export type EditEvent = {
	from: number,
	to: number,
	text: string,
	cursor: number?,
	len: number,
}

local TextEdit = {}

TextEdit.MAX_UNDO = 200

local function next_utf8_char(s: string, i: number, len: number): (number, number)
	local b = string.byte(s, i)
	if b < 0x80 then
		return i + 1, 1
	elseif b < 0xC0 then
		return i + 1, 1
	elseif b < 0xE0 then
		return math.min(i + 2, len + 1), 1
	elseif b < 0xF0 then
		return math.min(i + 3, len + 1), 1
	end
	return math.min(i + 4, len + 1), 2
end

function TextEdit.utf16_len(s: string): number
	local len = #s
	local i = 1
	local units = 0
	while i <= len do
		local next_i, u = next_utf8_char(s, i, len)
		units += u
		i = next_i
	end
	return units
end

function TextEdit.utf16_to_byte(s: string, offset16: number): number
	if offset16 <= 0 then
		return 1
	end
	local len = #s
	local i = 1
	local units = 0
	while i <= len do
		if units >= offset16 then
			return i
		end
		local next_i, u = next_utf8_char(s, i, len)
		if units + u > offset16 then
			return i
		end
		units += u
		i = next_i
	end
	return len + 1
end

function TextEdit.splice16(s: string, from16: number, to16: number, insert: string): (string, number)
	local total16 = TextEdit.utf16_len(s)
	local clamped_from = math.clamp(from16, 0, total16)
	local clamped_to = math.clamp(to16, clamped_from, total16)
	local b_from = TextEdit.utf16_to_byte(s, clamped_from)
	local b_to = TextEdit.utf16_to_byte(s, clamped_to)
	if b_to < b_from then
		b_to = b_from
	end
	local prefix = string.sub(s, 1, b_from - 1)
	local suffix = string.sub(s, b_to)
	local next_text = prefix .. insert .. suffix
	local next_cursor = TextEdit.utf16_len(prefix) + TextEdit.utf16_len(insert)
	return next_text, next_cursor
end

function TextEdit.new_editor(cursor: number?): EditorState
	local c = if cursor ~= nil and cursor > 0 then cursor else 0
	return {
		cursor = c,
		anchor = c,
		undo = {},
		redo = {},
		last_edit_at = 0,
	}
end

local function push_bounded(stack: { UndoEntry }, entry: UndoEntry)
	table.insert(stack, entry)
	while #stack > TextEdit.MAX_UNDO do
		table.remove(stack, 1)
	end
end

function TextEdit.apply_edit(src: string, editor: EditorState, ev: EditEvent, now_ms: number?): (boolean, string)
	if ev.len ~= TextEdit.utf16_len(src) then
		return false, src
	end
	push_bounded(editor.undo, {
		text = src,
		cursor = editor.cursor,
		anchor = editor.anchor,
	})
	editor.redo = {}
	local next_src, computed_cursor = TextEdit.splice16(src, ev.from, ev.to, ev.text)
	local next_len16 = TextEdit.utf16_len(next_src)
	local next_cursor = if ev.cursor ~= nil then math.clamp(ev.cursor, 0, next_len16) else computed_cursor
	editor.cursor = next_cursor
	editor.anchor = next_cursor
	if now_ms ~= nil then
		editor.last_edit_at = now_ms
	end
	return true, next_src
end

function TextEdit.undo(src: string, editor: EditorState): (boolean, string)
	if #editor.undo == 0 then
		return false, src
	end
	local prev = table.remove(editor.undo) :: UndoEntry
	push_bounded(editor.redo, {
		text = src,
		cursor = editor.cursor,
		anchor = editor.anchor,
	})
	editor.cursor = prev.cursor
	editor.anchor = prev.anchor
	return true, prev.text
end

function TextEdit.redo(src: string, editor: EditorState): (boolean, string)
	if #editor.redo == 0 then
		return false, src
	end
	local nxt = table.remove(editor.redo) :: UndoEntry
	push_bounded(editor.undo, {
		text = src,
		cursor = editor.cursor,
		anchor = editor.anchor,
	})
	editor.cursor = nxt.cursor
	editor.anchor = nxt.anchor
	return true, nxt.text
end

return TextEdit

-- Undo behavior tests for ipynb.nvim
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_undo.lua

local h = require("tests.helpers")

print("")
print(string.rep("=", 60))
print("Running undo behavior tests")
print(string.rep("=", 60))
print("")

--- Helper to make a change to the current cell
---@param prefix string Text to prepend to cell content
local function make_change(prefix)
	local current = h.get_edit_buffer_content()
	h.set_edit_content(prefix .. "\n" .. current)
	vim.api.nvim_exec_autocmds("TextChanged", { buffer = h.get_edit_buf() })
	vim.wait(50)
end

--------------------------------------------------------------------------------
-- Test 1.1: Single Edit Session Undo
-- Enter cell, make changes, exit, undo once
-- Expected: Changes revert in one undo
--------------------------------------------------------------------------------
h.run_test("single_insert_session_undo", function()
	h.open_notebook("simple.ipynb")
	local original = h.get_cell_content(1)

	-- Enter cell and make changes
	h.enter_cell(1)
	h.assert_true(h.is_in_edit_float(), "Should be in edit float")

	-- Make changes using direct buffer manipulation
	make_change("AAA BBB CCC")

	-- Verify content changed
	local modified = h.get_cell_content(1)
	h.assert_true(modified ~= original, "Content should be modified after edit")
	h.assert_true(modified:match("AAA"), "Should contain AAA")
	h.assert_true(modified:match("BBB"), "Should contain BBB")
	h.assert_true(modified:match("CCC"), "Should contain CCC")

	h.exit_cell()

	-- Single undo should revert changes
	h.undo()
	local after_undo = h.get_cell_content(1)
	h.assert_eq(after_undo, original, "Single undo should revert edit session")
end)

--------------------------------------------------------------------------------
-- Test 1.2: Multi-Cell Edit Undo Chain
-- Edit cell A, exit. Edit cell B, exit. Edit cell A again, exit.
-- Undo three times - each should revert one edit session in reverse order.
--------------------------------------------------------------------------------
h.run_test("multi_cell_undo_chain", function()
	h.open_notebook("simple.ipynb")

	local original_a = h.get_cell_content(1)
	local original_b = h.get_cell_content(2)

	-- Edit cell 1 (A)
	h.enter_cell(1)
	make_change("AAA")
	h.exit_cell()
	local after_edit_a1 = h.get_cell_content(1)
	h.assert_true(after_edit_a1:match("AAA"), "Cell 1 should have AAA")

	-- Edit cell 2 (B)
	h.enter_cell(2)
	make_change("BBB")
	h.exit_cell()
	local after_edit_b = h.get_cell_content(2)
	h.assert_true(after_edit_b:match("BBB"), "Cell 2 should have BBB")

	-- Edit cell 1 again
	h.enter_cell(1)
	make_change("CCC")
	h.exit_cell()
	local after_edit_a2 = h.get_cell_content(1)
	h.assert_true(after_edit_a2:match("CCC"), "Cell 1 should have CCC")

	-- Undo 1: should revert cell 1's second edit (CCC)
	h.undo()
	h.assert_eq(h.get_cell_content(1), after_edit_a1, "Undo 1: Cell 1 back to first edit")
	h.assert_eq(h.get_cell_content(2), after_edit_b, "Undo 1: Cell 2 unchanged")

	-- Undo 2: should revert cell 2's edit (BBB)
	h.undo()
	h.assert_eq(h.get_cell_content(1), after_edit_a1, "Undo 2: Cell 1 unchanged")
	h.assert_eq(h.get_cell_content(2), original_b, "Undo 2: Cell 2 back to original")

	-- Undo 3: should revert cell 1's first edit (AAA)
	h.undo()
	h.assert_eq(h.get_cell_content(1), original_a, "Undo 3: Cell 1 back to original")
	h.assert_eq(h.get_cell_content(2), original_b, "Undo 3: Cell 2 still original")
end)

--------------------------------------------------------------------------------
-- Test 1.3: Undo Within Edit Float
-- Enter cell, make changes, undo while still in float.
-- Expected: Edit buffer reflects original content after undo.
--------------------------------------------------------------------------------
h.run_test("undo_within_edit_float", function()
	h.open_notebook("simple.ipynb")
	local original = h.get_cell_content(1)

	h.enter_cell(1)
	make_change("NEW CONTENT")

	-- Still in edit float
	h.assert_true(h.is_in_edit_float(), "Should still be in edit float")

	-- Verify change happened
	local modified = h.get_cell_content(1)
	h.assert_true(modified:match("NEW CONTENT"), "Should have new content")

	-- Undo while in edit float (uses global_undo)
	h.undo()

	-- Edit buffer should now show original content
	local edit_content = h.get_edit_buffer_content()
	h.assert_eq(edit_content, original, "Edit buffer should reflect undo")

	-- Cell state should also be original
	h.assert_eq(h.get_cell_content(1), original, "Cell state should reflect undo")
end)

--------------------------------------------------------------------------------
-- Test 1.4: Redo After Undo
-- Make changes, undo, redo.
-- Expected: Content is restored after redo.
--------------------------------------------------------------------------------
h.run_test("undo_redo_cycle", function()
	h.open_notebook("simple.ipynb")
	local original = h.get_cell_content(1)

	h.enter_cell(1)
	make_change("REDO TEST")
	h.exit_cell()

	local modified = h.get_cell_content(1)
	h.assert_true(modified:match("REDO TEST"), "Should have modified content")

	h.undo()
	h.assert_eq(h.get_cell_content(1), original, "After undo: should be original")

	h.redo()
	h.assert_eq(h.get_cell_content(1), modified, "After redo: should be modified")
end)

--------------------------------------------------------------------------------
-- Test 1.5: Multiple Undo/Redo Cycles
-- Make multiple changes, undo all, redo all.
--------------------------------------------------------------------------------
h.run_test("multiple_undo_redo_cycles", function()
	h.open_notebook("simple.ipynb")
	local original = h.get_cell_content(1)

	-- Make 3 separate changes
	h.enter_cell(1)
	make_change("ONE")
	h.exit_cell()
	local state1 = h.get_cell_content(1)

	h.enter_cell(1)
	make_change("TWO")
	h.exit_cell()
	local state2 = h.get_cell_content(1)

	h.enter_cell(1)
	make_change("THREE")
	h.exit_cell()
	local state3 = h.get_cell_content(1)

	-- Undo all
	h.undo()
	h.assert_eq(h.get_cell_content(1), state2, "Undo to state2")
	h.undo()
	h.assert_eq(h.get_cell_content(1), state1, "Undo to state1")
	h.undo()
	h.assert_eq(h.get_cell_content(1), original, "Undo to original")

	-- Redo all
	h.redo()
	h.assert_eq(h.get_cell_content(1), state1, "Redo to state1")
	h.redo()
	h.assert_eq(h.get_cell_content(1), state2, "Redo to state2")
	h.redo()
	h.assert_eq(h.get_cell_content(1), state3, "Redo to state3")
end)

--------------------------------------------------------------------------------
-- Test 1.6: Multiple Insert Sessions Within Single Edit Float
-- Enter cell, insert mode -> edit -> normal, insert mode -> edit -> normal
-- Undo twice while still in edit float to verify granular undo blocks.
-- Expected: Each insert session creates a separate undo block.
--------------------------------------------------------------------------------
h.run_test("multiple_insert_sessions_in_edit_float", function()
	h.open_notebook("simple.ipynb")
	local original = h.get_cell_content(1)

	-- Enter edit float (normal mode in float)
	h.enter_cell(1)
	h.assert_true(h.is_in_edit_float(), "Should be in edit float")

	-- First insert session
	local first_edit
	vim.api.nvim_feedkeys("gg", "mtx", false)
	h.insert_text_and_esc("FIRST EDIT", "O")
	first_edit = h.get_edit_buffer_content()

	-- Verify first edit took effect (edit buffer)
	h.assert_true(first_edit:match("FIRST EDIT"), "Edit buffer should contain FIRST EDIT")

	-- Second insert session
	local second_edit
	vim.api.nvim_feedkeys("gg", "mtx", false)
	h.insert_text_and_esc("SECOND EDIT", "O")
	second_edit = h.get_edit_buffer_content()

	-- Verify second edit took effect (edit buffer)
	h.assert_true(second_edit:match("SECOND EDIT"), "Edit buffer should contain SECOND EDIT")
	h.assert_true(second_edit:match("FIRST EDIT"), "Edit buffer should still contain FIRST EDIT")

	-- Still in edit float
	h.assert_true(h.is_in_edit_float(), "Should still be in edit float")

	-- First undo: should revert second insert session only
	h.undo()
	local after_undo1 = h.get_edit_buffer_content()
	h.assert_false(after_undo1:match("SECOND EDIT"), "SECOND EDIT should be undone")
	h.assert_true(after_undo1:match("FIRST EDIT"), "FIRST EDIT should remain")

	-- Verify edit buffer also reflects the undo
	local edit_after_undo1 = h.get_edit_buffer_content()
	h.assert_false(edit_after_undo1:match("SECOND EDIT"), "Edit buffer: SECOND EDIT should be undone")
	h.assert_true(edit_after_undo1:match("FIRST EDIT"), "Edit buffer: FIRST EDIT should remain")

	-- Second undo: should revert first insert session
	h.undo()
	local after_undo2 = h.get_edit_buffer_content()
	h.assert_false(after_undo2:match("FIRST EDIT"), "FIRST EDIT should be undone")
	h.assert_eq(after_undo2, original, "Should be back to original content")

	-- Verify edit buffer matches original
	local edit_after_undo2 = h.get_edit_buffer_content()
	h.assert_eq(edit_after_undo2, original, "Edit buffer should be back to original")
end)

--------------------------------------------------------------------------------
-- Test 1.7: Undo Across Different Cells
-- Edit different cells, verify undo only affects correct cell.
--------------------------------------------------------------------------------
h.run_test("undo_isolation_between_cells", function()
	h.open_notebook("three_cells.ipynb")

	local orig1 = h.get_cell_content(1)
	local orig2 = h.get_cell_content(2)
	local orig3 = h.get_cell_content(3)

	-- Modify only cell 2
	h.enter_cell(2)
	make_change("MODIFIED")
	h.exit_cell()

	-- Verify only cell 2 changed
	h.assert_eq(h.get_cell_content(1), orig1, "Cell 1 should be unchanged")
	h.assert_true(h.get_cell_content(2):match("MODIFIED"), "Cell 2 should be modified")
	h.assert_eq(h.get_cell_content(3), orig3, "Cell 3 should be unchanged")

	-- Undo
	h.undo()

	-- All cells should be original
	h.assert_eq(h.get_cell_content(1), orig1, "Cell 1 still original after undo")
	h.assert_eq(h.get_cell_content(2), orig2, "Cell 2 back to original after undo")
	h.assert_eq(h.get_cell_content(3), orig3, "Cell 3 still original after undo")
end)

--------------------------------------------------------------------------------
-- Test 2: Undo restores cells, not just text
-- Cells 3 to 5 have the same text, so that only their identity tells them apart.
--------------------------------------------------------------------------------
local function code(id, source, text)
	return {
		id = id,
		cell_type = "code",
		metadata = { tags = { "tag of " .. id } },
		source = { source },
		execution_count = text and 7 or vim.NIL,
		outputs = text and { { output_type = "stream", name = "stdout", text = { text } } } or {},
	}
end

local CELLS = {
	code("first", "a = 1", "one"),
	code("params", "alpha = 0.1", "two"),
	code("twin1", "tick()", "tick 1"),
	code("twin2", "tick()", "tick 2"),
	code("twin3", "tick()", "tick 3"),
	{
		id = "note",
		cell_type = "markdown",
		metadata = { tags = { "tag of note" } },
		attachments = { ["a.png"] = { ["image/png"] = "aVZCT1J3MA==" } },
		source = { "![a.png](attachment:a.png)" },
	},
	{ id = "raw", cell_type = "raw", metadata = vim.empty_dict(), source = { "raw text" } },
	code("empty1", ""),
	code("empty2", "", "no text"),
}

---@return NotebookState state, string path
local function open_cells(cells)
	local path = vim.fn.tempname() .. ".ipynb"
	local notebook = { nbformat = 4, nbformat_minor = 5, metadata = vim.empty_dict(), cells = cells or CELLS }
	vim.fn.writefile({ vim.json.encode(notebook) }, path)
	return h.open_notebook_path(path), path
end

local function goto_cell(idx)
	vim.api.nvim_win_set_cursor(0, { h.get_all_cell_ranges()[idx].content_start + 1, 0 })
end

local function describe(cell, cell_type, source)
	local outputs = {}
	for _, output in ipairs(cell_type == "code" and cell.outputs or {}) do
		outputs[#outputs + 1] = type(output.text) == "table" and table.concat(output.text) or output.text
	end
	return ("%s %s %q outputs=%s count=%s metadata=%s attachments=%s"):format(
		cell.id,
		cell_type,
		source,
		table.concat(outputs, "|"),
		cell_type == "code" and tonumber(cell.execution_count) or "-",
		vim.json.encode(cell.metadata.tags or {}),
		cell_type ~= "code" and vim.json.encode(cell.attachments or {}) or "-"
	)
end

---All cells, one per line. Fails if an id is used twice or the notebook shows other text than the cells have.
local function snapshot()
	local state = h.get_state()
	local shown = require("ipynb.io").jupytext_to_cells(vim.api.nvim_buf_get_lines(state.facade_buf, 0, -1, false))
	h.assert_eq(#shown, #state.cells, "Number of cells in the notebook buffer")
	local lines, seen = {}, {}
	for i, cell in ipairs(state.cells) do
		h.assert_eq(seen[cell.id], nil, "Cell " .. i .. " has the id of another cell")
		seen[cell.id] = i
		h.assert_eq(shown[i].type .. shown[i].source, cell.type .. cell.source, "Text of cell " .. i)
		lines[i] = describe(cell, cell.type, cell.source)
	end
	return table.concat(lines, "\n")
end

local function saved(path)
	vim.cmd("write")
	local lines = {}
	for i, cell in ipairs(vim.json.decode(table.concat(vim.fn.readfile(path), "\n")).cells) do
		lines[i] = describe(cell, cell.cell_type, table.concat(cell.source))
	end
	return table.concat(lines, "\n")
end

local operations = {
	cut = { "dd" },
	delete_command = { "<Cmd>NotebookDeleteCell<CR>" },
	cut_twice = { "dd", "dd" },
	cut_and_paste_below = { "dd", "p" },
	cut_and_paste_above = { "dd", "P" },
	move = { "<M-j>", "<M-k>", "<M-k>" },
	convert_to_markdown = { "\\km" },
	convert_to_raw_and_code = { "\\kr", "\\ky" },
	convert_and_cut = { "\\km", "dd", "p" },
}
local names = vim.tbl_keys(operations)
table.sort(names)
for _, name in ipairs(names) do
	h.run_test("undo_and_redo_restore_whole_cells_after_" .. name, function()
		local _, path = open_cells()
		-- A cell with a tag, one with the text of its neighbours, and one with an image
		for _, idx in ipairs({ 2, 4, 6 }) do
			local states = { snapshot() }
			goto_cell(idx)
			for _, key in ipairs(operations[name]) do
				h.feedkeys(key)
				local state = snapshot()
				-- Converting the Markdown cell to Markdown is not a change
				if state ~= states[#states] then
					states[#states + 1] = state
				end
			end
			local function step(key, position)
				h.feedkeys(key)
				h.assert_eq(snapshot(), states[position], ("Cell %d, state %d after %s"):format(idx, position, key))
			end
			for position = #states - 1, 1, -1 do
				step("u", position)
			end
			h.assert_eq(saved(path), states[1], "Saved after undo")
			for position = 2, #states do
				step("<C-r>", position)
			end
			h.assert_eq(saved(path), states[#states], "Saved after redo")
			-- Back to the start for the next cell, with the last step redone on the way: dd p u <C-r>
			if #states > 1 then
				step("u", #states - 1)
				step("<C-r>", #states)
			end
			for position = #states - 1, 1, -1 do
				step("u", position)
			end
		end
	end)
end

h.run_test("undo_of_a_paste_right_after_opening", function()
	open_cells()
	goto_cell(4)
	h.feedkeys("dd")
	vim.cmd("edit!")
	local original = snapshot()
	goto_cell(4)
	h.feedkeys("p")
	h.assert_eq(#h.get_state().cells, #CELLS + 1)
	h.undo()
	h.assert_eq(snapshot(), original)
end)

h.run_test("undo_across_branches_and_edits_restores_whole_cells", function()
	open_cells()
	local original = snapshot()
	goto_cell(3)
	h.feedkeys("dd")
	h.undo()
	-- A new change after an undo starts another branch of the undo tree
	h.enter_cell(4)
	make_change("edited")
	h.exit_cell()
	local edited = snapshot()
	goto_cell(3)
	h.feedkeys("<M-j>")
	local moved = snapshot()
	h.undo()
	h.assert_eq(snapshot(), edited)
	h.undo()
	h.assert_eq(snapshot(), original)
	h.redo()
	h.redo()
	h.assert_eq(snapshot(), moved)
end)

h.run_test("undo_brings_back_a_cell_that_is_not_running_any_more", function()
	local state = open_cells()
	for _, key in ipairs({ "dd", "\\km" }) do
		state.kernel = { pending_cells = { params = {} } }
		state.cells[2].execution_state = "busy"
		goto_cell(2)
		h.feedkeys(key)
		state.kernel.pending_cells = {}
		h.undo()
		h.assert_eq(state.cells[2].id, "params")
		h.assert_eq(state.cells[2].execution_state, nil, "State after " .. key .. " and undo")
	end
	state.kernel = nil
end)

h.run_test("undo_brings_back_unsaved_outputs", function()
	local state, path = open_cells()
	require("ipynb.output").append_output(state.cells[2], { output_type = "stream", name = "stdout", text = "new" })
	h.assert_true(state.cells[2].outputs_unsaved)
	goto_cell(2)
	h.feedkeys("dd")
	h.undo()
	h.assert_true(state.cells[2].outputs_unsaved, "The outputs are still not in the file")
	h.assert_true(vim.bo[state.facade_buf].modified, "The notebook should not look saved")
	vim.cmd("edit!")
	h.assert_true(snapshot():find("new", 1, true) ~= nil, "Reloading should keep outputs that are not in the file")
	goto_cell(2)
	h.feedkeys("dd")
	h.undo()
	vim.cmd("split")
	h.feedkeys("ZZ")
	h.assert_true(table.concat(vim.fn.readfile(path)):find('"twonew"', 1, true) ~= nil, "ZZ should save the outputs")
end)

h.run_test("deleted_cells_are_forgotten_when_undo_cannot_reach_them", function()
	local state = open_cells()
	local deleted = setmetatable({}, { __mode = "v" })
	local function delete(idx)
		deleted[1] = state.cells[idx]
		goto_cell(idx)
		h.feedkeys("dd")
	end
	local function is_forgotten()
		collectgarbage()
		collectgarbage()
		return deleted[1] == nil
	end

	delete(2)
	h.assert_false(is_forgotten(), "Undo needs the cell")
	vim.cmd("edit!")
	h.assert_true(is_forgotten(), "Reloading clears the undo history")

	vim.bo[state.facade_buf].undolevels = 2
	delete(2)
	for _ = 1, 3 do
		h.enter_cell(1)
		make_change("more")
		h.exit_cell()
	end
	h.assert_true(is_forgotten(), "The undo step was dropped")
	local before = snapshot()
	h.enter_cell(1)
	make_change("again")
	h.exit_cell()
	h.undo()
	h.assert_eq(snapshot(), before)
end)

h.run_test("undolevels_of_a_notebook_stays_out_of_other_files", function()
	local state = open_cells()
	local global = vim.go.undolevels
	h.feedkeys(":setlocal undolevels=5<CR>")
	h.enter_cell(1)
	make_change("changed")
	h.exit_cell()
	h.assert_eq(vim.go.undolevels, global, "After an edit")
	require("ipynb.lsp.cell_edits").apply(state, { [2] = { "from a server" } })
	h.assert_eq(vim.go.undolevels, global, "After an edit of a language server")
	h.assert_eq(vim.bo[state.facade_buf].undolevels, 5)
	h.undo()
	h.undo()
end)

-- A failed reload keeps the notebook that is on screen, but Neovim has forgotten its undo steps too
h.run_test("undo_works_as_usual_after_a_reload_that_succeeds_or_fails", function()
	for _, breaks in ipairs({ false, true }) do
		local state, path = open_cells()
		local original = snapshot()
		goto_cell(2)
		h.feedkeys("dd")
		local cut = snapshot()
		if breaks then
			vim.fn.writefile({ "{" }, path)
		end
		h.feedkeys(":edit!<CR>")
		local reloaded = breaks and cut or original
		h.assert_eq(snapshot(), reloaded)
		h.assert_eq(vim.bo[state.facade_buf].modified, breaks)
		h.undo()
		h.assert_eq(snapshot(), reloaded, "Nothing to undo right after the reload")

		for _, idx in ipairs({ 2, 4 }) do
			goto_cell(idx)
			h.feedkeys("dd")
			local cut_again = snapshot()
			h.undo()
			h.assert_eq(snapshot(), reloaded)
			h.redo()
			h.assert_eq(snapshot(), cut_again)
			h.undo()
		end
	end
end)

h.run_test("typed_cell_marker_stays_in_its_cell", function()
	local state = open_cells()
	local original = snapshot()
	h.enter_cell(4)
	make_change("# <</ipynb_nvim>>\nx = 1")
	make_change("# <<ipynb_nvim:code>>")
	h.exit_cell()
	h.assert_eq(#state.cells, #CELLS)
	h.assert_eq(state.cells[4].source, "# <<ipynb_nvim:code>>\n# <</ipynb_nvim>>\nx = 1\ntick()")
	local typed = snapshot()
	goto_cell(2)
	h.feedkeys("dd")
	h.undo()
	h.assert_eq(snapshot(), typed)
	h.undo()
	h.undo()
	h.assert_eq(snapshot(), original)
end)

for name, keys in pairs({ cut = "dd", add = "\\kb<Esc>", move = "<M-j>", convert = "\\km" }) do
	h.run_test("changing_and_undoing_a_cell_leaves_other_windows_and_marks_alone " .. name, function()
		local cells = {}
		for i = 1, 40 do
			cells[i] = code("c" .. i, ("a = %d\nb = %d\nc = %d"):format(i, i, i))
		end
		open_cells(cells)
		vim.o.lines = 24
		-- One window above and one below the cell that changes
		local others = {}
		for _, idx in ipairs({ 5, 35 }) do
			vim.cmd("split")
			goto_cell(idx)
			vim.cmd("normal! zt")
			table.insert(others, vim.api.nvim_get_current_win())
			vim.cmd("normal! m" .. (idx == 5 and "a" or "b"))
			vim.cmd("wincmd p")
		end
		vim.cmd("clearjumps")
		goto_cell(30)
		vim.cmd("normal! " .. h.get_all_cell_ranges()[20].content_start + 2 .. "G")

		local function look()
			local seen = { vim.fn.getline("'a"), vim.fn.getline("'b"), vim.fn.getline(vim.fn.getjumplist()[1][1].lnum) }
			for _, win in ipairs(others) do
				local info = vim.fn.getwininfo(win)[1]
				vim.list_extend(seen, vim.api.nvim_buf_get_lines(info.bufnr, info.topline - 1, info.topline, false))
				local line = vim.api.nvim_win_get_cursor(win)[1]
				vim.list_extend(seen, vim.api.nvim_buf_get_lines(info.bufnr, line - 1, line, false))
			end
			return vim.inspect(seen)
		end
		local before, cursor = look(), vim.api.nvim_win_get_cursor(0)
		for _, line in ipairs({ "a = 5", "a = 35", "a = 30" }) do
			h.assert_true(before:find(line, 1, true) ~= nil, before)
		end
		h.feedkeys(keys)
		if h.get_state().edit_state then
			h.exit_cell()
		end
		vim.wait(50)
		h.assert_eq(look(), before, "After the change")
		h.undo()
		h.assert_eq(look(), before, "After undo")
		h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], cursor[1], "The cursor should be back")
		h.redo()
		h.assert_eq(look(), before, "After redo")
		vim.cmd("only")
	end)
end

-- Such as those that indent-blankline.nvim shows as guides. It looks at them again only when the cursor moves.
h.run_test("marks_in_the_line_of_the_cursor_stay_there_when_a_cell_is_added", function()
	open_cells({ code("a", "x = 1"), code("b", "def f(a):\n    return a"), code("c", "first = 1\nsecond = 2") })
	local buf, line = h.get_state().facade_buf, h.get_all_cell_ranges()[2].content_start + 2
	h.assert_eq(vim.fn.getline(line), "    return a")
	local ns = vim.api.nvim_create_namespace("test_marks")
	vim.api.nvim_buf_set_extmark(buf, ns, line - 1, 0, {})
	local function mark()
		return vim.fn.getbufline(buf, vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})[1][2] + 1)[1]
	end
	for _, keys in ipairs({ "\\kb<Esc>", "yyp", "\\ka<Esc>" }) do
		vim.api.nvim_win_set_cursor(0, { line, 4 })
		h.feedkeys(keys)
		h.exit_cell()
		h.assert_eq(#h.get_state().cells, 4, keys)
		h.assert_eq(mark(), "    return a", "After " .. keys)
		h.undo()
		h.assert_eq(mark(), "    return a", "After undoing " .. keys)
		h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], line, "The cursor should be back after undoing " .. keys)
		h.redo()
		h.assert_eq(mark(), "    return a", "After redoing " .. keys)
		h.undo()
	end
end)

---Several undo steps at once
local function go_back(count)
	h.feedkeys((":earlier %d<CR>"):format(count))
	vim.api.nvim_exec_autocmds("TextChanged", { buffer = h.get_state().facade_buf })
end

-- A record that does not fit the text, whatever the reason, is not used: cells are matched by their text
h.run_test("wrong_undo_position_does_not_mix_up_cells", function()
	open_cells()
	local original = snapshot()
	goto_cell(1)
	h.feedkeys("<M-j>")
	h.undo()
	for _, idx in ipairs({ 3, 5 }) do
		h.enter_cell(idx)
		make_change("new")
		h.exit_cell()
	end
	local undotree = vim.fn.undotree
	vim.fn.undotree = function()
		return vim.tbl_extend("force", undotree(), { entries = { { seq = 1, newhead = 1 } } })
	end
	local ok, err = pcall(function()
		go_back(3)
		h.assert_eq(snapshot(), original)
	end)
	vim.fn.undotree = undotree
	assert(ok, err)
end)

--------------------------------------------------------------------------------
-- Test 3: Undo while a cell is open in the editor
--------------------------------------------------------------------------------
h.run_test("undo_in_a_cell_that_gets_the_text_of_another_cell", function()
	for _, idx in ipairs({ 3, 4, 8 }) do
		local _, path = open_cells()
		local original = snapshot()
		local text = h.get_cell_content(idx)
		h.enter_cell(idx)
		make_change("l1\nl2\nl3")
		h.undo()
		h.assert_eq(h.get_edit_buffer_content(), text, "Undo should show in the editor")
		h.assert_eq(snapshot(), original)

		-- The next edit goes into this cell
		make_change("new")
		h.exit_cell()
		h.assert_eq(h.get_cell_content(idx), "new\n" .. text)
		h.assert_eq(#h.get_state().cells, #CELLS)
		h.undo()
		h.assert_eq(saved(path), original)
	end
end)

h.run_test("redo_restores_a_cell_converted_and_edited_in_the_editor", function()
	open_cells()
	local original = snapshot()
	h.enter_cell(2)
	h.feedkeys("\\km")
	make_change("new")
	local converted = snapshot()
	for _ = 1, 2 do
		h.undo()
	end
	h.assert_eq(snapshot(), original)
	for _ = 1, 2 do
		h.redo()
	end
	h.assert_eq(snapshot(), converted)
end)

h.run_test("undo_keeps_the_editor_on_its_cell", function()
	open_cells()
	goto_cell(2)
	h.feedkeys("dd")
	h.undo()
	h.enter_cell(3)
	make_change("X")
	h.undo()
	h.assert_eq(h.get_state().edit_state.cell_idx, 3)
	make_change("Y")
	h.assert_eq(h.get_cell_content(2), "alpha = 0.1")
	h.assert_eq(h.get_cell_content(3), "Y\ntick()")
end)

-- `:undo` is not the plugin's `u`: it undoes what was changed in the cell's buffer
h.run_test("undo_command_does_not_undo_the_filling_of_the_editor", function()
	open_cells()
	local original = snapshot()
	local function assert_unchanged(when)
		h.feedkeys(":silent! undo<CR>")
		vim.api.nvim_exec_autocmds("TextChanged", { buffer = h.get_edit_buf() })
		h.assert_eq(h.get_edit_buffer_content(), "alpha = 0.1", when)
		h.assert_eq(snapshot(), original, when)
	end
	h.enter_cell(2)
	assert_unchanged("Just opened")
	vim.cmd("edit!")
	assert_unchanged("After :edit!")
	make_change("new")
	assert_unchanged("After a change")
	make_change("new")
	h.exit_cell()
	h.undo()
	h.enter_cell(2)
	assert_unchanged("Reopened after undo in the notebook")
end)

h.run_test("undo_or_redo_that_removes_the_open_cell_closes_its_editor", function()
	local function add_below()
		h.feedkeys("\\kb")
	end
	local routes = {
		undo_of_add = { add_below, h.undo },
		undo_of_add_after_an_edit = {
			add_below,
			function()
				make_change("x = 1")
			end,
			h.undo,
			h.undo,
		},
		undo_of_paste = {
			function()
				h.feedkeys("ddp")
				h.enter_cell(3)
			end,
			h.undo,
		},
		redo_of_cut = {
			function()
				h.feedkeys("dd")
				h.undo()
				h.enter_cell(2)
			end,
			h.redo,
		},
	}
	for name, route in pairs(routes) do
		for _, idx in ipairs({ 2, #CELLS }) do
			if idx == 2 or vim.startswith(name, "undo_of_add") then
				local state = open_cells()
				local original = vim.split(snapshot(), "\n")
				goto_cell(idx)
				for i, action in ipairs(route) do
					if i == #route then
						h.assert_true(h.is_in_edit_float(), name .. ": the cell should be open")
					end
					action()
				end
				h.assert_false(h.is_in_edit_float(), name .. ": the editor should be closed")
				h.assert_eq(vim.api.nvim_get_current_buf(), state.facade_buf, name)
				h.assert_false(vim.bo[state.facade_buf].modifiable, name .. ": the notebook should be locked again")
				if name == "undo_of_paste" or name == "redo_of_cut" then
					table.remove(original, 2)
				end
				h.assert_eq(snapshot(), table.concat(original, "\n"), name)
			end
		end
	end
end)

--------------------------------------------------------------------------------
-- Test 4: g-, g+, :earlier and :later
-- Neovim reports their changes only from its main loop, so this needs another
-- Neovim that is sent the keys.
--------------------------------------------------------------------------------
---@param test fun(cells: (fun(): string), press: fun(keys: string))
local function in_another_nvim(test)
	local job = vim.fn.jobstart({
		vim.v.progpath, "--embed", "--headless", "-u", vim.fn.fnamemodify(h.fixture_path("../minimal_init.lua"), ":p"),
	}, { rpc = true })
	local function remote(lua, ...)
		return vim.rpcrequest(job, "nvim_exec_lua", lua, { ... })
	end
	local function cells()
		return remote([[
			local states = require('ipynb.state')
			local state = states.get() or states.get_from_edit_buf(vim.api.nvim_get_current_buf())
			local shown = require('ipynb.io').jupytext_to_cells(vim.api.nvim_buf_get_lines(state.facade_buf, 0, -1, false))
			local lines = {}
			for i, cell in ipairs(state.cells) do
				local first = require('ipynb.cells').get_cell_range(state, i)
				local at_marker = vim.api.nvim_buf_get_lines(state.facade_buf, first, first + 1, false)[1]
				assert(at_marker == '# <<ipynb_nvim:' .. cell.type .. '>>', 'cell ' .. i .. ' starts at: ' .. at_marker)
				assert(shown[i].source == cell.source, 'text of cell ' .. i)
				lines[i] = cell.id .. ' ' .. cell.type .. ' ' .. cell.source .. ' ' .. #(cell.outputs or {})
			end
			assert(#shown == #state.cells, 'number of cells')
			return table.concat(lines, '\n')
		]])
	end
	local function press(keys)
		vim.rpcrequest(job, "nvim_input", keys)
		vim.wait(100)
	end
	local ok, err = pcall(function()
		local _, path = open_cells()
		remote("vim.cmd.edit(...)", path)
		test(cells, press)
	end)
	vim.fn.jobstop(job)
	assert(ok, err)
end

h.run_test("undo_tree_commands_keep_cells_in_sync", function()
	in_another_nvim(function(cells, press)
		local original = cells()
		press("]]dd")
		local cut = cells()
		h.assert_true(cut ~= original, "dd should cut a cell")
		for _, keys in ipairs({ { "g-", "g+" }, { ":earlier<CR>", ":later<CR>" }, { ":earlier 1h<CR>", ":later 1h<CR>" } }) do
			press(keys[1])
			h.assert_eq(cells(), original, "After " .. keys[1])
			press(keys[2])
			h.assert_eq(cells(), cut, "After " .. keys[2])
		end

		-- g- also reaches changes that u and <C-r> cannot, as another change was made after undoing them
		press("u")
		press("gg]]]]dd")
		local other = cells()
		press("g-")
		h.assert_eq(cells(), cut, "After g- to the other branch")
		press("g-")
		h.assert_eq(cells(), original, "After g- to the start")
		press("2g+")
		h.assert_eq(cells(), other, "After 2g+")
	end)
end)

h.run_test("going_back_to_an_edit_after_a_conversion_keeps_cells", function()
	in_another_nvim(function(cells, press)
		press("gg]]<CR>")
		press("\\km")
		press("Onew<Esc>")
		local converted = cells()
		h.assert_true(converted:find("params markdown new", 1, true) ~= nil, "Cell 2 should be converted and edited")
		press("Goend<Esc>")
		press("<Esc>")
		-- The pasted cell has the text that cell 3 had
		press("gg]]]]<CR>")
		press("Onew<Esc>")
		press("<Esc>")
		press("gg]]]]]]dd")
		press("p")
		press(":earlier 4<CR>")
		h.assert_eq(cells(), converted)
	end)
end)

-- With branches, undotree().seq_cur names a change that is not in the text after this
h.run_test("going_back_by_time_restores_whole_cells", function()
	in_another_nvim(function(cells, press)
		local original = cells()
		press("gg<M-j>")
		local moved = cells()
		press("u")
		vim.wait(1100)
		press("gg]]]]dd")
		press("u")
		vim.wait(2100)
		press("gg]]]]]]]]<M-j>")
		press(":earlier 3s<CR>")
		h.assert_eq(cells(), original, "After :earlier 3s")
		press(":undo 1<CR>")
		h.assert_eq(cells(), moved, "After :undo 1")
	end)
end)

--------------------------------------------------------------------------------
-- Print summary and exit
--------------------------------------------------------------------------------
local success = h.summary()
if success then
	vim.cmd("qa!")
else
	vim.cmd("cquit 1")
end

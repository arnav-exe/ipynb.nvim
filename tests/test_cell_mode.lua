-- Keys and :Notebook... commands used while a cell is being edited: they must act on that cell and
-- keep what was typed into it.
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_cell_mode.lua

local h = require('tests.helpers')
local config = require('ipynb.config')
local kernel = require('ipynb.kernel')
local CELL = 3 -- the cell being edited; it is not the one at the same line of the notebook

-- No language servers: not needed here, and starting them for every test is slow.
vim.lsp.enable({ 'basedpyright', 'pyright', 'ruff' }, false)

-- Stand in for the kernel: note which code would run.
local ran, interrupts = {}, 0
kernel.execute = function(state, idx)
  local cell = state.cells[idx]
  if cell.type == 'code' then table.insert(ran, cell.source) end
end
kernel.interrupt = function() interrupts = interrupts + 1 end

local messages = {}
vim.notify = function(msg) table.insert(messages, msg) end

local function notified(text)
  return table.concat(messages, '\n'):find(text, 1, true) ~= nil
end

local function press(keys)
  h.feedkeys(keys)
  vim.wait(50)
end

---Open a notebook with the given code cells and edit cell CELL.
---@param sources string[]
---@param keymaps table|nil
local function open_cell(sources, keymaps)
  config.setup({ keymaps = keymaps })
  ran, interrupts, messages = {}, 0, {}
  local cells = {}
  for i, source in ipairs(sources) do
    cells[i] = {
      cell_type = 'code', id = 'cell-' .. i, metadata = vim.empty_dict(), execution_count = i, source = source,
      outputs = { { output_type = 'stream', name = 'stdout', text = 'output ' .. i } },
    }
  end
  local path = vim.fn.tempname() .. '.ipynb'
  vim.fn.writefile({
    vim.json.encode({ nbformat = 4, nbformat_minor = 5, metadata = vim.empty_dict(), cells = cells }),
  }, path)
  local state = h.open_notebook_path(path)
  h.enter_cell(CELL)
  return state, path
end

local function sources(state)
  return vim.tbl_map(function(cell) return cell.source end, state.cells)
end

local function assert_same(actual, expected, msg)
  h.assert_eq(vim.inspect(actual), vim.inspect(expected), msg)
end

---Check the notebook's text, its cells, and which cell has the cursor in which mode.
local function assert_notebook(state, expected, editing, cursor_cell, msg)
  assert_same(sources(state), expected, msg)
  for i, source in ipairs(expected) do
    local first, last = require('ipynb.cells').get_content_range(state, i)
    h.assert_eq(table.concat(vim.api.nvim_buf_get_lines(state.facade_buf, first, last + 1, false), '\n'), source,
      msg .. ': shown text of cell ' .. i)
  end
  h.assert_eq(state.edit_state ~= nil, editing, msg .. ': editing')
  local buf, line = vim.api.nvim_get_current_buf(), vim.fn.line('.') - 1
  if editing then
    h.assert_eq(buf, state.edit_state.buf, msg .. ': current buffer')
    h.assert_eq(state.edit_state.cell_idx, cursor_cell, msg .. ': cell being edited')
    h.assert_eq(h.get_edit_buffer_content(), expected[cursor_cell], msg .. ': text in the editor')
  else
    h.assert_eq(buf, state.facade_buf, msg .. ': current buffer')
    h.assert_eq(require('ipynb.cells').get_cell_at_line(state, line), cursor_cell, msg .. ': cell with the cursor')
  end
end

-- Output and variables (issue #54)

for _, keys in ipairs({ '<leader>ko', ':NotebookOutput<CR>' }) do
  h.run_test('output_of_the_cell_being_edited ' .. keys, function()
    open_cell({ 'a', 'b', 'c' })
    press(keys)
    local title = vim.inspect(vim.api.nvim_win_get_config(0).title)
    h.assert_true(title:find('[3]', 1, true), 'window title: ' .. title)
    h.assert_eq(vim.api.nvim_buf_get_lines(0, 0, 1, false)[1], 'output 3')
  end)
end

for _, keys in ipairs({ '<leader>kv', ':NotebookInspectCell<CR>' }) do
  h.run_test('variables_of_the_cell_being_edited ' .. keys, function()
    local inspector = require('ipynb.inspector')
    local get_identifiers, is_connected = inspector.get_cell_identifiers, kernel.is_connected
    local inspected
    inspector.get_cell_identifiers = function(_, idx)
      inspected = idx
      return {}
    end
    kernel.is_connected = function() return true end
    open_cell({ 'a', 'b', 'c' })
    press(keys)
    inspector.get_cell_identifiers, kernel.is_connected = get_identifiers, is_connected
    h.assert_eq(inspected, CELL)
  end)
end

-- Keys (issue #52)

h.run_test('interrupt_key_works_in_normal_mode_only', function()
  open_cell({ 'a', 'b', 'c' })
  press('<C-c>')
  h.assert_eq(interrupts, 1, 'Normal mode')
  press('A1<C-c>')
  h.assert_eq(vim.fn.mode(), 'n', 'mode after <C-c> in Insert mode')
  h.assert_eq(interrupts, 1, 'leaving Insert mode must not interrupt')
  press('<C-c>')
  h.assert_eq(interrupts, 2, 'Normal mode again')
end)

for _, mode in ipairs({ 'Normal', 'Insert' }) do
  -- Neovim fires TextChangedI only when no key is waiting, as between keys typed by hand
  local typed = mode == 'Normal' and 'A1<Esc>' or 'A1<Cmd>doautocmd <nomodeline> TextChangedI<CR>'

  h.run_test('execute_and_insert_from_' .. mode, function()
    local state = open_cell({ 'a', 'b', 'c', 'd' })
    press(typed .. '<M-CR>')
    assert_same(ran, { 'c1' })
    assert_notebook(state, { 'a', 'b', 'c1', '', 'd' }, true, 4, 'after <M-CR>')
    h.assert_eq(vim.fn.mode(), 'n')
    press('<Esc>')
    h.undo()
    assert_same(sources(state), { 'a', 'b', 'c1', 'd' }, 'one undo removes only the new cell')
  end)

  h.run_test('default_execute_keys_from_' .. mode, function()
    local state = open_cell({ 'a', 'b', 'c', 'd' })
    press(typed .. '<C-CR>')
    assert_same(ran, { 'c1' })
    assert_notebook(state, { 'a', 'b', 'c1', 'd' }, true, CELL, 'after <C-CR>')
    press('<S-CR>')
    assert_same(ran, { 'c1', 'c1' })
    assert_notebook(state, { 'a', 'b', 'c1', 'd' }, false, 4, 'after <S-CR>')
  end)
end

h.run_test('remapped_execute_keys', function()
  local state = open_cell({ 'a', 'b', 'c', 'd' }, {
    execute_cell = '<F5>', execute_and_next = '<leader>n', execute_and_insert = '<C-g>', execute_all_below = '<leader>r',
    interrupt_kernel = '<F8>',
  })
  press('A1<Cmd>doautocmd <nomodeline> TextChangedI<CR><F5>')
  assert_same(ran, { 'c1' }, 'execute_cell in Insert mode')
  -- <leader> is a space in many setups: it must stay an ordinary character here
  h.assert_eq(vim.fn.maparg('<leader>n', 'i'), '')
  h.assert_eq(vim.fn.maparg('<leader>r', 'i'), '')
  press('<F8>')
  h.assert_eq(interrupts, 1, 'interrupt_kernel')
  ran = {}
  press('<leader>r')
  assert_same(ran, { 'c1', 'd' }, 'execute_all_below')
  assert_notebook(state, { 'a', 'b', 'c1', 'd' }, true, CELL, 'after execute_all_below')
  ran = {}
  press('<C-g>')
  assert_same(ran, { 'c1' }, 'execute_and_insert')
  assert_notebook(state, { 'a', 'b', 'c1', '', 'd' }, true, 4, 'after execute_and_insert')
  ran = {}
  press('<Esc>')
  h.enter_cell(CELL)
  press('<leader>n')
  assert_same(ran, { 'c1' }, 'execute_and_next')
  assert_notebook(state, { 'a', 'b', 'c1', '', 'd' }, false, 4, 'after execute_and_next')
end)

-- Commands (issue #53)

h.run_test('cell_has_every_command_of_the_notebook', function()
  local state = open_cell({ 'a', 'b', 'c' })
  local function names(buf) return vim.tbl_keys(vim.api.nvim_buf_get_commands(buf, {})) end
  local in_cell, missing = names(0), {}
  h.assert_true(#names(state.facade_buf) > 30, 'the notebook should have its commands')
  for _, name in ipairs(names(state.facade_buf)) do
    if not vim.list_contains(in_cell, name) then table.insert(missing, name) end
  end
  assert_same(missing, {})
end)

-- Every command that acts on a cell or needs the notebook's window, typed in cell 3 after changing
-- it from "c" to "c1" in the same mode: the cells afterwards, whether a cell is being edited, the cell
-- with the cursor, and what ran.
local all = { 'a', 'b', 'c1', 'd' }
local cases = {
  { 'InsertCellAbove', { 'a', 'b', '', 'c1', 'd' }, true, 3 },
  { 'InsertCellBelow', { 'a', 'b', 'c1', '', 'd' }, true, 4 },
  { 'DeleteCell', { 'a', 'b', 'd' }, false, 3 },
  { 'CutCell', { 'a', 'b', 'd' }, false, 3 },
  -- These two paste the cell cut by the case before them
  { 'PasteCellAbove', { 'a', 'b', 'c1', 'c1', 'd' }, false, 3 },
  { 'PasteCellBelow', { 'a', 'b', 'c1', 'c1', 'd' }, false, 4 },
  { 'MoveCellUp', { 'a', 'c1', 'b', 'd' }, false, 2 },
  { 'MoveCellDown', { 'a', 'b', 'd', 'c1' }, false, 4 },
  { 'ToggleCellType', all, true, 3, type = 'markdown' },
  { 'MakeMarkdown', all, true, 3, type = 'markdown' },
  { 'MakeRaw', all, true, 3, type = 'raw' },
  { 'MakeCode', all, true, 3 },
  { 'ExecuteCell', all, true, 3, ran = { 'c1' } },
  { 'ExecuteAndNext', all, false, 4, ran = { 'c1' } },
  { 'ExecuteAllBelow', all, true, 3, ran = { 'c1', 'd' } },
  { 'ExecuteAll', all, true, 3, ran = all },
  { 'ClearOutput', all, true, 3 },
  { 'FormatCell', all, true, 3 },
  { 'FormatAll', all, false, 3 },
  { 'FoldCell', all, false, 3 },
  { 'FoldAll', all, false, 3 },
  { 'UnfoldAll', all, false, 3 },
  { 'JumpToCell', all, false, 3 },
  { 'Info', all, true, 3 },
}

for _, from in ipairs({ 'Normal', 'Insert' }) do
  for _, case in ipairs(cases) do
    local name, expected, editing, cursor_cell = unpack(case)
    h.run_test(('command_from_%s_mode %s'):format(from, name), function()
      vim.ui.select = function() end
      local state = open_cell({ 'a', 'b', 'c', 'd' })
      local command = 'Notebook' .. name .. '<CR>'
      vim.v.errmsg = ''
      press(from == 'Normal' and 'A1<Esc>:' .. command or 'A1<Cmd>' .. command .. '<Esc>')
      if from == 'Insert' and editing and not state.edit_state then
        h.enter_cell(cursor_cell) -- the <Esc> above left the new cell
      end
      h.assert_eq(vim.v.errmsg, '')
      assert_notebook(state, expected, editing, cursor_cell, name)
      assert_same(ran, case.ran or {}, 'code that ran')
      h.assert_eq(state.cells[CELL].type, case.type or 'code', 'type of the cell')
      h.assert_eq(vim.fn.mode(), 'n')
      if name == 'ClearOutput' then
        assert_same(vim.tbl_map(function(cell) return #cell.outputs end, state.cells), { 1, 1, 0, 1 }, 'outputs')
      elseif name == 'Info' then
        h.assert_true(notified('Current cell: 3'), table.concat(messages, '\n'))
      end
      if expected ~= all then
        h.exit_cell()
        h.undo()
        assert_same(sources(state), all, 'one undo reverts the command, and not the typing before it')
      end
    end)
  end
end

h.run_test('undo_restores_a_deleted_cell_as_it_was_typed', function()
  for _, delete in ipairs({ '<Esc>:NotebookDeleteCell<CR>', '<Cmd>NotebookDeleteCell<CR>' }) do
    local state = open_cell({ 'a', 'b', 'c', 'd' })
    press('A typed' .. delete)
    assert_same(sources(state), { 'a', 'b', 'd' })
    h.undo()
    assert_same(sources(state), { 'a', 'b', 'c typed', 'd' })
    h.undo()
    assert_same(sources(state), { 'a', 'b', 'c', 'd' })
  end
end)

h.run_test('only_cell_is_neither_deleted_nor_closed', function()
  local state = open_cell({ 'a', 'b', 'c' })
  press('<Esc>:NotebookDeleteCell<CR>:NotebookDeleteCell<CR>')
  h.enter_cell(1)
  press('A1<Esc>')
  for name, warning in pairs({ DeleteCell = 'Cannot delete the only cell', CutCell = 'Cannot cut the only cell' }) do
    press(':Notebook' .. name .. '<CR>')
    h.assert_true(notified(warning), warning)
    assert_notebook(state, { 'a1' }, true, 1, name)
  end
end)

h.run_test('commands_see_a_change_made_by_the_same_command_line', function()
  local state, path = open_cell({ 'a', 'b', 'c', 'd' })
  press(':s/c/x/ | NotebookExecuteCell<CR>')
  press(':s/x/y/ | NotebookExecuteAll<CR>')
  assert_same(ran, { 'x', 'a', 'b', 'y', 'd' })
  press(':s/y/z/ | NotebookSave<CR>')
  local saved = vim.json.decode(table.concat(vim.fn.readfile(path), '\n')).cells[CELL].source
  h.assert_eq(type(saved) == 'table' and table.concat(saved) or saved, 'z', 'in the file')
  h.assert_false(vim.bo.modified, 'the cell should not be marked as modified')
  assert_notebook(state, { 'a', 'b', 'z', 'd' }, true, CELL, 'after saving')
end)

h.run_test('commands_refuse_a_cell_that_is_no_longer_edited', function()
  local state = open_cell({ 'a', 'b', 'c', 'd' })
  local buf = h.get_edit_buf()
  press('<Esc>')
  vim.cmd('sbuffer ' .. buf)
  press(':NotebookDeleteCell<CR>:NotebookExecuteAllBelow<CR>')
  assert_same(sources(state), { 'a', 'b', 'c', 'd' })
  assert_same(ran, {})
  h.assert_true(notified('not being edited'))
  vim.cmd('close')
end)

h.run_test('commands_follow_a_notebook_that_was_closed_and_reopened', function()
  local _, path = open_cell({ 'a', 'b', 'c', 'd' })
  press('<Esc>')
  vim.cmd('bdelete')
  local state = h.open_notebook_path(path)
  h.enter_cell(CELL)
  press(':NotebookDeleteCell<CR>')
  assert_same(sources(state), { 'a', 'b', 'd' })
end)

h.run_test('list_kernels_uses_the_notebooks_python', function()
  local list_kernels, asked = kernel.list_kernels, nil
  kernel.list_kernels = function(path) asked = path end
  local state = open_cell({ 'a', 'b', 'c' })
  press(':NotebookListKernels<CR>')
  kernel.list_kernels = list_kernels
  h.assert_eq(asked, state.source_path)
end)

if h.summary() then vim.cmd('qa!') else vim.cmd('cquit 1') end

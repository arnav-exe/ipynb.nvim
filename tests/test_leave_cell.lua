-- Leaving or reloading a cell with Vim's own commands must never lose its text.
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_leave_cell.lua

local h = require('tests.helpers')
local CELL = 2

local function open_cell()
  local path = vim.fn.tempname() .. '.ipynb'
  vim.fn.writefile(vim.fn.readfile(h.fixture_path('three_cells.ipynb')), path)
  local state = h.open_notebook_path(path)
  h.enter_cell(CELL)
  return state, h.get_cell_content(CELL), path
end

local function press(keys)
  h.feedkeys(keys)
  vim.wait(50)
end

---The text of a cell as the notebook shows it, between its own two markers.
local function shown(state, idx)
  local first, last = require('ipynb.cells').get_content_range(state, idx)
  local lines = vim.api.nvim_buf_get_lines(state.facade_buf, first - 1, last + 2, false)
  assert(table.remove(lines, 1):find('<<ipynb_nvim:', 1, true), 'no start marker above cell ' .. idx)
  assert(table.remove(lines):find('<</ipynb_nvim>>', 1, true), 'no end marker below cell ' .. idx)
  return table.concat(lines, '\n')
end

local function assert_text(state, expected, msg)
  h.assert_eq(shown(state, CELL), expected, msg)
  h.assert_eq(h.get_cell_content(CELL), expected, msg)
  shown(state, CELL + 1)
end

local function saved_text(path)
  vim.cmd('silent write')
  local source = vim.json.decode(table.concat(vim.fn.readfile(path), '\n')).cells[CELL].source
  return type(source) == 'table' and table.concat(source) or source
end

for _, keys in ipairs({
  '<Esc>', ':q<CR>', ':wq<CR>', ':x<CR>', 'ZZ', ':close!<CR>', ':bdelete!<CR>', ':bwipeout!<CR>', '<C-j>', '<C-k>',
  ':q!<CR>', 'ZQ', ':w<CR>:q!<CR>',
}) do
  h.run_test('leaving_a_cell_keeps_its_text ' .. keys, function()
    local state, original, path = open_cell()
    local function leave(expected)
      press(keys)
      h.assert_true(not state.edit_state or state.edit_state.cell_idx ~= CELL, 'the cell should be closed')
      assert_text(state, expected, 'after leaving')
      h.exit_cell()
    end
    leave(original)

    -- Once more with an edit, from the second window of a split.
    vim.cmd('vsplit')
    h.enter_cell(CELL)
    press('A # typed<Esc>')
    local edited = original:gsub('^[^\n]*', '%0 # typed')
    leave(edited)
    h.assert_eq(saved_text(path), edited, 'in the file')
    h.undo()
    assert_text(state, original, 'after undo')
    vim.cmd('only')
  end)
end

h.run_test('force_quit_keeps_a_change_made_by_the_same_command', function()
  local state, original = open_cell()
  press(':s/$/ # typed/ | q!<CR>')
  assert_text(state, (original:gsub('^[^\n]*', '%0 # typed')))
end)

h.run_test('cell_reopened_after_force_quit_is_edited_as_usual', function()
  local state, original, path = open_cell()
  press(':q!<CR>')
  press('<CR>')
  h.assert_eq(h.get_edit_buffer_content(), original)
  press('Izz <Esc>')
  press('<Esc>')
  assert_text(state, 'zz ' .. original)
  h.assert_eq(saved_text(path), 'zz ' .. original)
end)

for _, case in ipairs({ { ':e!<CR>', '' }, { ':e!<CR>', ' # typed' }, { ':e<CR>', '' }, { ':w<CR>:e<CR>', ' # typed' } }) do
  local keys, typed = unpack(case)
  h.run_test('reloading_a_cell_keeps_its_text ' .. keys .. typed, function()
    local state, original, path = open_cell()
    local text = original:gsub('^[^\n]*', '%0' .. typed)
    if typed ~= '' then press('A' .. typed .. '<Esc>') end
    press(keys)
    h.assert_eq(h.get_edit_buffer_content(), text, 'in the cell')
    assert_text(state, text, 'after reloading')

    press('Izz <Esc>')
    assert_text(state, 'zz ' .. text, 'after typing')
    h.undo()
    assert_text(state, text, 'after undo')
    press('<Esc>')
    h.assert_eq(saved_text(path), text, 'in the file')
  end)
end

h.run_test('reloaded_or_reopened_cell_keeps_its_highlighting', function()
  local state = h.open_notebook('mixed.ipynb')
  for idx, cell in ipairs(state.cells) do
    -- Neovim ships the parser for Markdown, but not the one for Python.
    if cell.type == 'markdown' then
      h.enter_cell(idx)
      local buf = h.get_edit_buf()
      for _, keys in ipairs({ '', ':e!<CR>', ':q!<CR><CR>' }) do
        press(keys)
        h.assert_eq(h.get_edit_buf(), buf, 'open cell after ' .. keys)
        h.assert_true(vim.treesitter.highlighter.active[buf], 'no highlighting after ' .. keys)
      end
      return
    end
  end
  error('no Markdown cell')
end)

if h.summary() then vim.cmd('qa!') else vim.cmd('cquit 1') end

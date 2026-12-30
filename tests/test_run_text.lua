-- Running a cell must send the text on the screen to the kernel, also when Neovim has not told the
-- plugin about the last change yet: TextChangedI does not fire while Neovim's completion menu is
-- open, or while more keys are waiting, as they always are in this file.
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_run_text.lua

local h = require('tests.helpers')

-- No language servers: not needed here, and starting them for every test is slow.
vim.lsp.enable({ 'basedpyright', 'pyright', 'ruff' }, false)
require('ipynb.config').setup({ keymaps = { execute_and_insert = '<F5>', execute_all_below = '<F6>' } })
vim.keymap.set('i', '<F7>', '<Cmd>NotebookExecuteCell<CR>')
vim.keymap.set('i', '<F8>', '<Cmd>NotebookExecuteAll<CR>')

-- Stand in for the kernel: note the code that is sent to it, by cell.
local sent
vim.fn.chansend = function(_, data)
  local message = vim.json.decode(data)
  if message.action == 'execute' then sent[message.cell_id] = message.code end
  return #data
end

---Edit the second cell of a notebook with a kernel, on a new line at its end.
local function open_cell()
  local state = h.open_notebook('three_cells.ipynb')
  state.kernel = { connected = true, job_id = 99999, pending_cells = {}, execution_state = 'idle' }
  h.enter_cell(2)
  h.feedkeys('Govalue_one<CR>value_two<Esc>')
  vim.wait(50)
  sent = {}
  return state, state.cells[2].id, h.get_cell_content(2)
end

local function press(keys)
  h.feedkeys(keys)
  vim.wait(50)
end

local function assert_sent(state, id, expected)
  h.assert_eq(sent[id], expected, 'sent to the kernel')
  h.assert_eq(h.get_cell_content(2), expected, 'text of the cell')
  local first, last = require('ipynb.cells').get_content_range(state, 2)
  h.assert_eq(table.concat(vim.api.nvim_buf_get_lines(state.facade_buf, first, last + 1, false), '\n'), expected,
    'text in the notebook')
end

for _, key in ipairs({ '<C-CR>', '<S-CR>', '<F5>', '<F6>', '<F7>', '<F8>' }) do
  h.run_test('completed_word_is_run_while_the_menu_is_open ' .. key, function()
    local state, id, before = open_cell()
    press('ovalu<C-p><Cmd>let g:menu = pumvisible()<CR>' .. key)
    h.assert_eq(vim.g.menu, 1, 'the completion menu should be open')
    assert_sent(state, id, before .. '\nvalue_two')
  end)

  h.run_test('text_typed_at_once_with_the_key_is_run ' .. key, function()
    local state, id, before = open_cell()
    press('ox = 1' .. key)
    assert_sent(state, id, before .. '\nx = 1')
  end)

  h.run_test('text_typed_right_after_undo_is_run ' .. key, function()
    local state, id, before = open_cell()
    press('ox = 1<Esc>uoy = 2' .. key)
    assert_sent(state, id, before .. '\ny = 2')
  end)
end

for _, key in ipairs({ '<C-CR>', '<S-CR>', '<F5>', '<F6>' }) do
  h.run_test('selected_field_of_a_snippet_is_kept ' .. key, function()
    local state, id, before = open_cell()
    press('o<Cmd>lua vim.snippet.expand("print(${1:value})")<CR>' .. key)
    assert_sent(state, id, before .. '\nprint(value)')
  end)
end

h.run_test('undone_text_is_not_run', function()
  local state, id, before = open_cell()
  press('ox = 1<Esc>u<C-CR>')
  assert_sent(state, id, before)
end)

h.run_test('running_in_insert_mode_does_not_split_the_undo_step', function()
  local state, id, before = open_cell()
  press('ovalu<C-p><C-CR>_more<Esc>')
  h.assert_eq(sent[id], before .. '\nvalue_two')
  h.assert_eq(h.get_cell_content(2), before .. '\nvalue_two_more')
  h.undo()
  h.assert_eq(h.get_cell_content(2), before, 'after undo')
  h.assert_eq(h.get_edit_buffer_content(), before, 'in the cell after undo')
  h.redo()
  h.assert_eq(h.get_edit_buffer_content(), before .. '\nvalue_two_more', 'in the cell after redo')
  h.assert_eq(state.edit_state.cell_idx, 2)
end)

h.run_test('leaving_right_after_undo_keeps_the_text', function()
  for _, leave in ipairs({ '<Esc>', ':q!<CR>', 'ZQ', '<C-j>' }) do
    local state, _, before = open_cell()
    press('ox = 1<Esc>uoy = 2<Esc>' .. leave)
    h.assert_true(not state.edit_state or state.edit_state.cell_idx ~= 2, 'the cell should be closed: ' .. leave)
    h.assert_eq(h.get_cell_content(2), before .. '\ny = 2', leave)
    h.close_all_notebooks()
  end
end)

if h.summary() then vim.cmd('qa!') else vim.cmd('cquit 1') end

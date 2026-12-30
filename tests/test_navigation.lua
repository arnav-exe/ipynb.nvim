-- Tests for moving between cells: ]] and [[, <C-j> and <C-k>, and the cell picker

local h = require('tests.helpers')

print('')
print(string.rep('=', 60))
print('Running navigation tests')
print(string.rep('=', 60))
print('')

---Open a new notebook with these cells. By default: code, never run, two lines.
local function open(cells)
  for i, cell in ipairs(cells) do
    cell.id = 'cell' .. i
    cell.cell_type = cell.cell_type or 'code'
    cell.source = cell.source or ('x = %d\ny = %d'):format(i, i)
    cell.metadata = vim.empty_dict()
    if cell.cell_type == 'code' then
      cell.execution_count = cell.execution_count or vim.NIL
      cell.outputs = {}
    end
  end
  local path = vim.fn.tempname() .. '.ipynb'
  local notebook = { cells = cells, metadata = vim.empty_dict(), nbformat = 4, nbformat_minor = 5 }
  vim.fn.writefile({ vim.json.encode(notebook) }, path)
  return h.open_notebook_path(path)
end

local function open_cells(count)
  local cells = {}
  for i = 1, count do
    cells[i] = {}
  end
  return open(cells)
end

---Press keys and check the cell and the line in it (1 is the first line of text) of the cursor
local function assert_keys(keys, cell_idx, line)
  h.feedkeys(keys)
  vim.wait(50) -- <C-j> and <C-k> open the cell a moment later
  local state = h.get_state()
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local actual_idx
  if state.edit_state then
    actual_idx = state.edit_state.cell_idx
  else
    actual_idx = require('ipynb.cells').get_cell_at_line(state, row - 1)
    row = row - h.get_all_cell_ranges()[actual_idx].start - 1
  end
  h.assert_eq(('cell %d line %d'):format(actual_idx, row), ('cell %d line %d'):format(cell_idx, line), 'After ' .. keys)
end

---Run fn and return the messages of vim.notify
local function notifications(fn)
  local messages, notify = {}, vim.notify
  vim.notify = function(msg) table.insert(messages, msg) end
  local ok, err = pcall(fn)
  vim.notify = notify
  assert(ok, err)
  return table.concat(messages, '\n')
end

h.run_test('cell_picker_lists_every_kind_of_cell', function()
  local state = open({
    { source = 'never_run' }, { source = 'finished', execution_count = 7 }, { source = 'busy' }, { source = 'queued' },
    { source = '' }, { source = '\n  second line' }, { source = '# Title', cell_type = 'markdown' },
    { source = 'raw', cell_type = 'raw' },
  })
  state.cells[3].execution_state = 'busy'
  state.cells[4].execution_state = 'queued'

  local select, shown = vim.ui.select, {}
  vim.ui.select = function(items, opts, on_choice)
    shown = vim.tbl_map(opts.format_item, items)
    return select(items, opts, on_choice)
  end
  local ok, err = pcall(assert_keys, '<Leader>kj6<CR>', 6, 1)
  vim.ui.select = select
  assert(ok, err)
  h.assert_eq(table.concat(shown, '|'),
    '[ ] never_run|[7] finished|[*] busy|[.] queued|[ ] |[ ] second line|[M] # Title|[R] raw')
end)

h.run_test('notebook_info_on_a_cell_that_was_never_run', function()
  open({ {}, { execution_count = 7 } })
  local info = notifications(function() h.feedkeys(':NotebookInfo<CR>') end)
  h.assert_true(info:find('Current cell: 1', 1, true), info)
  h.assert_false(info:find('Execution count', 1, true), info)
  info = notifications(function() h.feedkeys(']]:NotebookInfo<CR>') end)
  h.assert_true(info:find('Execution count: 7', 1, true), info)
end)

h.run_test('cell_motions_take_a_count', function()
  open_cells(12)
  assert_keys('gg5]]', 6, 1)
  assert_keys(']]', 7, 1)
  assert_keys('3[[', 4, 1)
  assert_keys('99]]', 12, 1)
  assert_keys('99[[', 1, 1)
end)

h.run_test('cell_motions_are_jumps', function()
  open_cells(12)
  h.feedkeys('5]]j:clearjumps<CR>')
  assert_keys(']]', 7, 1)
  assert_keys('2]]', 9, 1)
  assert_keys('[[', 8, 1)
  assert_keys('<C-o>', 9, 1)
  assert_keys('<C-o>', 7, 1)
  assert_keys('<C-o>', 6, 2)
  assert_keys('2<C-i>', 9, 1)
  assert_keys("G''", 9, 1)

  -- A motion that cannot move is not a jump
  h.feedkeys('G:clearjumps<CR>]]')
  h.assert_eq(#vim.fn.getjumplist()[1], 0, 'Jumps after ]] in the last cell')
end)

h.run_test('cell_picker_is_a_jump', function()
  open_cells(12)
  h.feedkeys('5]]j:clearjumps<CR>')
  assert_keys('<Leader>kj9<CR>', 9, 1)
  assert_keys('<Leader>kj2<CR>', 2, 1)
  assert_keys('<Leader>kj<CR>', 2, 1) -- cancelled
  assert_keys('<C-o>', 9, 1)
  assert_keys('<C-o>', 6, 2)
  assert_keys('2<C-i>', 2, 1)
end)

h.run_test('cell_mode_motions_take_a_count_and_are_jumps', function()
  local state = open_cells(12)
  h.feedkeys('5]]j:clearjumps<CR>')
  assert_keys('<CR>', 6, 2)
  assert_keys('3<C-j>', 9, 1)
  assert_keys('99<C-j>', 12, 1)
  assert_keys('2<C-k>', 10, 1)
  assert_keys('99<C-k>', 1, 1)
  assert_keys('<C-k>', 1, 1)

  -- Back in the notebook, <C-o> goes through the cells in the notebook buffer
  h.feedkeys('<Esc>')
  h.assert_true(state.edit_state == nil, '<Esc> should leave the cell')
  for _, jump in ipairs(vim.fn.getjumplist()[1]) do
    h.assert_eq(jump.bufnr, state.facade_buf, 'Buffer in the jump list')
  end
  assert_keys('<C-o>', 10, 1)
  assert_keys('<C-o>', 12, 1)
  assert_keys('<C-o>', 9, 1)
  assert_keys('<C-o>', 6, 2)
  h.assert_eq(vim.api.nvim_get_current_buf(), state.facade_buf, 'Buffer after <C-o>')
end)

h.run_test('execute_and_next_moves_one_cell_whatever_the_count', function()
  local cells = {}
  for i = 1, 6 do
    cells[i] = { cell_type = 'markdown' }
  end
  open(cells)
  assert_keys('3<S-CR>', 2, 1)
  h.enter_cell(2)
  assert_keys('3<S-CR>', 3, 1)
end)

os.exit(h.summary() and 0 or 1)

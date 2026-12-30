-- Tests for cells that contain a NUL character, for example from :s/,/\n/g

local h = require('tests.helpers')

print('=' .. string.rep('=', 59))
print('Running NUL character tests')
print('=' .. string.rep('=', 59))

-- First in a process that limits itself, because a parser with this bug fills the memory
h.run_test('parser_accepts_nul', function()
  local parser = vim.api.nvim_get_runtime_file('parser/ipynb.*', false)[1]
  local child = h.fixture_path('nul_parse_child.lua')
  local res = vim.system({ vim.v.progpath, '--clean', '--headless', '-l', child, parser }):wait(20000)
  h.assert_eq(res.stdout, 'parsed', ('exit code %d, signal %d: %s'):format(res.code, res.signal, res.stderr))
end)
if h.results.failed > 0 then
  print('The other tests would parse a NUL in this process, so they do not run.')
  h.summary()
  os.exit(1)
end

local dir = vim.fn.tempname()
vim.fn.mkdir(dir, 'p')

---Open a new notebook whose cells have these sources: one code cell, then markdown cells
local function open(name, sources)
  local cells = {}
  for i, source in ipairs(sources) do
    cells[i] = { cell_type = 'markdown', id = 'cell' .. i, metadata = vim.empty_dict(), source = source }
  end
  cells[1].cell_type, cells[1].outputs, cells[1].execution_count = 'code', {}, 1
  local path = dir .. '/' .. name .. '.ipynb'
  local notebook = { cells = cells, metadata = vim.empty_dict(), nbformat = 4, nbformat_minor = 5 }
  vim.fn.writefile({ vim.json.encode(notebook) }, path)
  return h.open_notebook_path(path), path
end

local function read(path)
  local file = assert(io.open(path, 'rb'))
  local text = file:read('*a')
  file:close()
  return text
end

---The cell has this source in the notebook buffer, the state and the shadow file.
local function assert_source(state, cell_idx, source)
  h.assert_eq(state.cells[cell_idx].source, source, 'Source in the state')
  local first, last = require('ipynb.cells').get_content_range(state, cell_idx)
  local lines = vim.api.nvim_buf_get_lines(state.facade_buf, first, last + 1, false)
  h.assert_eq(table.concat(lines, '\n'), source, 'Source in the notebook buffer')
  require('ipynb.lsp.shadow').flush_shadow_write(state)
  if state.cells[cell_idx].type == 'code' then
    h.assert_true(read(state.shadow_path):find('\n' .. source .. '\n', 1, true), 'Source in the shadow file')
  end
end

h.run_test('typed_nul_is_undone_and_saved', function()
  local state, path = open('typed', { 'x = 1' })
  h.enter_cell(1)
  h.insert_text_and_esc('print(1,2)', 'o')
  h.feedkeys(':s/,/\\n/g<CR>')
  vim.api.nvim_exec_autocmds('TextChanged', { buffer = h.get_edit_buf() })
  assert_source(state, 1, 'x = 1\nprint(1\0002)')

  h.undo()
  assert_source(state, 1, 'x = 1\nprint(1,2)')
  h.redo()
  assert_source(state, 1, 'x = 1\nprint(1\0002)')

  h.feedkeys('A<C-v>000<Esc>')
  vim.api.nvim_exec_autocmds('TextChanged', { buffer = h.get_edit_buf() })
  assert_source(state, 1, 'x = 1\nprint(1\0002)\0')

  h.exit_cell()
  vim.cmd('write')
  h.assert_eq(require('ipynb.io').read_ipynb(path)[1].source, 'x = 1\nprint(1\0002)\0', 'Source in the file')
end)

h.run_test('saved_nul_opens', function()
  local state = open('saved', { "x = 1\nprint('a\0b')", '\0' })
  assert_source(state, 1, "x = 1\nprint('a\0b')")
  assert_source(state, 2, '\0')

  vim.cmd('edit')
  state = h.get_state()
  assert_source(state, 1, "x = 1\nprint('a\0b')")

  -- Writes the whole shadow file again
  vim.api.nvim_win_set_cursor(0, { 7, 0 })
  h.feedkeys('<Leader>ky')
  h.assert_eq(state.cells[2].type, 'code')
  assert_source(state, 2, '\0')
end)

h.run_test('cell_picker_shows_nul', function()
  open('picker', { 'x = 1', '\0 title' })
  h.feedkeys('<Leader>kj2<CR>')
  h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], 6, 'Line of the cursor')
end)

vim.fn.delete(dir, 'rf')
os.exit(h.summary() and 0 or 1)

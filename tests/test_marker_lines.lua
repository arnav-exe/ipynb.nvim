-- Lines of a cell that look like the lines that separate cells in the notebook buffer. They must be saved like any
-- other text, and must not disturb the highlighting (issues #94 and #138).
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_marker_lines.lua

local h = require('tests.helpers')

vim.lsp.enable({ 'basedpyright', 'pyright', 'ruff' }, false)

-- As they are, as the notebook buffer has them, and almost like them
local LINES = {}
for _, marker in ipairs({ '# <</ipynb_nvim>>', '# <<ipynb_nvim:code>>', '# <<ipynb_nvim:markdown>>', '# <<ipynb_nvim:raw>>' }) do
  vim.list_extend(LINES, {
    marker, marker .. ' ', marker .. '  ', marker .. '\t', marker .. ' x', '#' .. marker, '# ' .. marker, ' ' .. marker,
  })
end
local TEXT = 'before\n' .. table.concat(LINES, '\n') .. '\nafter'

---Open a notebook whose second cell has the type and text
local function open(cell_type, source)
  local function cell(id, type, text)
    local result = { id = id, cell_type = type, metadata = vim.empty_dict(), source = text }
    if type == 'code' then
      result.outputs, result.execution_count = {}, 1
    end
    return result
  end
  local path = vim.fn.tempname() .. '.ipynb'
  vim.fn.writefile({ vim.json.encode({
    cells = { cell('first', 'code', 'a = 1'), cell('second', cell_type, source), cell('third', 'code', 'c = 3') },
    metadata = { language_info = { name = 'python' } }, nbformat = 4, nbformat_minor = 5,
  }) }, path)
  return h.open_notebook_path(path), path
end

---Compare what is in the file after saving, on the screen, and in the syntax tree
local function assert_cells(state, path, expected)
  vim.cmd('silent write')
  local saved = vim.json.decode(table.concat(vim.fn.readfile(path), '\n')).cells
  h.assert_eq(#saved, #expected, 'Number of cells in the file')
  local root = vim.treesitter.get_parser(state.facade_buf, 'ipynb'):parse()[1]:root()
  h.assert_false(root:has_error(), 'Syntax error')
  local nodes = vim.tbl_filter(function(node) return node:type() == 'cell' end, root:named_children())
  h.assert_eq(#nodes, #expected, 'Number of cells in the syntax tree')
  for i, source in ipairs(expected) do
    local text = saved[i].source
    h.assert_eq(type(text) == 'table' and table.concat(text) or text, source, 'Cell ' .. i .. ' in the file')
    local first, last = require('ipynb.cells').get_content_range(state, i)
    local shown = vim.api.nvim_buf_get_lines(state.facade_buf, first, last + 1, false)
    for row, line in ipairs(vim.split(source, '\n')) do
      h.assert_eq(vim.trim(shown[row]), vim.trim(line), 'Line on the screen')
    end
    local top, _, bottom = nodes[i]:range()
    h.assert_eq(top, first - 1, 'First line of cell ' .. i .. ' in the syntax tree')
    h.assert_eq(bottom, last + 2, 'Last line of cell ' .. i .. ' in the syntax tree')
  end
end

for _, cell_type in ipairs({ 'code', 'markdown', 'raw' }) do
  h.run_test('marker_lines_in_a_file_are_kept ' .. cell_type, function()
    local state, path = open(cell_type, TEXT)
    assert_cells(state, path, { 'a = 1', TEXT, 'c = 3' })
    h.enter_cell(1)
    h.insert_text_and_esc('x', 'A')
    h.exit_cell()
    assert_cells(state, path, { 'a = 1x', TEXT, 'c = 3' })
    -- Entering a cell must not change it either
    h.enter_cell(2)
    h.assert_eq(h.get_edit_buffer_content(), TEXT)
    vim.cmd('edit!')
    h.assert_eq(h.get_edit_buffer_content(), TEXT, 'after :e! in the cell')
    h.exit_cell()
    h.assert_false(vim.bo[state.facade_buf].modified, 'Nothing was changed')
    vim.cmd('edit!')
    assert_cells(state, path, { 'a = 1x', TEXT, 'c = 3' })
  end)

  h.run_test('typed_and_pasted_marker_lines_are_kept ' .. cell_type, function()
    local state, path = open(cell_type, 'b')
    h.enter_cell(2)
    local expected = 'b'
    for _, line in ipairs(LINES) do
      if not line:find('\t') then
        h.insert_text_and_esc(line, 'o')
        h.feedkeys(':s/^\\s\\+$//e<CR>')
        expected = expected .. '\n' .. line
      end
    end
    -- Automatic comments and indentation would add to what is typed
    h.assert_eq(h.get_edit_buffer_content():gsub('\n%s+', '\n'), expected:gsub('\n%s+', '\n'))
    local typed = h.get_edit_buffer_content()
    assert_cells(state, path, { 'a = 1', typed, 'c = 3' })

    vim.fn.setreg('a', TEXT, 'l')
    h.feedkeys('G"ap')
    vim.api.nvim_exec_autocmds('TextChanged', { buffer = h.get_edit_buf() })
    assert_cells(state, path, { 'a = 1', typed .. '\n' .. TEXT, 'c = 3' })
    h.undo()
    h.assert_eq(h.get_edit_buffer_content(), typed)
    assert_cells(state, path, { 'a = 1', typed, 'c = 3' })
    h.redo()
    h.assert_eq(h.get_edit_buffer_content(), typed .. '\n' .. TEXT)
    h.exit_cell()
    assert_cells(state, path, { 'a = 1', typed .. '\n' .. TEXT, 'c = 3' })
  end)
end

os.exit(h.summary() and 0 or 1)

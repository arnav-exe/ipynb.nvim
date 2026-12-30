-- Cells of a type that the notebook format does not define must be saved with everything they had.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_unknown_cell_types.lua

local h = require('tests.helpers')

print(string.rep('=', 60))
print('Running unknown cell type tests')
print(string.rep('=', 60))

local function read(path)
  return table.concat(vim.fn.readfile(path, 'b'), '\n')
end

local function sources(state)
  return vim.iter(state.cells):map(function(cell) return cell.source end):join(' | ')
end

local foreign = [[
{
 "cells": [
  {
   "cell_type": "sql-cell",
   "connection": {
    "empty": {},
    "port": 5432.0
   },
   "id": "c1",
   "metadata": {
    "tags": []
   },
   "level": 2.0,
   "outputs": [
    {
     "rows": 1
    }
   ],
   "source": "select 1\nfrom t"
  },
  {
   "cell_type": "vnd.chart/2 >>",
   "id": "c2",
   "metadata": {},
   "spec": null
  },
  {
   "id": "c3",
   "metadata": {},
   "note": "no type",
   "source": [
    "three"
   ]
  },
  {
   "cell_type": "raw",
   "id": "c4",
   "metadata": {},
   "source": [
    "four"
   ]
  }
 ],
 "metadata": {
  "kernelspec": {
   "display_name": "Python 3",
   "language": "python",
   "name": "python3"
  },
  "language_info": {
   "name": "python"
  }
 },
 "nbformat": 4,
 "nbformat_minor": 5
}
]]

local function open()
  h.close_all_notebooks()
  local path = vim.fn.tempname() .. '.ipynb'
  vim.fn.writefile(vim.split(foreign, '\n'), path, 'b')
  return h.open_notebook_path(path), path
end

---@param expected string Text of the file after :w
local function assert_saved(path, expected)
  vim.cmd.write()
  h.assert_eq(read(path), expected)
end

local function replace(text, old, new)
  local first, last = text:find(old, 1, true)
  assert(first, old .. ' should be in the notebook')
  return text:sub(1, first - 1) .. new .. text:sub(last + 1)
end

h.run_test('cells of an unknown type are saved as they were', function()
  local state, path = open()
  h.assert_eq(sources(state), 'select 1\nfrom t |  | three | four')
  assert_saved(path, foreign)

  -- Only the text of an edited cell changes
  h.enter_cell(4)
  h.feedkeys('A!<Esc>')
  h.exit_cell()
  local expected = replace(foreign, '"four"', '"four!"')
  assert_saved(path, expected)
  h.enter_cell(1)
  h.feedkeys('A0<Esc>')
  h.exit_cell()
  assert_saved(path, replace(expected, '"select 1\\nfrom t"', '[\n    "select 10\\n",\n    "from t"\n   ]'))
  h.feedkeys('u')
  assert_saved(path, expected)
end)

h.run_test('cell of an unknown type keeps everything when it is cut and pasted', function()
  local state, path = open()
  local before = vim.json.decode(foreign).cells[1]
  h.enter_cell(1)
  h.exit_cell()
  require('ipynb.keymaps').cut_cell(state)
  require('ipynb.keymaps').paste_cell(state, 'below')
  vim.cmd.write()
  local cell = vim.json.decode(read(path)).cells[2]
  h.assert_true(cell.id ~= before.id, 'A pasted cell gets its own id')
  cell.id = before.id
  h.assert_eq(vim.inspect(cell), vim.inspect(before))
end)

h.run_test('cell of an unknown type can be converted', function()
  local _, path = open()
  h.enter_cell(1)
  h.exit_cell()
  vim.cmd.NotebookMakeMarkdown()
  vim.cmd.write()
  local cell = vim.json.decode(read(path)).cells[1]
  h.assert_eq(cell.cell_type, 'markdown')
  h.assert_eq(table.concat(cell.source), 'select 1\nfrom t')
  h.assert_eq(cell.connection, nil)
end)

h.run_test('cell of an unknown type comes back whole when undo restores it', function()
  local small = vim.json.encode({
    cells = {
      { cell_type = 'sql-cell', id = 'c1', metadata = vim.empty_dict(), source = { 'select 1' } },
      { cell_type = 'code', execution_count = vim.NIL, id = 'c2', metadata = vim.empty_dict(), outputs = {}, source = { 'x=1' } },
    },
    metadata = vim.empty_dict(), nbformat = 4, nbformat_minor = 5,
  })
  for _, text in ipairs({ small, foreign }) do
    for _, keys in ipairs({ 'dd', 'ddp', '\\km' }) do
      h.close_all_notebooks()
      local path = vim.fn.tempname() .. '.ipynb'
      vim.fn.writefile(vim.split(text, '\n'), path, 'b')
      h.open_notebook_path(path)
      vim.api.nvim_win_set_cursor(0, { 2, 0 })
      h.feedkeys(keys)
      h.feedkeys(keys == 'ddp' and 'uu' or 'u')
      vim.cmd.write()
      h.assert_eq(vim.inspect(vim.json.decode(read(path)).cells), vim.inspect(vim.json.decode(text).cells), keys .. ' and undo')
    end
  end
end)

vim.cmd(h.summary() and 'qa!' or 'cquit 1')

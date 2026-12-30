-- A notebook file that cannot be read completely must never be overwritten with what the buffer
-- shows, and an open notebook must stay as it is when loading its file again fails.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_failed_load.lua

local h = require('tests.helpers')
local output = require('ipynb.output')

print(string.rep('=', 60))
print('Running failed load tests')
print(string.rep('=', 60))

local function code_cell(id, source)
  return {
    cell_type = 'code',
    id = id,
    metadata = vim.empty_dict(),
    execution_count = vim.NIL,
    outputs = {},
    source = { source },
  }
end

local function encode(cells, extra)
  return vim.json.encode(vim.tbl_extend('force', {
    nbformat = 4, nbformat_minor = 5, metadata = vim.empty_dict(), cells = cells,
  }, extra or {}))
end

local good = encode({ code_cell('c1', 'a = 1'), code_cell('c2', 'b = 2') })
local merged = encode({ code_cell('c1', 'a = 1'), code_cell('c2', 'b = 3') })

---Write a file as another program would, so that :checktime notices it
local mtime = os.time()
local function put(path, text)
  vim.fn.writefile(vim.split(text, '\n'), path, 'b')
  mtime = mtime + 10
  vim.uv.fs_utime(path, mtime, mtime)
end

local function read(path)
  return table.concat(vim.fn.readfile(path, 'b'), '\n')
end

---@return string path in its own directory
local function new_path(name)
  h.close_all_notebooks()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir)
  return dir .. '/' .. name
end

local function sources(state)
  return vim.iter(state.cells):map(function(cell) return cell.source end):join(' | ')
end

---Type a command and return the error it shows, if any. After an error Neovim waits for a second
---before it draws the screen, so every error makes these tests slower.
local function command(cmd)
  vim.v.errmsg = ''
  h.feedkeys(':' .. cmd .. '<CR>')
  vim.wait(20)
  return vim.v.errmsg
end

local function assert_contains(text, part)
  h.assert_true(text:find(part, 1, true) ~= nil, ('"%s" should contain "%s"'):format(text, part))
end

---Open a file that must be refused, and check that it cannot be overwritten
local function assert_refused(name, text, reason)
  local path = new_path(name)
  put(path, text)
  -- pcall(): scripts must see the error too
  local ok, err = pcall(vim.cmd.edit, vim.fn.fnameescape(path))
  h.assert_false(ok, name .. ' should not open')
  assert_contains(err, name .. ' was not opened: ' .. reason)
  h.feedkeys('ihello<Esc>')
  ok, err = pcall(vim.cmd, 'w!')
  h.assert_false(ok, name .. ' should not be saved')
  assert_contains(err, 'Not saved, because ' .. name .. ' was not opened: ' .. reason)
  h.assert_eq(read(path), text, 'File after :w!')
end

--------------------------------------------------------------------------------
-- Loading an open notebook again
--------------------------------------------------------------------------------

local breakages = {
  { name = 'conflict_markers', reason = 'it has Git conflict markers',
    text = '{\n "cells": [\n<<<<<<< HEAD\n ],\n=======\n  1\n ],\n>>>>>>> other\n "nbformat": 4\n}\n' },
  { name = 'truncated', reason = 'it is not valid JSON at character', text = good:sub(1, 100) },
  { name = 'empty', reason = 'it is empty', text = '' },
  { name = 'old_format', reason = 'it has notebook format 3', text = '{"nbformat": 3, "worksheets": []}' },
  { name = 'damaged_metadata', reason = 'its metadata is damaged',
    text = encode({ code_cell('c1', 'a = 1') }, { metadata = { language_info = vim.NIL } }) },
  { name = 'gone', reason = 'it no longer exists' },
  { name = 'unreadable', reason = 'it cannot be read', text = good, mode = 0 },
}

---@param reload string Command that loads the file again
---@param unsaved boolean Whether the notebook has unsaved text and output
local function test_reload(breakage, reload, unsaved)
  local path = new_path('nb.ipynb')
  put(path, good)
  local state = h.open_notebook_path(path)
  local buf = state.facade_buf
  if unsaved then
    h.enter_cell(1)
    h.feedkeys('A0<Esc>')
    h.exit_cell()
    output.append_output(state.cells[2], { output_type = 'stream', name = 'stdout', text = 'ran\n' })
    -- Neovim asks what to do if the buffer has changes too: load the file
    vim.api.nvim_create_autocmd('FileChangedShell', {
      buffer = buf,
      callback = function() vim.v.fcs_choice = 'reload' end,
    })
  end
  local expected = unsaved and 'a = 10 | b = 2' or 'a = 1 | b = 2'
  local lines = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')

  local function check(step)
    h.assert_true(require('ipynb.state').get(buf) == state, step .. ' should keep the notebook state')
    h.assert_eq(sources(state), expected, 'Cells after ' .. step)
    h.assert_eq(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n'), lines, 'Text after ' .. step)
    h.assert_true(vim.bo[buf].modified, 'The notebook should count as modified after ' .. step)
    h.assert_eq(#state.cells[2].outputs, unsaved and 1 or 0, 'Outputs after ' .. step)
  end

  if breakage.text then
    put(path, breakage.text)
    if breakage.mode then vim.uv.fs_chmod(path, breakage.mode) end
  else
    vim.fn.delete(path)
  end
  assert_contains(command(reload), 'nb.ipynb was not reloaded: ' .. breakage.reason)
  check(reload)
  h.assert_true(vim.treesitter.highlighter.active[buf] ~= nil, 'Highlighting should survive')

  -- Undo must not bring back the empty buffer
  h.feedkeys('u')
  check('u')
  local ok, err = pcall(vim.cmd.write)
  h.assert_false(ok, 'The changed file should not be overwritten')
  -- Neovim itself refuses to write an unreadable file
  assert_contains(err, breakage.mode and 'E505' or 'changed on disk')
  check(':w')
  if breakage.mode then vim.uv.fs_chmod(path, tonumber('644', 8)) end
  h.assert_eq(vim.uv.fs_stat(path) and read(path) or nil, breakage.text, 'File after :w')

  -- Editing goes on
  h.enter_cell(2)
  h.feedkeys('A5<Esc>')
  h.exit_cell()
  h.assert_eq(sources(state), expected .. '5', 'Cells after an edit')
  h.feedkeys('u')
  check('an edit and u')

  put(path, merged)
  h.assert_eq(command('edit!'), '', 'The repaired file should load')
  h.assert_eq(sources(state), 'a = 1 | b = 3')
  h.assert_false(vim.bo[buf].modified, 'The repaired notebook is what the file holds')
  h.assert_eq(command('w'), '', 'The repaired notebook can be saved')
end

for _, breakage in ipairs(breakages) do
  h.run_test(breakage.name .. ', unsaved changes: edit!', function()
    test_reload(breakage, 'edit!', true)
  end)
end

for _, case in ipairs({
  { reload = 'edit', unsaved = false },
  { reload = 'checktime', unsaved = true },
  -- What an autocmd in a Lua config does. Neovim handles errors differently there.
  { reload = 'lua vim.cmd.checktime()', unsaved = false },
}) do
  h.run_test(breakages[1].name .. ': ' .. case.reload, function()
    test_reload(breakages[1], case.reload, case.unsaved)
  end)
end

h.run_test('unchanged file can be saved after a failed reload', function()
  local path = new_path('nb.ipynb')
  put(path, good)
  local state = h.open_notebook_path(path)
  put(path, breakages[1].text)
  command('edit')
  put(path, good)
  h.assert_eq(command('w'), '')
  h.assert_eq(#vim.json.decode(read(path)).cells, 2)
  h.assert_false(vim.bo[state.facade_buf].modified)
end)

h.run_test('failed reload can be overwritten with :w!', function()
  local path = new_path('nb.ipynb')
  put(path, good)
  local state = h.open_notebook_path(path)
  put(path, breakages[1].text)
  command('edit')
  h.assert_eq(command('w!'), '')
  h.assert_eq(#vim.json.decode(read(path)).cells, 2)
  h.assert_false(vim.bo[state.facade_buf].modified)
end)

h.run_test('typing in a cell goes on after a failed reload', function()
  local path = new_path('nb.ipynb')
  put(path, good)
  local state = h.open_notebook_path(path)
  h.enter_cell(2)
  h.feedkeys('A5<Esc>')
  vim.api.nvim_create_autocmd('FileChangedShell', {
    buffer = state.facade_buf,
    callback = function() vim.v.fcs_choice = 'reload' end,
  })
  put(path, breakages[1].text)
  assert_contains(command('checktime'), 'it has Git conflict markers')
  h.assert_true(h.is_in_edit_float(), 'The cell should stay open')
  h.feedkeys('A6<Esc>')
  h.assert_eq(sources(state), 'a = 1 | b = 256')
  h.exit_cell()
  h.assert_eq(sources(state), 'a = 1 | b = 256')
end)

h.run_test('notebook in a hidden buffer survives a failed reload', function()
  for _, reload in ipairs({ 'checktime %d', 'buffer %d' }) do
    local path = new_path('nb.ipynb')
    put(path, good)
    local state = h.open_notebook_path(path)
    local lines = vim.fn.getline(1, '$')
    vim.cmd.enew()
    put(path, breakages[1].text)
    assert_contains(command(reload:format(state.facade_buf)), 'it has Git conflict markers')
    vim.cmd.buffer(state.facade_buf)
    h.assert_eq(sources(state), 'a = 1 | b = 2')
    h.assert_eq(table.concat(vim.fn.getline(1, '$'), '\n'), table.concat(lines, '\n'))
    h.assert_true(vim.bo.modified)
  end
end)

h.run_test('raw file shown by :noautocmd edit is not taken for the notebook', function()
  local path = new_path('nb.ipynb')
  put(path, good)
  h.open_notebook_path(path)
  command('noautocmd edit')
  for _, cmd in ipairs({ 'w', 'w!' }) do
    local ok, err = pcall(vim.cmd, cmd)
    h.assert_false(ok, 'The raw file should not be saved as a notebook')
    assert_contains(err, 'Not saved, because this buffer does not show the notebook')
    h.assert_eq(read(path), good)
  end
  h.assert_eq(command('edit!'), '')
  h.assert_eq(sources(h.get_state()), 'a = 1 | b = 2')
end)

--------------------------------------------------------------------------------
-- Opening
--------------------------------------------------------------------------------

h.run_test('files that are not complete notebooks are refused', function()
  for _, case in ipairs({
    { 'conflict.ipynb', breakages[1].text, 'it has Git conflict markers' },
    { 'truncated.ipynb', good:sub(1, 100), 'it is not valid JSON at character' },
    { 'list.ipynb', '[]', 'it has no list of cells' },
    { 'null.ipynb', 'null', 'it has no list of cells' },
    { 'object.ipynb', '{}', 'it has no list of cells' },
    { 'cells.ipynb', '{"nbformat": 4, "cells": {"a": 1}}', 'it has no list of cells' },
    { 'cell.ipynb', encode({ code_cell('c1', 'a'), vim.NIL }), 'cell 2 is damaged' },
    { 'source.ipynb', encode({ { cell_type = 'code', source = vim.NIL } }), 'cell 1 is damaged' },
    { 'outputs.ipynb', encode({ { cell_type = 'code', source = 'a', outputs = vim.NIL } }), 'cell 1 is damaged' },
    { 'metadata.ipynb', encode({}, { metadata = vim.NIL }), 'its metadata is damaged' },
  }) do
    assert_refused(unpack(case))
  end
end)

h.run_test('no command writes to a file that was refused', function()
  local path = new_path('nb.ipynb')
  put(path, breakages[1].text)
  command('edit ' .. path)
  h.feedkeys('ihello<Esc>')
  for _, cmd in ipairs({ 'w', 'wa', 'wq', 'w! %:p' }) do
    local ok, err = pcall(vim.cmd, cmd)
    h.assert_false(ok, ':' .. cmd .. ' should fail')
    assert_contains(err, 'Not saved, because nb.ipynb was not opened')
    h.assert_eq(read(path), breakages[1].text, 'File after :' .. cmd)
  end
end)

h.run_test('unreadable file is not a new notebook', function()
  local path = new_path('secret.ipynb')
  put(path, good)
  vim.uv.fs_chmod(path, tonumber('200', 8)) -- it can be written, but not read
  local ok, err = pcall(vim.cmd.edit, path)
  h.assert_false(ok, 'An unreadable file should not open')
  assert_contains(err, 'secret.ipynb was not opened: it cannot be read')
  ok, err = pcall(vim.cmd, 'w!')
  h.assert_false(ok, 'An unreadable file should not be overwritten')
  assert_contains(err, 'Not saved, because secret.ipynb was not opened')
  vim.uv.fs_chmod(path, tonumber('644', 8))
  h.assert_eq(read(path), good)
  h.assert_eq(command('edit!'), '')
  h.assert_eq(sources(h.get_state()), 'a = 1 | b = 2')
end)

h.run_test('repaired file opens', function()
  for _, reload in ipairs({ 'edit', 'checktime' }) do
    local path = new_path('nb.ipynb')
    put(path, breakages[1].text)
    command('edit ' .. path)
    put(path, good)
    h.assert_eq(command(reload), '')
    h.assert_eq(sources(h.get_state()), 'a = 1 | b = 2')
    h.enter_cell(2)
    h.feedkeys('A5<Esc>')
    h.exit_cell()
    h.assert_eq(command('w'), '')
    h.assert_eq(table.concat(vim.json.decode(read(path)).cells[2].source), 'b = 25')
  end
end)

h.run_test('notebook in an old format is refused with the command that converts it', function()
  local old = '{"nbformat": 3, "nbformat_minor": 0, "metadata": {}, "worksheets": [{"cells": []}]}'
  assert_refused('my old.ipynb', old, 'it has notebook format 3, and only 4 is supported. '
    .. "Convert it with: jupyter nbconvert --to notebook --nbformat 4 'my old.ipynb'")
end)

h.run_test('empty file opens as a new notebook', function()
  for _, text in ipairs({ '', '\n', ' \n\n' }) do
    local path = new_path('zero.ipynb')
    put(path, text)
    h.assert_eq(command('edit ' .. path), '')
    local state = h.get_state()
    h.assert_eq(sources(state), '')
    -- As with a file that does not exist, :e! drops what was typed
    for _ = 1, 2 do
      h.enter_cell(1)
      h.feedkeys('ihello<Esc>')
      h.exit_cell()
      h.assert_eq(command('edit!'), '')
      h.assert_eq(sources(state), '')
    end
    h.enter_cell(1)
    h.feedkeys('ihello<Esc>')
    h.exit_cell()
    h.assert_eq(command('w'), '')
    h.assert_eq(table.concat(vim.json.decode(read(path)).cells[1].source), 'hello')
    h.assert_false(vim.bo[state.facade_buf].modified)
  end
end)

vim.cmd(h.summary() and 'qa!' or 'cquit 1')

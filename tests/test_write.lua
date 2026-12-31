-- Write commands must do in a notebook what they do in any other buffer: write the file they name,
-- leave every other file alone, and clear 'modified' only when the notebook's own file was written.
-- Each one is tried from Notebook mode and from inside a cell.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_write.lua

local h = require('tests.helpers')
local kernel = require('ipynb.kernel')
local tests_dir = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h')

print(string.rep('=', 60))
print('Running write command tests')
print(string.rep('=', 60))

local function write_notebook(path, source)
  local cell = {
    cell_type = 'code',
    id = 'c1',
    metadata = vim.empty_dict(),
    execution_count = vim.NIL,
    outputs = {},
    source = { source },
  }
  vim.fn.writefile({
    vim.json.encode({ nbformat = 4, nbformat_minor = 5, metadata = vim.empty_dict(), cells = { cell } }),
  }, path)
end

---Text of the only cell of a notebook, or of the line that holds it in the raw text of the notebook buffer
local function text_in(path)
  if vim.fn.filereadable(path) == 0 then return nil end
  local lines = vim.fn.readfile(path)
  if path:match('%.ipynb$') then
    return table.concat(vim.json.decode(table.concat(lines, '\n')).cells[1].source)
  end
  return lines[2]
end

---Open good.ipynb ("x = 1") in its own directory, next to exists.ipynb ("z = 0")
local function open()
  h.close_all_notebooks()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir)
  dir = vim.uv.fs_realpath(dir)
  write_notebook(dir .. '/good.ipynb', 'x = 1')
  write_notebook(dir .. '/exists.ipynb', 'z = 0')
  vim.cmd.cd(dir)
  return h.open_notebook_path('good.ipynb'), dir .. '/'
end

local function command(cmd)
  h.feedkeys(':' .. cmd .. '<CR>')
end

---Append to the cell's line, from Notebook mode or from inside the cell
local function type_text(mode, text)
  if mode == 'notebook' then
    h.enter_cell(1)
  end
  h.feedkeys('A' .. text .. '<Esc>')
  if mode == 'notebook' then
    h.exit_cell()
  end
end

---:checktime, which also runs when the terminal gets the focus back. Neovim must know that the plugin
---wrote the file, or it takes the save for a change by another program: it reloads the notebook, and if
---there are unsaved changes it asks the user first.
local function checktime()
  local asked = false
  local autocmd = vim.api.nvim_create_autocmd('FileChangedShell', {
    callback = function() asked = true end,
  })
  vim.cmd.checktime()
  vim.api.nvim_del_autocmd(autocmd)
  h.assert_false(asked, 'Neovim should not think that the file was changed by another program')
end

---Start a stand-in for the kernel that answers every run with "ran <code>"
local function start_kernel(state)
  local jobstart = vim.fn.jobstart
  vim.fn.jobstart = function(_, opts)
    local bridge = tests_dir .. '/fixtures/kernel_echo_bridge.lua'
    return jobstart({ vim.v.progpath, '--headless', '-u', 'NONE', '-i', 'NONE', '-l', bridge }, opts)
  end
  local ok, started = pcall(kernel.start_bridge, state, vim.v.progpath)
  vim.fn.jobstart = jobstart
  assert(ok and started, 'Bridge job should start')
  assert(vim.wait(5000, function() return state.kernel.connected end, 10), 'Kernel should start')
end

---Run the cell with the plugin's key and wait for its output
local function run_cell(state, mode)
  h.feedkeys(mode == 'cell' and '<C-CR>' or '\\kx')
  assert(vim.wait(5000, function() return #state.cells[1].outputs > 0 end, 10), 'Output should arrive')
end

---@param files table<string, string|false> expected cell text per file, false if there must be no such file
local function check(state, dir, step, name, modified, files)
  h.assert_eq(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(state.facade_buf), ':t'), name, step .. ', notebook name')
  h.assert_eq(state.source_path, dir .. name, step .. ', source_path')
  h.assert_eq(vim.bo[state.facade_buf].modified, modified, step .. ', modified')
  for file, text in pairs(files) do
    h.assert_eq(text_in(dir .. file) or false, text, step .. ', ' .. file)
  end
end

for _, mode in ipairs({ 'notebook', 'cell' }) do
  local function start()
    local state, dir = open()
    if mode == 'cell' then h.enter_cell(1) end
    type_text(mode, '0')
    return state, dir
  end

  -- Writing a copy
  for _, case in ipairs({
    { cmd = 'w other.ipynb', file = 'other.ipynb' },
    { cmd = 'w! exists.ipynb', file = 'exists.ipynb' },
    { cmd = 'w other.py', file = 'other.py' },
  }) do
    h.run_test(('write_copy_leaves_notebook_unsaved: %s, %s mode'):format(case.cmd, mode), function()
      local state, dir = start()
      command(case.cmd)
      check(state, dir, case.cmd, 'good.ipynb', true, { ['good.ipynb'] = 'x = 1', [case.file] = 'x = 10' })

      type_text(mode, '0')
      command('w')
      check(state, dir, ':w', 'good.ipynb', false, { ['good.ipynb'] = 'x = 100', [case.file] = 'x = 10' })
    end)
  end

  -- Moving on to another file
  for _, case in ipairs({
    { cmd = 'saveas other.ipynb', file = 'other.ipynb' },
    -- the name contains the id of the cell
    { cmd = 'saveas abc1.ipynb', file = 'abc1.ipynb' },
    { cmd = 'saveas! exists.ipynb', file = 'exists.ipynb' },
    { cmd = 'saveas other.py', file = 'other.py' },
  }) do
    h.run_test(('saveas_leaves_original_alone: %s, %s mode'):format(case.cmd, mode), function()
      local state, dir = start()
      command(case.cmd)
      check(state, dir, case.cmd, case.file, false, { ['good.ipynb'] = 'x = 1', [case.file] = 'x = 10' })

      -- Later saves go to the new file from both modes
      h.exit_cell()
      type_text('notebook', '0')
      command('w')
      check(state, dir, ':w in notebook mode', case.file, false, { ['good.ipynb'] = 'x = 1', [case.file] = 'x = 100' })
      h.enter_cell(1)
      type_text('cell', '0')
      command('w')
      check(state, dir, ':w in a cell', case.file, false, { ['good.ipynb'] = 'x = 1', [case.file] = 'x = 1000' })
      h.assert_eq(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ':t'), ('[%s:c1]'):format(case.file), 'cell name')
    end)
  end

  h.run_test(('existing_file_needs_bang, %s mode'):format(mode), function()
    local state, dir = start()
    for _, cmd in ipairs({ 'w exists.ipynb', 'saveas exists.ipynb' }) do
      local ok, err = pcall(vim.cmd, cmd)
      h.assert_true(not ok and err:find('E13:', 1, true), cmd .. ' should be refused: ' .. tostring(err))
      check(state, dir, cmd, 'good.ipynb', true, { ['good.ipynb'] = 'x = 1', ['exists.ipynb'] = 'z = 0' })
    end
  end)

  h.run_test(('write_after_cd, %s mode'):format(mode), function()
    local state, dir = start()
    local elsewhere = vim.fn.tempname()
    vim.fn.mkdir(elsewhere)
    vim.cmd.cd(elsewhere)
    command('w')
    check(state, dir, ':w', 'good.ipynb', false, { ['good.ipynb'] = 'x = 10' })
    h.assert_eq(#vim.fn.readdir(elsewhere), 0, 'Nothing should be written to the new directory')
  end)

  h.run_test(('file_command_does_not_overwrite_without_bang, %s mode'):format(mode), function()
    local state, dir = start()
    command('file exists.ipynb')
    local ok, err = pcall(vim.cmd, 'w')
    h.assert_true(not ok and err:find('E13:', 1, true), ':w should be refused: ' .. tostring(err))
    h.assert_eq(text_in(dir .. 'exists.ipynb'), 'z = 0')
    command('w!')
    check(state, dir, ':w!', 'exists.ipynb', false, { ['good.ipynb'] = 'x = 1', ['exists.ipynb'] = 'x = 10' })
  end)

  h.run_test(('write_copy_leaves_output_unsaved, %s mode'):format(mode), function()
    local state = start()
    command('w')
    start_kernel(state)
    run_cell(state, mode)
    command('w other.ipynb')
    h.assert_true(vim.bo[state.facade_buf].modified, 'Quitting should still warn about the output')

    -- A reload keeps output that is not in the notebook's file yet
    h.exit_cell()
    vim.cmd('edit!')
    h.assert_eq(#state.cells[1].outputs, 1, 'The output should still count as unsaved')
  end)

  h.run_test(('write_copy_leaves_kernel_choice_unsaved, %s mode'):format(mode), function()
    local state = start()
    command('w')
    kernel.set_kernel_name(state, 'other')
    command('w other.ipynb')
    type_text(mode, '0')
    h.undo()
    h.assert_true(vim.bo[state.facade_buf].modified, 'Quitting should still warn about the kernel')
  end)

  for _, save in ipairs(mode == 'cell' and { 'w' } or { 'w', 'NotebookSave' }) do
    h.run_test(('checktime_after_save_keeps_undo_history: %s, %s mode'):format(save, mode), function()
      local state, dir = start()
      command(save)
      check(state, dir, save, 'good.ipynb', false, { ['good.ipynb'] = 'x = 10' })
      h.exit_cell()
      checktime()
      h.undo()
      h.assert_eq(h.get_cell_content(1), 'x = 1', 'Undo should still work')
    end)

    h.run_test(('checktime_after_save_keeps_later_edits: %s, %s mode'):format(save, mode), function()
      local state, dir = start()
      command(save)
      type_text(mode, '0')
      checktime()
      check(state, dir, 'checktime', 'good.ipynb', true, { ['good.ipynb'] = 'x = 10' })
      h.assert_eq(h.get_cell_content(1), 'x = 100')
    end)

    h.run_test(('checktime_after_save_and_run_keeps_everything: %s, %s mode'):format(save, mode), function()
      local state, dir = start()
      start_kernel(state)
      command(save)
      run_cell(state, mode)
      checktime()
      type_text(mode, '0')
      checktime()
      check(state, dir, 'checktime', 'good.ipynb', true, { ['good.ipynb'] = 'x = 10' })
      h.assert_eq(h.get_cell_content(1), 'x = 100', 'Text typed after the save should still be there')
      h.assert_eq(#state.cells[1].outputs, 1, 'The output should still be there')
      h.assert_eq(h.is_in_edit_float(), mode == 'cell', 'The cell editor should stay as it was')
      h.exit_cell()
      h.undo()
      h.undo()
      h.assert_eq(h.get_cell_content(1), 'x = 1', 'Undo should still work')
    end)
  end
end

-- The name in a command can lead to the notebook's own file through a symlink or '..'. Neovim resolves
-- symlinked folders in the full name of the buffer, but not in the name it passes to autocommands.
for _, mode in ipairs({ 'notebook', 'cell' }) do
  ---Type "0", :w, and check that the notebook counts as saved in `file`
  local function save(state, file)
    local text = state.cells[1].source .. '0'
    type_text(mode, '0')
    h.assert_true(vim.bo[state.facade_buf].modified, 'Typing should modify the notebook')
    command('w')
    h.assert_eq(text_in(file), text, file)
    h.assert_false(vim.bo[state.facade_buf].modified, 'modified after :w')
  end

  ---Open `name` with link/ as a symlink to folder/, which holds folder.ipynb and file.ipynb, a symlink to it
  local function open_linked(name)
    local _, dir = open()
    vim.fn.mkdir(dir .. 'folder')
    vim.uv.fs_symlink(dir .. 'folder', dir .. 'link')
    write_notebook(dir .. 'folder/folder.ipynb', 'y = 1')
    vim.uv.fs_symlink('folder.ipynb', dir .. 'folder/file.ipynb')
    local state = h.open_notebook_path(name:gsub('^/', dir))
    if mode == 'cell' then h.enter_cell(1) end
    return state, dir
  end

  h.run_test(('saveas_into_linked_folder, %s mode'):format(mode), function()
    local state, dir = open_linked('/good.ipynb')
    command('saveas ' .. dir .. 'link/other.ipynb')
    h.assert_false(vim.bo[state.facade_buf].modified, 'modified after :saveas')
    save(state, dir .. 'folder/other.ipynb')
    vim.cmd.cd('/')
    save(state, dir .. 'folder/other.ipynb')
    save(state, dir .. 'folder/other.ipynb')
    h.assert_eq(text_in(dir .. 'good.ipynb'), 'x = 1')
  end)

  for name, file in pairs({
    ['/link/folder.ipynb'] = 'folder.ipynb',
    ['link/folder.ipynb'] = 'folder.ipynb',
    ['/folder/file.ipynb'] = 'folder.ipynb',
    ['folder/../link/file.ipynb'] = 'folder.ipynb',
    ['/link/new.ipynb'] = 'new.ipynb',
  }) do
    h.run_test(('save_through_link: %s, %s mode'):format(name, mode), function()
      local state, dir = open_linked(name)
      save(state, dir .. 'folder/' .. file)
      vim.cmd.cd('/')
      save(state, dir .. 'folder/' .. file)
      save(state, dir .. 'folder/' .. file)
      h.assert_eq(vim.uv.fs_lstat(dir .. 'folder/file.ipynb').type, 'link', 'The link should still be a link')
    end)
  end

  h.run_test(('link_moved_to_another_folder, %s mode'):format(mode), function()
    for _, name in ipairs({ '/link/folder.ipynb', 'link/folder.ipynb' }) do
      local state, dir = open_linked(name)
      vim.fn.mkdir(dir .. 'moved')
      write_notebook(dir .. 'moved/folder.ipynb', 'z = 1')
      vim.uv.fs_unlink(dir .. 'link')
      vim.uv.fs_symlink(dir .. 'moved', dir .. 'link')
      type_text(mode, '0')
      local ok, err = pcall(vim.cmd, 'w')
      h.assert_true(not ok and err:find('changed on disk', 1, true), ':w should be refused: ' .. tostring(err))
      h.assert_true(vim.bo[state.facade_buf].modified, 'modified after a refused :w')
      h.assert_eq(text_in(dir .. 'moved/folder.ipynb'), 'z = 1')
      h.assert_eq(text_in(dir .. 'folder/folder.ipynb'), 'y = 1')
    end
  end)
end

h.run_test('another_name_for_the_notebook_file', function()
  -- A link made while the notebook is open leads to the notebook's file: that is not a copy
  local state, dir = open()
  vim.uv.fs_symlink('good.ipynb', dir .. 'alias.ipynb')
  type_text('notebook', '0')
  command('w! alias.ipynb')
  check(state, dir, ':w! alias.ipynb', 'good.ipynb', false, { ['good.ipynb'] = 'x = 10' })
  type_text('notebook', '0')
  command('w')
  check(state, dir, ':w', 'good.ipynb', false, { ['good.ipynb'] = 'x = 100' })

  -- A link that leads nowhere is another file, also when the notebook's file is gone
  vim.uv.fs_symlink('missing.ipynb', dir .. 'broken.ipynb')
  vim.uv.fs_unlink(dir .. 'good.ipynb')
  type_text('notebook', '0')
  command('w! broken.ipynb')
  check(state, dir, ':w! broken.ipynb', 'good.ipynb', true, { ['missing.ipynb'] = 'x = 1000', ['good.ipynb'] = false })
end)

for _, case in ipairs({
  { cmd = 's/1/7/ | w', text = 'x = 7' },
  { cmd = 's/1/7/ | wq', text = 'x = 7' },
  { cmd = 's/1/7/ | x', text = 'x = 7' },
  { cmd = 's/1/7/ | wall', text = 'x = 7' },
  { cmd = 'g/1/d | w', text = '' },
  { cmd = 's/1/7/ | saveas other.ipynb', text = 'x = 7', file = 'other.ipynb' },
}) do
  h.run_test('change_and_write_on_one_line: ' .. case.cmd, function()
    local state, dir = open()
    h.enter_cell(1)
    command(case.cmd)
    local file = case.file or 'good.ipynb'
    check(state, dir, case.cmd, file, false, { [file] = case.text })
    h.assert_eq(state.cells[1].source, case.text)
    h.exit_cell()
    h.undo()
    h.assert_eq(h.get_cell_content(1), 'x = 1', 'Undo should bring back the text')
  end)
end

-- In a macro, Neovim does not become idle between undoing and saving
h.run_test('edit_right_after_undo_is_written', function()
  local state, dir = open()
  h.enter_cell(1)
  vim.fn.setreg('q', vim.keycode('A + 2<Esc>uA + 3<Esc>:silent write<CR>'))
  h.feedkeys('@q')
  check(state, dir, 'after the macro', 'good.ipynb', false, { ['good.ipynb'] = 'x = 1 + 3' })
end)

h.run_test('original_reopened_after_saveas_has_its_own_cell_editor', function()
  local other, dir = open()
  h.enter_cell(1)
  h.exit_cell()
  command('saveas other.ipynb')
  local good = h.open_notebook_path('good.ipynb')
  h.enter_cell(1)
  h.assert_false(h.get_edit_buf() == other.cells[1].edit_buf, 'The two notebooks should not share an edit buffer')
  type_text('cell', '0')
  command('w')
  check(good, dir, ':w in the original', 'good.ipynb', false, { ['good.ipynb'] = 'x = 10', ['other.ipynb'] = 'x = 1' })
  h.assert_eq(other.cells[1].source, 'x = 1')
end)

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

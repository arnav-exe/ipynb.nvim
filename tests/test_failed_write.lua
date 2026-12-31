-- A write that fails or is refused must leave the old file and the unsaved changes alone, and say so in one line.
-- A limit on the file size stands in for a full disk.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_failed_write.lua

local h = require('tests.helpers')
local ffi = require('ffi')
local uv = vim.uv

print(string.rep('=', 60))
print('Running failed write tests')
print(string.rep('=', 60))

-- A read-only folder has no room for the shadow file
require('ipynb.config').get().shadow.location = 'temp'
vim.lsp.enable({ 'basedpyright', 'pyright', 'ruff' }, false) -- not needed here, and slow to start

-- What the user gets to see. With this, Neovim also does not wait a second before it draws over an error.
local messages = {}
vim.ui_attach(vim.api.nvim_create_namespace('test_messages'), { ext_messages = true }, function(event, _, content)
  if event == 'msg_show' then
    for _, chunk in ipairs(content) do messages[#messages + 1] = chunk[2] end
  end
end)

ffi.cdef([[
  struct ipynb_rlimit { uint64_t cur, max; };
  int setrlimit(int resource, const struct ipynb_rlimit *limit);
  void (*signal(int signum, void (*handler)(int)))(int);
]])
ffi.C.signal(25, ffi.cast('void (*)(int)', 1)) -- ignore SIGXFSZ, so that writing too much is an error
local NO_LIMIT = 0x7fffffffffffffffULL

local function command(cmd)
  h.feedkeys(':' .. cmd .. '<CR>')
end

---Run a command line in a Neovim that cannot write files of more than 3 KB
local function run_limited(cmd)
  assert(ffi.C.setrlimit(1, ffi.new('struct ipynb_rlimit', 3000, NO_LIMIT)) == 0)
  local ok, err = pcall(command, cmd)
  assert(ffi.C.setrlimit(1, ffi.new('struct ipynb_rlimit', NO_LIMIT, NO_LIMIT)) == 0)
  assert(ok, err)
end

local function read(path)
  local file = io.open(path, 'rb')
  local contents = file and file:read('*a')
  if file then file:close() end
  return contents
end

local fixture = vim.fn.fnamemodify(h.fixture_path('simple.ipynb'), ':p')
local OLD = read(fixture)

local function write_old(path)
  local file = assert(io.open(path, 'wb'))
  file:write(OLD)
  file:close()
end

local function files_in(dir)
  local names = {}
  for name in vim.fs.dir(dir, { depth = 2 }) do names[#names + 1] = name end
  table.sort(names)
  return table.concat(names, ' ')
end

---A new current folder with a notebook
---@param prepare fun(dir: string)|nil creates the notebook, instead of a normal file
local function open(prepare)
  h.close_all_notebooks()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir)
  dir = uv.fs_realpath(dir)
  if prepare then prepare(dir) else write_old(dir .. '/n.ipynb') end
  vim.cmd.cd(dir)
  vim.cmd('silent only | new') -- so that :wq can close a window
  local state = h.open_notebook_path('n.ipynb')
  return state, dir
end

---Change the text of the first cell to one that does not fit into the limit
local function edit(mode)
  h.enter_cell(1)
  h.feedkeys(":call setline('.', 'new' . repeat('x', 4000))<CR>")
  if mode == 'notebook' then h.exit_cell() end
  messages = {}
end

local function assert_message(text)
  local shown = table.concat(messages, '\n')
  local _, count = shown:gsub(vim.pesc(text), '')
  assert(count == 1, ('Expected the message "%s" once in: %s'):format(text, shown))
  assert(not shown:find('traceback', 1, true) and not shown:find('lua callback', 1, true), shown)
end

local function assert_unsaved(state, mode)
  h.assert_true(vim.bo[state.facade_buf].modified, 'The notebook should stay modified')
  h.assert_eq(#vim.fn.win_findbuf(state.facade_buf), 1, 'windows of the notebook')
  if mode == 'cell' then
    h.assert_true(state.edit_state ~= nil, 'The cell should stay open')
    h.assert_true(vim.bo[state.edit_state.buf].modified, 'The cell should stay modified')
  end
end

---Neovim asks the user whether to load a file that has changed, and with the answer "yes" the changes are gone
local function assert_not_asked()
  local asked = false
  local autocmd = vim.api.nvim_create_autocmd('FileChangedShell', { callback = function() asked = true end })
  vim.cmd.checktime()
  vim.api.nvim_del_autocmd(autocmd)
  h.assert_false(asked, 'Neovim should not think that another program changed the file')
end

for _, mode in ipairs({ 'notebook', 'cell' }) do
  for _, cmd in ipairs({ 'w', 'w!', 'silent! w', 'wq', 'silent! wq', 'x', 'wa', 'silent! wa', 'NotebookSave' }) do
    h.run_test(('failed_write_keeps_old_file: %s, %s mode'):format(cmd, mode), function()
      local state, dir = open()
      edit(mode)
      run_limited(cmd)
      h.assert_eq(read(dir .. '/n.ipynb'), OLD, 'The file should be the old one')
      h.assert_eq(files_in(dir), 'n.ipynb', 'files')
      assert_unsaved(state, mode)
      if not cmd:find('silent') then assert_message('Not saved: file too large. The file on disk is unchanged') end
      vim.wait(20)
      assert_not_asked()

      command('w')
      h.assert_true(read(dir .. '/n.ipynb'):find('newxxx', 1, true) ~= nil, 'A later :w should save')
      h.assert_false(vim.bo[state.facade_buf].modified)
      h.assert_eq(files_in(dir), 'n.ipynb', 'files after saving')
    end)
  end

  h.run_test(('failed_copy_leaves_no_trace: %s mode'):format(mode), function()
    local state, dir = open()
    write_old(dir .. '/exists.ipynb')
    edit(mode)
    run_limited('w! exists.ipynb')
    run_limited('silent! w! exists.ipynb')
    messages = {}
    run_limited('w new.ipynb')
    assert_message('Not saved: file too large')
    h.assert_eq(files_in(dir), 'exists.ipynb n.ipynb', 'files')
    h.assert_eq(read(dir .. '/exists.ipynb'), OLD)
    h.assert_eq(read(dir .. '/n.ipynb'), OLD)
    assert_unsaved(state, mode)
  end)
end

-- Files that must stay what they are, whether the write fails or not
for _, case in ipairs({
  { name = 'link', file = 'dir/real.ipynb', prepare = function(dir)
    vim.fn.mkdir(dir .. '/dir')
    write_old(dir .. '/dir/real.ipynb')
    uv.fs_symlink('dir/real.ipynb', dir .. '/n.ipynb')
  end },
  { name = 'link to a missing file', file = 'dir/real.ipynb', prepare = function(dir)
    vim.fn.mkdir(dir .. '/dir')
    uv.fs_symlink('dir/real.ipynb', dir .. '/n.ipynb')
  end },
  { name = 'hard link', file = 'twin', prepare = function(dir)
    write_old(dir .. '/twin')
    uv.fs_link(dir .. '/twin', dir .. '/n.ipynb')
  end },
  { name = 'mode', file = 'n.ipynb', prepare = function(dir)
    write_old(dir .. '/n.ipynb')
    uv.fs_chmod(dir .. '/n.ipynb', 384) -- 0600
  end },
  { name = 'read-only', file = 'n.ipynb', cmd = 'w!', prepare = function(dir)
    write_old(dir .. '/n.ipynb')
    uv.fs_chmod(dir .. '/n.ipynb', 292) -- 0444
  end },
  { name = 'read-only folder', file = 'n.ipynb', read_only_dir = true, prepare = function(dir)
    write_old(dir .. '/n.ipynb')
  end },
  { name = 'long name', file = ('é'):rep(120) .. '.ipynb', prepare = function(dir)
    write_old(dir .. '/' .. ('é'):rep(120) .. '.ipynb')
    uv.fs_symlink(('é'):rep(120) .. '.ipynb', dir .. '/n.ipynb')
  end },
}) do
  h.run_test('write_keeps_kind_of_file: ' .. case.name, function()
    local state, dir = open(case.prepare)
    local file = dir .. '/' .. case.file
    local before, link, names = uv.fs_stat(file), uv.fs_readlink(dir .. '/n.ipynb'), files_in(dir)
    if case.read_only_dir then uv.fs_chmod(dir, 365) end -- 0555
    local cmd = case.cmd or 'w'
    edit('notebook')
    run_limited(cmd)
    local failed, names_failed = read(file), files_in(dir)
    command(cmd)
    uv.fs_chmod(dir, 493) -- 0755, so that the folder can be deleted

    h.assert_eq(failed, before and OLD, 'The file after a failed write')
    h.assert_eq(names_failed, names, 'files after a failed write')
    h.assert_true(read(file):find('newxxx', 1, true) ~= nil, 'The next write should save')
    h.assert_false(vim.bo[state.facade_buf].modified)
    h.assert_eq(uv.fs_readlink(dir .. '/n.ipynb'), link, 'link')
    if before then
      local after = uv.fs_stat(file)
      h.assert_eq(after.ino, before.ino, 'It should be the same file')
      h.assert_eq(after.mode, before.mode, 'mode')
      h.assert_eq(files_in(dir), names, 'files')
    end
    h.assert_eq(vim.fn.glob(vim.fn.stdpath('state') .. '/backup/*~'), '', "files in Neovim's backup folder")
  end)
end

---Let the first calls of a function of vim.uv fail, by default all of them and as on a full disk
---@param name string
---@param fn function
---@param count number|nil
---@param fail function|nil gets the original function and its arguments
local function with_failing(name, fn, count, fail)
  local original, calls = uv[name], 0
  uv[name] = function(...)
    calls = calls + 1
    if calls > (count or math.huge) then return original(...) end
    if fail then return fail(original, ...) end
    return nil, 'ENOSPC: no space left on device: a -> b', 'ENOSPC'
  end
  local ok, err = pcall(fn)
  uv[name] = original
  assert(ok, err)
  assert(calls > 0, name .. ' should be called')
end

for _, mode in ipairs({ 'notebook', 'cell' }) do
  h.run_test(('nothing_is_written_without_a_backup: %s mode'):format(mode), function()
    local state, dir = open()
    local other = vim.fn.tempname()
    vim.fn.mkdir(other)
    edit(mode)
    with_failing('fs_copyfile', function()
      command('w')
      messages = {}
      command('w!')
      assert_message(
        'Not saved: no space left on device for a backup. Free some space, or save elsewhere with :w /other/place.ipynb'
      )
      h.assert_eq(read(dir .. '/n.ipynb'), OLD)
      assert_unsaved(state, mode)
      command('w ' .. other .. '/place.ipynb')
    end)
    h.assert_true(read(other .. '/place.ipynb'):find('newxxx', 1, true) ~= nil, 'Saving elsewhere should work')
    h.assert_eq(files_in(other), 'place.ipynb', 'files')
    assert_unsaved(state, mode)
  end)

  -- On a network folder, a full quota is often reported only when the file is closed
  for _, cmd in ipairs({ 'w', 'silent! w' }) do
    for _, case in ipairs({ { step = 'fs_close', count = 1 }, { step = 'fs_close' }, { step = 'fs_fsync', count = 1 } }) do
      local name = ('%s, %s mode, %s fails %s'):format(cmd, mode, case.step, case.count and 'once' or 'always')
      h.run_test('late_error_keeps_old_file: ' .. name, function()
        local state, dir = open()
        local inode = uv.fs_stat(dir .. '/n.ipynb').ino
        edit(mode)
        with_failing(case.step, function() command(cmd) end, case.count, function(original, fd)
          uv.fs_ftruncate(fd, 100)
          original(fd)
          return nil, 'Unknown system error -122: Unknown system error -122', 'Unknown system error -122'
        end)
        h.assert_eq(read(dir .. '/n.ipynb'), OLD)
        h.assert_eq(files_in(dir), 'n.ipynb', 'files')
        assert_unsaved(state, mode)
        if case.count then h.assert_eq(uv.fs_stat(dir .. '/n.ipynb').ino, inode, 'It should be the same file') end
        if cmd == 'w' then assert_message('Not saved: disk quota exceeded. The file on disk is unchanged') end
      end)
    end
  end
end

h.run_test('old_file_comes_back_when_its_space_is_taken', function()
  local state, dir = open()
  edit('notebook')
  with_failing('fs_write', function() command('w') end)
  h.assert_eq(read(dir .. '/n.ipynb'), OLD)
  h.assert_eq(files_in(dir), 'n.ipynb', 'files')
  assert_unsaved(state, 'notebook')
end)

h.run_test('backup_stays_if_the_old_file_cannot_come_back', function()
  local state, dir = open()
  edit('notebook')
  with_failing('fs_write', function()
    with_failing('fs_rename', function() command('w') end)
  end)
  local backup = vim.fn.glob(dir .. '/n.ipynb.*~')
  assert_message(('%s/n.ipynb is damaged, its old version is in %s'):format(dir, backup))
  h.assert_eq(read(backup), OLD)
  assert_unsaved(state, 'notebook')
end)

for _, mode in ipairs({ 'notebook', 'cell' }) do
  h.run_test(('failed_write_keeps_edits_if_changed_files_are_reloaded: %s mode'):format(mode), function()
    local autocmd = vim.api.nvim_create_autocmd('FileChangedShell', { command = "let v:fcs_choice = 'reload'" })
    local state = open()
    edit(mode)
    run_limited('w')
    vim.wait(20)
    vim.api.nvim_del_autocmd(autocmd)
    h.assert_eq(state.cells[1].source:sub(1, 6), 'newxxx', 'The change should still be there')
    assert_unsaved(state, mode)
  end)
end

-- What Neovim leaves behind when it is killed while saving
for _, case in ipairs({
  { name = 'empty', contents = '', message = 'n.ipynb is empty. An older version is in ' },
  { name = 'cut off', contents = OLD:sub(1, 300), message = 'n.ipynb was not opened: it is not valid JSON' },
}) do
  h.run_test('opening_names_the_backup_after_a_kill: ' .. case.name, function()
    h.close_all_notebooks()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir)
    dir = uv.fs_realpath(dir)
    local file = assert(io.open(dir .. '/n.ipynb', 'wb'))
    file:write(case.contents)
    file:close()
    local function open_again()
      command('silent! bwipeout! ' .. dir .. '/n.ipynb')
      messages = {}
      command('edit ' .. dir .. '/n.ipynb')
      return table.concat(messages, '\n')
    end
    write_old(dir .. '/other.ipynb.1~')
    write_old(dir .. '/xn.ipynb.1~')
    h.assert_eq(open_again():find('older version', 1, true), nil, 'Backups of other files do not count')

    for i, name in ipairs({ 'n.ipynb.9~', 'n.ipynb.10~', 'n.ipynb.8~' }) do
      write_old(dir .. '/' .. name)
      uv.fs_utime(dir .. '/' .. name, i, i == 2 and 2000 or 1000)
    end
    vim.fn.writefile({}, dir .. '/n.ipynb.11~') -- newer, but a backup of the emptied file
    local names = files_in(dir)
    open_again()
    assert_message(case.message)
    assert_message('An older version is in ' .. vim.fn.fnamemodify(dir .. '/n.ipynb.10~', ':~:.'))
    h.assert_eq(read(dir .. '/n.ipynb'), case.contents, 'Nothing should be restored')
    h.assert_eq(files_in(dir), names, 'files')
  end)
end

h.run_test('failed_write_without_changes_does_not_close_the_notebook', function()
  local state, dir = open(function(dir)
    vim.fn.mkdir(dir .. '/dir')
    write_old(dir .. '/dir/real.ipynb')
    uv.fs_symlink('dir/real.ipynb', dir .. '/n.ipynb')
  end)
  vim.fn.delete(dir .. '/dir', 'rf')
  command('wq!')
  assert_message('Not saved: no such file or directory')
  assert_unsaved(state, 'notebook')
end)

-- Refused writes
for _, case in ipairs({
  { name = 'changed on disk', cmd = 'w', message = 'Notebook changed on disk. Reload it or use :write! to overwrite.', prepare = function()
    vim.fn.writefile({ '{}' }, 'n.ipynb')
  end },
  { name = 'read-only', cmd = 'w', message = 'E505: "n.ipynb" is read-only (add ! to override)', prepare = function()
    uv.fs_chmod('n.ipynb', 292)
  end },
  { name = 'existing file', cmd = 'file exists.ipynb | w', message = 'E13: File exists (add ! to override)', prepare = function()
    write_old('exists.ipynb')
    vim.api.nvim_exec_autocmds('TextChanged', { buffer = 0 }) -- Neovim itself refuses this one
  end },
  { name = 'NotebookSave', cmd = 'NotebookSave', message = 'Notebook changed on disk. Reload it or use :write! to overwrite.', prepare = function()
    vim.fn.writefile({ '{}' }, 'n.ipynb')
  end },
}) do
  h.run_test('refused_write_in_a_cell_shows_one_line: ' .. case.name, function()
    local state = open()
    edit('cell')
    case.prepare()
    command(case.cmd)
    assert_message(case.message)
    assert_unsaved(state, 'cell')
    h.assert_false(pcall(vim.cmd, case.cmd:gsub('^file.*', 'w')), 'The command should fail in a script')
  end)
end

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

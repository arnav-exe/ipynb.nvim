-- However a write is started, the notebook file must get the notebook, and never the text of the plugin's buffers. Neovim
-- runs no BufWriteCmd inside an autocommand without ++nested or after :noautocmd, and many people save like that.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_auto_save.lua

local h = require('tests.helpers')
local uv = vim.uv

print(string.rep('=', 60))
print('Running auto-save tests')
print(string.rep('=', 60))

local function read(path)
  local file = io.open(path, 'rb')
  local contents = file and file:read('*a')
  if file then file:close() end
  return contents
end

local function write(path, contents)
  local file = assert(io.open(path, 'wb'))
  file:write(contents)
  file:close()
end

---@param text string|nil what the second cell has printed
local function notebook(text)
  local function cell(id, cell_type, source, outputs)
    return { id = id, cell_type = cell_type, metadata = { tags = { id } }, source = { source }, outputs = outputs,
      execution_count = outputs and 7 or nil }
  end
  return vim.json.encode({
    cells = {
      cell('one', 'code', 'a = 1', vim.empty_dict() and {}),
      cell('two', 'code', 'b = 2', { { output_type = 'stream', name = 'stdout', text = { text or 'printed\n' } } }),
      cell('three', 'markdown', '# Title'),
    },
    metadata = { language_info = { name = 'python' }, custom = { 1, 2 } }, nbformat = 4, nbformat_minor = 5,
  }) .. '\n'
end

-- Another Neovim, where keys work as if they were typed. Each test gets a new one.
local child, dir

local function lua(code, ...)
  return vim.rpcrequest(child, 'nvim_exec_lua', code, { ... })
end

---Press keys and wait until Neovim has handled them, and what they have scheduled
local function press(keys)
  lua('vim.g.handled = 0')
  vim.rpcrequest(child, 'nvim_input', keys .. '<F12>')
  assert(vim.wait(5000, function()
    return not vim.rpcrequest(child, 'nvim_get_mode').blocking and lua('return vim.g.handled') == 1
  end, 5), 'Neovim did not handle the keys: ' .. vim.inspect(vim.rpcrequest(child, 'nvim_get_mode')))
  vim.wait(30)
  lua('return 1')
end

---Open n.ipynb in a new folder
---@param setup string|nil command to run before that
---@param contents string|nil
---@param env table|nil
local function open(setup, contents, env)
  dir = uv.fs_realpath(vim.fn.tempname():match('^(.*)/')) .. '/' .. uv.hrtime()
  vim.fn.mkdir(dir)
  write(dir .. '/n.ipynb', contents or notebook())
  child = vim.fn.jobstart({
    vim.v.progpath, '--embed', '--headless', '-u', vim.fn.fnamemodify('tests/minimal_init.lua', ':p'),
  }, { rpc = true, env = env })
  lua([[
    require('ipynb.config').get().shadow.location = 'temp'
    vim.lsp.enable({ 'basedpyright', 'pyright', 'ruff' }, false)
    vim.keymap.set({ 'n', 'i', 'x' }, '<F12>', '<Cmd>let g:handled = 1<CR>')
    vim.o.writebackup = true -- the default, also in the folder for temporary files
    vim.o.backupskip = ''
    _G.messages = {}
    vim.ui_attach(vim.api.nvim_create_namespace('test'), { ext_messages = true }, function(event, _, content)
      if event ~= 'msg_show' then return end
      local text = ''
      for _, chunk in ipairs(content) do text = text .. chunk[2] end
      table.insert(messages, text)
    end)
    vim.cmd.cd(...)
  ]], dir)
  if setup then lua('vim.cmd(...)', setup) end
  lua('pcall(vim.cmd.edit, "n.ipynb")')
end

local function run_test(name, test)
  h.run_test(name, function()
    local ok, err = pcall(test)
    if child then vim.fn.jobstop(child) end
    child = nil
    if not ok then error(err, 0) end
  end)
end

local function is_modified()
  return lua('return vim.bo[next(require("ipynb.state").notebooks)].modified')
end

---How many messages contain a text
local function count(text)
  return #vim.tbl_filter(function(message) return message:find(text, 1, true) end, lua('return messages'))
end

---Change the second cell, and leave it or not
local function change(mode, text)
  if lua('return vim.bo.filetype') == 'ipynb' then press('gg]]<CR>') end
  press('A' .. text .. '<Esc>')
  if mode == 'notebook' then press('<Esc>') end
end

---The notebook was saved, and exactly like :w! does it
local function check_saved(source, path)
  path = path or dir .. '/n.ipynb'
  local contents = read(path)
  h.assert_eq(vim.json.decode(contents).cells[2].source[1], source, 'text on disk')
  h.assert_false(is_modified(), 'the notebook should count as saved')
  lua('vim.api.nvim_buf_call(vim.fn.bufnr(...), function() vim.cmd("write!") end)', vim.fs.basename(path))
  h.assert_eq(read(path), contents, 'the file should be as :w! writes it')
  local names = {}
  for name in vim.fs.dir(dir) do names[#names + 1] = name end
  table.sort(names)
  h.assert_eq(table.concat(names, ' '):gsub('second.ipynb', ''):gsub(' $', ''), 'n.ipynb', 'files in the folder')
end

local function lua_autocmd(code)
  return 'lua vim.api.nvim_create_autocmd({ "InsertLeave", "TextChanged" }, { callback = function(args) ' .. code .. ' end })'
end
local EVENTS = 'autocmd InsertLeave,TextChanged * '

-- Each saves by itself after a change, or with these keys
local WAYS = {
  { 'silent! update', EVENTS .. 'silent! update' },
  { 'silent! write', EVENTS .. 'silent! write' },
  { 'silent! write!', EVENTS .. 'silent! write!' },
  { 'silent! wall', EVENTS .. 'silent! wall' },
  { 'update', EVENTS .. 'update' },
  { 'lockmarks', EVENTS .. 'lockmarks silent! update' },
  { '++nested', EVENTS .. '++nested silent! update' },
  { 'a function', 'function! Save() | silent! write | endfunction | ' },
  { 'leaving the cell or the window', 'autocmd BufLeave,WinLeave,FocusLost * silent! update', '<Cmd>doautocmd FocusLost<CR>' },
  { 'the pause after a key', 'set updatetime=10 | autocmd CursorHold * silent! update', 'l', wait = true },
  { 'Lua', lua_autocmd('vim.cmd("silent! write")') },
  { 'Lua without silent!', lua_autocmd('vim.cmd.update()') },
  { 'pcall', lua_autocmd('pcall(vim.cmd, "silent! write")') },
  { 'nvim_buf_call', lua_autocmd('vim.api.nvim_buf_call(args.buf, function() vim.cmd("silent! write") end)') },
  { 'vim.schedule', lua_autocmd('vim.schedule(function() vim.cmd("silent! write") end)') },
  { 'a timer with noautocmd', lua_autocmd('vim.defer_fn(function() vim.cmd("noautocmd silent! write") end, 10)'), wait = true },
  { ':noautocmd w', nil, ':noautocmd w<CR>' },
  { ':noautocmd w!', nil, ':noautocmd w!<CR>' },
  { ':noautocmd wall', nil, ':noautocmd wall<CR>' },
  { ':silent! w', nil, ':silent! w<CR>' },
  { ':update', nil, ':update<CR>' },
  { ':wall', nil, ':wall<CR>' },
  { "'eventignore'", 'set eventignore=BufWriteCmd', ':w<CR>' },
  { 'a mapping', 'nnoremap <F5> <Cmd>noautocmd update<CR>', '<F5>' },
  { "'autowriteall'", 'set autowriteall | autocmd User Save !true', ':doautocmd User Save<CR>' },
}
WAYS[8][2] = 'exe "function! Save()\\nsilent! write\\nendfunction" | ' .. EVENTS .. 'call Save()'

for _, way in ipairs(WAYS) do
  for _, mode in ipairs({ 'notebook', 'cell' }) do
    run_test(('%s, %s'):format(way[1], mode), function()
      open(way[2])
      for _, source in ipairs({ 'b = 20', 'b = 200' }) do
        change(mode, '0')
        if way[3] then press(way[3]) end
        if way.wait then
          vim.wait(3000, function() return not is_modified() end, 10)
        end
        check_saved(source)
      end
      h.assert_eq(lua('return vim.bo.filetype'), mode == 'cell' and 'python' or 'ipynb', 'filetype of the current buffer')
    end)
  end
end

for _, command in ipairs({ 'silent! wall', 'noautocmd silent! wall', '++nested silent! wall' }) do
  run_test('two notebooks, ' .. command, function()
    open()
    write(dir .. '/second.ipynb', notebook())
    press(':split second.ipynb<CR>')
    change('notebook', '1')
    press('<C-w>j')
    change('notebook', '0')
    lua('vim.cmd(...)', 'autocmd User Save ' .. command)
    press(':doautocmd User Save<CR>')
    check_saved('b = 20')
    check_saved('b = 21', dir .. '/second.ipynb')
  end)
end

for _, command in ipairs({ 'silent! update', 'silent! wall', '++nested silent! update' }) do
  run_test('saving after each key does not disturb typing, ' .. command, function()
    open('autocmd TextChangedI * ' .. command)
    press('gg]]<CR>A')
    for _, key in ipairs({ '0', '<CR>', 'c', '=', '3' }) do press(key) end
    h.assert_eq(vim.rpcrequest(child, 'nvim_get_mode').mode, 'i', 'mode')
    h.assert_eq(lua('return vim.fn.col(".")'), 4, 'column of the cursor')
    h.assert_eq(table.concat(vim.json.decode(read(dir .. '/n.ipynb')).cells[2].source), 'b = 20\nc=3', 'text on disk')
    press('<Esc>u')
    h.assert_eq(lua('return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "|")'), 'b = 2', 'text after one u')
    h.assert_true(is_modified(), 'undo should count as a change')
  end)
end

run_test('a language server that is enabled later does not get a cell as a file', function()
  open()
  change('notebook', '0') -- the buffer of the cell is still there
  lua([[
    _G.opened = {}
    vim.lsp.config('fake', { filetypes = { 'python' }, cmd = function()
      return {
        request = function(_, _, callback) callback(nil, { capabilities = { textDocumentSync = 1 } }) return true, 1 end,
        notify = function(method, params)
          if method == 'textDocument/didOpen' then table.insert(opened, params.textDocument.text) end
          return true
        end,
        is_closing = function() return false end,
        terminate = function() end,
      }
    end })
    vim.lsp.enable('fake')
  ]])
  vim.wait(200)
  h.assert_eq(#lua('return opened'), 1, 'files that the server knows')
  h.assert_true(lua('return opened[1]'):find('a = 1.*b = 20') ~= nil, 'it should know all cells')
end)

run_test("':checktime' after the file was touched, with 'noautoread'", function()
  open('set noautoread')
  uv.fs_utime(dir .. '/n.ipynb', 1e9, 1e9)
  press(':checktime<CR>O')
  h.assert_eq(count('charconvert'), 0, 'messages')
end)

for _, setup in ipairs({ 'TextChangedI * update', 'TextChangedI,BufLeave * write', 'InsertLeave * silent! update | silent! foo' }) do
  run_test('no error and no lost key, ' .. setup, function()
    open('autocmd ' .. setup)
    vim.rpcrequest(child, 'nvim_input', 'gg]]<CR>A') -- does not wait, like a person
    for key in ('0123456789'):gmatch('.') do
      vim.rpcrequest(child, 'nvim_input', key)
      vim.wait(10)
    end
    press('<Esc>')
    check_saved('b = 20123456789')
    press('<Esc>')
    h.assert_eq(lua('return vim.bo.filetype'), 'ipynb', 'filetype of the current buffer')
    h.assert_eq(count('E676'), 0, 'messages')
  end)
end

for _, nested in ipairs({ '', '++nested ' }) do
  for _, key in ipairs({ '<Esc>', '<C-w>w', '<C-j>' }) do
    run_test(('leaving a cell: %s%s'):format(nested, key), function()
      open('autocmd BufLeave * ' .. nested .. 'silent! update')
      for _, source in ipairs({ 'b = 20', 'b = 200' }) do
        change('cell', '0')
        press(key)
        check_saved(source)
        if key == '<C-j>' then press('<Esc>') end
      end
    end)
  end
end

run_test('a read-only notebook stays as it is', function()
  open('autocmd InsertLeave * silent! update')
  uv.fs_chmod(dir .. '/n.ipynb', tonumber('444', 8))
  local old = read(dir .. '/n.ipynb')
  for _ = 1, 3 do change('cell', '0') end
  h.assert_true(read(dir .. '/n.ipynb') == old, 'the file should not change')
  h.assert_true(is_modified(), 'the notebook should not count as saved')
  press(':w!<CR>')
  h.assert_eq(vim.json.decode(read(dir .. '/n.ipynb')).cells[2].source[1], 'b = 2000')
end)

run_test('FileType handlers do not take a cell for a file', function() -- or language servers would attach to it
  open('let g:types = [] | autocmd FileType python,markdown call add(g:types, &buftype)')
  lua('vim.cmd(...)', EVENTS .. 'silent! update')
  change('cell', '0')
  change('cell', '0')
  lua('vim.g.types = {}')
  press('\\km')
  press('\\ky')
  h.assert_eq(table.concat(lua('return vim.g.types'), ' '), 'acwrite acwrite', "'buftype' when the type of the cell changes")
  change('cell', '0')
  check_saved('b = 2000')
end)

for _, case in ipairs({ { 'update', 'en' }, { 'update', 'de' }, { 'wall', 'de' } }) do
run_test(('saving a big notebook waits until the typing stops: %s, %s'):format(case[1], case[2]), function()
  open('autocmd TextChangedI * silent! ' .. case[1], notebook(('x'):rep(3e5)), { LC_ALL = 'en_US.UTF-8', LANGUAGE = case[2] })
  -- Wait longer than the plugin does, so that a busy machine does not matter
  lua('local defer = vim.defer_fn vim.defer_fn = function(callback, ms) return defer(callback, ms * 4) end')
  local old = read(dir .. '/n.ipynb')
  press('gg]]<CR>A')
  for _ = 1, 5 do press('0') end
  h.assert_true(read(dir .. '/n.ipynb') == old, 'the file should not change yet')
  h.assert_true(is_modified(), 'the notebook should not count as saved')
  h.assert_true(lua('return vim.bo.modified'), 'the cell should not count as saved')
  assert(vim.wait(5000, function() return not is_modified() end, 10), 'it should be saved')
  h.assert_eq(vim.rpcrequest(child, 'nvim_get_mode').mode, 'i', 'mode')
  h.assert_eq(vim.json.decode(read(dir .. '/n.ipynb')).cells[2].source[1], 'b = 200000')
  press('5')
  press('<Cmd>write<CR>') -- not from an autocommand
  h.assert_false(is_modified(), 'this one should not wait')
end)
end

for command, messages in vim.spairs({
  ['silent! update'] = 0, ['++nested silent! update'] = 0, ['++nested silent update'] = 0, ['++nested update'] = 1,
}) do
  run_test('messages about saving a big notebook, ' .. command, function()
    open('autocmd TextChangedI * ' .. command, notebook(('x'):rep(3e5)))
    press('gg]]<CR>A0')
    assert(vim.wait(5000, function() return not is_modified() end, 10), 'it should be saved')
    vim.wait(messages * 5000, function() return count('Saved notebook') > 0 end, 10)
    h.assert_eq(count('Saved notebook'), messages, 'messages')
    lua([[vim.uv.fs_write = function() return nil, 'ENOSPC: no space left on device', 'ENOSPC' end]])
    press('0')
    vim.wait(5000, function() return count('Not saved: no space left on device') > 0 end, 10)
    h.assert_eq(count('Not saved: no space left on device'), 1, 'a failed save is not silent')
  end)
end

run_test('a silent save shows no notification', function()
  open(EVENTS .. '++nested silent! update')
  lua('vim.notify = function(message) table.insert(messages, message) end') -- as plugins for notifications do
  change('cell', '0')
  check_saved('b = 20')
  h.assert_eq(count('Saved notebook'), 1, 'only for the :write! of check_saved()')
end)

run_test('a big notebook after :e in a cell', function()
  open('autocmd TextChangedI * silent! update', notebook(('x'):rep(3e5)))
  local old = read(dir .. '/n.ipynb')
  press('gg]]<CR>:e<CR>')
  press('A0')
  h.assert_true(read(dir .. '/n.ipynb') == old, 'the file should not change yet')
end)

run_test('a change and a save on one line do not wait', function()
  open(nil, notebook(('x'):rep(3e5)))
  press('gg]]<CR>:s/2/3/ | write<CR>')
  h.assert_false(is_modified(), 'modified')
  h.assert_eq(vim.json.decode(read(dir .. '/n.ipynb')).cells[2].source[1], 'b = 3')
end)

-- Neovim takes an error in the function that saves the notebook for success
for name, code in vim.spairs({
  ['reading the file'] = 'vim.fn.readfile = function() error("boom") end',
  ['comparing the cells'] = 'require("ipynb.cells").sync_cells_from_facade = function() error("boom") end',
  ['the kernel'] = 'require("ipynb.kernel").fill_language = function() error({}) end',
  ['writing'] = 'vim.uv.fs_open = function() error("boom") end',
  ['the whole module'] = 'package.loaded["ipynb.io"].convert = nil',
}) do
  for _, command in ipairs({ 'silent! write', 'write', 'silent! wall!' }) do
    for _, mode in ipairs({ 'notebook', 'cell' }) do
      run_test(('nothing counts as saved after an error in %s: %s, %s'):format(name, command, mode), function()
        open('autocmd User Save ' .. command)
        local old = read(dir .. '/n.ipynb')
        change(mode, '0')
        lua(code)
        vim.rpcrequest(child, 'nvim_input', ':doautocmd User Save<CR>')
        vim.wait(100)
        if command == 'write' then vim.rpcrequest(child, 'nvim_input', '<CR>') end -- after Neovim's own error message
        vim.wait(1000, function() return count('Not saved: ') > 0 end, 10)
        h.assert_true(is_modified(), 'modified')
        h.assert_true(read(dir .. '/n.ipynb') == old, 'the file should not change')
        if code:find('"boom"') then h.assert_eq(count('Not saved: '), 1, 'messages') end
        press('<Esc>:qa<CR>')
        h.assert_true(count('E37') + count('E162') > 0, ':qa should refuse')
      end)
    end
  end
end

for _, rights in ipairs({ '444', '400' }) do
  for _, mode in ipairs({ 'notebook', 'cell' }) do
    run_test(('rights of a read-only notebook: %s, %s'):format(rights, mode), function()
      open('autocmd User Save silent! write!')
      uv.fs_chmod(dir .. '/n.ipynb', tonumber(rights, 8))
      local function check() h.assert_eq(('%o'):format(uv.fs_stat(dir .. '/n.ipynb').mode % 512), rights, 'rights') end
      change(mode, '0')
      press(':doautocmd User Save<CR>')
      check()
      h.assert_eq(is_modified(), mode == 'cell', 'modified') -- nothing tells about the `!` in a cell
      uv.fs_chmod(dir .. '/n.ipynb', tonumber('644', 8))
      local contents = notebook('from another program\n')
      write(dir .. '/n.ipynb', contents)
      uv.fs_chmod(dir .. '/n.ipynb', tonumber(rights, 8))
      change(mode, '5')
      press(':doautocmd User Save<CR>')
      check()
      h.assert_true(read(dir .. '/n.ipynb') == contents, 'the file should not change')
    end)
  end
end

for _, setting in ipairs({ ':set charconvert=Convert()', ':doautocmd User Set', ':set charconvert=', ':set fileencoding=utf-8', ':let &charconvert = ""' }) do
  for _, line in ipairs({ '<CR>:doautocmd User Save<CR>', ' | doautocmd User Save<CR>' }) do
  for _, mode in ipairs({ 'notebook', 'cell' }) do
    -- An autocommand that sets the option and saves at once is the only gap, and `:set fileencoding` fails in the notebook
    if not (line:find('|') and (setting:find('User') or setting:find('fileenc') and mode == 'notebook')) then
    run_test(("options that are set while a notebook is open: %s%s, %s"):format(setting, line, mode), function()
      open('autocmd User Save silent! write!')
      -- Like the example in :help 'charconvert'
      lua('vim.cmd(...)', 'function! Convert()\ncall system("iconv -f " .. v:charconvert_from .. " -t " .. v:charconvert_to .. '
        .. '" < " .. v:fname_in .. " > " .. v:fname_out)\nreturn v:shell_error\nendfunction')
      lua('vim.cmd("autocmd User Set set charconvert=Convert()")')
      change(mode, '0')
      press(setting .. line)
      check_saved('b = 20')
    end)
    end
  end
  end
end

run_test("'charconvert' is set and the notebook saved without a key in between", function()
  open('autocmd User Set set charconvert=')
  lua('vim.cmd("autocmd User Save silent! write!")')
  change('notebook', '0')
  lua('vim.cmd("doautocmd User Set")')
  vim.wait(50)
  lua('vim.cmd("doautocmd User Save")')
  check_saved('b = 20')
end)

run_test('another file that exists stays as it is', function()
  open()
  write(dir .. '/run.sh', 'echo\n')
  uv.fs_chmod(dir .. '/run.sh', tonumber('700', 8))
  h.assert_false(lua('return pcall(vim.cmd, "noautocmd write! run.sh")'), 'it should fail')
  h.assert_eq(read(dir .. '/run.sh'), 'echo\n')
  h.assert_eq(('%o'):format(uv.fs_stat(dir .. '/run.sh').mode % 512), '700', 'rights')
end)

run_test('a temporary file can be written again and again', function() -- plugins do that, for example for a linter
  open()
  lua('vim.g.file = vim.fn.tempname()')
  for _, source in ipairs({ 'b = 20', 'b = 200' }) do
    change('notebook', '0')
    lua('vim.cmd("noautocmd write! " .. vim.g.file)')
    h.assert_true(vim.list_contains(lua('return vim.fn.readfile(vim.g.file)'), source), 'text in the file')
  end
end)

---Change the file like another program
local function change_file()
  local contents = notebook('from another program\n')
  write(dir .. '/n.ipynb', contents)
  return contents, uv.fs_stat(dir .. '/n.ipynb').mtime.nsec
end

for _, command in ipairs({ 'silent! update', 'silent! wall', '++nested silent! update' }) do
  run_test('a file that another program has changed stays as it is, ' .. command, function()
    open('autocmd TextChangedI,InsertLeave * ' .. command)
    change('cell', '0')
    local contents, time = change_file()
    press('A')
    for _ = 1, 3 do
      vim.rpcrequest(child, 'nvim_input', '1')
      vim.wait(50)
      -- Neovim asks if it writes the notebook itself, as for any other file
      if vim.rpcrequest(child, 'nvim_get_mode').blocking then vim.rpcrequest(child, 'nvim_input', 'n') end
    end
    press('<Esc>')
    h.assert_true(read(dir .. '/n.ipynb') == contents, 'the file should not change')
    h.assert_eq(uv.fs_stat(dir .. '/n.ipynb').mtime.nsec, time, 'its time')
    h.assert_true(is_modified(), 'the notebook should not count as saved')
    if command == 'silent! update' then
      h.assert_eq(count('Notebook changed on disk. Reload it or use :write! to overwrite.'), 1, 'messages')
    end
    press(':w!<CR>')
    h.assert_eq(vim.json.decode(read(dir .. '/n.ipynb')).cells[2].source[1], 'b = 20111')
  end)
end

run_test('no question after another program has changed the file and it was loaded', function()
  open(EVENTS .. 'silent! update')
  change('notebook', '0')
  change_file()
  press(':checktime<CR>')
  press('Gdd') -- the last cell
  h.assert_eq(#vim.json.decode(read(dir .. '/n.ipynb')).cells, 2, 'number of cells on disk')
  check_saved('b = 2')
end)

run_test('no question after keeping the notebook as it is', function()
  open()
  change('notebook', '0')
  local contents = change_file()
  press(':checktime<CR>O')
  lua('vim.cmd(...)', EVENTS .. 'silent! wall')
  change('notebook', '0')
  change('notebook', '0')
  h.assert_true(read(dir .. '/n.ipynb') == contents, 'the file should not change')
  h.assert_eq(count('Notebook changed on disk'), 1, 'messages')
end)

for _, mode in ipairs({ 'notebook', 'cell' }) do
  run_test('a copy: ' .. mode, function()
    open('autocmd InsertLeave * silent! write! copy.ipynb')
    local old = read(dir .. '/n.ipynb')
    lua('vim.api.nvim_create_autocmd("InsertLeave", { callback = function() vim.g.left = 1 end })')
    change(mode, '0')
    change(mode, '5') -- overwrites the first copy
    if mode == 'notebook' then press(':noautocmd w! copy.ipynb<CR>') end
    h.assert_eq(vim.json.decode(read(dir .. '/copy.ipynb')).cells[2].source[1], 'b = 205')
    h.assert_eq(vim.json.decode(read(dir .. '/copy.ipynb')).cells[2].outputs[1].text[1], 'printed\n')
    h.assert_true(read(dir .. '/n.ipynb') == old, 'the notebook itself should not be written')
    h.assert_true(is_modified(), 'the notebook should not count as saved')
  end)

  run_test('a failed write: ' .. mode, function()
    open('autocmd TextChangedI,TextChanged * silent! update')
    local old = read(dir .. '/n.ipynb')
    lua([[vim.uv.fs_write = function() return nil, 'ENOSPC: no space left on device', 'ENOSPC' end]])
    press('gg]]<CR>A')
    for _ = 1, 3 do press('0') end
    press('<Esc>')
    if mode == 'notebook' then press('<Esc>dd') end
    h.assert_true(is_modified(), 'the notebook should not count as saved')
    h.assert_eq(count('Not saved: no space left on device'), 1, 'messages')
    h.assert_eq(#vim.fn.readdir(dir), 1, 'number of files')
    h.assert_true(read(dir .. '/n.ipynb') == old or read(dir .. '/n.ipynb') == '', 'no internal text')
  end)

  run_test('part of the text: ' .. mode, function()
    open()
    write(dir .. '/log.txt', 'log\n')
    write(dir .. '/other.ipynb', notebook():gsub('"id":"%w+"', '"id":"x"'))
    local other = read(dir .. '/other.ipynb')
    if mode == 'cell' then press('gg]]<CR>Ayy<CR>zz<Esc>') end
    for _, command in ipairs({ '1w! part.ipynb', '1w! >> log.txt', 'w! >> log.txt', 'w! >> other.ipynb' }) do
      h.assert_false(lua('return pcall(vim.cmd, "noautocmd " .. ...)', command), command .. ' should fail')
    end
    h.assert_eq(read(dir .. '/part.ipynb'), nil)
    h.assert_eq(read(dir .. '/log.txt'), 'log\n')
    h.assert_true(read(dir .. '/other.ipynb') == other, 'the other notebook should not change')
  end)
end

run_test('a notebook that could not be opened keeps its file', function()
  local damaged = notebook():gsub('"cells"', '<<<<<<< HEAD "cells"')
  open('autocmd FocusLost,InsertLeave * silent! write!', damaged)
  press('<Cmd>doautocmd FocusLost<CR>')
  press('ihallo<Esc>')
  h.assert_eq(read(dir .. '/n.ipynb'), damaged)
end)

run_test('through a link with another name', function()
  open()
  write(dir .. '/second.ipynb', notebook())
  uv.fs_symlink('second.ipynb', dir .. '/link.txt')
  change('notebook', '0')
  press(':w! link.txt<CR>')
  h.assert_eq(vim.json.decode(read(dir .. '/second.ipynb')).cells[2].source[1], 'b = 20')
end)

run_test('after :saveas in a folder with an .editorconfig', function()
  open()
  write(dir .. '/.editorconfig', 'root = true\n[*]\ncharset = utf-8\n')
  change('cell', '0')
  press(':saveas new.ipynb<CR>')
  change('notebook', '5')
  press(':noautocmd w!<CR>')
  h.assert_eq(vim.json.decode(read(dir .. '/new.ipynb')).cells[2].source[1], 'b = 205')
end)

run_test("the user's 'charconvert' still works, and other files are written as before", function()
  open('set charconvert=Convert()')
  lua([[
    vim.cmd('function! Convert()\nlet g:converted = v:charconvert_to\nreturn writefile(["converted"], v:fname_out)\nendfunction')
    vim.cmd.edit('other.txt')
    vim.bo.fileencoding = 'unknown'
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'text' })
    vim.cmd.write()
  ]])
  h.assert_eq(lua('return vim.g.converted'), 'unknown')
  h.assert_eq(read(dir .. '/other.txt'), 'converted\n')
  lua('vim.cmd.edit("plain.txt") vim.fn.setline(1, "ä") vim.cmd.write()')
  h.assert_eq(read(dir .. '/plain.txt'), 'ä\n')
end)

h.summary()

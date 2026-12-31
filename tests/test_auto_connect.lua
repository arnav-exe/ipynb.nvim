-- kernel.auto_connect starts the kernel when the user goes to a notebook: once, without a word too
-- many, and not for notebooks that are only loaded. A second Neovim with a screen does the opening,
-- because the option does nothing without one. A shell script stands in for Python and the kernel.
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_auto_connect.lua

local h = require('tests.helpers')

print('')
print(string.rep('=', 60))
print('Running automatic kernel start tests')
print(string.rep('=', 60))
print('')

local root = vim.fn.fnamemodify('.', ':p')
local STARTED = '{"type":"kernel_started","kernel_name":"python3","kernel_id":"x","language":"python"}'
local NOT_INSTALLED = '{"type":"error","error":"Failed to start kernel: No such kernel named python3"}'
local child, dir

local function blocked()
  return vim.rpcrequest(child, 'nvim_get_mode').blocking
end

local function lua(code, ...)
  assert(not blocked(), 'Neovim waits at a hit-enter prompt')
  return vim.rpcrequest(child, 'nvim_exec_lua', code, { ... })
end

---Type keys, and wait until Neovim has handled them and what they scheduled. Fails at a hit-enter prompt.
local function press(keys)
  lua('vim.g.handled = 0')
  vim.rpcrequest(child, 'nvim_input', keys .. '<F12>')
  assert(vim.wait(5000, function() return not blocked() and lua('return vim.g.handled') == 1 end, 5),
    keys .. ' was not handled')
end

---The commands that the bridges got
local function log()
  local path = dir .. '/python.log'
  return vim.fn.filereadable(path) == 1 and vim.tbl_map(vim.json.decode, vim.fn.readfile(path)) or {}
end

local function starts()
  return #vim.tbl_filter(function(cmd) return cmd.action == 'start' end, log())
end

local function assert_starts(expected, msg)
  vim.wait(3000, function() return starts() >= expected end, 10)
  vim.wait(300) -- a start that should not be there would be sent after 100 ms
  h.assert_eq(starts(), expected, msg)
end

---Let the kernels answer
local function answer()
  vim.fn.writefile({}, dir .. '/python.go')
end

local function notices()
  return lua('return _G.notices')
end

---Start Neovim in a folder with a.ipynb, b.ipynb, c.ipynb, broken.ipynb and text.txt
---@param args string[]
---@param opts { reply: string?, auto: boolean?, headless: boolean?, waiting: boolean? }|nil waiting: until answer()
local function start(args, opts)
  opts = opts or {}
  dir = vim.fn.tempname()
  vim.fn.mkdir(dir)
  local notebook = vim.fn.readfile(h.fixture_path('three_cells.ipynb'))
  for _, name in ipairs({ 'a', 'b', 'c' }) do vim.fn.writefile(notebook, dir .. '/' .. name .. '.ipynb') end
  vim.fn.writefile({ '{ "cells": [' }, dir .. '/broken.ipynb')
  vim.fn.writefile({ 'text' }, dir .. '/text.txt')
  vim.fn.writefile({
    '#!/bin/sh',
    [[if [ "$1" = -m ]; then echo '{"kernelspecs": {"stats": {"spec": {"display_name": "Stats", "language": "R"}}}}'; exit; fi]],
    [[echo '{"type":"ready"}'; echo 'a warning' >&2]],
    'while read -r line; do',
    [[  printf '%s\n' "$line" >> "$0.log"]],
    '  case "$line" in',
    [[    *'"start"'*) until [ -e "$0.go" ]; do sleep 0.02; done; echo ']] .. (opts.reply or STARTED) .. [[' ;;]],
    '  esac',
    'done',
  }, dir .. '/python')
  vim.fn.setfperm(dir .. '/python', 'rwx------')
  if not opts.waiting then answer() end
  vim.fn.writefile({
    'vim.opt.rtp:prepend(' .. vim.inspect(root) .. ')',
    'vim.o.swapfile = false',
    'vim.keymap.set({ "", "!" }, "<F12>", "<Cmd>let g:handled = 1<CR>")',
    '_G.notices = {}',
    'local notify = vim.notify',
    'vim.notify = function(text, ...) table.insert(_G.notices, text) return notify(text, ...) end',
    ('require("ipynb").setup({ kernel = { auto_connect = %s, python_path = %q } })')
      :format(opts.auto ~= false, dir .. '/python'),
  }, dir .. '/init.lua')

  local cmd = { vim.v.progpath, '--embed', '-i', 'NONE', '-u', dir .. '/init.lua' }
  if opts.headless then table.insert(cmd, '--headless') end
  child = vim.fn.jobstart(vim.list_extend(cmd, args), { rpc = true, cwd = dir, env = { NVIM_LOG_FILE = dir .. '/log' } })
  if not opts.headless then
    vim.rpcrequest(child, 'nvim_ui_attach', 80, 24, {})
  end
  press('')
end

local function run_test(name, args, opts, fn)
  h.run_test(name, function()
    local ok, err = pcall(function()
      start(args, opts)
      fn()
    end)
    vim.fn.jobstop(child)
    vim.fn.jobwait({ child }, 5000)
    vim.fn.delete(dir, 'rf')
    assert(ok, err)
  end)
end

run_test('opening_a_notebook_starts_one_kernel_quietly', { 'a.ipynb' }, {}, function()
  assert_starts(1)
  press('')
  h.assert_eq(vim.inspect(notices()), vim.inspect({ 'Kernel started: python3' }), 'One message is enough')
  h.assert_false(lua('return vim.bo.modified'), 'The notebook should not count as modified')
  h.assert_eq(lua('return vim.fn.expand("%") .. vim.fn.mode() .. vim.fn.winnr("$")'), 'a.ipynbn1')

  press(':e!<CR>')
  press(':saveas d.ipynb<CR>')
  press(':new<CR>:q<CR>:e text.txt<CR>:b d.ipynb<CR>')
  assert_starts(1, 'The notebook has a kernel already')
end)

run_test('after_a_shutdown_the_kernel_stays_off_until_the_notebook_is_opened_again', { 'a.ipynb' }, {}, function()
  assert_starts(1)
  press(':NotebookKernelShutdown<CR>')
  press(':e text.txt<CR>:b a.ipynb<CR>:e!<CR>')
  press(':NotebookExecuteCell<CR>')
  assert_starts(1)
  h.assert_eq(notices()[#notices()], 'No kernel connected. Use :NotebookKernelStart')
  press(':bdelete!<CR>:e a.ipynb<CR>')
  assert_starts(2)
end)

run_test('only_the_notebook_that_the_user_goes_to_gets_a_kernel', { '-O', 'a.ipynb', 'b.ipynb', 'c.ipynb' }, {}, function()
  assert_starts(1, 'Three windows, and the cursor in one')
  press('<C-w>l')
  assert_starts(2, 'The cursor in the second one')
end)

run_test('loading_a_notebook_without_going_to_it_starts_no_kernel', { 'text.txt' }, {}, function()
  press(':argadd a.ipynb<CR>:badd b.ipynb<CR>:call bufload("b.ipynb")<CR>')
  press(':silent vimgrep /Cell/j a.ipynb<CR>')
  press(':pedit c.ipynb<CR>:pclose<CR>')
  press(':silent args a.ipynb b.ipynb text.txt | silent argdo normal! gg<CR>')
  press(':call nvim_open_win(bufnr("a.ipynb"), 0, #{relative: "editor", row: 2, col: 9, width: 40, height: 9})<CR>')
  press(':silent! e broken.ipynb<CR>')
  assert_starts(0)
  vim.fn.writefile(vim.fn.readfile(dir .. '/a.ipynb'), dir .. '/broken.ipynb')
  press(':e!<CR>')
  assert_starts(1, 'The repaired notebook')
end)

run_test('off_by_default', { 'a.ipynb' }, { auto = false }, function()
  assert_starts(0)
end)

run_test('no_kernel_without_a_screen', { 'a.ipynb' }, { headless = true }, function()
  assert_starts(0)
end)

run_test('a_failed_start_gives_one_short_message', { 'a.ipynb' }, { reply = NOT_INSTALLED }, function()
  vim.wait(3000, function() return #notices() > 0 end, 10)
  press(':e text.txt<CR>:b a.ipynb<CR>:e!<CR>') -- fails at a hit-enter prompt
  assert_starts(1)
  h.assert_eq(#notices(), 1, vim.inspect(notices()))
  local text = notices()[1]
  assert(text:find('^Kernel not started: ipykernel.*… Run :NotebookKernelStart for details$'), text)
end)

run_test('cells_run_right_after_opening_wait_for_the_kernel', { 'a.ipynb', '+NotebookExecuteAll' }, { waiting = true }, function()
  assert_starts(1)
  h.assert_eq(#log(), 1, 'The cells should wait')
  h.assert_eq(#notices(), 0, vim.inspect(notices()))
  answer()
  assert(vim.wait(3000, function() return #log() == 4 end, 10), 'The cells should run')
end)

run_test('a_new_notebook_starts_the_kernel_it_was_created_for', { 'text.txt' }, {}, function()
  press(':NotebookCreate new stats<CR>')
  assert_starts(1)
  h.assert_eq(log()[1].kernel_name, 'stats')
end)

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

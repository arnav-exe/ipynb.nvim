-- 'buflisted' only decides whether a notebook is in the buffer list. Turning it off, as plugins do to hide a buffer, must
-- not close the notebook. Closing one that is not listed must still stop its kernel.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_unlisted.lua

local h = require('tests.helpers')
local kernel = require('ipynb.kernel')
local notebooks = require('ipynb.state').notebooks
local bridge = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h') .. '/fixtures/kernel_echo_bridge.lua'

print(string.rep('=', 60))
print('Running unlisted notebook tests')
print(string.rep('=', 60))

vim.lsp.enable({ 'basedpyright', 'pyright', 'ruff' }, false) -- not needed here, and slow to start

local function new_file()
  h.close_all_notebooks()
  notebooks = require('ipynb.state').notebooks
  local path = vim.fn.tempname() .. '.ipynb'
  vim.fn.writefile(vim.fn.readfile(h.fixture_path('three_cells.ipynb')), path)
  return path
end

---Start a stand-in for the kernel that answers every run with "ran <code>"
---@return number pid
local function start_kernel(state)
  local jobstart = vim.fn.jobstart
  vim.fn.jobstart = function(_, opts)
    return jobstart({ vim.v.progpath, '--headless', '-u', 'NONE', '-i', 'NONE', '-l', bridge }, opts)
  end
  local ok, started = pcall(kernel.start_bridge, state, vim.v.progpath)
  vim.fn.jobstart = jobstart
  assert(ok and started, 'Bridge job should start')
  assert(vim.wait(5000, function() return state.kernel.connected end, 10), 'Kernel should start')
  return vim.fn.jobpid(state.kernel.job_id)
end

local function is_running(pid)
  return vim.uv.kill(pid, 0) == 0
end

---Open a notebook with a kernel in the lower of two windows
local function open()
  local path = new_file()
  vim.cmd('silent only | new | wincmd p')
  local state = h.open_notebook_path(path)
  return state, start_kernel(state), path
end

---Edit the first cell and save it from inside the cell
local function edit_and_save(path, text)
  h.feedkeys('gg')
  h.enter_cell(1)
  h.feedkeys(('S%s<Esc>:w<CR>'):format(text))
  h.feedkeys('<Esc>')
  h.assert_eq(vim.trim(vim.json.decode(table.concat(vim.fn.readfile(path))).cells[1].source[1]), text, 'saved text')
end

h.run_test('unlisted_notebook_stays_open', function()
  local state, pid, path = open()
  for _, option in ipairs({ 'nobuflisted', 'buflisted', 'nobuflisted' }) do
    h.feedkeys((':set %s<CR>'):format(option))
    vim.wait(20)
    h.assert_true(notebooks[state.facade_buf] == state and is_running(pid), 'The kernel should run after :set ' .. option)
    vim.v.errmsg = ''
    h.feedkeys('jk')
    vim.wait(80)
    h.assert_eq(vim.v.errmsg, '', 'Moving the cursor should raise no error')
    edit_and_save(path, 'after = "' .. option .. '"')
    h.feedkeys('u:w<CR>')
    h.assert_eq(#vim.json.decode(table.concat(vim.fn.readfile(path))).cells, 3)
  end
  h.feedkeys('gg\\kx')
  assert(vim.wait(5000, function() return #state.cells[1].outputs > 0 end, 10), 'The kernel should still answer')
end)

for _, cmd in ipairs({ 'bdelete', 'bdelete!', 'bwipeout', 'setlocal bufhidden=delete | quit', 'set buflisted | bdelete' }) do
  h.run_test('closing_an_unlisted_notebook_stops_its_kernel: ' .. cmd, function()
    local state, pid, path = open()
    local shadow_buf = state.shadow_buf
    h.feedkeys(':set nobuflisted<CR>')
    h.feedkeys((':%s<CR>'):format(cmd))
    assert(vim.wait(5000, function() return not is_running(pid) end, 10), 'The kernel should stop')
    h.assert_eq(notebooks[state.facade_buf], nil, 'state of the closed notebook')
    h.assert_false(vim.api.nvim_buf_is_valid(shadow_buf), 'The shadow buffer should be gone')

    local again = h.open_notebook_path(path)
    h.assert_false(again == state, 'Opening it again should start from the file')
    edit_and_save(path, 'again = 1')
  end)
end

h.run_test('unlisted_notebook_closed_and_opened_in_one_command', function()
  local state, pid, path = open()
  h.feedkeys(':set nobuflisted<CR>')
  h.feedkeys((':bdelete | edit %s<CR>'):format(path))
  assert(vim.wait(5000, function() return not is_running(pid) end, 10), 'The kernel should stop')
  h.assert_false(h.get_state() == state, 'Opening it again should start from the file')
  h.feedkeys('gg<CR>') -- the keys belong to the buffer, and :bdelete removes them
  h.assert_true(h.get_state().edit_state ~= nil, '<CR> should open the cell')
end)

for _, cmd in ipairs({ 'edit!', 'bunload' }) do
  h.run_test('unlisted_notebook_keeps_its_kernel: ' .. cmd, function()
    local state, pid = open()
    h.feedkeys(':set nobuflisted<CR>')
    h.feedkeys((':%s<CR>'):format(cmd))
    vim.wait(50)
    h.assert_true(notebooks[state.facade_buf] == state and is_running(pid), 'The kernel should run')
  end)
end

-- bufadd() makes an unlisted buffer
for _, cmd in ipairs({ 'bdelete!', 'bwipeout!' }) do
  h.run_test('notebook_from_bufadd_can_be_closed_and_opened_again: ' .. cmd, function()
    local path = new_file()
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    h.assert_true(notebooks[buf] ~= nil, 'The notebook should be loaded')
    vim.cmd(cmd .. ' ' .. buf)
    vim.wait(20)
    h.assert_eq(notebooks[buf], nil, 'state of the closed notebook')

    h.open_notebook_path(path)
    h.assert_eq(vim.bo.filetype, 'ipynb')
    edit_and_save(path, 'again = 1')
  end)
end

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

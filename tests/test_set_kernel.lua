-- :NotebookSetKernel and :NotebookCreate must take the language from the
-- installed kernelspec. A kernel's name does not tell it: conda-ml is Python.
-- The next start or restart must then give that kernel.
-- Uses kernelspecs in a temporary JUPYTER_PATH, and starts no kernels.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_set_kernel.lua

local h = require('tests.helpers')
local procs = require('tests.kernel_procs')

print(string.rep('=', 60))
print('Running set kernel tests')
print(string.rep('=', 60))

local ok, reason = procs.available()
if not ok then
  print('SKIP: ' .. reason)
  vim.cmd('qa!')
  return
end

local jupyter_path = vim.fn.tempname()
vim.env.JUPYTER_PATH = jupyter_path
for name, spec in pairs({
  ['conda-ml'] = { display_name = 'ML env', language = 'python' },
  rapids = { display_name = 'RAPIDS', language = 'python' },
  stats = { display_name = 'R stats', language = 'R' },
  nolang = { display_name = 'No language' },
  dotnet = { display_name = '.NET (C#)', language = 'C#' },
}) do
  spec.argv = { 'false' }
  local dir = jupyter_path .. '/kernels/' .. name
  vim.fn.mkdir(dir, 'p')
  vim.fn.writefile({ vim.json.encode(spec) }, dir .. '/kernel.json')
end

local config = require('ipynb.config').get()
config.kernel.python_path = procs.python

local messages = {}
vim.notify = function(text)
  messages[#messages + 1] = text
end

---Run a command that sets the kernel, and wait until it is set.
---@return string messages
local function set(command)
  messages = {}
  vim.cmd(command)
  assert(vim.wait(20000, function()
    return #messages > 0 and messages[#messages]:find('^Kernel set to') ~= nil
  end, 10), command .. ' should set the kernel: ' .. vim.inspect(messages))
  return table.concat(messages, '\n')
end

local function open()
  local path = vim.fn.tempname() .. '.ipynb'
  assert(vim.uv.fs_copyfile(h.fixture_path('simple.ipynb'), path))
  return h.open_notebook_path(path)
end

---Check the open notebook, then save it and check the file.
local function check(name, display_name, language)
  local state = assert(require('ipynb.state').get())
  h.assert_eq(vim.b[state.facade_buf].ipynb_language, language, name .. ': highlighting')
  h.assert_eq(vim.bo[state.shadow_buf].filetype, language, name .. ': language server')
  vim.cmd('write')
  local saved = vim.json.decode(table.concat(vim.fn.readfile(state.source_path), '\n')).metadata
  h.assert_eq(saved.language_info.name, language, name .. ': saved language_info')
  h.assert_eq(saved.kernelspec.name, name)
  h.assert_eq(saved.kernelspec.language, language, name .. ': saved kernelspec.language')
  h.assert_eq(saved.kernelspec.display_name, display_name, name .. ': saved display_name')
end

h.run_test('set_kernel_uses_the_language_and_title_of_the_kernelspec', function()
  open()
  for _, k in ipairs({ { 'conda-ml', 'ML env', 'python' }, { 'stats', 'R stats', 'r' }, { 'rapids', 'RAPIDS', 'python' } }) do
    set('NotebookSetKernel ' .. k[1])
    check(unpack(k))
  end
end)

-- Neovim does not accept these names as a filetype
h.run_test('languages_with_other_names_in_neovim', function()
  for name, filetype in pairs({ ['C#'] = 'cs', ['F#'] = 'fsharp', ['C++'] = 'cpp', ['C++17'] = 'cpp', ['Wolfram Language'] = 'wolfram_language' }) do
    local path = vim.fn.tempname() .. '.ipynb'
    local notebook = vim.json.decode(table.concat(vim.fn.readfile(h.fixture_path('simple.ipynb')), '\n'))
    notebook.metadata.language_info = { name = name }
    vim.fn.writefile({ vim.json.encode(notebook) }, path)
    local state = h.open_notebook_path(path)
    h.assert_eq(vim.bo[state.shadow_buf].filetype, filetype)
    h.enter_cell(1)
    h.assert_eq(vim.bo.filetype, filetype)
    h.exit_cell()
    vim.cmd('write')
    local saved = vim.json.decode(table.concat(vim.fn.readfile(path), '\n')).metadata
    h.assert_eq(saved.language_info.name, name, 'The file should keep the name')
  end
  local state = open()
  set('NotebookSetKernel dotnet')
  h.assert_eq(vim.bo[state.shadow_buf].filetype, 'cs')
end)

-- Language servers do not get the magics of a Python notebook. In R, `%` is an operator.
h.run_test('set_kernel_updates_the_text_for_the_language_server', function()
  local state = open()
  state.cells[1].source = '%matplotlib inline'
  require('ipynb.facade').refresh(state)
  for _, k in ipairs({ { 'stats', '%matplotlib inline' }, { 'rapids', 'eval("")  # ipynb 1' } }) do
    set('NotebookSetKernel ' .. k[1])
    h.assert_eq(vim.api.nvim_buf_get_lines(state.shadow_buf, 1, 2, false)[1], k[2], k[1])
  end
end)

h.run_test('set_kernel_keeps_the_language_if_jupyter_does_not_know_it', function()
  open()
  set('NotebookSetKernel nolang')
  check('nolang', 'No language', 'python')
  local text = set('NotebookSetKernel rapids2')
  assert(text:find("kernel 'rapids2' not found in Jupyter.\nAvailable: .*conda%-ml"), text)
  check('rapids2', 'rapids2', 'python')

  set('NotebookSetKernel stats')
  config.kernel.python_path = vim.fn.exepath('false') -- a Python without Jupyter
  local passed, err = pcall(function()
    text = set('NotebookSetKernel conda-ml')
    assert(text:find("unable to validate kernel 'conda-ml'", 1, true), text)
    check('conda-ml', 'conda-ml', 'r')
  end)
  config.kernel.python_path = procs.python
  assert(passed, err)
end)

h.run_test('create_uses_the_kernelspec_and_guesses_only_for_a_missing_kernel', function()
  for _, k in ipairs({
    { 'conda-ml', 'ML env', 'python' },
    { 'stats', 'R stats', 'r' },
    -- Not installed. The new notebook has no language of its own yet.
    { 'ir-0', 'ir-0', 'r' },
    { 'julia-0', 'julia-0', 'julia' },
    { 'rapids2', 'rapids2', 'python' },
  }) do
    set('NotebookCreate ' .. vim.fn.tempname() .. ' ' .. k[1])
    check(unpack(k))
  end
end)

h.run_test('a_kernel_chosen_during_a_start_keeps_its_language', function()
  local state = open()
  -- Stands in for Python: a bridge whose kernel is up as soon as <path>.go exists.
  local python = vim.fn.tempname()
  vim.fn.writefile({
    '#!/bin/sh',
    'read -r line',
    'until [ -e "$0.go" ]; do sleep 0.05; done',
    [[echo '{"type":"kernel_started","kernel_name":"python3","kernel_id":"x","language":"python"}']],
    'read -r line',
  }, python)
  vim.fn.setfperm(python, 'rwx------')
  vim.cmd('NotebookKernelStart ' .. python)
  set('NotebookSetKernel stats')
  h.assert_false(state.kernel.connected, 'The first kernel should still be starting')
  vim.fn.writefile({}, python .. '.go')
  assert(vim.wait(5000, function() return state.kernel.connected end, 10), 'The first kernel should start')
  vim.wait(100)
  check('stats', 'R stats', 'r')
end)

---Stands in for Python: a bridge that starts any kernel, or connects to one, at once. It writes what
---it is asked to do to <path>.log, and "end" when it is told to end.
local function fake_python()
  local python = vim.fn.tempname()
  vim.fn.writefile({
    '#!/bin/sh',
    'while read -r line; do',
    [[  name=$(echo "$line" | sed -n 's/.*"kernel_name": *"\([^"]*\)".*/\1/p')]],
    [[  action=$(echo "$line" | sed -n 's/.*"action": *"\([^"]*\)".*/\1/p')]],
    '  echo "$action $name" >> "$0.log"',
    '  case $action in',
    [[    start) echo '{"type":"kernel_started","kernel_name":"'$name'","kernel_id":"x","language":"python"}' ;;]],
    [[    connect) echo '{"type":"kernel_connected"}' ;;]],
    [[    restart) echo '{"type":"restarted"}' ;;]],
    '  esac',
    'done',
    'echo end >> "$0.log"',
  }, python)
  vim.fn.setfperm(python, 'rwx------')
  return python
end

---Wait until the bridge was asked to do this, and nothing else.
local function wait_asked(python, expected)
  local function asked()
    return vim.fn.filereadable(python .. '.log') == 1
      and table.concat(vim.iter(vim.fn.readfile(python .. '.log')):map(vim.trim):totable(), ', ') or ''
  end
  vim.wait(5000, function() return asked() == expected end, 10)
  vim.wait(200)
  h.assert_eq(asked(), expected)
end

local function wait_connected(state)
  assert(vim.wait(5000, function() return state.kernel and state.kernel.connected end, 10), 'The kernel should start')
end

h.run_test('a_restart_starts_the_kernel_that_was_chosen', function()
  local state, python = open(), fake_python()
  vim.cmd('NotebookKernelStart ' .. python)
  wait_connected(state)
  h.assert_eq(set('NotebookSetKernel python3'), 'Kernel set to: python3 (language: python)')
  vim.cmd('NotebookKernelRestart')
  wait_asked(python, 'start python3, restart')

  h.assert_eq(set('NotebookSetKernel conda-ml'), 'Kernel set to: conda-ml (language: python). '
    .. 'python3 keeps running until :NotebookKernelRestart, which clears the variables')
  h.assert_true(state.kernel.connected, 'The kernel should not be ended without a restart')
  wait_asked(python, 'start python3, restart')
  vim.cmd('NotebookKernelRestart')
  vim.cmd('NotebookExecuteCell') -- waits for the new kernel
  wait_asked(python, 'start python3, restart, end, start conda-ml, execute')
  h.assert_eq(state.kernel.kernel_name, 'conda-ml')
  vim.cmd('NotebookKernelRestart')
  wait_asked(python, 'start python3, restart, end, start conda-ml, execute, restart')
end)

h.run_test('a_restart_during_a_start_starts_the_kernel_that_was_chosen', function()
  local state, python = open(), fake_python()
  set('NotebookSetKernel conda-ml')
  vim.cmd('NotebookKernelStart ' .. python)
  vim.cmd('NotebookSetKernel python3')
  vim.cmd('NotebookKernelRestart')
  wait_connected(state)
  vim.wait(200)
  h.assert_eq(state.kernel.kernel_name, 'python3')
end)

h.run_test('a_kernel_is_started_right_after_it_was_chosen', function()
  local state, python = open(), fake_python()
  vim.cmd('NotebookSetKernel conda-ml')
  vim.cmd('NotebookKernelStart ' .. python)
  wait_asked(python, 'start conda-ml')
  assert(vim.wait(20000, function() return state.metadata.kernelspec.name == 'conda-ml' end, 10))
  h.assert_eq(messages[#messages], 'Kernel set to: conda-ml (language: python)')
end)

h.run_test('a_connected_kernel_is_never_restarted', function()
  local state, python = open(), fake_python()
  config.kernel.python_path = python
  -- Also not while the notebook connects to it, and not because another kernel was chosen
  vim.cmd('NotebookKernelConnect kernel.json')
  config.kernel.python_path = procs.python
  messages = {}
  vim.cmd('NotebookKernelRestart')
  assert(messages[#messages]:find("^Can't restart this kernel"), vim.inspect(messages))
  wait_connected(state)
  local text = set('NotebookSetKernel conda-ml')
  assert(text:find('stays connected to its present kernel until :NotebookKernelShutdown$'), text)
  vim.cmd('NotebookKernelRestart')
  assert(messages[#messages]:find("^Can't restart this kernel"), vim.inspect(messages))
  wait_asked(python, 'connect')

  -- After a shutdown, a restart starts a kernel of its own as usual.
  vim.cmd('NotebookKernelShutdown')
  vim.cmd('NotebookKernelRestart')
  wait_asked(python, 'connect, end, start conda-ml')
end)

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

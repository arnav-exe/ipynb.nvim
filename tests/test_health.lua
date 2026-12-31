-- :checkhealth ipynb has to tell whether the notebook's kernel can start, with the Python that it
-- would use, and whether figures can be shown.
-- Uses kernelspecs in a temporary JUPYTER_PATH and a stand-in for snacks.nvim, and starts no kernels.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_health.lua

local h = require('tests.helpers')
local procs = require('tests.kernel_procs')

print(string.rep('=', 60))
print('Running health tests')
print(string.rep('=', 60))

local ok, reason = procs.available()
if not ok then
  print('SKIP: ' .. reason)
  vim.cmd('qa!')
  return
end

local config = require('ipynb.config').get()

---Write an executable script
local function script(path, line, shell)
  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  vim.fn.writefile({ '#!' .. (shell or '/bin/sh'), line }, path)
  vim.fn.setfperm(path, 'rwx------')
  return path
end

---Make a Python that lacks a module
local function python_without(module, path)
  local code = ('import runpy, sys; sys.modules["%s"] = None; del sys.argv[0]; runpy.run_path(sys.argv[0], run_name="__main__")')
    :format(module)
  return script(path or vim.fn.tempname(), ("exec %s -c '%s' \"$@\""):format(procs.python, code))
end

---Open a notebook in a new folder
local function open(kernel_name)
  local folder = vim.fn.tempname()
  vim.fn.mkdir(folder)
  vim.fn.writefile({ vim.json.encode({
    nbformat = 4,
    nbformat_minor = 5,
    metadata = { kernelspec = { name = kernel_name, display_name = kernel_name } },
    cells = { { cell_type = 'code', id = 'a', metadata = vim.empty_dict(), execution_count = vim.NIL, outputs = {}, source = 'x' } },
  }) }, folder .. '/a.ipynb')
  h.open_notebook_path(folder .. '/a.ipynb')
  return folder
end

---Run :checkhealth and get its report
local function report()
  vim.cmd('silent checkhealth ipynb')
  local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  vim.cmd('bwipeout!')
  return text
end

local function assert_has(text, part)
  h.assert_true(text:find(part, 1, true) ~= nil, ('"%s" should be in the report:\n%s'):format(part, text))
end

local function assert_lacks(text, part)
  h.assert_true(text:find(part, 1, true) == nil, ('"%s" should not be in the report:\n%s'):format(part, text))
end

local INSTALL = ' -m pip install jupyter_client ipykernel'

h.run_test('missing_packages_are_an_error_with_the_command_that_installs_them', function()
  open('python3')
  for module, problem in pairs({ jupyter_client = "jupyter_client can't be loaded", ipykernel = 'ipykernel is not installed' }) do
    config.kernel.python_path = python_without(module)
    local text = report()
    assert_has(text, config.kernel.python_path .. ' (config)')
    assert_has(text, 'ERROR No kernel can start: ' .. problem)
    assert_has(text, INSTALL)
  end

  config.kernel.python_path = procs.python
  local text = report()
  assert_has(text, 'jupyter_client and the kernel python3 are installed')
  assert_lacks(text, 'ERROR')
end)

h.run_test('the_python_is_the_one_of_the_notebook', function()
  config.kernel.python_path = nil
  local folder = open('python3')
  local python = python_without('ipykernel', folder .. '/.venv/bin/python')
  assert_has(report(), python .. ' (venv)')
  h.feedkeys('\r')
  h.assert_true(h.is_in_edit_float(), 'The cell should be open')
  assert_has(report(), python .. ' (venv)')
end)

h.run_test('a_python_that_came_with_a_folder_runs_only_for_a_notebook', function()
  config.kernel.python_path = nil
  local folder = open('python3')
  local python = script(folder .. '/.venv/bin/python', 'echo >> "$0.ran"; exit 1')
  assert_has(report(), 'ERROR No kernel can start')
  h.assert_eq(vim.fn.delete(python .. '.ran'), 0, 'It should have been run')

  h.close_all_notebooks()
  vim.cmd('enew')
  vim.cmd.cd(folder)
  local text = report()
  vim.cmd.cd('-')
  assert_has(text, python .. ' (venv)')
  assert_has(text, 'open a notebook and run `:checkhealth ipynb` there')
  assert_lacks(text, 'ERROR')
  h.assert_eq(vim.fn.filereadable(python .. '.ran'), 0, 'It should not have been run')
end)

h.run_test('a_kernel_in_use_counts_and_not_the_python_that_would_be_used', function()
  config.kernel.python_path = python_without('jupyter_client')
  open('python3')
  local state = h.get_state()
  state.kernel = { job_id = 0, connected = true, python_path = procs.python }
  local text = report()
  assert_has(text, procs.python .. ' (in use)')
  assert_has(text, 'OK A kernel is running')
  assert_lacks(text, 'ERROR')

  state.kernel.connected = false -- it is still starting
  assert_has(report(), 'OK jupyter_client and the kernel python3 are installed')

  state.kernel = nil
  assert_has(report(), 'ERROR No kernel can start')
end)

h.run_test('the_kernel_of_the_notebook_must_exist', function()
  config.kernel.python_path = procs.python
  local jupyter_path = vim.fn.tempname()
  vim.env.JUPYTER_PATH = jupyter_path
  local launcher = { '-m', 'ipykernel_launcher', '-f', '{connection_file}' }
  for name, argv in pairs({
    gone = { '/nonexistent/julia' },
    other = { 'sh' },
    same_python = { 'python', unpack(launcher) },
    empty = {},
    damaged = {},
  }) do
    local dir = jupyter_path .. '/kernels/' .. name
    vim.fn.mkdir(dir, 'p')
    vim.fn.writefile({ vim.json.encode({ argv = argv, display_name = name, language = 'x' }) }, dir .. '/kernel.json')
  end

  local expected = {
    missing = 'ERROR No kernel can start: the kernel missing is not installed',
    gone = 'ERROR No kernel can start: the program of the kernel gone does not exist: /nonexistent/julia',
    other = 'OK jupyter_client and the kernel other are installed',
    same_python = 'OK jupyter_client and the kernel same_python are installed',
    empty = 'ERROR No kernel can start: the kernel empty is damaged',
    damaged = 'ERROR No kernel can start: the kernel damaged is damaged',
  }
  vim.fn.writefile({ '{ "argv"' }, jupyter_path .. '/kernels/damaged/kernel.json')
  for name, line in pairs(expected) do
    open(name)
    assert_has(report(), line)
  end

  config.kernel.python_path = python_without('ipykernel')
  open('same_python')
  assert_has(report(), 'ERROR No kernel can start: ipykernel is not installed')
  open('other')
  assert_has(report(), 'OK jupyter_client and the kernel other are installed')
  vim.env.JUPYTER_PATH = nil
end)

h.run_test('a_python_that_does_not_work_is_an_error', function()
  for path, problem in pairs({
    ['/nonexistent/python'] = '/nonexistent/python (config) is not executable',
    [script(vim.fn.tempname(), 'exit 3')] = 'Python gave no answer',
    [script(vim.fn.tempname(), '', '/nonexistent/interpreter')] = "Python can't be run",
    [script(vim.fn.tempname(), 'echo "SyntaxError: invalid syntax" >&2; exit 1')] = 'SyntaxError: invalid syntax',
  }) do
    config.kernel.python_path = path
    open('python3')
    local text = report()
    assert_has(text, 'ERROR No kernel can start: ')
    assert_has(text, problem)
    assert_has(text, 'kernel.python_path in your config')
    assert_has(text, 'Configuration loaded')
  end

  config.kernel.python_path = nil
  h.close_all_notebooks()
  vim.cmd('enew')
  vim.cmd.cd('/') -- no virtual environment above it
  local path = vim.env.PATH
  vim.env.PATH = vim.fn.tempname()
  local text = report()
  vim.env.PATH = path
  vim.cmd.cd('-')
  assert_has(text, 'ERROR No kernel can start: Python not found')
end)

h.run_test('a_python_that_hangs_is_stopped_with_everything_it_started', function()
  local python = script(vim.fn.tempname(), 'sleep 600 & echo $! > "$0.pid"; wait')
  config.kernel.python_path = python
  open('python3')
  local wait = vim.wait
  vim.wait = function(ms, ...) return wait(ms == 10000 and 1000 or ms, ...) end
  local reported, text = pcall(report)
  vim.wait = wait
  assert(reported, text)
  assert_has(text, 'ERROR No kernel can start: Python gave no answer')
  local child = tonumber(vim.fn.readfile(python .. '.pid')[1])
  h.assert_true(procs.wait_exit(child, 2000), 'The child should be stopped')
end)

h.run_test('figures_need_a_terminal_and_imagemagick', function()
  config.kernel.python_path = procs.python
  open('python3')
  local path, snacks = vim.env.PATH, package.loaded.snacks
  local terminal = {}
  local function check(programs)
    vim.env.PATH = vim.fn.tempname()
    for _, program in ipairs(programs) do script(vim.env.PATH .. '/' .. program, 'exit 0') end
    package.loaded['ipynb.images'] = nil
    local text = report()
    vim.env.PATH = path
    return text
  end

  package.loaded.snacks = nil
  assert_has(check({ 'magick' }), 'WARNING No figures: install snacks.nvim to view')
  package.loaded.snacks = { image = {
    placement = {},
    supports_terminal = function() return terminal.supported end,
    terminal = { env = function() return terminal end },
  } }
  assert_has(check({ 'magick' }), "WARNING No figures: this terminal can't show images")
  terminal = { supported = true, placeholders = false } -- WezTerm
  assert_has(check({ 'magick' }), 'WARNING No figures: this terminal supports')
  terminal = { supported = true, placeholders = true }
  for _, programs in ipairs({ { 'magick' }, { 'convert', 'identify' } }) do
    assert_lacks(check(programs), 'No figures')
  end
  assert_has(check({}), 'WARNING No figures: ImageMagick is not installed')

  config.images.enabled = false
  assert_lacks(check({}), 'No figures')
  config.images.enabled = true
  package.loaded.snacks, package.loaded['ipynb.images'] = snacks, nil
end)

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

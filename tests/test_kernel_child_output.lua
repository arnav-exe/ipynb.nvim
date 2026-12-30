-- What a child process or a C library writes to the kernel's own stdout and stderr belongs under
-- the cell, not in the bridge's message stream or in notifications.
-- Uses real kernels; skipped without a Python that has jupyter_client and
-- ipykernel (set IPYNB_TEST_PYTHON to choose one).
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_kernel_child_output.lua

local h = require('tests.helpers')
local procs = require('tests.kernel_procs')

print(string.rep('=', 60))
print('Running kernel child output tests')
print(string.rep('=', 60))

local ok, reason = procs.available()
if not ok then
  print('SKIP: ' .. reason)
  vim.cmd('qa!')
  return
end

local notify = vim.notify
local messages = {}
vim.notify = function(msg)
  messages[#messages + 1] = msg
end

local function find_message(text)
  for _, msg in ipairs(messages) do
    if msg:find(text, 1, true) then
      return msg
    end
  end
end

-- ipykernel reads what a child writes in a thread of its own. On a busy machine that takes a moment:
-- the output can come after a later print, in Jupyter as well, and output that comes after the end of
-- the cell is dropped (issue #57). So the cells wait after each child.
local SETTLE = '\nimport time; time.sleep(0.5)\n'

---Open a notebook with one code cell per source and start its kernel.
---@param sources string[]
---@param kernel_name string|nil
---@return NotebookState
local function open_and_start(sources, kernel_name)
  local cells = {}
  for i, source in ipairs(sources) do
    cells[i] = {
      cell_type = 'code',
      id = 'cell-' .. i,
      metadata = vim.empty_dict(),
      execution_count = vim.NIL,
      outputs = {},
      source = source .. SETTLE,
    }
  end
  local path = vim.fn.tempname() .. '.ipynb'
  vim.fn.writefile({ vim.json.encode({
    nbformat = 4,
    nbformat_minor = 5,
    metadata = {
      kernelspec = { name = kernel_name or 'python3', display_name = 'test', language = 'python' },
    },
    cells = cells,
  }) }, path)
  local state = h.open_notebook_path(path)
  messages = {}
  vim.cmd('NotebookKernelStart ' .. procs.python)
  return state
end

local function wait_connected(state)
  assert(vim.wait(30000, function()
    return state.kernel.connected
  end, 50), 'Kernel should connect: ' .. table.concat(messages, '\n'))
end

---Run every cell and return what each one shows as "run number: text".
local function run_all(state)
  vim.cmd('NotebookExecuteAll')
  vim.wait(20000, function()
    for _, cell in ipairs(state.cells) do
      if cell.execution_state ~= 'idle' then
        return false
      end
    end
    return true
  end, 50)
  vim.wait(200) -- outputs are appended by scheduled callbacks
  return vim.tbl_map(function(cell)
    local text = {}
    for _, output in ipairs(cell.outputs) do
      text[#text + 1] = output.text or output.evalue
    end
    return tostring(cell.execution_count) .. ': ' .. table.concat(text)
  end, state.cells)
end

h.run_test('child_output_without_a_newline_stays_in_its_cell', function()
  local state = open_and_start({
    'import subprocess\nsubprocess.run(["printf", "from a child, "])' .. SETTLE .. 'print("done")',
    'import os\nos.system("printf 50%%"); None',
    'import ctypes\nctypes.CDLL(None).write(1, b"from C", 6); None',
    'subprocess.run("printf out; sleep 0.5; printf err >&2", shell=True); None',
    'subprocess.run("head -c 200000 /dev/zero | tr \'\\\\0\' x", shell=True); None',
    'print("last")',
  })
  wait_connected(state)
  local shown = run_all(state)
  h.assert_eq(shown[1], '1: from a child, done\n')
  h.assert_eq(shown[2], '2: 50%')
  h.assert_eq(shown[3], '3: from C')
  h.assert_eq(shown[4], '4: outerr')
  h.assert_eq(#shown[5], #'5: ' + 200000, 'A large output should arrive whole')
  h.assert_eq(shown[6], '6: last\n')
end)

h.run_test('child_stderr_is_shown_under_the_cell_only', function()
  local state = open_and_start({
    'import subprocess\nsubprocess.run("for i in 1 2 3; do echo log $i >&2; done", shell=True); None',
    -- Far more than a pipe holds: the kernel would stop here if nobody read its stderr.
    'subprocess.run("seq 200000 >&2", shell=True); None',
    'subprocess.run("echo after it >&2", shell=True); None',
  })
  wait_connected(state)
  local shown = run_all(state)
  h.assert_eq(shown[1], '1: log 1\nlog 2\nlog 3\n')
  h.assert_eq(#shown[2], #'2: ' + 1288895, 'A large output should arrive whole')
  h.assert_eq(shown[3], '3: after it\n')
  h.assert_eq(find_message('stderr'), nil, 'Nothing should be notified, at the start or by a cell')
end)

-- A kernel that writes a warning to stderr and starts, unless the file `broken` exists.
-- It adds one byte to the file `starts` next to that when it is about to listen.
---@param startup_seconds number|nil
local function install_flaky_kernel(startup_seconds)
  local dir = vim.fn.tempname()
  local broken = dir .. '/broken'
  vim.fn.mkdir(dir .. '/kernels/flaky', 'p')
  vim.fn.writefile({ vim.json.encode({
    display_name = 'flaky',
    language = 'python',
    argv = { procs.python, '-c', table.concat({
      'import os, sys, time',
      'print("careful", file=sys.stderr)',
      ('if os.path.exists(%q):'):format(broken),
      '    for i in range(100): print("line", i, file=sys.stderr)',
      '    raise ImportError("no engine")',
      ('time.sleep(%s)'):format(startup_seconds or 0),
      ('with open(%q, "a") as f: f.write("x")'):format(dir .. '/starts'),
      'from ipykernel import kernelapp',
      'kernelapp.launch_new_instance()',
    }, '\n'), '-f', '{connection_file}' },
  }) }, dir .. '/kernels/flaky/kernel.json')
  vim.env.JUPYTER_PATH = dir
  return broken
end

local function assert_explained(failure)
  assert(vim.wait(20000, function()
    return find_message(failure) ~= nil
  end, 50), 'The failure should be reported')
  local msg = find_message(failure)
  h.assert_true(msg:find('ImportError: no engine', 1, true) ~= nil, 'The kernel\'s error should be shown: ' .. msg)
  h.assert_true(#vim.split(msg, '\n') <= 11, 'Only the end should be shown: ' .. msg)
end

h.run_test('warnings_of_a_kernel_that_starts_are_not_reported', function()
  install_flaky_kernel()
  wait_connected(open_and_start({ 'print(1)' }, 'flaky'))
  h.assert_eq(find_message('careful'), nil)
end)

h.run_test('a_kernel_that_cannot_start_says_why', function()
  vim.fn.writefile({}, install_flaky_kernel())
  open_and_start({ 'print(1)' }, 'flaky')
  assert_explained('Failed to start kernel')
end)

-- So slow that the bridge asks more than once whether the kernel is ready: it asks every second. The
-- answers that are left must not count for the next kernel.
local SLOW = 1.5

-- A cell that is sent before the bridge can hear the new kernel would show no output.
h.run_test('a_restart_is_reported_when_the_new_kernel_listens', function()
  local starts = vim.fs.dirname(install_flaky_kernel(SLOW)) .. '/starts'
  local state = open_and_start({ 'print("one")' }, 'flaky')
  wait_connected(state)
  vim.cmd('NotebookKernelRestart')
  assert(vim.wait(30000, function()
    return find_message('Kernel restarted') ~= nil
  end, 5), 'The kernel should restart')
  h.assert_eq(vim.fn.getfsize(starts), 2, 'The new kernel should have started')
  h.assert_eq(run_all(state)[1], '1: one\n')
end)

h.run_test('a_kernel_that_cannot_restart_says_why', function()
  local broken = install_flaky_kernel(SLOW)
  local state = open_and_start({ 'print(1)' }, 'flaky')
  wait_connected(state)
  vim.fn.writefile({}, broken)
  vim.cmd('NotebookKernelRestart')
  assert_explained('Failed to restart')
  h.assert_eq(find_message('Kernel restarted'), nil)
  h.assert_false(state.kernel.connected, 'The kernel should be shown as disconnected')

  vim.fn.delete(broken)
  vim.cmd('NotebookKernelRestart')
  wait_connected(state)
  h.assert_eq(run_all(state)[1], '1: 1\n')
end)

h.close_all_notebooks()
vim.notify = notify

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

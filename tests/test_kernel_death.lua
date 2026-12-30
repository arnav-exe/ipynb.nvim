-- A kernel can die at any time, and an interrupt or an inspection can meet a cell that goes on.
-- The notebook must show what the kernel really does, and must never wait for a kernel that is gone.
-- Uses real kernels; skipped without a Python that has jupyter_client and
-- ipykernel (set IPYNB_TEST_PYTHON to choose one).
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_kernel_death.lua

local h = require('tests.helpers')
local procs = require('tests.kernel_procs')

print(string.rep('=', 60))
print('Running kernel death and interrupt tests')
print(string.rep('=', 60))

local ok, reason = procs.available()
if not ok then
  print('SKIP: ' .. reason)
  vim.cmd('qa!')
  return
end

local messages = {}
vim.notify = function(msg)
  messages[#messages + 1] = msg
end

local function count_messages(text)
  return #vim.tbl_filter(function(msg)
    return msg:find(text, 1, true) ~= nil
  end, messages)
end

---Open a notebook with one code cell per source.
---@param sources string[]
---@return NotebookState
local function open(sources)
  local cells = {}
  for i, source in ipairs(sources) do
    cells[i] = {
      cell_type = 'code',
      id = 'cell-' .. i,
      metadata = vim.empty_dict(),
      execution_count = vim.NIL,
      outputs = {},
      source = source,
    }
  end
  local path = vim.fn.tempname() .. '.ipynb'
  vim.fn.writefile({
    vim.json.encode({ nbformat = 4, nbformat_minor = 5, metadata = vim.empty_dict(), cells = cells }),
  }, path)
  messages = {}
  return h.open_notebook_path(path)
end

local function wait_for(what, seconds, condition)
  assert(vim.wait(seconds * 1000, condition, 20), 'Expected ' .. what .. '. Messages: ' .. vim.inspect(messages))
end

local function wait_connected(state)
  wait_for('a running kernel', 30, function()
    return state.kernel and state.kernel.connected
  end)
end

---@return NotebookState state, integer kernel_pid
local function open_and_start(sources)
  local state = open(sources)
  vim.cmd('NotebookKernelStart ' .. procs.python)
  wait_connected(state)
  return state, procs.children(vim.fn.jobpid(state.kernel.job_id))[1]
end

local function run(state, idx)
  vim.api.nvim_win_set_cursor(0, { require('ipynb.cells').get_content_range(state, idx) + 1, 0 })
  h.feedkeys('<C-CR>')
end

---What every cell shows as "state: outputs", for example "busy: one".
local function shown(state)
  return table.concat(vim.tbl_map(function(cell)
    local text = vim.tbl_map(function(output)
      return output.ename or output.text
    end, cell.outputs or {})
    return (cell.execution_state or 'new') .. ': ' .. vim.trim((table.concat(text):gsub('\n', ' '):gsub('%d+ s%.', 'N s.')))
  end, state.cells), ', ')
end

local function wait_shown(state, seconds, expected)
  if not vim.wait(seconds * 1000, function() return shown(state) == expected end, 20) then
    h.assert_eq(shown(state), expected, 'Messages: ' .. vim.inspect(messages))
  end
end

---The kernel is gone: one message says so, nothing runs or waits, and `command` gives a kernel that works.
local function assert_recovers(state, message, command)
  wait_for('the death to be reported', 10, function()
    return count_messages(message) > 0
  end)
  h.assert_false(require('ipynb.kernel').is_connected(state), 'The kernel should be shown as disconnected')
  for i, cell in ipairs(state.cells) do
    h.assert_true(cell.execution_state ~= 'busy' and cell.execution_state ~= 'queued', 'Cell ' .. i .. ' should not wait')
  end
  h.assert_eq(state._input_state, nil, 'No prompt should be left')

  vim.cmd(command)
  wait_connected(state)
  run(state, #state.cells)
  wait_for('the last cell to run', 10, function()
    return shown(state):find('idle: last$') ~= nil
  end)
  h.assert_eq(count_messages(message), 1, 'The death should be reported once')
end

h.run_test('a_kernel_that_dies_in_a_cell_is_reported', function()
  local state = open_and_start({ 'import time; time.sleep(0.5); import os; os._exit(3)', 'print("last")' })
  vim.cmd('NotebookExecuteAll')
  wait_shown(state, 10, 'busy: , queued: ')
  assert_recovers(state, 'Kernel died (exit code 3)', 'NotebookKernelRestart')
end)

h.run_test('a_kernel_killed_at_a_prompt_or_while_idle_is_reported', function()
  local state, pid = open_and_start({ 'input()', 'print("last")' })
  run(state, 1)
  wait_for('a prompt', 10, function() return state._input_state ~= nil end)
  vim.uv.kill(pid, 'sigkill')
  assert_recovers(state, 'Kernel died (killed', 'NotebookKernelStart ' .. procs.python)

  messages = {}
  vim.uv.kill(procs.children(vim.fn.jobpid(state.kernel.job_id))[1], 'sigkill')
  assert_recovers(state, 'Kernel died (killed', 'NotebookKernelRestart')
end)

h.run_test('restarting_a_dead_kernel_at_once_is_not_a_death', function()
  local state, pid = open_and_start({ 'print("last")' })
  vim.uv.kill(pid, 'sigkill')
  vim.cmd('NotebookKernelRestart')
  wait_for('the restart', 30, function() return count_messages('Kernel restarted') == 1 end)
  run(state, 1)
  wait_shown(state, 10, 'idle: last')
  h.assert_eq(count_messages('died'), 0)
end)

-- Forwards one port to another for each pair of arguments. Killing it breaks the connections, as when
-- an SSH tunnel or the network fails.
local PROXY = [=[
import asyncio, sys

async def copy(reader, writer):
    try:
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
    finally:
        writer.close()

async def forward(port, target):
    async def accept(reader, writer):
        try:
            target_reader, target_writer = await asyncio.open_connection("127.0.0.1", target)
        except OSError:
            writer.close()
            return
        await asyncio.gather(copy(reader, target_writer), copy(target_reader, writer), return_exceptions=True)
    await asyncio.start_server(accept, "127.0.0.1", port)

async def main():
    ports = [int(arg) for arg in sys.argv[1:]]
    for port, target in zip(ports[::2], ports[1::2]):
        await forward(port, target)
    await asyncio.Event().wait()

asyncio.run(main())
]=]

local function free_port()
  local socket = assert(vim.uv.new_tcp())
  socket:bind('127.0.0.1', 0)
  local port = socket:getsockname().port
  socket:close()
  return port
end

---Run fn with a kernel that somebody else started, connected through PROXY.
---@param sources string[]
---@param fn fun(state: NotebookState, owner: table, proxy: table) `owner` and `proxy` have start() and kill(signal)
local function with_connected_kernel(sources, fn)
  local function process(cmd)
    local self = { cmd = cmd }
    function self.start() self.job = vim.system(self.cmd) end
    function self.kill(signal)
      self.job:kill(signal)
      if signal == 'sigkill' then self.job:wait() end
    end
    return self
  end
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir)
  local owner = process({ procs.python, '-m', 'ipykernel_launcher', '-f', dir .. '/kernel.json' })
  local proxy = process({ procs.python, '-c', PROXY })
  owner.start()
  proxy.start()
  local passed, err = pcall(function()
    wait_for('a connection file', 30, function() return vim.fn.getfsize(dir .. '/kernel.json') > 0 end)
    vim.wait(100)
    local connection = vim.json.decode(table.concat(vim.fn.readfile(dir .. '/kernel.json')))
    for _, name in ipairs({ 'shell_port', 'iopub_port', 'stdin_port', 'control_port', 'hb_port' }) do
      local port = free_port()
      vim.list_extend(proxy.cmd, { tostring(port), tostring(connection[name]) })
      connection[name] = port
    end
    vim.fn.writefile({ vim.json.encode(connection) }, dir .. '/proxy.json')
    proxy.kill('sigkill')
    proxy.start()

    local state = open(sources)
    require('ipynb.config').get().kernel.python_path = procs.python
    vim.cmd('NotebookKernelConnect ' .. dir .. '/proxy.json')
    wait_connected(state)
    fn(state, owner, proxy)
  end)
  require('ipynb.config').get().kernel.python_path = nil
  owner.kill('sigkill')
  proxy.kill('sigkill')
  assert(passed, err)
end

-- The line in the output of a cell that ran while the connection was broken, see shown().
local MISSING = '[No connection to the kernel for N s. Anything printed meanwhile is missing.]'

h.run_test('a_connected_kernel_outlives_a_pause_and_a_broken_connection', function()
  local go = vim.fn.tempname()
  with_connected_kernel({
    ('import os, time\nx = 1\nwhile not os.path.exists(%q): time.sleep(0.1)\nprint("done")'):format(go),
    'print(x)',
    'print("last")',
  }, function(state, owner, proxy)
    local function break_connection(seconds, meanwhile)
      proxy.kill('sigkill')
      vim.wait(seconds * 1000)
      if meanwhile then meanwhile() end
      proxy.start()
    end

    -- It misses heartbeats, as in a suspended machine or a kernel that answers them only between cells.
    owner.kill('sigstop')
    vim.wait(2500)
    owner.kill('sigcont')
    break_connection(1)
    vim.wait(1500)
    run(state, 3)
    wait_shown(state, 10, 'new: , new: , idle: last')
    h.assert_eq(count_messages('onnect'), 1, 'Nothing should be said about it: ' .. vim.inspect(messages))

    vim.cmd('NotebookExecuteAll')
    wait_shown(state, 10, 'busy: , queued: , queued: ')
    break_connection(11, function()
      h.assert_eq(count_messages('Lost the connection to the kernel'), 1)
    end)
    wait_shown(state, 10, 'busy: ' .. MISSING .. ', queued: , queued: ')
    h.assert_eq(count_messages('Connected to the kernel again'), 1)
    vim.fn.writefile({}, go)
    wait_shown(state, 10, 'idle: ' .. MISSING .. ' done, idle: 1, idle: last')

    -- Two cells end while nobody can hear it.
    vim.fn.delete(go)
    vim.cmd('NotebookExecuteAll')
    wait_shown(state, 10, 'busy: , queued: , queued: ')
    break_connection(1, function()
      vim.fn.writefile({}, go)
      vim.wait(1000)
    end)
    wait_shown(state, 10, ('idle: %s, idle: %s, idle: %s'):format(MISSING, MISSING, MISSING))
    h.assert_false(require('ipynb.kernel').is_busy(state), 'The kernel should be shown as idle')
  end)
end)

h.run_test('a_connected_kernel_that_ends_is_reported', function()
  with_connected_kernel({ 'import time; time.sleep(60)', 'print("last")' }, function(state, owner)
    vim.cmd('NotebookExecuteAll')
    wait_shown(state, 10, 'busy: , queued: ')
    owner.kill('sigkill')
    owner.start()
    wait_for('the restart to be reported', 20, function() return count_messages('Kernel restarted') == 1 end)
    h.assert_eq(shown(state), 'idle: ' .. MISSING .. ', idle: ')
    run(state, 2)
    wait_shown(state, 10, 'idle: ' .. MISSING .. ', idle: last')

    -- An owner removes the file of a kernel that ended.
    vim.cmd('NotebookExecuteAll')
    wait_shown(state, 10, 'busy: , queued: ')
    owner.kill('sigkill')
    vim.fn.delete(vim.fs.dirname(owner.cmd[#owner.cmd]) .. '/proxy.json')
    assert_recovers(state, 'The kernel has ended', 'NotebookKernelRestart')
  end)
end)

h.run_test('a_kernel_can_be_started_while_a_connected_one_is_out_of_reach', function()
  with_connected_kernel({ 'print("last")' }, function(state, owner)
    owner.kill('sigkill')
    wait_for('the loss to be reported', 20, function() return count_messages('Lost the connection to the kernel') == 1 end)
    vim.cmd('NotebookKernelStart ' .. procs.python)
    wait_for('a new kernel', 30, function() return count_messages('Kernel started') == 1 end)
    run(state, 1)
    wait_shown(state, 10, 'idle: last')
  end)
end)

h.run_test('a_cell_that_catches_an_interrupt_still_runs', function()
  local state = open_and_start({
    'import time\ntry:\n    print("start", flush=True); time.sleep(60)\nexcept KeyboardInterrupt:\n    print("saving")\ntime.sleep(1.5)\nprint("saved")',
    'print("last")',
  })
  vim.cmd('NotebookExecuteAll')
  wait_shown(state, 10, 'busy: start, queued: ')
  h.feedkeys('<C-c>')
  wait_shown(state, 10, 'busy: start saving, queued: ')
  vim.wait(300)
  h.assert_eq(shown(state), 'busy: start saving, queued: ')
  h.assert_true(require('ipynb.kernel').is_busy(state), 'The kernel should be shown as busy')
  wait_shown(state, 10, 'idle: start saving saved, idle: last')

  -- A second interrupt stops it, and the kernel skips the queued cell.
  vim.cmd('NotebookExecuteAll')
  wait_shown(state, 10, 'busy: start, queued: ')
  h.feedkeys('<C-c>')
  wait_shown(state, 10, 'busy: start saving, queued: ')
  h.feedkeys('<C-c>')
  wait_shown(state, 10, 'idle: start saving KeyboardInterrupt, idle: ')
end)

h.run_test('inspecting_during_a_cell_does_not_delay_an_interrupt', function()
  local state = open_and_start({ 'import time\na = b = c = 1\nprint("start", flush=True); time.sleep(60)' })
  -- Neovim comes without a treesitter parser for Python, so find the names without one.
  local inspector = require('ipynb.inspector')
  inspector.get_identifier_at_cursor = function() return 'a', 1 end
  inspector.get_cell_identifiers = function() return { 'a', 'b', 'c' } end
  for name, inspect in pairs({
    ['one variable'] = function() vim.cmd('NotebookInspect') end,
    ['all variables'] = function() vim.cmd('NotebookInspectCell') end,
    ['automatic hover'] = function() inspector.show_hover_silent(state) end,
  }) do
    messages = {}
    run(state, 1)
    wait_shown(state, 10, 'busy: start')
    inspect()
    h.feedkeys('<C-c>')
    wait_shown(state, 4, 'idle: start KeyboardInterrupt') -- an unanswered inspection takes 5 s
    h.assert_eq(count_messages('Kernel is busy'), name == 'automatic hover' and 0 or 1, name)
  end
end)

h.close_all_notebooks()

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

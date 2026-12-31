-- A cell that prints without end must not use up the memory, and can be interrupted at any time.
-- Uses real kernels; skipped without a Python that has jupyter_client and
-- ipykernel (set IPYNB_TEST_PYTHON to choose one).
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_kernel_endless_output.lua

local h = require('tests.helpers')
local procs = require('tests.kernel_procs')

print(string.rep('=', 60))
print('Running endless output tests')
print(string.rep('=', 60))

local ok, reason = procs.available()
if not ok then
  print('SKIP: ' .. reason)
  vim.cmd('qa!')
  return
end

-- Without the fix these tests would use up the memory of the machine
pcall(function()
  vim.system({ 'prlimit', '--data=800000000', '--pid', tostring(vim.fn.getpid()) }):wait()
end)

local messages = {}
vim.notify = function(msg) messages[#messages + 1] = msg end

-- Enough for these tests themselves too
local MAX_MB = 300

---Run a cell in a new notebook
---@return NotebookState
local function run(source)
  local path = vim.fn.tempname() .. '.ipynb'
  local cell = {
    cell_type = 'code', id = 'cell-1', metadata = vim.empty_dict(), execution_count = vim.NIL, outputs = {}, source = source,
  }
  vim.fn.writefile({
    vim.json.encode({ nbformat = 4, nbformat_minor = 5, metadata = vim.empty_dict(), cells = { cell } }),
  }, path)
  local state = h.open_notebook_path(path)
  vim.cmd('NotebookKernelStart ' .. procs.python)
  assert(vim.wait(30000, function() return state.kernel and state.kernel.connected end, 20), vim.inspect(messages))
  h.feedkeys('<C-CR>')
  return state
end

---Wait, but not longer than the memory lasts: this must never fill that of the machine
---@return boolean
local function wait(seconds, condition)
  local memory = 0
  local result = vim.wait(seconds * 1000, function()
    memory = vim.uv.resident_set_memory() / 1e6
    return memory > MAX_MB or condition()
  end, 20)
  if memory > MAX_MB then
    h.close_all_notebooks()
    error(('Neovim uses %d MB'):format(memory))
  end
  return result
end

---@return number
local function count_notices(state)
  return #vim.tbl_filter(function(output)
    return output.name == 'stderr' and output.text:find('^%[Too much output') ~= nil
  end, state.cells[1].outputs)
end

---@param outputs Output[]
---@return string
local function printed(outputs)
  return table.concat(vim.iter(outputs):map(function(output) return output.text or '' end):flatten():totable())
end

-- Python raises KeyboardInterrupt wherever it is, also while ipykernel sends output. In about 1 of 20
-- interrupts ipykernel then hangs, with any client. So these cells only note the signal, and end by themselves.
local ENDLESS = [[
import signal
interrupted = []
signal.signal(signal.SIGINT, lambda *_: interrupted.append(1))
i = 0
while not interrupted and i < limit: i += 1; %s
if interrupted: raise KeyboardInterrupt]]

---@param statement string
---@param limit string
---@return string source
local function endless(statement, limit)
  return ENDLESS:gsub('limit', limit):gsub('%%s', function() return statement end)
end

for name, statement in pairs({
  ['short lines'] = 'print("step")',
  ['long lines'] = 'print("x" * 300)',
  ['displays'] = 'display(1)',
}) do
  h.run_test('endless_' .. name:gsub(' ', '_') .. '_are_cut_and_can_be_interrupted', function()
    local state = run(endless(statement, '10 ** 12'))
    local cell = state.cells[1]
    assert(wait(20, function() return count_notices(state) > 0 end), 'The output should be cut')
    wait(2, function() end)

    vim.cmd('NotebookKernelInterrupt')
    assert(wait(5, function()
      return cell.execution_state == 'idle' and cell.outputs[#cell.outputs].ename == 'KeyboardInterrupt'
    end), 'The cell should end soon')
    h.assert_eq(count_notices(state), 1)
    h.close_all_notebooks()
  end)
end

h.run_test('a_lot_of_output_is_complete_in_the_cell_the_window_and_the_file', function()
  -- The first run is cut, and the second one, which waits for its end, must not be. The first
  -- one catches its error, or the kernel would skip the second.
  local state = run('first = "first" not in globals()\ntry:\n    '
    .. endless('print(i, "x" * 190)', '(10 ** 12 if first else 100000)'):gsub('\n', '\n    ') .. '\nexcept KeyboardInterrupt: pass')
  assert(wait(20, function() return count_notices(state) > 0 end), 'The output should be cut')
  h.feedkeys('<C-CR>')
  vim.cmd('NotebookKernelInterrupt')
  assert(wait(10, function() return state.cells[1].run == 2 end), 'The second run should start')
  assert(wait(60, function() return state.cells[1].execution_state == 'idle' end), 'The cell should end')
  vim.wait(0) -- the last output is added a moment later
  local lines = {}
  for i = 1, 100000 do lines[i] = i .. ' ' .. ('x'):rep(190) end
  local expected = table.concat(lines, '\n') .. '\n'
  h.assert_true(printed(state.cells[1].outputs) == expected, 'The cell should have all of it')

  vim.cmd('NotebookOutput')
  h.assert_true(vim.deep_equal(vim.api.nvim_buf_get_lines(0, 0, -1, false), lines), 'The output window should show all of it')
  vim.cmd('close')

  vim.cmd('silent write')
  local saved = vim.json.decode(table.concat(vim.fn.readfile(state.source_path), '\n')).cells[1].outputs
  h.assert_true(printed(saved) == expected, 'The file should have all of it')
end)

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

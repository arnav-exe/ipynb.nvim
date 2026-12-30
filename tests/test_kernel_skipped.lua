-- When a cell fails or is interrupted, the kernel skips the cells queued after it. They must not
-- look as if they ran. Uses real kernels; skipped without a Python that has jupyter_client and
-- ipykernel (set IPYNB_TEST_PYTHON to choose one).
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_kernel_skipped.lua

local h = require('tests.helpers')
local procs = require('tests.kernel_procs')

print(string.rep('=', 60))
print('Running skipped cell tests')
print(string.rep('=', 60))

local ok, reason = procs.available()
if not ok then
  print('SKIP: ' .. reason)
  vim.cmd('qa!')
  return
end

---Open a notebook whose cells all have a count and an output from an earlier session, and start its kernel.
---@param sources string[]
---@return NotebookState
local function open(sources)
  h.close_all_notebooks()
  local cells = {}
  for i, source in ipairs(sources) do
    cells[i] = {
      cell_type = 'code',
      id = 'cell-' .. i,
      metadata = vim.empty_dict(),
      execution_count = i,
      outputs = { { output_type = 'stream', name = 'stdout', text = { 'old\n' } } },
      source = source,
    }
  end
  local path = vim.fn.tempname() .. '.ipynb'
  vim.fn.writefile({
    vim.json.encode({ nbformat = 4, nbformat_minor = 5, metadata = vim.empty_dict(), cells = cells }),
  }, path)
  local state = h.open_notebook_path(path)
  vim.cmd('NotebookKernelStart ' .. procs.python)
  assert(vim.wait(30000, function()
    return state.kernel.connected
  end, 50), 'Kernel should connect')
  return state
end

local function wait_state(state, idx, expected)
  assert(vim.wait(20000, function()
    return state.cells[idx].execution_state == expected
  end, 10), ('Cell %d should become %s'):format(idx, expected))
end

local function goto_cell(state, idx)
  vim.api.nvim_win_set_cursor(0, { require('ipynb.cells').get_content_range(state, idx) + 1, 0 })
end

-- What a cell shows and what is saved: "[count] time" as drawn, with the digits of the time
-- replaced, then the saved count and the output.
local function shown(state)
  vim.wait(100) -- the header is drawn in the next turn of the event loop
  vim.cmd('silent write')
  local saved = vim.json.decode(table.concat(vim.fn.readfile(state.source_path), '\n')).cells
  local ns = vim.api.nvim_get_namespaces().notebook_visuals
  local result = {}
  for i, cell in ipairs(state.cells) do
    local start = require('ipynb.cells').get_content_range(state, i) - 1
    local header = ''
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(state.facade_buf, ns, { start, 0 }, { start, -1 }, { details = true })) do
      for _, chunk in ipairs(mark[4].virt_text or {}) do
        header = chunk[2] == 'IpynbExecCount' and chunk[1] or header
      end
    end
    local output = saved[i].outputs[1] or {}
    result[i] = table.concat({
      (header:gsub('%] [%d.]+ m?s$', '] time')),
      saved[i].execution_count == nil and 'missing' or tostring(saved[i].execution_count),
      output.ename or table.concat(vim.iter({ output.text or {} }):flatten():totable()):gsub('\n$', ''),
    }, '|')
    h.assert_eq(cell.execution_state, 'idle')
  end
  return result
end

local function assert_shown(state, expected)
  h.assert_eq(table.concat(shown(state), '  '), table.concat(expected, '  '))
end

local SKIPPED = '|vim.NIL|'
local FAIL = 'import time; time.sleep(0.3); 1 / 0'

h.run_test('cells_after_an_error_do_not_look_executed', function()
  local state = open({ 'print("a")', FAIL, 'print("b")', 'print("c")' })
  vim.cmd('NotebookExecuteAll')
  wait_state(state, 4, 'idle')
  assert_shown(state, { '[1] time|1|a', '[2] time|2|ZeroDivisionError', SKIPPED, SKIPPED })

  -- A skipped cell can be run later, and skipped again.
  goto_cell(state, 3)
  h.feedkeys('<C-CR>')
  wait_state(state, 3, 'idle')
  assert_shown(state, { '[1] time|1|a', '[2] time|2|ZeroDivisionError', '[3] time|3|b', SKIPPED })
  goto_cell(state, 2)
  vim.cmd('NotebookExecuteAllBelow')
  wait_state(state, 4, 'idle')
  assert_shown(state, { '[1] time|1|a', '[4] time|4|ZeroDivisionError', SKIPPED, SKIPPED })
end)

-- The cell ran once and failed, so its second run was skipped. That took no time, but the first did.
h.run_test('a_cell_queued_twice_does_not_show_the_time_of_the_skipped_run', function()
  local state = open({ 'import time; time.sleep(1)', FAIL })
  h.feedkeys('<C-CR>')
  goto_cell(state, 2)
  h.feedkeys('<C-CR>')
  h.feedkeys('<C-CR>')
  wait_state(state, 1, 'idle')
  assert(vim.wait(10000, function() return #state.cells[2].outputs > 0 end, 10), 'Cell 2 should fail')
  vim.wait(500) -- let the kernel skip the second run
  assert_shown(state, { '[1] time|1|', '[2]|2|ZeroDivisionError' })
end)

h.run_test('cells_queued_at_an_interrupt_or_restart_do_not_look_executed', function()
  local state = open({ 'import time; time.sleep(60)', 'print("b")' })
  vim.cmd('NotebookExecuteAll')
  wait_state(state, 1, 'busy')
  h.assert_eq(state.cells[2].execution_state, 'queued')
  vim.wait(300) -- let the kernel enter the sleep
  h.feedkeys('<C-c>')
  assert(vim.wait(10000, function() return #state.cells[1].outputs > 0 end, 20), 'Cell 1 should be interrupted')
  vim.wait(300)
  assert_shown(state, { '[1] time|1|KeyboardInterrupt', SKIPPED })

  vim.cmd('NotebookExecuteAll')
  assert(vim.wait(20000, function() return state.cells[1].execution_count ~= nil end, 10), 'Cell 1 should start')
  h.assert_eq(state.cells[2].execution_state, 'queued')
  vim.cmd('NotebookKernelRestart')
  wait_state(state, 1, 'idle')
  assert_shown(state, { SKIPPED, SKIPPED }) -- a restart clears every cell

  goto_cell(state, 2)
  h.feedkeys('<C-CR>')
  wait_state(state, 2, 'idle')
  assert_shown(state, { SKIPPED, '[1] time|1|b' })
end)

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

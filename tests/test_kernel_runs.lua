-- Output belongs to the run that printed it: when a cell is run again, converted, cut, cleared or
-- restored meanwhile, and when a thread or task prints after its cell has finished. Uses real kernels;
-- skipped without a Python that has jupyter_client and ipykernel (set IPYNB_TEST_PYTHON to choose one).
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_kernel_runs.lua

local h = require('tests.helpers')
local procs = require('tests.kernel_procs')
local cells_mod = require('ipynb.cells')

print(string.rep('=', 60))
print('Running tests of repeated runs and late output')
print(string.rep('=', 60))

local ok, reason = procs.available()
if not ok then
  print('SKIP: ' .. reason)
  vim.cmd('qa!')
  return
end

-- Cells wait until such a file exists. So they end when a test wants it, however slow the machine is.
local GATE = vim.fn.tempname() .. '.gate-'

local function open_gate(name)
  vim.fn.writefile({}, GATE .. name)
end

local function close_gates()
  for _, path in ipairs(vim.fn.glob(GATE .. '*', true, true)) do
    vim.fn.delete(path)
  end
end

---Wait for a gate that a cell opens
local function wait_gate(name)
  assert(vim.wait(20000, function() return vim.fn.filereadable(GATE .. name) == 1 end, 10), 'No cell opened ' .. name)
end

---@param sources string[]
---@param more table<number, table>|nil What some cells have besides
---@return NotebookState
local function open(sources, more)
  h.close_all_notebooks()
  close_gates()
  local cells = {}
  for i, source in ipairs(sources) do
    cells[i] = vim.tbl_extend('force', {
      cell_type = 'code', id = 'cell-' .. i, source = source, execution_count = vim.NIL, outputs = {},
      metadata = vim.empty_dict(),
    }, more and more[i] or {})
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

local function goto_cell(state, idx)
  vim.api.nvim_win_set_cursor(0, { cells_mod.get_content_range(state, idx) + 1, 0 })
end

local function press(state, idx, keys)
  goto_cell(state, idx)
  h.feedkeys(keys)
end

---@return string
local function text_of(output)
  return type(output.text) == 'table' and table.concat(output.text) or output.text -- a list if it is from a file
end

---What a cell shows as "state [count] outputs", for example "idle [2] start end"
local function shown(cell)
  local text = {}
  for _, output in ipairs(cell.outputs or {}) do
    text[#text + 1] = output.ename or text_of(output)
  end
  local count = type(cell.execution_count) == 'number' and cell.execution_count or ' '
  return vim.trim(('%s [%s] %s'):format(cell.execution_state or 'new', count, (table.concat(text, ' '):gsub('%s+', ' '))))
end

local function wait_shown(state, idx, expected)
  vim.wait(15000, function()
    return shown(state.cells[idx]) == expected
  end, 10)
  h.assert_eq(shown(state.cells[idx]), expected, 'Cell ' .. idx)
end

---The part of a cell's header with its state and count, without the time
local function header(state, idx)
  vim.wait(50) -- drawn in the next turn of the event loop
  local start = cells_mod.get_cell_range(state, idx)
  local ns = vim.api.nvim_get_namespaces().notebook_visuals
  local text = ''
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(state.facade_buf, ns, { start, 0 }, { start, -1 }, { details = true })) do
    for _, chunk in ipairs(mark[4].virt_text or {}) do
      if vim.list_contains({ 'IpynbExecuting', 'IpynbQueued', 'IpynbExecCount' }, chunk[2]) then
        text = text .. chunk[1]
      end
    end
  end
  return (text:gsub(' [%d.]+ m?s', ''))
end

-- Prints which run in this kernel it is, before and after it waits for the gate with that number
local SLOW = ([[
import os, time
n = globals().get("n", 0) + 1
print("start", n, flush=True)
while not os.path.exists("%s" + str(n)): time.sleep(0.01)
print("end", n)]]):format(GATE)

h.run_test('a_cell_run_again_while_running_shows_one_run_at_a_time', function()
  local state = open({ SLOW })
  press(state, 1, '<C-CR>')
  wait_shown(state, 1, 'busy [1] start 1')
  h.feedkeys('<C-CR>')
  h.feedkeys('<C-CR>')
  h.assert_eq(shown(state.cells[1]), 'busy [1] start 1', 'The first run should stay')
  h.assert_eq(header(state, 1), '[*][~][1]', 'The header should show that the cell runs again')
  open_gate(1)
  wait_shown(state, 1, 'busy [2] start 2')
  h.assert_true(state.kernel.pending_cells['cell-1'].started_ns ~= nil, 'The header should count the seconds')
  open_gate(2)
  wait_shown(state, 1, 'busy [3] start 3')
  h.assert_eq(header(state, 1), '[*][3]')
  open_gate(3)
  wait_shown(state, 1, 'idle [3] start 3 end 3')
  h.assert_eq(next(state.kernel.pending_cells), nil)
end)

h.run_test('a_cell_can_be_edited_moved_cut_and_restored_between_two_runs', function()
  local state = open({ SLOW, 'pass', 'pass' })
  press(state, 1, '<C-CR>')
  wait_shown(state, 1, 'busy [1] start 1')
  h.enter_cell(1)
  h.set_edit_content((SLOW:gsub('"start"', '"new"')))
  h.feedkeys('<C-CR>')
  h.exit_cell()
  press(state, 1, '<M-j>')
  h.assert_eq(shown(state.cells[2]), 'busy [1] start 1')
  open_gate(1)
  wait_shown(state, 2, 'busy [2] new 2')

  h.feedkeys('<C-CR>')
  press(state, 2, 'dd')
  h.feedkeys('p') -- a copy, which is another cell
  h.undo()
  h.undo()
  h.assert_eq(shown(state.cells[2]), 'busy [2] new 2')
  open_gate(2)
  wait_shown(state, 2, 'busy [3] new 3')
  open_gate(3)
  wait_shown(state, 2, 'idle [3] new 3 end 3')
  h.assert_eq(shown(state.cells[1]) .. '|' .. shown(state.cells[3]), 'new [ ]|new [ ]')
end)

---Run a cell again, and let the request reach the kernel. Nothing shows when a busy kernel has it.
local function run_again()
  h.feedkeys('<C-CR>')
  vim.wait(300)
end

h.run_test('the_error_of_the_first_run_stays_when_the_second_is_skipped', function()
  local state = open({ SLOW .. '\n1 / 0', SLOW, 'print("sleeps", flush=True); time.sleep(60)' })
  press(state, 1, '<C-CR>')
  wait_shown(state, 1, 'busy [1] start 1')
  run_again()
  open_gate(1)
  wait_shown(state, 1, 'idle [1] start 1 end 1 ZeroDivisionError')
  h.assert_eq(next(state.kernel.pending_cells), nil)

  press(state, 3, '<C-CR>')
  wait_shown(state, 3, 'busy [2] sleeps')
  run_again()
  h.feedkeys('<C-c>')
  wait_shown(state, 3, 'idle [2] sleeps KeyboardInterrupt')
  h.assert_eq(next(state.kernel.pending_cells), nil)

  press(state, 2, '<C-CR>')
  wait_shown(state, 2, 'busy [3] start 2')
  h.feedkeys('<C-CR>')
  close_gates()
  vim.cmd('NotebookKernelRestart')
  h.feedkeys('<C-CR>') -- for the new kernel
  assert(vim.wait(20000, function() return #state.kernel.restarts == 0 end, 5), 'The kernel should restart')
  h.assert_true(state.cells[2].execution_state ~= 'idle', 'It should wait for the new kernel')
  wait_shown(state, 2, 'busy [1] start 1')
  open_gate(1)
  wait_shown(state, 2, 'idle [1] start 1 end 1')
end)

h.run_test('a_running_cell_that_is_converted_has_no_output_and_no_mark', function()
  local state = open({
    ('import os, time; i = 0\nwhile not os.path.exists("%send"): print(i, flush=True); i += 1; time.sleep(0.05)'):format(GATE),
    'pass',
  })
  for _, back in ipairs({ '\\ky', 'u' }) do
    close_gates()
    press(state, 1, '<C-CR>')
    assert(vim.wait(15000, function() return #state.cells[1].outputs > 0 end, 10), 'The cell should print')
    h.feedkeys('\\km')
    vim.wait(300)
    h.assert_eq(state.cells[1].type .. ' ' .. shown(state.cells[1]), 'markdown new [ ]')
    h.assert_eq(header(state, 1), '')
    if back == '\\ky' then
      h.feedkeys(back)
      vim.wait(200)
      h.assert_eq(shown(state.cells[1]), 'new [ ]', 'It should be like a new cell, although the kernel goes on')
    end
    h.assert_true(require('ipynb.kernel').is_busy(state), 'The kernel should go on')
    open_gate('end')
    assert(vim.wait(15000, function() return next(state.kernel.pending_cells) == nil end, 10), 'The run should end')
    if back == 'u' then
      h.undo()
      h.assert_true(shown(state.cells[1]):find('^new %[2%] 0') ~= nil, 'Undo should bring back the output: ' .. shown(state.cells[1]))
    end
    h.assert_true(not header(state, 1):find('*', 1, true), 'No cell should look as if it were running')
  end
end)

-- Print "late 1", "late 2" and "late 3" after the cell has finished, each when the gate with that
-- number is open, and then open the gate "printed 1" and so on
local THREAD = ([[
import os, threading, time
def late():
    for i in "123":
        while not os.path.exists("%s" + i): time.sleep(0.01)
        print("late", i, flush=True)
        open("%s" + "printed " + i, "w").close()
threading.Thread(target=late).start()
print("started")]]):gsub('%%s', GATE)
local TASK = THREAD:gsub('threading, time', 'asyncio'):gsub('\ndef', '\nasync def'):gsub('time%.sleep', 'await asyncio.sleep')
  :gsub('threading.Thread%(target=late%).start%(%)', 'task = asyncio.create_task(late())')
local function print_late()
  for i = 1, 3 do open_gate(i) end
end

h.run_test('output_of_threads_and_tasks_arrives_after_the_cell_has_finished', function()
  local state = open({ THREAD, TASK, ([[
print("other", flush=True)
while not os.path.exists("%send"): await asyncio.sleep(0.01)]]):format(GATE) })
  press(state, 1, '<C-CR>')
  wait_shown(state, 1, 'idle [1] started')
  vim.cmd('silent write')
  vim.cmd('silent edit!') -- does not cut off the thread
  h.assert_false(vim.bo[state.facade_buf].modified)
  -- The kernel takes an inspection for the request that the thread belongs to
  local inspected
  require('ipynb.kernel').inspect(state, 'print', nil, function() inspected = true end)
  assert(vim.wait(15000, function() return inspected end, 10), 'The kernel should answer')
  print_late()
  wait_shown(state, 1, 'new [1] started late 1 late 2 late 3')
  h.assert_true(vim.bo[state.facade_buf].modified, 'Output that is not in the file should count as unsaved')

  close_gates()
  press(state, 2, '<C-CR>')
  wait_shown(state, 2, 'idle [2] started')
  vim.cmd('silent edit!') -- also if the output is not in the file
  press(state, 3, '<C-CR>')
  wait_shown(state, 3, 'busy [3] other')
  print_late()
  wait_shown(state, 2, 'new [2] started late 1 late 2 late 3')
  open_gate('end')
  wait_shown(state, 3, 'idle [3] other')
end)

h.run_test('late_output_does_not_come_back_to_a_changed_cell', function()
  local state = open({ TASK, 'pass' })
  local function start()
    close_gates()
    h.assert_eq(state.cells[1].type, 'code')
    press(state, 1, '<C-CR>')
    assert(vim.wait(15000, function() return shown(state.cells[1]):find('^idle %[%d+%] started$') end, 10))
  end
  local function assert_shown(expected, message)
    wait_gate('printed 3')
    vim.wait(200) -- on its way to Neovim
    h.assert_eq(shown(state.cells[1]):gsub('%d+', 'N'), expected, message)
  end
  local function run(keys, expected)
    start()
    vim.cmd('silent write')
    h.feedkeys(keys)
    local modified = vim.bo[state.facade_buf].modified
    print_late()
    assert_shown(expected, keys)
    h.assert_eq(vim.bo[state.facade_buf].modified, modified, 'Lost output should not change the notebook: ' .. keys)
  end
  run('\\kc', 'idle [N]')
  run('\\km\\ky', 'new [ ]')
  run('dd', 'new [ ]')
  h.undo()
  h.assert_eq(shown(state.cells[1]):gsub('%d+', 'N'), 'new [N] started')

  -- With a gap, the output would look complete, but not be.
  start()
  h.feedkeys('dd')
  open_gate(1)
  wait_gate('printed 1')
  vim.wait(200)
  h.undo()
  print_late()
  assert_shown('new [N] started', 'After a gap')

  -- Neovim gets the output of both runs at once: the new one lets the old one print, then prints itself.
  start()
  h.enter_cell(1)
  h.set_edit_content(([[
while not os.path.exists("%s" + "go"): await asyncio.sleep(0.01)
for i in "123": open("%s" + i, "w").close()
while not os.path.exists("%s" + "printed 3"): await asyncio.sleep(0.01)
print("second", flush=True)
open("%s" + "second", "w").close()]]):gsub('%%s', GATE))
  h.feedkeys('<C-CR>')
  open_gate('go')
  for _ = 1, 1000 do -- not vim.wait(), which takes what has arrived
    if vim.fn.filereadable(GATE .. 'second') == 1 then break end
    vim.uv.sleep(20)
  end
  vim.uv.sleep(200)
  h.exit_cell()
  assert(vim.wait(15000, function() return state.cells[1].execution_state == 'idle' end, 10), 'The cell should end')
  assert_shown('idle [N] second', 'After another run')
end)

---Change the text of a cell, without saving
local function edit(idx, text)
  h.enter_cell(idx)
  h.set_edit_content(text)
  h.exit_cell()
end

-- Reload while cell 1 runs or waits. The file always has its old output.
local WAIT = 'import os, time\nwhile not os.path.exists("%s%s"): time.sleep(0.01)'
local OTHER = WAIT:format(GATE, 'other')
local OLD = 'print("old 1", flush=True)\n' .. WAIT:format(GATE, 'end') .. '\nprint("old 2")'
local NEW = OLD:gsub('"old', '"new') -- with the quotes, because the path of the gate can contain the word too
local SAVED = 'old 1 old 2'

---Start another kernel, which needs much longer than the few keys after this
local function start_again()
  vim.cmd('NotebookKernelShutdown')
  vim.cmd('NotebookKernelStart ' .. procs.python)
end

for _, case in ipairs({
  { name = 'changed_text', act = function(state)
    edit(1, NEW)
    press(state, 1, '<C-CR>')
    wait_shown(state, 1, 'busy [1] new 1')
  end, dropped = true, shown = 'new [9] ' .. SAVED },
  { name = 'same_text', act = function(state)
    press(state, 1, '<C-CR>')
    wait_shown(state, 1, 'busy [1] old 1')
  end, at_once = 'busy [1] old 1', unsaved = true, shown = 'idle [1] ' .. SAVED },
  { name = 'text_changed_and_saved_after_the_key', act = function(state)
    press(state, 1, '<C-CR>')
    wait_shown(state, 1, 'busy [1] old 1')
    edit(1, NEW)
    vim.cmd('silent write')
  end, at_once = 'busy [1] old 1', shown = 'idle [1] ' .. SAVED },
  { name = 'text_changed_after_the_key', act = function(state)
    press(state, 1, '<C-CR>')
    wait_shown(state, 1, 'busy [1] old 1')
    edit(1, NEW)
  end, at_once = 'busy [1] old 1', unsaved = true, shown = 'idle [1] ' .. SAVED },
  { name = 'text_changed_between_two_runs', act = function(state)
    press(state, 1, '<C-CR>')
    wait_shown(state, 1, 'busy [1] old 1')
    edit(1, NEW)
    press(state, 1, '<C-CR>')
  end, at_once = 'busy [1] old 1', unsaved = true, dropped = true, shown = 'idle [1] ' .. SAVED },
  { name = 'text_changed_and_the_first_run_has_ended', act = function(state)
    press(state, 1, '<C-CR>')
    press(state, 2, '<C-CR>')
    edit(1, NEW)
    press(state, 1, '<C-CR>')
    open_gate('end')
    wait_shown(state, 1, 'queued [1] ' .. SAVED)
  end, unsaved = true, dropped = true, shown = 'new [1] ' .. SAVED },
  { name = 'text_changed_and_the_first_run_was_ended_by_a_restart', act = function(state)
    press(state, 1, '<C-CR>')
    wait_shown(state, 1, 'busy [1] old 1')
    vim.cmd('NotebookKernelRestart')
    press(state, 2, '<C-CR>')
    edit(1, NEW)
    press(state, 1, '<C-CR>')
    wait_shown(state, 2, 'busy [1]')
  end, unsaved = true, dropped = true, shown = 'new [ ]' },
  { name = 'text_changed_back_between_two_runs', act = function(state)
    edit(1, NEW)
    press(state, 1, '<C-CR>')
    wait_shown(state, 1, 'busy [1] new 1')
    edit(1, OLD)
    press(state, 1, '<C-CR>')
    edit(1, NEW)
  end, at_once = 'queued [9] ' .. SAVED, dropped = true, shown = 'idle [2] ' .. SAVED },
  { name = 'changed_type', file = { 'markdown', 'code' }, act = function(state)
    press(state, 1, '<C-CR>')
    wait_shown(state, 1, 'busy [1] old 1')
  end, dropped = true, shown = 'new [ ]' },
  { name = 'missing_cell', file = { false, 'code' }, act = function(state)
    press(state, 1, '<C-CR>')
    wait_shown(state, 1, 'busy [1] old 1')
  end, dropped = true, shown = 'new [ ]' },
  { name = 'waiting_cell_with_changed_text', act = function(state)
    press(state, 2, '<C-CR>')
    edit(1, NEW)
    press(state, 1, '<C-CR>')
    h.assert_eq(shown(state.cells[1]), 'queued [ ]')
  end, unsaved = true, dropped = true, shown = 'new [9] ' .. SAVED },
  { name = 'waiting_cell_with_the_same_text', act = function(state)
    press(state, 2, '<C-CR>')
    press(state, 1, '<C-CR>')
    h.assert_eq(shown(state.cells[1]), 'queued [ ]')
  end, at_once = 'queued [ ]', unsaved = true, shown = 'idle [2] ' .. SAVED },
  { name = 'cell_waiting_for_the_kernel_with_changed_text', act = function(state)
    edit(1, NEW)
    start_again()
    press(state, 1, '<C-CR>')
    h.assert_eq(shown(state.cells[1]), 'queued [9] ' .. SAVED)
  end, dropped = true, shown = 'new [9] ' .. SAVED },
  { name = 'cut_cell_waiting_for_the_kernel', act = function(state)
    edit(1, NEW)
    start_again()
    press(state, 1, '<C-CR>')
    press(state, 1, 'dd')
    h.assert_eq(#state.cells, 1)
  end, shown = 'new [9] ' .. SAVED },
  { name = 'converted_cell_waiting_for_the_kernel', act = function(state)
    edit(1, NEW)
    start_again()
    press(state, 1, '<C-CR>')
    press(state, 1, '\\km')
    h.assert_eq(state.cells[1].type, 'markdown')
  end, shown = 'new [9] ' .. SAVED },
  { name = 'cell_waiting_twice_with_changed_text', act = function(state)
    press(state, 2, '<C-CR>')
    press(state, 1, '<C-CR>')
    edit(1, NEW)
    press(state, 1, '<C-CR>')
    h.assert_eq(shown(state.cells[1]), 'queued [ ]')
  end, at_once = 'queued [ ]', unsaved = true, dropped = true, shown = 'idle [2] ' .. SAVED },
}) do
  h.run_test('reload_during_a_run_' .. case.name, function()
    local state = open({ OLD, OTHER }, {
      { execution_count = 9, outputs = { { output_type = 'stream', name = 'stdout', text = 'old 1\nold 2\n' } } },
    })
    case.act(state)
    if case.file then
      local notebook = vim.json.decode(table.concat(vim.fn.readfile(state.source_path), '\n'))
      for i = 2, 1, -1 do
        if not case.file[i] then
          table.remove(notebook.cells, i)
        elseif case.file[i] == 'markdown' then
          notebook.cells[i] = { cell_type = 'markdown', id = notebook.cells[i].id, source = OLD, metadata = vim.empty_dict() }
        end
      end
      vim.fn.writefile({ vim.json.encode(notebook) }, state.source_path)
    end

    local notify, messages = vim.notify, {}
    vim.notify = function(text) messages[#messages + 1] = text:match('^Dropped the output') end
    vim.cmd('silent edit!')
    vim.notify = notify
    h.assert_eq(shown(state.cells[1]), case.at_once or case.shown, 'Right after the reload')
    h.assert_eq(#messages, case.dropped and 1 or 0, 'Messages')
    h.assert_eq(vim.bo[state.facade_buf].modified, case.unsaved or false, 'Output that is not in the file is unsaved')

    open_gate('end')
    open_gate('other')
    assert(vim.wait(20000, function()
      h.assert_true(not shown(state.cells[1]):find('new %d'), 'Not even for a moment: ' .. shown(state.cells[1]))
      return state.kernel.connected and not state.kernel.starting and state.kernel.execution_state == 'idle'
        and next(state.kernel.pending_cells) == nil
    end, 10), 'The kernel should finish')
    vim.wait(700) -- also for a dropped run that starts only now
    h.assert_eq(shown(state.cells[1]), case.shown, 'After the run')
    for i in ipairs(state.cells) do
      h.assert_true(not header(state, i):find('[*~]'), 'No cell should look as if it were running')
    end
    vim.cmd('silent write')
    local saved = vim.json.decode(table.concat(vim.fn.readfile(state.source_path), '\n')).cells[1]
    h.assert_eq(vim.trim((table.concat(vim.iter(saved.outputs or {}):map(function(output)
      return table.concat(vim.iter({ output.text }):flatten():totable())
    end):totable()):gsub('%s+', ' '))), case.shown:match('old.*') or '', 'In the file')
  end)
end

h.run_test('cells_after_an_expected_error_run', function()
  local state = open({ '1 / 0', 'print("a"); 1 / 0', 'print("b")' }, {
    { metadata = { tags = { 'raises-exception' } } }, { metadata = { tags = { 'other' } } },
  })
  vim.cmd('NotebookExecuteAll')
  wait_shown(state, 2, 'idle [2] a ZeroDivisionError')
  wait_shown(state, 3, 'idle [ ]')
  h.assert_eq(shown(state.cells[1]), 'idle [1] ZeroDivisionError')
end)

-- Every line names the text that was run, the run and its place in it, also those of a task that goes
-- on after the cell. So wherever a line ends up, it says whether it belongs there. It is printed as
-- one string, because the kernel can send what it has between two of them.
local function printing(name)
  return ([[
# %s
import asyncio, time
runs = globals().get("runs", {}); runs["%s"] = r = runs.get("%s", 0) + 1
async def late(r):
    for i in range(10, 13): await asyncio.sleep(0.03); print(f"%s {r} {i}", flush=True)
for i in range(6): print(f"%s {r} {i}", flush=True); time.sleep(0.02)
task = asyncio.create_task(late(r))]]):gsub('%%s', name)
end

---@param state NotebookState
---@param fail fun(text: string)
local function check_outputs(state, fail)
  local outputs_ns = vim.api.nvim_get_namespaces().notebook_outputs
  for idx, cell in ipairs(state.cells) do
    local name, run, last = cell.source:match('^# (%a)'), nil, -1 -- edits only change the digits after it
    for _, output in ipairs(cell.outputs or {}) do
      if output.name == 'stdout' then -- the kernel itself can warn on stderr when a cell is interrupted
        for line in text_of(output):gmatch('[^\n]+') do
          local by, r, i = line:match('^(%a)(%d+ %d+) (%d+)$')
          if line == 'KeyboardInterrupt' then
            by, r, i = name, run or '', last + 1 -- IPython prints this if an interrupt comes just after the cell
          end
          if cell.type ~= 'code' or by ~= name or (run and r ~= run) or tonumber(i) <= last then
            fail(('Cell %d (%s, %s) shows a line that is not its own: %s\n%s'):format(idx, name, cell.type, line, shown(cell)))
          end
          run, last = r, tonumber(i)
        end
      end
    end
    if cell.type ~= 'code' and cell.execution_state then
      fail(('Cell %d is %s, but %s'):format(idx, cell.type, cell.execution_state))
    end
    -- Where it is drawn
    if cell.output_extmark and #(cell.outputs or {}) > 0 then
      local mark = vim.api.nvim_buf_get_extmark_by_id(state.facade_buf, outputs_ns, cell.output_extmark, {})
      local _, end_line = cells_mod.get_cell_range(state, idx)
      if mark[1] ~= end_line then
        fail(('The output of cell %d is in line %s, not %d'):format(idx, mark[1], end_line))
      end
    end
  end
end

-- Repeat a failure with IPYNB_TEST_SEED, or search longer with IPYNB_TEST_STEPS
h.run_test('random_changes_never_move_output_or_leave_a_running_mark', function()
  local seed = tonumber(vim.env.IPYNB_TEST_SEED) or vim.uv.hrtime() % 100000
  local steps = tonumber(vim.env.IPYNB_TEST_STEPS) or 100
  math.randomseed(seed)
  local fails = '\n1 / 0'
  local state = open({ printing('A0'), printing('B0'), printing('C0'), printing('D0') .. fails })
  press(state, 4, 'dd') -- or the first paste would bring a cell of another test
  h.undo()
  local log = {}
  local function fail(text)
    error(('%s\nSeed %d, after %s'):format(text, seed, table.concat(log, ' ', math.max(1, #log - 25))), 0)
  end
  local keys = {}
  for key, weight in pairs({
    ['<C-CR>'] = 12, ['<C-CR><C-CR>'] = 5, u = 8, ['<C-r>'] = 3, dd = 4, p = 3, P = 2, ['\\km'] = 3, ['\\ky'] = 5,
    ['<M-j>'] = 3, ['<M-k>'] = 3, ['\\kc'] = 2, ['<C-c>'] = 2, ['\\k0'] = 1, [':silent write<CR>'] = 1, [':silent edit!<CR>'] = 2, edit = 4,
  }) do
    for _ = 1, weight do keys[#keys + 1] = key end
  end
  table.sort(keys) -- pairs() has no fixed order

  for step = 1, steps do
    local key = keys[math.random(#keys)]
    local idx = math.random(#state.cells)
    if not (key == 'dd' and #state.cells < 3 or key:lower() == 'p' and #state.cells > 7) then
      log[#log + 1] = idx .. key
      if key == 'edit' then
        local name = state.cells[idx].source:match('^# (%a)')
        edit(idx, printing(name .. step) .. (name == 'D' and fails or ''))
      else
        press(state, idx, key)
      end
      check_outputs(state, fail)
      vim.wait(math.random(0, 3) * 40)
      check_outputs(state, fail)
    end
    if step % 50 == 0 or step == steps then
      local marked
      vim.wait(20000, function()
        marked = next(state.kernel.pending_cells) and 'pending: ' .. vim.inspect(state.kernel.pending_cells)
        for i, cell in ipairs(state.cells) do
          if (cell.execution_state or 'idle') ~= 'idle' then
            marked = ('cell %d: %s'):format(i, shown(cell))
          end
        end
        return not marked
      end, 10)
      if marked then
        fail('Something looks as if it were running for ever: ' .. marked)
      end
      vim.wait(300) -- late output
      check_outputs(state, fail)
      for i, cell in ipairs(state.cells) do
        if (cell.execution_state or 'idle') ~= 'idle' or header(state, i):find('[*~]') then
          fail(('Cell %d looks as if it were running: %s %s'):format(i, shown(cell), header(state, i)))
        end
      end
    end
  end
end)

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

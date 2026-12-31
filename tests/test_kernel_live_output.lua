-- clear_output(), display(...).update() and the layout of saved outputs, with real kernels.
-- Skipped without a Python that has jupyter_client and ipykernel (set IPYNB_TEST_PYTHON to choose one).
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_kernel_live_output.lua

local h = require('tests.helpers')
local procs = require('tests.kernel_procs')

print(string.rep('=', 60))
print('Running live output tests with real kernels')
print(string.rep('=', 60))

local ok, reason = procs.available()
if not ok then
  print('SKIP: ' .. reason)
  vim.cmd('qa!')
  return
end

local IMPORTS = 'import os, threading, time\nfrom IPython.display import clear_output, display, HTML\n'
-- Cells wait until this file exists, so they go on when a test wants it
local GATE = vim.fn.tempname()
local WAIT = ('while not os.path.exists("%s"): time.sleep(0.01)\n'):format(GATE)

---@param sources string[]
---@return NotebookState
local function open(sources)
  h.close_all_notebooks()
  vim.fn.delete(GATE)
  local cells = {}
  for i, source in ipairs(sources) do
    cells[i] = { type = 'code', id = 'cell-' .. i, source = IMPORTS .. source, metadata = {} }
  end
  local path = vim.fn.tempname() .. '.ipynb'
  require('ipynb.io').write_ipynb(path, cells)
  local state = h.open_notebook_path(path)
  vim.cmd('NotebookKernelStart ' .. procs.python)
  assert(vim.wait(30000, function() return state.kernel.connected end, 20), 'Kernel should connect')
  return state
end

---What the cells hold, joined by " | "
local function held(state)
  return table.concat(vim.tbl_map(function(cell)
    return vim.trim(table.concat(vim.tbl_map(function(output)
      local text = output.ename or output.text or output.data['text/plain']
      return (table.concat(vim.iter({ text }):flatten():totable()):gsub('%s+', ' '))
    end, cell.outputs or {})))
  end, state.cells), ' | ')
end

local function wait_held(state, expected, message)
  vim.wait(15000, function() return held(state) == expected end, 10)
  h.assert_eq(held(state), expected, message)
end

local function wait_idle(state)
  assert(vim.wait(20000, function()
    return next(state.kernel.pending_cells) == nil and state.kernel.execution_state == 'idle'
  end, 10), 'The cells should end')
  h.wait_until_settled() -- the last output is added and drawn a moment later
end

h.run_test('cells_show_the_last_state_of_a_live_output', function()
  local state = open({
    'for i in range(3):\n    clear_output(wait=True); print("frame", i)',
    'print("gone"); clear_output()',
    'print("stays"); clear_output(wait=True)',
    'clear_output(wait=True); print("gone"); clear_output(wait=True); 1 / 0',
    'h = display("v0", display_id=True); h.update("v1"); h.update("v2")',
    'far = display("v0", display_id=True); _ = display("same", display_id=far.display_id)',
    'far.update("from cell 7")',
  })
  vim.cmd('NotebookExecuteAll')
  -- The error of cell 4 would stop the others
  wait_idle(state)
  vim.api.nvim_win_set_cursor(0, { require('ipynb.cells').get_content_range(state, 5) + 1, 0 })
  vim.cmd('NotebookExecuteAllBelow')
  wait_idle(state)
  wait_held(state, "frame 2 |  | stays | ZeroDivisionError | 'v2' | 'from cell 7''from cell 7' | ")
end)

h.run_test('live_output_follows_its_cell', function()
  local state = open({
    'h = display("start", display_id=True)\n' .. WAIT .. 'h.update("end")',
    'print("start")\n' .. WAIT .. 'clear_output(wait=True); print("end")',
    'print("C")',
  })
  vim.cmd('NotebookExecuteAll')
  wait_held(state, "'start' |  | ")
  h.feedkeys('gg<M-j>')
  h.assert_eq(state.cells[2].id, 'cell-1')
  h.feedkeys('Gddgg')
  h.assert_eq(#state.cells, 2)
  h.feedkeys('u')
  vim.fn.writefile({}, GATE)
  wait_idle(state)
  wait_held(state, "end | 'end' | C")
  local ns = vim.api.nvim_create_namespace('notebook_outputs')
  for i, cell in ipairs(state.cells) do
    local _, last = require('ipynb.cells').get_cell_range(state, i)
    h.assert_eq(vim.api.nvim_buf_get_extmark_by_id(state.facade_buf, ns, cell.output_extmark, {})[1], last)
  end
end)

h.run_test('a_thread_can_go_on_with_live_output_after_its_cell', function()
  local state = open({
    'def late():\n    ' .. WAIT:gsub('\n$', '') .. '\n    for i in range(5):\n        clear_output(wait=True); print("late", i, flush=True)\n'
      .. 'threading.Thread(target=late).start(); print("started")',
    'print("B")',
  })
  -- The kernel takes what a thread prints for output of the cell that ran last
  h.feedkeys('G<C-CR>gg<C-CR>')
  wait_held(state, 'started | B')
  wait_idle(state)
  vim.fn.writefile({}, GATE)
  wait_held(state, 'late 4 | B')
end)

h.run_test('outputs_are_saved_as_jupyter_writes_them', function()
  local state = open({
    'for i in range(4): print("line", i)',
    'print("no line end\\r\\nform feed \\f, é\\u2028", end="")\nos.write(2, b"")\nimport sys; print("error", file=sys.stderr); print("more")',
    'HTML("<table>\\n<tr><td>1</td></tr>\\n</table>")',
    'display({"application/json": {"id": 2**53 + 1, "ns": 1767121200123456789, "f": 1.0, "lines": "a\\nb"},'
      .. ' "image/svg+xml": "<svg>\\n</svg>", "application/javascript": "a\\nb", "image/png": "QUJD\\n", "text/plain": ""}, raw=True)',
    'print(("x" * 99 + "\\n") * 60000)', -- more than is kept in one part
    '1 / 0',
  })
  vim.cmd('NotebookExecuteAll')
  wait_idle(state)
  h.assert_true(#state.cells[5].outputs > 1, 'The text should be kept in parts')
  vim.cmd('silent write')
  local result = vim.system({ procs.python, '-c', [==[
import nbformat, sys
text = open(sys.argv[1], encoding='utf-8', newline='').read()
notebook = nbformat.reads(text, as_version=4)
nbformat.validate(notebook)
assert len(notebook.cells[4].outputs) == 1
assert notebook.cells[3].outputs[0].data['application/json'] == {'id': 2**53 + 1, 'ns': 1767121200123456789, 'f': 1.0, 'lines': 'a\nb'}
notebook = nbformat.writes(notebook) + '\n'
lines, expected = text.split('\n'), notebook.split('\n')
different = [pair for pair in zip(lines, expected) if pair[0] != pair[1]][:3]
assert not different and len(lines) == len(expected), different]==], state.source_path }, { text = true }):wait()
  h.assert_eq(result.code, 0, result.stderr)
end)

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

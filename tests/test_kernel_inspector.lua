-- The variable inspector: what a real kernel says about a name has to reach the popups.
-- Uses real kernels; skipped without a Python that has jupyter_client and
-- ipykernel (set IPYNB_TEST_PYTHON to choose one).
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_kernel_inspector.lua

local h = require('tests.helpers')
local procs = require('tests.kernel_procs')

print(string.rep('=', 60))
print('Running kernel inspector tests')
print(string.rep('=', 60))

local ok, reason = procs.available()
if not ok then
  print('SKIP: ' .. reason)
  vim.cmd('qa!')
  return
end

local DEFINITIONS = {
  'x = 5',
  'def area(r):',
  '    "Area of a circle."',
  '    return r * 2',
  'class Shape:',
  '    "A shape."',
  'two_lines = type("Two\\nLines", (), {"__str__": lambda self: "odd"})()',
}
local NAMES = { 'x', 'area', 'print', 'Shape', 'two_lines' }

-- Neovim comes without a treesitter parser for Python, so find the names without one.
local inspector = require('ipynb.inspector')
local cells_mod = require('ipynb.cells')
inspector.get_identifier_at_cursor = function(state)
  return vim.fn.expand('<cword>'), cells_mod.get_cell_at_line(state, vim.fn.line('.') - 1)
end

---Open a notebook that defines names in cell 1 and uses one per line in cell 2, start its kernel,
---run cell 1, and put the cursor on the first line of cell 2.
---@param definitions string[]|nil
---@param names string[]|nil
---@return integer first_row 1-indexed
---@return NotebookState state
local function open_and_run(definitions, names)
  names = names or NAMES
  inspector.get_cell_identifiers = function() return names end
  local cells = {}
  for i, source in ipairs({ definitions or DEFINITIONS, names }) do
    cells[i] = {
      cell_type = 'code',
      id = 'cell-' .. i,
      metadata = vim.empty_dict(),
      execution_count = vim.NIL,
      outputs = {},
      source = table.concat(source, '\n'),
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
  h.feedkeys('<S-CR>')
  assert(vim.wait(10000, function()
    return type(state.cells[1].execution_count) == 'number' and state.cells[1].execution_state == 'idle'
  end, 50), 'Cell 1 should run')

  local first_row = cells_mod.get_content_range(state, 2) + 1
  vim.api.nvim_win_set_cursor(0, { first_row, 0 })
  return first_row, state
end

---Wait for a popup and return its title and text.
---@param is_popup fun(win: integer): boolean
---@param what string
---@return string title, string text
local function wait_popup(is_popup, what)
  local title, text
  assert(vim.wait(5000, function()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local config = vim.api.nvim_win_get_config(win)
      if config.relative ~= '' and config.title and is_popup(win) then
        title = vim.trim(config.title[1][1])
        text = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false), '\n')
        return true
      end
    end
  end, 20), 'No popup for ' .. what)
  return title, text
end

---Rest the cursor on a line of cell 2, with automatic hover on.
---@return string title, string text
local function rest_on(row, name)
  if not inspector.is_auto_hover_enabled() then
    h.feedkeys('<leader>kH')
  end
  vim.api.nvim_win_set_cursor(0, { row, 0 })
  -- Neither event comes by itself without a UI.
  vim.api.nvim_exec_autocmds('CursorMoved', { buffer = 0 })
  vim.api.nvim_exec_autocmds('CursorHold', { buffer = 0 })
  return wait_popup(function(win)
    return not vim.api.nvim_win_get_config(win).focusable
  end, name)
end

---Press a key that opens a popup and moves the cursor into it.
---@return string title, string text
local function press(key)
  local before = vim.api.nvim_get_current_win()
  h.feedkeys(key)
  return wait_popup(function(win)
    return win ~= before and win == vim.api.nvim_get_current_win()
  end, key)
end

h.run_test('auto_hover_shows_the_docstring_of_names_without_a_value', function()
  local row = open_and_run()
  local expected = { x = '5', area = 'Area of a circle.', print = 'Prints the values', Shape = 'A shape.' }
  for i, name in ipairs({ 'x', 'area', 'print', 'Shape' }) do
    local _, text = rest_on(row + i - 1, name)
    h.assert_true(text:find(expected[name], 1, true) ~= nil, name .. ' shows: ' .. text)
  end
end)

h.run_test('inspector_shows_types', function()
  local row = open_and_run()
  local _, list = press('<leader>kv')
  h.assert_eq(list, table.concat({
    'Shape: type = ...',
    'area: function = ...',
    'print: builtin_function_or_method = ...',
    'two_lines: Two = odd',
    'x: int = 5',
  }, '\n'))
  h.assert_eq(press('K'), 'Shape: type', 'Popup of a listed variable')
  h.feedkeys('q')
  h.feedkeys('q')

  h.assert_eq(press('<leader>kh'), 'x: int', 'Popup of the variable at the cursor')
  h.feedkeys('q')

  h.assert_eq(rest_on(row, 'x'), 'x: int', 'Automatic hover')
end)

---Open a notebook with a name `slow`, which the kernel can only show when a file exists.
---@param run fun(row: integer, state: NotebookState, go: string, messages: string[], wait_asked: fun()) wait_asked waits until the kernel tries to show `slow`
local function with_slow_name(run)
  local asked, go = vim.fn.tempname(), vim.fn.tempname()
  local row, state = open_and_run({
    'import os, time',
    'class Slow:',
    '    def __repr__(self):',
    ('        open(%q, "w").close()'):format(asked),
    ('        while not os.path.exists(%q): time.sleep(0.05)'):format(go),
    '        return "slow value"',
    'slow, x, y = Slow(), 5, 6',
  }, { 'slow', 'x', 'y' })
  local notify, messages = vim.notify, {}
  vim.notify = function(msg) messages[#messages + 1] = msg end
  local passed, err = pcall(run, row, state, go, messages, function()
    assert(vim.wait(10000, function() return vim.fn.filereadable(asked) == 1 end, 20), 'The kernel should inspect the name')
    vim.fn.delete(asked)
    vim.wait(200) -- what the kernel says about its state arrives
  end)
  vim.notify = notify
  vim.fn.writefile({}, go)
  assert(passed, err)
end

---Titles of the popups about a name, in alphabetical order
local function popups()
  local titles = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local config = vim.api.nvim_win_get_config(win)
    titles[#titles + 1] = config.relative ~= '' and config.title and vim.trim(config.title[1][1]):match('^%w+: .*') or nil
  end
  table.sort(titles)
  return table.concat(titles, ', ')
end

h.run_test('the_newest_inspection_waits_for_a_slow_one', function()
  with_slow_name(function(row, _, go, messages, wait_asked)
    h.feedkeys('<leader>kh')
    wait_asked()
    for i = 1, 2 do
      vim.api.nvim_win_set_cursor(0, { row + i, 0 })
      h.feedkeys('<leader>kh')
    end
    vim.wait(300)
    h.assert_eq(popups(), '')
    vim.fn.writefile({}, go)
    vim.wait(5000, function() return popups() == 'slow: Slow, y: int' end, 20)
    vim.wait(300)
    h.assert_eq(popups(), 'slow: Slow, y: int')
    h.assert_eq(#messages, 0, vim.inspect(messages))
  end)
end)

h.run_test('an_interrupt_ends_an_inspection_and_the_one_that_waits', function()
  with_slow_name(function(row, state, _, messages, wait_asked)
    for _, key in ipairs({ '<leader>kh', '<leader>kv' }) do
      for _ = 1, 5 do
        h.feedkeys(key)
      end
      wait_asked()
      local start = vim.uv.hrtime()
      h.feedkeys('<C-c>')
      assert(vim.wait(10000, function() return state.kernel.execution_state == 'idle' end, 5), 'The kernel should be free')
      local seconds = (vim.uv.hrtime() - start) / 1e9
      h.assert_true(seconds < 2, ('After %s, the interrupt took %.1f s'):format(key, seconds))
      vim.wait(300)
      h.assert_eq(state.kernel.execution_state, 'idle', 'The kernel should not go on with another one')
      h.assert_eq(popups(), '')
    end
    messages = vim.tbl_filter(function(msg) return not msg:find('^Inspecting') end, messages)
    h.assert_eq(table.concat(messages, ', '), 'Kernel interrupted, Kernel interrupted')
    vim.api.nvim_win_set_cursor(0, { row + 1, 0 })
    h.assert_eq(press('<leader>kh'), 'x: int')
  end)
end)

h.run_test('a_kernel_that_does_not_answer_an_inspection_is_busy', function()
  with_slow_name(function(row, _, go, messages, wait_asked)
    h.feedkeys('<leader>kh')
    wait_asked()
    vim.api.nvim_win_set_cursor(0, { row + 1, 0 })
    h.feedkeys('<leader>kh')
    local busy = "Kernel is busy: it can't inspect variables now"
    assert(vim.wait(8000, function() return #messages == 2 end, 20), vim.inspect(messages))
    h.assert_eq(messages[1], 'Inspection failed: the kernel does not answer')
    h.assert_eq(messages[2], busy)
    h.feedkeys('<leader>kh')
    vim.wait(200)
    h.assert_eq(messages[3], busy)

    vim.fn.writefile({}, go)
    vim.wait(500)
    h.assert_eq(popups(), '', 'The late answer should not open a popup')
    h.assert_eq(press('<leader>kh'), 'x: int')
  end)
end)

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

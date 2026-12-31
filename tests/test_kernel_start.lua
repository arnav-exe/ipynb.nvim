-- Starting a kernel takes seconds, and people press the key again, shut down,
-- or close the notebook meanwhile. However a start goes, a notebook must end
-- up with one kernel or none, and a failed start must not spoil the next one.
-- Most tests use shell scripts in place of Python that answer like the bridge;
-- the last one uses a real kernel (set IPYNB_TEST_PYTHON to choose its Python).
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_kernel_start.lua

local h = require('tests.helpers')
local procs = require('tests.kernel_procs')

print(string.rep('=', 60))
print('Running kernel start tests')
print(string.rep('=', 60))

local messages = {}
vim.notify = function(text, level)
  messages[#messages + 1] = { text = text, level = level }
end

local function errors()
  local texts = {}
  for _, m in ipairs(messages) do
    if m.level == vim.log.levels.ERROR then
      texts[#texts + 1] = m.text
    end
  end
  return texts
end

local STARTED = '{"type":"kernel_started","kernel_name":"python3","kernel_id":"x","language":"python"}'

-- A Python whose bridge answers each start with `reply`, after 0.2 s or when answer() is called.
-- It writes the actions it receives to <path>.log.
local function fake_python(reply, waits)
  local path = vim.fn.tempname()
  vim.fn.writefile({
    '#!/bin/sh',
    [[echo '{"type":"ready"}']],
    'while read -r line; do',
    [[  printf '%s\n' "$line" >> "$0.log"]],
    '  case "$line" in',
    [[    *'"start"'*|*'"connect"'*) ]] .. (waits and 'until [ -e "$0.go" ]; do sleep 0.02; done' or 'sleep 0.2')
      .. [[; echo ']] .. reply .. [[' ;;]],
    '  esac',
    'done',
  }, path)
  vim.fn.setfperm(path, 'rwx------')
  return path
end

local function answer(python)
  vim.fn.writefile({}, python .. '.go')
end

local function starts(python)
  local log = python .. '.log'
  local lines = vim.fn.filereadable(log) == 1 and vim.fn.readfile(log) or {}
  return #vim.tbl_filter(function(line) return line:find('"start"', 1, true) end, lines)
end

---The code of the cells that were sent to the kernel
local function executed(python)
  local code = {}
  for _, line in ipairs(vim.fn.readfile(python .. '.log')) do
    local cmd = vim.json.decode(line)
    code[#code + 1] = cmd.action == 'execute' and cmd.code or nil
  end
  return code
end

local function open()
  h.close_all_notebooks()
  messages = {}
  return h.open_notebook('simple.ipynb')
end

local function wait_connected(state)
  assert(vim.wait(30000, function()
    return state.kernel and state.kernel.connected
  end, 20), 'The kernel should start')
end

local function wait_error()
  assert(vim.wait(5000, function() return #errors() > 0 end, 20), 'An error should be shown')
  vim.wait(300) -- let any further messages arrive
  h.assert_eq(#errors(), 1, 'One error should be shown: ' .. vim.inspect(errors()))
  return errors()[1]
end

h.run_test('a_second_start_is_refused_until_the_first_is_done', function()
  local python = fake_python(STARTED)
  local state = open()
  vim.cmd('NotebookKernelStart ' .. python)
  vim.cmd('NotebookKernelStart ' .. python)
  vim.wait(150) -- after the first start was sent, before its answer
  vim.cmd('NotebookKernelStart ' .. python)
  wait_connected(state)
  vim.wait(500)
  h.assert_eq(starts(python), 1, 'The bridge should be asked for one kernel')
end)

h.run_test('start_shutdown_start_gives_one_kernel', function()
  local first, second = fake_python(STARTED), fake_python(STARTED)
  local state = open()
  vim.cmd('NotebookKernelStart ' .. first)
  vim.cmd('NotebookKernelShutdown')
  vim.cmd('NotebookKernelStart ' .. second)
  wait_connected(state)
  vim.wait(500)
  h.assert_eq(starts(first), 0, 'The first start was cancelled')
  h.assert_eq(starts(second), 1, 'The second bridge should be asked for one kernel')
end)

h.run_test('a_failed_start_stops_its_bridge_and_the_next_one_uses_the_given_python', function()
  local bad = fake_python('{"type":"error","error":"Failed to start kernel: No such kernel named python3"}')
  local good = fake_python(STARTED)
  local state = open()
  vim.cmd('NotebookKernelStart ' .. bad)
  local bridge = vim.fn.jobpid(state.kernel.job_id)
  local err = wait_error()
  assert(err:find('ipykernel is not installed. Run: ' .. bad .. ' -m pip install', 1, true), err)
  h.assert_true(procs.wait_exit(bridge, 2000), 'The failed bridge should exit')

  vim.cmd('NotebookKernelStart ' .. good)
  wait_connected(state)
  h.assert_eq(starts(bad), 1)
  h.assert_eq(starts(good), 1)
end)

h.run_test('a_python_that_exits_gives_one_error_and_can_be_retried', function()
  local state = open()
  vim.cmd('NotebookKernelStart ' .. vim.fn.exepath('true'))
  h.assert_eq(wait_error(), 'Kernel not started: ' .. vim.fn.exepath('true') .. ' exited with code 0')
  vim.cmd('NotebookKernelStart ' .. fake_python(STARTED))
  wait_connected(state)
end)

h.run_test('a_start_without_an_answer_is_given_up', function()
  local hangs = vim.fn.tempname()
  vim.fn.writefile({ '#!/bin/sh', 'exec sleep 1000' }, hangs)
  vim.fn.setfperm(hangs, 'rwx------')
  local defer_fn, limits = vim.defer_fn, 0
  vim.defer_fn = function(fn, ms) -- a minute takes two seconds
    limits = limits + (ms == 60000 and 1 or 0)
    return defer_fn(fn, ms == 60000 and 2000 or ms)
  end
  local passed, err = pcall(function()
    local state = open()
    vim.cmd('NotebookKernelStart ' .. hangs)
    local bridge = vim.fn.jobpid(state.kernel.job_id)
    vim.cmd('NotebookExecuteAll')
    local text = wait_error()
    assert(text:find('^%d cells not run%. Kernel not started: no answer from ' .. vim.pesc(hangs) .. ' after 60 s$'), text)
    for i, cell in ipairs(state.cells) do
      h.assert_true(cell.execution_state ~= 'queued', 'Cell ' .. i .. ' should not wait')
    end

    -- The limit of a start that was cancelled does not end the next one, and neither does its own once it has succeeded.
    vim.cmd('NotebookKernelStart ' .. fake_python(STARTED))
    vim.cmd('NotebookKernelShutdown')
    vim.wait(1200)
    local slow = fake_python(STARTED, true)
    vim.cmd('NotebookKernelStart ' .. slow)
    vim.wait(1200)
    answer(slow)
    wait_connected(state)
    vim.wait(1200)
    h.assert_true(state.kernel.connected, 'The kernel should go on')
    h.assert_eq(#errors(), 1, vim.inspect(errors()))
    h.assert_eq(limits, 3)
    assert(vim.wait(5000, function() return vim.uv.kill(bridge, 0) ~= 0 end, 50), 'The Python that hangs should be stopped')
  end)
  vim.defer_fn = defer_fn
  assert(passed, err)
end)

h.run_test('a_python_path_that_cannot_run_gives_an_error_message', function()
  for _, path in ipairs({ '/nope/python', vim.fn.fnamemodify(vim.fn.tempname(), ':h') }) do
    local state = open()
    vim.cmd('NotebookKernelStart ' .. path)
    h.assert_eq(wait_error(), 'Python is not executable: ' .. path .. ' (explicit). Check the path.')
    vim.cmd('NotebookKernelStart ' .. fake_python(STARTED))
    wait_connected(state)
  end
end)

---Give the first two cells an output, as if they had run before the notebook was saved
local function add_outputs(state)
  for i = 1, 2 do
    state.cells[i].outputs = { { output_type = 'stream', name = 'stdout', text = 'old\n' } }
  end
end

---Run the cell with the cursor, as the user does
local function run(state, idx)
  vim.api.nvim_win_set_cursor(0, { require('ipynb.cells').get_content_range(state, idx) + 1, 0 })
  h.feedkeys('\\kx')
  h.assert_eq(state.cells[idx].execution_state, 'queued', 'The cell should be marked')
end

h.run_test('a_python_whose_interpreter_is_missing_gives_one_error_and_can_be_retried', function()
  local state = open()
  local path = vim.fn.tempname()
  vim.fn.writefile({ '#!/nonexistent/interpreter' }, path)
  vim.fn.setfperm(path, 'rwx------')
  vim.cmd('NotebookKernelStart ' .. path)
  local err = wait_error()
  h.assert_eq(err:sub(1, 42), "Kernel not started: Python can't be run: n")
  h.assert_true(err:find(path, 1, true) ~= nil, err)

  vim.cmd('NotebookKernelStart ' .. fake_python(STARTED))
  wait_connected(state)
end)

h.run_test('cells_run_during_a_start_run_when_the_kernel_is_ready', function()
  local python = fake_python(STARTED, true)
  local state = open()
  add_outputs(state)
  local first, second = state.cells[1].source, state.cells[2].source
  vim.cmd('NotebookKernelStart ' .. python)
  run(state, 2)
  run(state, 1)
  h.feedkeys('A # typed later<Esc><Esc>')
  h.assert_eq(#state.cells[1].outputs, 1, 'The start can fail, so the outputs should stay')
  answer(python)
  wait_connected(state)
  vim.wait(200)
  h.assert_eq(vim.inspect(executed(python)), vim.inspect({ second, first }), 'In order, with the text of that moment')
  h.assert_eq(#state.cells[1].outputs, 0)
  h.assert_eq(state.cells[1].execution_state, 'queued')
end)

h.run_test('a_failed_start_drops_the_cells_that_wait_for_it', function()
  local state = open()
  add_outputs(state)
  local bad = fake_python('{"type":"error","error":"Failed to start kernel: no"}', true)
  vim.cmd('NotebookKernelStart ' .. bad)
  run(state, 1)
  run(state, 2)
  answer(bad)
  local err = wait_error()
  assert(err:find('^2 cells not run%. Kernel error: Failed to start kernel: no'), err)
  for i = 1, 2 do
    h.assert_eq(state.cells[i].execution_state, 'idle')
    h.assert_eq(#state.cells[i].outputs, 1, 'A cell that did not run keeps its outputs')
  end
  h.assert_false(vim.bo.modified)
  local python = fake_python(STARTED)
  vim.cmd('NotebookKernelStart ' .. python)
  wait_connected(state)
  vim.wait(200)
  h.assert_eq(#executed(python), 0, 'A later start should not run them')
end)

for name, cancel in pairs({
  interrupt = function() h.feedkeys('<C-c>') end,
  restart = function() vim.cmd('NotebookKernelRestart') end,
  shutdown = function() vim.cmd('NotebookKernelShutdown') end,
}) do
  h.run_test('waiting_cells_do_not_run_after: ' .. name, function()
    local python = fake_python(STARTED, true)
    local state = open()
    vim.cmd('NotebookKernelStart ' .. python)
    run(state, 1)
    cancel()
    h.assert_eq(state.cells[1].execution_state, 'idle')
    if name == 'shutdown' then
      python = fake_python(STARTED)
      vim.cmd('NotebookKernelStart ' .. python)
    end
    answer(python)
    wait_connected(state)
    vim.wait(200)
    h.assert_eq(#executed(python), 0)
  end)
end

h.run_test('a_waiting_cell_that_is_deleted_or_converted_does_not_run', function()
  local python = fake_python(STARTED, true)
  local state = open()
  vim.cmd('NotebookKernelStart ' .. python)
  run(state, 1)
  h.feedkeys('\\km')
  run(state, 2)
  h.feedkeys('dd')
  answer(python)
  wait_connected(state)
  vim.wait(200)
  h.assert_eq(#executed(python), 0)
  h.undo()
  h.undo()
  for i = 1, 2 do
    h.assert_eq(state.cells[i].type, 'code')
    assert(state.cells[i].execution_state ~= 'queued', 'Cell ' .. i .. ' should not stay marked')
  end
end)

h.run_test('an_error_after_a_successful_start_does_not_stop_the_kernel', function()
  local python = fake_python(STARTED)
  local lines = vim.fn.readfile(python)
  table.insert(lines, #lines - 1, [[    *'"execute"'*) echo '{"type":"error","error":"harmless"}' ;;]])
  vim.fn.writefile(lines, python)
  local state = open()
  vim.cmd('NotebookKernelStart ' .. python)
  wait_connected(state)
  h.assert_false(state.kernel.starting, 'The start is over')
  run(state, 1)
  h.assert_eq(wait_error(), 'Kernel error: harmless')
  h.assert_true(state.kernel.connected and state.kernel.job_id, 'The kernel should still be there')
end)

---Open a notebook with this metadata
local function open_with(metadata)
  local path = vim.fn.tempname() .. '.ipynb'
  local notebook = vim.json.decode(table.concat(vim.fn.readfile(h.fixture_path('simple.ipynb')), '\n'))
  notebook.metadata = metadata
  vim.fn.writefile({ vim.json.encode(notebook) }, path)
  h.close_all_notebooks()
  return h.open_notebook_path(path)
end

local function start_kernel(state, language)
  vim.cmd('NotebookKernelStart ' .. fake_python((STARTED:gsub('"python"', '"' .. language .. '"'))))
  wait_connected(state)
  vim.wait(100)
  h.assert_false(vim.bo.modified, 'A start should not modify the notebook')
end

local function assert_shown(state, language, msg)
  h.assert_eq(vim.b.ipynb_language, language, msg .. ': highlighting')
  h.assert_eq(vim.bo[state.shadow_buf].filetype, language, msg .. ': language server')
end

local function assert_saved(state, metadata, msg)
  vim.cmd('write')
  local saved = vim.json.decode(table.concat(vim.fn.readfile(state.source_path), '\n')).metadata
  h.assert_true(vim.deep_equal(saved, metadata), msg .. ': ' .. vim.inspect(saved))
end

local R_SPEC = { name = 'python3', display_name = 'R', language = 'R' }
local COLAB_SPEC = { name = 'python3', display_name = 'R' } -- the language is optional
local R_INFO = { name = 'R', file_extension = '.r' }

for name, case in pairs({
  ['the same'] = { { kernelspec = R_SPEC, language_info = R_INFO }, starts = 'R', before = 'r', after = 'r' },
  ['kernel without language'] = { { kernelspec = R_SPEC, language_info = R_INFO }, starts = '', before = 'r', after = 'r' },
  ['wrong in the file'] = { { kernelspec = R_SPEC, language_info = { name = 'python' } }, starts = 'R', before = 'python', after = 'r' },
  ['not in the kernelspec'] = { { kernelspec = COLAB_SPEC, language_info = R_INFO }, starts = 'R', before = 'r', after = 'r' },
  -- Saving adds a language_info, but only with a language that is known
  ['only in the kernelspec'] = { { kernelspec = R_SPEC }, starts = 'R', before = 'r', after = 'r', adds = { name = 'R' }, at_once = true },
  ['not in the file'] = { { kernelspec = COLAB_SPEC }, starts = 'R', before = 'python', after = 'r', adds = { name = 'R' } },
  ['nowhere'] = { { kernelspec = COLAB_SPEC }, starts = '', before = 'python', after = 'python' },
}) do
  h.run_test('a_start_shows_the_language_and_keeps_the_metadata: ' .. name, function()
    local metadata = case[1]
    local with_language = vim.tbl_extend('keep', metadata, { language_info = case.adds })
    local state = open_with(metadata)
    assert_shown(state, case.before, 'opened')
    assert_saved(state, case.at_once and with_language or metadata, 'saved before the start')
    vim.cmd('edit!')
    assert_shown(state, case.before, 'reloaded before the start')

    start_kernel(state, case.starts)
    assert_shown(state, case.after, 'started')
    vim.cmd('edit!')
    assert_shown(state, case.after, 'reloaded')
    assert_saved(state, with_language, 'saved')
    vim.cmd('edit!')
    assert_shown(state, case.after, 'saved and reloaded')
  end)
end

h.run_test('a_language_that_is_not_known_is_not_saved_by_set_kernel', function()
  local state = open_with({ kernelspec = COLAB_SPEC })
  require('ipynb.kernel').set_kernel_name(state, 'other', nil) -- not installed
  assert_saved(state, { kernelspec = { name = 'other', display_name = 'other' } }, 'saved')
end)

h.run_test('python_path_in_the_config_expands_home_and_variables_and_nothing_else', function()
  local config = require('ipynb.config')
  local before, wildignore, home = config.config, vim.o.wildignore, vim.env.HOME
  vim.o.wildignore = '*/venv/*,*python*'
  vim.env.IPYNB_TEST_VENV = '/my venvs'
  local got = {}
  local cases = {
    ['~/venv/bin/python'] = home .. '/venv/bin/python',
    ['$HOME/venv/bin/python'] = home .. '/venv/bin/python',
    ['${IPYNB_TEST_VENV}/a/bin/python'] = '/my venvs/a/bin/python',
    ['/opt/venv/bin/python'] = '/opt/venv/bin/python',
    ['~/my [new] venv*/{a,b}/python'] = home .. '/my [new] venv*/{a,b}/python',
    ['/data/$IPYNB_TEST_UNSET/~/%/python'] = '/data/$IPYNB_TEST_UNSET/~/%/python',
    ['./python'] = './python',
    python3 = 'python3',
  }
  for path in pairs(cases) do
    config.setup({ kernel = { python_path = path } })
    got[path] = require('ipynb.kernel').get_python_info('x.ipynb')
  end
  config.config, vim.o.wildignore, vim.env.IPYNB_TEST_VENV = before, wildignore, nil
  h.assert_true(vim.deep_equal(got, cases), vim.inspect(got))
end)

-- What the cell borders show, e.g. "╰──[▶ \\kx]──[▶↓ \\kX]──"
local function borders(state)
  local ns = vim.api.nvim_get_namespaces().notebook_visuals
  return vim.inspect(vim.api.nvim_buf_get_extmarks(state.facade_buf, ns, 0, -1, { details = true }))
end

for command, reply in pairs({
  NotebookKernelStart = STARTED,
  ['NotebookKernelConnect x.json'] = '{"type":"kernel_connected"}',
}) do
  h.run_test('the_border_hint_changes_when_the_kernel_is_ready: ' .. command, function()
    local config = require('ipynb.config').get()
    config.kernel.python_path = fake_python(reply)
    local state = open()
    vim.cmd(command)
    config.kernel.python_path = nil
    vim.wait(100)
    assert(borders(state):find('\\ks]', 1, true), 'Before: the border should offer to start the kernel')
    wait_connected(state)
    vim.wait(100)
    assert(not borders(state):find('\\ks]', 1, true), 'After: the border should not offer to start the kernel')
    assert(borders(state):find('\\kx]', 1, true), 'After: the border should offer to run the cell')
  end)
end

local available, reason = procs.available()
if not available then
  print('SKIP: ' .. reason)
else
  h.run_test('closing_the_notebook_during_a_start_leaves_no_process', function()
    local state = open()
    vim.cmd('NotebookKernelStart ' .. procs.python)
    local bridge, kernel = vim.fn.jobpid(state.kernel.job_id), nil
    assert(vim.wait(30000, function()
      kernel = procs.children(bridge)[1]
      return kernel ~= nil
    end, 5), 'The bridge should launch a kernel')
    vim.cmd('bwipeout! ' .. state.facade_buf)
    local stopped = procs.wait_exit(bridge, 10000) and procs.wait_exit(kernel, 10000)
    for _, pid in ipairs({ bridge, kernel }) do
      if procs.alive(pid) then vim.uv.kill(pid, 'sigkill') end
    end
    h.assert_true(stopped, 'The bridge and its kernel should be gone')
  end)
end

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

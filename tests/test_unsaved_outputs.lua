-- Outputs, execution counts and the kernel are saved with the notebook but are
-- not part of the buffer's text. They must set 'modified', or :q, ZZ, :x and
-- :wqa drop them without a word.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_unsaved_outputs.lua

local h = require('tests.helpers')
local kernel = require('ipynb.kernel')

print(string.rep('=', 60))
print('Running unsaved output tests')
print(string.rep('=', 60))

local function code_cell(id, source, count, text)
  return {
    cell_type = 'code',
    id = id,
    metadata = vim.empty_dict(),
    execution_count = count or vim.NIL,
    outputs = text and { { output_type = 'stream', name = 'stdout', text = { text } } } or {},
    source = { source },
  }
end

local function write_notebook(path, cells)
  vim.fn.writefile({
    vim.json.encode({ nbformat = 4, nbformat_minor = 5, metadata = vim.empty_dict(), cells = cells }),
  }, path)
end

local function read_cell(path, idx)
  local cell = vim.json.decode(table.concat(vim.fn.readfile(path), '\n')).cells[idx]
  return cell.outputs[1] and table.concat(vim.iter({ cell.outputs[1].text }):flatten():totable()), cell.execution_count
end

local function modified(state)
  return vim.bo[state.facade_buf].modified
end

---Open a notebook with a kernel whose messages the test sends itself.
---@return NotebookState state, string path, fun(cell_id: string, count: number|nil, output: string|table|nil) reply, fun(msg: table) send
local function open(cells)
  h.close_all_notebooks()
  local path = vim.fn.tempname() .. '.ipynb'
  write_notebook(path, cells)
  local state = h.open_notebook_path(path)

  local jobstart = vim.fn.jobstart
  local job, on_stdout
  vim.fn.jobstart = function(_, opts)
    on_stdout = opts.on_stdout
    job = jobstart({ 'cat' }) -- swallows the commands, and ends when its stdin is closed
    return job
  end
  local ok, started = pcall(kernel.start_bridge, state, vim.v.progpath)
  vim.fn.jobstart = jobstart
  assert(ok and started, 'Bridge job should start')

  local function send(msg)
    on_stdout(job, { vim.json.encode(msg), '' })
    vim.wait(20)
  end
  send({ type = 'kernel_started', kernel_name = 'python3', language = 'python' })
  h.assert_false(modified(state), 'Opening a notebook and starting its kernel should not modify it')

  return state, path, function(cell_id, count, output)
    if count then
      send({ type = 'execute_input', cell_id = cell_id, execution_count = count })
    end
    if type(output) == 'string' then
      output = { output_type = 'stream', name = 'stdout', text = output }
    end
    if output then
      send({ type = 'output', cell_id = cell_id, output = output })
    end
  end, send
end

local function goto_cell(state, idx)
  vim.api.nvim_win_set_cursor(0, { require('ipynb.cells').get_content_range(state, idx) + 1, 0 })
end

local function run(state, idx)
  goto_cell(state, idx)
  h.feedkeys('\\kx')
  h.assert_eq(state.cells[idx].execution_state, 'queued', 'The key should run the cell')
end

local function edit(state, idx, text)
  goto_cell(state, idx)
  h.feedkeys('A' .. text .. '<Esc>')
  h.feedkeys('<Esc>')
end

-- With a second window, ZZ closes the notebook's window instead of ending the test.
local function press_ZZ(state)
  vim.cmd('new')
  vim.cmd('wincmd p')
  h.assert_eq(vim.api.nvim_get_current_buf(), state.facade_buf)
  h.feedkeys('ZZ')
  h.assert_eq(#vim.api.nvim_list_wins(), 1, 'ZZ should close the window')
end

h.run_test('output_is_not_lost_on_quit', function()
  local state, path, reply = open({ code_cell('c1', 'print(1)') })
  run(state, 1)
  reply('c1', 1, '1\n')

  h.assert_true(modified(state), 'New output should mark the notebook as modified')
  local ok, err = pcall(vim.cmd, 'quit')
  h.assert_true(not ok and err:find('E37') ~= nil, ':q should warn')
  press_ZZ(state)
  local text, count = read_cell(path, 1)
  h.assert_eq(text, '1\n', 'ZZ should save the output')
  h.assert_eq(count, 1)
end)

h.run_test('silent_run_marks_notebook_modified', function()
  local state, path, reply = open({ code_cell('c1', 'x = 1') })
  run(state, 1)
  h.assert_true(modified(state), 'Leaving should warn while the cell waits for the kernel')
  vim.cmd('write')
  h.assert_false(modified(state))
  reply('c1', 7)

  h.assert_true(modified(state), 'A new execution count should mark the notebook as modified')
  press_ZZ(state)
  h.assert_eq(select(2, read_cell(path, 1)), 7, 'ZZ should save the execution count')
end)

h.run_test('undo_to_the_saved_text_keeps_modified', function()
  local state, _, reply = open({ code_cell('c1', 'print(1)'), code_cell('c2', 'x = 1') })
  edit(state, 2, ' # new')
  h.assert_eq(state.cells[2].source, 'x = 1 # new')
  run(state, 1)
  reply('c1', 1, '1\n')

  h.undo()
  h.assert_eq(state.cells[2].source, 'x = 1')
  h.assert_true(modified(state), 'The output is still unsaved')

  vim.cmd('write')
  h.assert_false(modified(state))
  h.redo()
  h.assert_true(modified(state), 'The text differs from the file')
  h.undo()
  h.assert_false(modified(state), 'Text and output are both saved')
end)

h.run_test('undo_without_unsaved_outputs_clears_modified', function()
  local state = open({ code_cell('c1', 'print(1)', 1, '1\n'), code_cell('c2', 'x = 1') })
  goto_cell(state, 2)
  h.feedkeys('\\kc')
  edit(state, 2, ' # new')
  h.assert_true(modified(state))
  h.undo()
  h.assert_false(modified(state), 'Saved outputs and a cleared empty cell are no reason to save')
end)

h.run_test('undo_that_removes_the_executed_cell_clears_modified', function()
  local state, _, reply = open({ code_cell('c1', 'x = 1') })
  h.feedkeys('\\kb')
  if h.is_in_edit_float() then
    h.feedkeys('<Esc>')
  end
  run(state, 2)
  reply(state.cells[2].id, 1)
  h.undo()
  h.assert_eq(#state.cells, 1)
  h.assert_false(modified(state), 'The notebook is as it was saved')
end)

h.run_test('clearing_outputs_marks_notebook_modified', function()
  local cells = { code_cell('c1', 'x = 1'), code_cell('c2', 'print(1)', 1, '1\n') }
  local state, path = open(cells)
  goto_cell(state, 1)
  h.feedkeys('\\kc')
  h.assert_false(modified(state), 'There was nothing to clear')
  goto_cell(state, 2)
  h.feedkeys('\\kc')
  h.assert_true(modified(state), 'Clear output')
  press_ZZ(state)
  h.assert_eq(read_cell(path, 2), nil, 'ZZ should save the cleared output')

  -- Clear all and restart also remove the count of a cell without output.
  for name, keys in pairs({ ['Clear all'] = '\\kC', Restart = '\\k0' }) do
    state = open({ code_cell('c1', 'x = 1', 5) })
    h.feedkeys(keys)
    h.assert_true(modified(state), name)
    state = open({ code_cell('c1', 'x = 1') })
    h.feedkeys(keys)
    h.assert_false(modified(state), name .. ' without anything to clear')
  end
end)

h.run_test('setting_the_kernel_marks_notebook_modified', function()
  local state = open({ code_cell('c1', 'x = 1') })
  edit(state, 1, ' # new')
  kernel.set_kernel_name(state, 'other')
  h.undo()
  h.assert_true(modified(state), 'The kernel name is still unsaved')
  vim.cmd('write')
  edit(state, 1, ' # new')
  h.undo()
  h.assert_false(modified(state), 'The kernel name was saved')

  kernel.set_kernel_name(state, 'another')
  h.assert_true(modified(state))
  vim.cmd('edit!')
  h.assert_eq(state.metadata.kernelspec.name, 'other')
  h.assert_false(modified(state), 'Reloading dropped the unsaved kernel name')
end)

h.run_test('saving_while_a_cell_runs', function()
  local state, path, reply = open({ code_cell('c1', 'print(1)') })
  run(state, 1)
  reply('c1', 1, '1\n')
  vim.cmd('write')
  h.assert_false(modified(state))

  reply('c1', nil, '2\n')
  h.assert_true(modified(state), 'Output after the save is unsaved')
  vim.cmd('write')
  vim.wait(50)
  vim.cmd('checktime')
  h.assert_false(modified(state), 'Nothing arrived since the save')
  h.assert_eq(read_cell(path, 1), '1\n2\n')
end)

h.run_test('output_while_editing_a_cell', function()
  local state, _, reply = open({ code_cell('c1', 'print(1)'), code_cell('c2', 'x = 1') })
  run(state, 1)
  vim.cmd('write')
  h.enter_cell(2)
  h.insert_text_and_esc(' # new', 'A')
  reply('c1', 1, '1\n')
  h.assert_eq(state.cells[2].source, 'x = 1 # new')
  h.undo()
  h.assert_eq(state.cells[2].source, 'x = 1')
  h.assert_true(modified(state), 'The output is still unsaved')
  h.assert_true(h.is_in_edit_float(), 'The cell should stay open')
end)

-- After an error the kernel skips the queued cells: they get busy and idle, but no execute_input.
h.run_test('skipped_cell_is_saved_as_not_run', function()
  local state, path, reply, send = open({ code_cell('c1', '1 / 0'), code_cell('c2', 'print(1)', 7, '1\n') })
  vim.cmd('NotebookExecuteAll')
  reply('c1', 1, 'error')
  vim.cmd('write')
  for _, name in ipairs({ 'busy', 'idle' }) do
    send({ type = 'status', state = name, cell_id = 'c2' })
  end
  h.assert_false(modified(state), 'The cell was already saved without its old results')
  local cell = vim.json.decode(table.concat(vim.fn.readfile(path), '\n')).cells[2]
  h.assert_eq(cell.execution_count, vim.NIL, 'nbformat requires the key')
  h.assert_eq(#cell.outputs, 0)
end)

h.run_test('skipped_empty_cell_leaves_nothing_to_save', function()
  local function skip(send)
    send({ type = 'status', state = 'busy', cell_id = 'c2' })
    send({ type = 'status', state = 'idle', cell_id = 'c2' })
  end
  local function reset(send)
    send({ type = 'interrupted' })
  end
  for name, stop in pairs({ skip = skip, reset = reset }) do
    local state, _, reply, send = open({ code_cell('c1', 'x = 1'), code_cell('c2', 'print(1)') })
    run(state, 1)
    reply('c1', 1)
    vim.cmd('write')
    run(state, 2)
    h.assert_true(modified(state), name .. ': leaving should warn while the cell waits')
    stop(send)
    h.assert_eq(state.cells[2].execution_state, 'idle')
    h.assert_false(modified(state), name .. ': the file has the same')

    -- Nor may it bring the mark back later, or hide that something else is unsaved.
    edit(state, 1, ' # new')
    run(state, 2)
    stop(send)
    h.assert_true(modified(state), name .. ': the text is unsaved')
    h.undo()
    h.assert_false(modified(state), name .. ': undo restored the saved text')
    run(state, 1)
    run(state, 2)
    reply('c1', 2)
    stop(send)
    h.assert_true(modified(state), name .. ': the count of the other cell is unsaved')

    -- A cell that started has something to save, even if it was stopped before it printed.
    vim.cmd('write')
    run(state, 2)
    reply('c2', 3)
    stop(send)
    h.assert_true(modified(state), name .. ': the count is unsaved')
  end
end)

-- Loading a figure runs the event loop, so more output of the cell can arrive before it is drawn.
h.run_test('output_while_a_figure_loads', function()
  local state, path, reply = open({ code_cell('c1', 'plot()') })
  local images = require('ipynb.images')
  local supports_placeholders, get_image_virt_lines = images.supports_placeholders, images.get_image_virt_lines
  local late
  images.supports_placeholders = function() return true end
  images.get_image_virt_lines = function()
    if not late then
      vim.bo[state.facade_buf].modified = false
      reply('c1', nil, 'late\n')
      late = { modified = modified(state), outputs = #state.cells[1].outputs }
    end
    return { { { 'FIGURE' } } }
  end
  local ok, err = pcall(function()
    run(state, 1)
    reply('c1', 1, { output_type = 'display_data', data = { ['image/png'] = 'QUJD' }, metadata = vim.empty_dict() })
    h.assert_eq(late and late.outputs, 2, 'The second output should arrive while the figure loads')
    h.assert_true(late.modified, 'It should mark the notebook as modified')
    press_ZZ(state)
    local saved = vim.json.decode(table.concat(vim.fn.readfile(path), '\n')).cells[1].outputs
    h.assert_eq(#saved, 2, 'ZZ should save both')
  end)
  images.supports_placeholders, images.get_image_virt_lines = supports_placeholders, get_image_virt_lines
  assert(ok, err)
end)

-- With unsaved output Neovim asks before it loads a file that another program
-- changed. Loading keeps the output of cells whose code is the same.
h.run_test('output_kept_by_a_reload_is_still_unsaved', function()
  for _, reload in ipairs({ 'edit!', 'checktime' }) do
    local state, path, reply = open({ code_cell('c1', 'print(1)'), code_cell('c2', 'x = 1') })
    run(state, 1)
    reply('c1', 1, '1\n')

    write_notebook(path, { code_cell('c1', 'print(1)'), code_cell('c2', 'x = 2') })
    local later = os.time() + 10
    vim.uv.fs_utime(path, later, later)
    local reason
    vim.api.nvim_create_autocmd('FileChangedShell', {
      buffer = state.facade_buf,
      callback = function()
        reason = vim.v.fcs_reason
        vim.v.fcs_choice = 'reload'
      end,
    })
    vim.cmd(reload)

    h.assert_eq(reason, reload == 'checktime' and 'conflict' or nil, 'The change should not be loaded without asking')
    h.assert_eq(state.cells[2].source, 'x = 2')
    h.assert_eq(state.cells[1].outputs[1].text, '1\n', 'Output of unchanged code should survive')
    h.assert_true(modified(state), reload .. ': the output is still not in the file')
  end
end)

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

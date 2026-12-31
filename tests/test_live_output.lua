-- What clear_output() and display(...).update() do to outputs, how these are saved, and where they are drawn.
-- With a stand-in for the kernel bridge. See test_kernel_live_output.lua for real kernels.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_live_output.lua

local h = require('tests.helpers')
local cells_mod = require('ipynb.cells')
local output_mod = require('ipynb.output')

print(string.rep('=', 60))
print('Running live output tests')
print(string.rep('=', 60))

local function stream(text)
  return { output_type = 'stream', name = 'stdout', text = text }
end

local function shows(text)
  return { output_type = 'display_data', data = { ['text/plain'] = text }, metadata = vim.empty_dict() }
end

---Open a notebook with a code cell for each list of outputs
---@return NotebookState
---@return fun(message: table|string) send Passes on a message from the bridge
local function open(outputs)
  local cells = {}
  for i, saved in ipairs(outputs) do
    cells[i] = {
      cell_type = 'code', id = 'cell-' .. i, metadata = vim.empty_dict(), execution_count = i, source = 'x = ' .. i, outputs = saved,
    }
  end
  local path = vim.fn.tempname() .. '.ipynb'
  vim.fn.writefile({ vim.json.encode({ cells = cells, metadata = vim.empty_dict(), nbformat = 4, nbformat_minor = 5 }) }, path)
  local state = h.open_notebook_path(path)

  local jobstart, receive = vim.fn.jobstart, nil
  vim.fn.jobstart = function(_, opts)
    local job = jobstart({ 'cat' }) -- ends when the notebook is closed
    receive = opts.on_stdout
    return job
  end
  local ok, started = pcall(require('ipynb.kernel').start_bridge, state, vim.v.progpath)
  vim.fn.jobstart = jobstart
  assert(ok and started, 'The bridge should start')
  return state, function(message)
    receive(state.kernel.job_id, { type(message) == 'string' and message or vim.json.encode(message), '' })
  end
end

local function to_cell(idx, output, more)
  return vim.tbl_extend('force', { type = 'output', cell_id = 'cell-' .. idx, output = output }, more or {})
end

local function update(text)
  return { type = 'update_display', display_id = 'id', data = { ['text/plain'] = text }, metadata = vim.empty_dict() }
end

---What is drawn at the end of each cell, without the separator. "?" if a mark is somewhere else.
local function drawn(state)
  local ns, at = vim.api.nvim_create_namespace('notebook_outputs'), {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(state.facade_buf, ns, 0, -1, { details = true })) do
    local rows = vim.tbl_map(function(chunks) return chunks[1][1] end, vim.list_slice(mark[4].virt_lines, 2))
    if #rows == 0 then rows = { 'only the separator' } end
    at[mark[2]] = (at[mark[2]] or '') .. table.concat(rows, '/')
  end
  local result = {}
  for i in ipairs(state.cells) do
    local _, last = cells_mod.get_cell_range(state, i)
    result[i], at[last] = at[last] or '', nil
  end
  return table.concat(result, ', ') .. (next(at) and ' ?' or '')
end

local function wait_drawn(state, expected, message)
  vim.wait(2000, function() return drawn(state) == expected end, 5)
  h.assert_eq(drawn(state), expected, message)
end

local function saved_outputs(state)
  vim.cmd('silent write')
  return vim.tbl_map(function(cell) return cell.outputs end,
    vim.json.decode(table.concat(vim.fn.readfile(state.source_path), '\n')).cells)
end

h.run_test('new_output_takes_the_place_of_cleared_output_without_flicker', function()
  local state, send = open({ { stream('old') }, { stream('B') } })
  local seen = {}
  for i = 1, 5 do
    send(to_cell(1, stream('frame ' .. i), { clear = true }))
    send(to_cell(1, stream(' more')))
    vim.wait(100, function() seen[drawn(state)] = true end, 1)
  end
  send(to_cell(1, stream('frame 6'), { clear = true }))
  send(to_cell(1, stream('frame 7'), { clear = true })) -- before the one before it is in the cell
  wait_drawn(state, 'frame 7, B')
  h.assert_eq(seen[', B'], nil, 'The cell should never be empty')
  h.assert_true(vim.bo[state.facade_buf].modified)
  h.assert_eq(vim.inspect(saved_outputs(state)[1][1].text), '{ "frame 7" }')
end)

h.run_test('clear_output_without_wait_empties_the_cell', function()
  local state, send = open({ { stream('old'), shows('older') }, { stream('B') } })
  send(to_cell(1, nil, { clear = true }))
  wait_drawn(state, ', B')
  h.assert_true(vim.bo[state.facade_buf].modified)
  h.assert_eq(#saved_outputs(state)[1], 0)
  h.assert_false(vim.bo[state.facade_buf].modified)
  send(to_cell(1, stream('new')))
  send(to_cell(1, nil, { clear = true }))
  send(to_cell(1, stream('newer')))
  wait_drawn(state, 'newer, B')
end)

h.run_test('a_run_that_is_not_shown_any_more_clears_nothing', function()
  local state, send = open({ { stream('A') } })
  local cell = state.cells[1]
  cell.run, cell.last_run, cell.run_sources = 2, 2, { [2] = cell.source }
  send(to_cell(1, nil, { clear = true, run = 1 }))
  send(to_cell(1, stream('of run 1'), { clear = true, run = 1 }))
  h.wait_until_settled()
  h.assert_eq(drawn(state), 'A')
  send(to_cell(1, stream('of run 2'), { clear = true, run = 2 }))
  wait_drawn(state, 'of run 2')
  -- Clearing the cell by hand is not undone by what has arrived just before
  send(to_cell(1, stream('late'), { clear = true, run = 2 }))
  output_mod.clear_outputs(state, 1)
  h.wait_until_settled()
  h.assert_eq(drawn(state), '')
end)

h.run_test('an_update_changes_every_output_with_its_display_id', function()
  local state, send = open({ {}, {}, { stream('C') } })
  send(to_cell(1, shows('v0'), { display_id = 'id' }))
  send(to_cell(1, shows('other'), { display_id = 'other id' }))
  send(to_cell(1, shows('none')))
  send(to_cell(2, vim.tbl_extend('force', shows('v1'), { output_type = 'execute_result', execution_count = 7 }), { display_id = 'id' }))
  wait_drawn(state, 'v1/other/none, Out: v1, C', 'Using an id again changes the earlier display')
  vim.cmd('silent write')
  send(update('v2'))
  wait_drawn(state, 'v2/other/none, Out: v2, C')
  h.assert_true(vim.bo[state.facade_buf].modified)
  local saved = saved_outputs(state)
  h.assert_eq(vim.inspect(saved[1][1]), vim.inspect({
    output_type = 'display_data', data = { ['text/plain'] = { 'v2' } }, metadata = vim.empty_dict() }), 'No id should be saved')
  h.assert_eq(saved[2][1].execution_count, 7)
  h.assert_eq(saved[2][1].output_type, 'execute_result')

  send(to_cell(1, stream('new'), { clear = true }))
  send(update('v3'))
  wait_drawn(state, 'new, Out: v3, C', 'What was cleared does not come back')
end)

h.run_test('a_display_is_updated_wherever_its_cell_goes', function()
  for name, case in pairs({
    ['moving it'] = { function() h.feedkeys('gg<M-j>') end, 'B, new, C' },
    ['cutting it'] = { function() h.feedkeys('ggdd') end, 'B, C' },
    ['cutting and pasting it'] = { function() h.feedkeys('ggdd') h.feedkeys('Gp') end, 'B, C, new' },
    ['pasting it twice'] = { function() h.feedkeys('ggdd') h.feedkeys('p') h.feedkeys('p') end, 'B, new, new, C' },
    ['undoing a cut'] = { function() h.feedkeys('ggddu') end, 'new, B, C' },
    ['undoing a move'] = { function() h.feedkeys('gg<M-j>u') end, 'new, B, C' },
    ['converting it'] = { function() h.feedkeys('gg\\km') end, ', B, C' },
    ['undoing a conversion'] = { function() h.feedkeys('gg\\kmu') end, 'new, B, C' },
    ['inserting a cell above'] = { function(state) require('ipynb.facade').insert_cell(state, 0, 'code') end, ', new, B, C' },
    ['editing it'] = { function() h.enter_cell(1) h.set_edit_content('a\nb\nc') h.exit_cell() end, 'new, B, C' },
    ['clearing it'] = { function(state) output_mod.clear_outputs(state, 1) end, ', B, C' },
    ['saving'] = { function() vim.cmd('silent write') end, 'new, B, C' },
    [':e!'] = { function() vim.cmd('silent edit!') end, 'new, B, C' },
    [':w and :e!'] = { function() vim.cmd('silent write') vim.cmd('silent edit!') end, 'new, B, C' },
  }) do
    local state, send = open({ {}, { stream('B') }, { stream('C') } })
    send(to_cell(1, shows('old'), { display_id = 'id' }))
    wait_drawn(state, 'old, B, C')
    case[1](state)
    send(update('new'))
    wait_drawn(state, case[2], 'After ' .. name)
    h.wait_until_settled()
    h.assert_eq(drawn(state), case[2], 'A moment after ' .. name)
    h.close_all_notebooks()
  end
end)

h.run_test('a_new_kernel_does_not_update_the_displays_of_the_one_before', function()
  local state, send = open({ {}, {} })
  send(to_cell(1, shows('of the old kernel'), { display_id = 'id' }))
  wait_drawn(state, 'of the old kernel, ')
  send({ type = 'restarted' })
  send(to_cell(2, shows('new'), { display_id = 'id' }))
  send(update('newer'))
  wait_drawn(state, 'of the old kernel, newer')
end)

h.run_test('many_updates_at_once_are_handled_together', function()
  local state, send = open({ {} })
  local update_display, updates = output_mod.update_display, 0
  output_mod.update_display = function(...)
    updates = updates + 1
    return update_display(...)
  end
  local ok, err = pcall(function()
    for i = 1, 500 do send(to_cell(1, shows('display ' .. i), { display_id = 'id' })) end
    for i = 1, 500 do send(update('update ' .. i)) end
    vim.wait(0)
    for i, output in ipairs(state.cells[1].outputs) do h.assert_eq(output.data['text/plain'], 'update 500', 'Output ' .. i) end
    h.assert_eq(#state.cells[1].outputs, 500)
    h.assert_eq(updates, 1)
  end)
  output_mod.update_display = update_display
  assert(ok, err)
end)

h.run_test('the_limits_count_what_is_really_kept', function()
  local state, send = open({ {} })
  local cell, big = state.cells[1], ('x'):rep(30 * 2 ^ 20) -- 100 MB is the limit
  local function add(text, more)
    send(to_cell(1, shows(text), more))
    vim.wait(0)
  end
  for _ = 1, 10 do add(big, { clear = true }) end
  h.assert_false(output_mod.is_cut(cell), 'Only the last one is kept')
  add('', { clear = true, display_id = 'id' })
  for _ = 1, 10 do
    send(update(big))
    vim.wait(0)
  end
  add(big)
  add(big)
  h.assert_false(output_mod.is_cut(cell), 'There are three')
  send(update(''))
  add(big)
  h.assert_false(output_mod.is_cut(cell), 'There are still three')
  send(update(big))
  add('one more')
  h.assert_true(output_mod.is_cut(cell), 'There are four')
  add('', { clear = true })
  h.assert_false(output_mod.is_cut(cell), 'The cell starts again')
end)

h.run_test('numbers_in_outputs_are_saved_as_the_kernel_sent_them', function()
  local numbers = '9007199254740993, 1767121200123456789, -12345678901234567890, 0.1, 1.0, -0.0, 1e-07, 1e+22, NaN, 3'
  local json = '{"z": 1, "a": {"nested": [' .. numbers .. ']}}'
  local state, send = open({ {}, {}, {} })
  for _, line in ipairs({
    '{"type": "output", "cell_id": "cell-1", "output": {"output_type": "display_data", "data": {"application/json": %s}, "metadata": {}}}',
    '{"type": "output", "cell_id": "cell-2", "display_id": "id", "output": {"output_type": "execute_result", "execution_count": 2,'
      .. ' "metadata": {}, "data": {"text/plain": "x"}}}',
    '{"type": "output", "cell_id": "cell-3", "output": {"output_type": "display_data", "data": {}, "metadata": {"m": %s}}}',
  }) do
    send((line:gsub('%%s', function() return json end)))
  end
  send('{"type": "update_display", "display_id": "id", "data": {"application/json": ' .. json .. '}, "metadata": {}}')
  h.wait_until_settled()
  local function check(message)
    vim.cmd('silent write')
    local text = table.concat(vim.fn.readfile(state.source_path), ' '):gsub('%s+', ' ')
    local _, count = text:gsub(vim.pesc('"nested": [ ' .. numbers .. ' ] }, "z": 1'), '')
    h.assert_eq(count, 3, message .. ': ' .. text)
  end
  check('Saved')
  h.feedkeys('ggddp')
  check('Cut and pasted')
  vim.cmd('silent edit!')
  h.feedkeys('ggddP')
  check('Loaded again')
end)

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

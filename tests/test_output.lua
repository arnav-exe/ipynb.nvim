-- Focused tests for cell output stream handling

local h = require('tests.helpers')
local output = require('ipynb.output')

print('=' .. string.rep('=', 59))
print('Running output stream tests')
print('=' .. string.rep('=', 59))

local function stream(name, text)
  return {
    output_type = 'stream',
    name = name,
    text = text,
  }
end

h.run_test('tqdm_updates_replace_the_current_line', function()
  local cell = { outputs = {} }
  local updates = {
    '\r  0%|          | 0/5 [00:00<?, ?it/s]',
    '\r 20%|██        | 1/5 [00:01<00:04, 1.00s/it]',
    '\r 40%|████      | 2/5 [00:02<00:03, 1.00s/it]',
    '\r 60%|██████    | 3/5 [00:03<00:02, 1.00s/it]',
    '\r 80%|████████  | 4/5 [00:04<00:01, 1.00s/it]',
    '\r100%|██████████| 5/5 [00:05<00:00, 1.00s/it]',
    '\r100%|██████████| 5/5 [00:05<00:00, 1.00s/it]',
    '\n',
  }

  for _, text in ipairs(updates) do
    output.append_output(cell, stream('stderr', text))
  end

  h.assert_eq(#cell.outputs, 1, 'Adjacent tqdm updates should be coalesced')
  h.assert_eq(
    cell.outputs[1].text,
    '100%|██████████| 5/5 [00:05<00:00, 1.00s/it]\n',
    'Only the final progress bar state should remain'
  )
  h.assert_true(not cell.outputs[1].text:find('\r', 1, true), 'Carriage returns should not remain')
end)

h.run_test('stream_updates_remain_visible_while_running', function()
  local cell = { outputs = {} }

  output.append_output(cell, stream('stderr', '\r  0%|          | 0/5'))
  h.assert_eq(cell.outputs[1].text, '  0%|          | 0/5')

  output.append_output(cell, stream('stderr', '\r 20%|██        | 1/5'))
  h.assert_eq(#cell.outputs, 1)
  h.assert_eq(cell.outputs[1].text, ' 20%|██        | 1/5')
end)

h.run_test('ordinary_stream_lines_are_preserved', function()
  local cell = { outputs = {} }

  output.append_output(cell, stream('stdout', 'before\n'))
  output.append_output(cell, stream('stdout', '\r0%'))
  output.append_output(cell, stream('stdout', '\r100%'))
  output.append_output(cell, stream('stdout', '\nafter\n'))

  h.assert_eq(#cell.outputs, 1)
  h.assert_eq(cell.outputs[1].text, 'before\n100%\nafter\n')
end)

h.run_test('carriage_return_cursor_is_preserved_across_chunks', function()
  local cell = { outputs = {} }

  output.append_output(cell, stream('stdout', 'abcdef'))
  output.append_output(cell, stream('stdout', '\r12'))
  output.append_output(cell, stream('stdout', '34'))

  h.assert_eq(cell.outputs[1].text, '1234ef')
end)

h.run_test('different_streams_and_rich_outputs_are_not_coalesced', function()
  local cell = { outputs = {} }

  output.append_output(cell, stream('stdout', 'out'))
  output.append_output(cell, stream('stderr', 'err'))
  output.append_output(cell, {
    output_type = 'execute_result',
    data = { ['text/plain'] = '42' },
  })
  output.append_output(cell, stream('stderr', 'later'))

  h.assert_eq(#cell.outputs, 4, 'Only adjacent streams with the same name should coalesce')
  h.assert_eq(cell.outputs[1].text, 'out')
  h.assert_eq(cell.outputs[2].text, 'err')
  h.assert_eq(cell.outputs[4].text, 'later')
end)

h.run_test('clear_outputs_resets_stream_cursor_state', function()
  local cell = { id = 'output-test', outputs = {} }
  local state = { cells = { cell } }

  output.append_output(cell, stream('stderr', '\r50%'))
  h.assert_true(cell._stream_state ~= nil)

  output.clear_outputs(state, 1)

  h.assert_eq(#cell.outputs, 0)
  h.assert_eq(cell._stream_state, nil)
end)

local function with_image_backend(callback, fail_first)
  local images = require('ipynb.images')
  local state = { facade_buf = vim.api.nvim_get_current_buf() }
  local cell = { id = 'image-cache' }
  local output = { output_type = 'display_data', data = { ['image/svg+xml'] = '<svg/>' } }
  local loaded, paths = {}, {}
  local old_snacks, supports = package.loaded.snacks, images.supports_placeholders
  images.supports_placeholders = function() return true end
  package.loaded.snacks = { image = {
    terminal = { size = function() return {} end, request = function() end },
    image = { new = function(path)
      if not loaded[path] then
        table.insert(paths, path)
        local failed = fail_first and #paths == 1
        loaded[path] = {
          id = #paths, info = { size = { width = 8, height = 16 } },
          failed = function() return failed end, ready = function() return not failed end,
        }
      end
      return loaded[path]
    end },
  } }
  local ok, err = xpcall(function()
    callback(function() return images.get_image_virt_lines(state, cell, output, 1) end,
      function() images.clear_images(state, cell.id) end, paths)
  end, debug.traceback)
  package.loaded.snacks, images.supports_placeholders = old_snacks, supports
  assert(ok, err)
end

h.run_test('image transfer source survives a placement redraw', function()
  with_image_backend(function(render, clear, paths)
    assert(render())
    local path = paths[1]
    clear()
    assert(vim.fn.filereadable(path) == 1, 'Kitty may still be reading this path')
    assert(vim.uv.fs_utime(path, 100, 100))
    assert(render())
    assert(vim.uv.fs_stat(path).mtime.sec == 100, 'redraw rewrote image in place')
    clear()
  end)
end)

h.run_test('recover from a cached failed image conversion', function()
  with_image_backend(function(render, clear, paths)
    assert(render(), 'a path cached as failed needs a fresh image object')
    clear()
    assert(render())
    assert(#paths == 2, 'redraw should reuse the recovered path')
    clear()
  end, true)
end)

---A notebook cell whose rendered output is a text row and 60 image rows, far
---taller than the window
local function cell_with_tall_output()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '# %%', 'plot()' })
  local rows = { { { '┄┄┄┄', 'IpynbBorder' } }, { { 'Figure 1', 'IpynbOutput' } } }
  for r = 1, 60 do
    table.insert(rows, { { ('image row %02d'):format(r), 'IpynbImage101' } })
  end
  local cell = {
    id = 'tall-output',
    outputs = { { output_type = 'display_data', data = { ['text/plain'] = 'Figure 1' } } },
  }
  local ns = vim.api.nvim_create_namespace('notebook_outputs')
  cell.output_extmark = vim.api.nvim_buf_set_extmark(buf, ns, 1, 0, { virt_lines = rows })
  return { facade_buf = buf, cells = { cell } }
end

h.run_test('output_float_shows_rendered_rows_as_lines', function()
  local state = cell_with_tall_output()
  output.open_output_float(state, 1)
  local buf = vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)

  h.assert_eq(#lines, 61, 'One line per output row, without the separator')
  h.assert_eq(lines[1], 'Figure 1')
  h.assert_eq(lines[61], 'image row 60')
  local marks = vim.api.nvim_buf_get_extmarks(buf, -1, { 2, 0 }, { 2, -1 }, { details = true })
  h.assert_eq(marks[1] and marks[1][4].hl_group, 'IpynbImage101', 'Image rows keep their placeholder highlight')
  h.assert_eq(vim.wo.wrap, false, 'Image rows must not wrap')
  vim.cmd('close')
end)

h.run_test('output_float_scrolls_through_every_row', function()
  local state = cell_with_tall_output()
  output.open_output_float(state, 1)
  local win = vim.api.nvim_get_current_win()
  h.assert_true(vim.api.nvim_win_get_height(win) < 61, 'The output must be taller than the float')

  for n = 1, 40 do
    vim.cmd('exe "normal! \\<C-e>"')
    h.assert_eq(vim.fn.winsaveview().topline, n + 1, 'Each <C-e> scrolls one output row')
  end
  vim.cmd('normal! gg')
  local scroll = vim.wo.scroll
  vim.cmd('exe "normal! \\<C-d>"')
  h.assert_eq(vim.fn.winsaveview().topline, scroll + 1, '<C-d> scrolls half a window, not past the images')
  vim.cmd('close')
end)

---Open a notebook with one code cell for each given output, which is saved in the cell. A string is printed text.
local function open_with_outputs(outputs)
  local cells = {}
  for i, saved in ipairs(outputs) do
    cells[i] = {
      cell_type = 'code',
      id = 'cell-' .. i,
      metadata = vim.empty_dict(),
      execution_count = i,
      source = 'x = ' .. i,
      outputs = { type(saved) == 'string' and stream('stdout', saved) or saved },
    }
  end
  local path = vim.fn.tempname() .. '.ipynb'
  local notebook = { cells = cells, metadata = vim.empty_dict(), nbformat = 4, nbformat_minor = 5 }
  vim.fn.writefile({ vim.json.encode(notebook) }, path)
  return h.open_notebook_path(path)
end

---What is drawn under each cell: rows joined by "/", and by " + " if there are several marks
local function drawn(state)
  local ns = vim.api.nvim_create_namespace('notebook_outputs')
  local cells = {}
  for i in ipairs(state.cells) do
    local first, last = require('ipynb.cells').get_cell_range(state, i)
    local marks = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(state.facade_buf, ns, { first, 0 }, { last, -1 }, { details = true })) do
      local rows = {}
      for row = 2, #mark[4].virt_lines do -- the first row is the separator
        local text, group = unpack(mark[4].virt_lines[row][1])
        rows[#rows + 1] = group:match('^IpynbImage') and 'FIGURE' or text
      end
      marks[#marks + 1] = table.concat(rows, '/')
    end
    cells[i] = table.concat(marks, ' + ')
  end
  return table.concat(cells, ', ')
end

h.run_test('outputs_stay_drawn_when_cells_are_moved_and_pasted', function()
  local state = open_with_outputs({ 'A', 'B', 'C', 'D' })
  h.assert_eq(drawn(state), 'A, B, C, D')

  h.feedkeys(']]<M-j>')
  h.assert_eq(drawn(state), 'A, C, B, D', 'After moving cell 2 down')

  h.feedkeys('gg]]dd')
  h.assert_eq(drawn(state), 'A, B, D', 'After cutting cell 2')
  h.feedkeys('Gp')
  h.assert_eq(drawn(state), 'A, B, D, C', 'After pasting it at the end')
end)

h.run_test('clearing_a_converted_cell_keeps_the_other_outputs', function()
  local state = open_with_outputs({ 'A', 'B', 'C' })
  h.feedkeys(']]\\km')
  h.feedkeys('\\ky')
  h.feedkeys('\\kc')
  h.assert_eq(drawn(state), 'A, , C')
end)

---Run the real image code with a stand-in for snacks.nvim that needs time to ask the terminal
---what it supports, and to load an image. Until the terminal answers, nothing is supported.
local function with_slow_images(callback)
  local images, snacks = package.loaded['ipynb.images'], package.loaded.snacks
  local terminal, placed = nil, {}
  local callbacks = {}
  -- Needs a callback, as in snacks v2.24 to v2.29
  local function detect(callback)
    if terminal and terminal.placeholders then return callback() end
    table.insert(callbacks, assert(callback))
    if terminal then return end
    terminal = {}
    vim.defer_fn(function()
      terminal.placeholders = true
      for _, answered in ipairs(callbacks) do answered() end
    end, 30)
  end
  local function env()
    if not terminal then
      detect(function() end)
      vim.wait(1000, function() return terminal.placeholders end, 5)
    end
    return terminal
  end
  package.loaded['ipynb.images'] = nil
  package.loaded.snacks = { image = {
    placement = {},
    supports_terminal = function() return env().placeholders end,
    terminal = {
      env = env,
      detect = detect,
      size = function() end,
      request = function(request) placed[request.p] = request.a == 'p' or nil end,
    },
    image = { new = function()
      local loaded = false
      vim.defer_fn(function() loaded = true end, 30)
      return {
        id = 1, info = { size = { width = 8, height = 16 } },
        failed = function() return false end, ready = function() return loaded end,
      }
    end },
  } }
  local ok, err = xpcall(callback, debug.traceback, placed)
  package.loaded['ipynb.images'], package.loaded.snacks = images, snacks
  assert(ok, err)
end

local figure = { output_type = 'display_data', data = { ['image/svg+xml'] = '<svg/>' } }

---Add an output to a cell and draw it at once
local function receive(state, cell_idx, message)
  output.append_output(state.cells[cell_idx], message)
  output.render_outputs(state, cell_idx)
end

h.run_test('output_that_arrives_while_a_figure_loads_is_drawn_once', function()
  with_slow_images(function(placed)
    local state = open_with_outputs({ 'A', 'B', 'C' })
    h.feedkeys(']]\\kc')
    vim.defer_fn(function() receive(state, 2, stream('stdout', 'while asking the terminal')) end, 10)
    receive(state, 2, figure)
    h.assert_eq(drawn(state), 'A, FIGURE/while asking the terminal, C')

    vim.defer_fn(function() receive(state, 2, stream('stdout', 'while loading')) end, 10)
    vim.defer_fn(function() receive(state, 3, stream('stdout', '2')) end, 10)
    receive(state, 2, figure)
    h.assert_eq(drawn(state), 'A, FIGURE/while asking the terminal/FIGURE/while loading, C2')

    h.feedkeys('\\kc')
    h.assert_eq(drawn(state), 'A, , C2', 'Clearing the cell should leave nothing')
    h.assert_eq(next(placed), nil, 'The terminal should have been told to drop the figure')
  end)
end)

h.run_test('figures_of_other_cells_wait_for_the_answer_of_the_terminal', function()
  with_slow_images(function()
    local state = open_with_outputs({ 'A', 'B', 'C', 'D' })
    local before_the_answer
    vim.defer_fn(function()
      receive(state, 2, figure)
      receive(state, 3, figure)
      receive(state, 3, stream('stdout', 'after the figure'))
      receive(state, 4, stream('stdout', '2'))
      before_the_answer = drawn(state)
    end, 10)
    receive(state, 1, figure)
    h.assert_eq(before_the_answer, 'A, B, C, D2', 'Only text can be drawn before the answer')
    vim.wait(1000, function() return drawn(state):match('after') ~= nil end, 5)
    vim.wait(200)
    h.assert_eq(drawn(state), 'A/FIGURE, B/FIGURE, C/FIGURE/after the figure, D2')
  end)
end)

h.run_test('figures_wait_for_the_answer_to_a_question_that_snacks_asked', function()
  with_slow_images(function()
    local state = open_with_outputs({ 'A', 'B' })
    package.loaded.snacks.image.terminal.detect(function() end)
    receive(state, 1, figure)
    receive(state, 2, figure)
    h.assert_eq(drawn(state), 'A/FIGURE, B/FIGURE')
  end)
end)

h.run_test('the_text_in_place_of_a_figure_says_why_it_is_not_shown', function()
  local images = require('ipynb.config').get().images
  for reason, prepare in pairs({
    ['install snacks.nvim to view'] = function() package.loaded.snacks = nil end,
    ['update snacks.nvim to view'] = function() package.loaded.snacks.image = nil end,
    ["this terminal can't show images"] = function()
      package.loaded.snacks.image.supports_terminal = function() return false end
    end,
    ['images.enabled is false'] = function() images.enabled = false end,
  }) do
    with_slow_images(function()
      prepare()
      local result = { output_type = 'execute_result', data = figure.data }
      local state = open_with_outputs({ figure, result })
      local text = '[Image output - ' .. reason .. ']'
      h.assert_eq(drawn(state), text .. ', ' .. text)
      h.assert_eq(table.concat(output.build_output_text({ outputs = { figure, result } }), ', '), text .. ', ' .. text)
      h.close_all_notebooks()
    end)
    images.enabled = true
  end
end)

h.run_test('figures_are_not_lost_when_asking_the_terminal_fails', function()
  local notify_once = vim.notify_once
  for name, case in pairs({
    ['detect raises an error'] = { detect = function() error('broken') end, expected = 'FIGURE', warnings = 1 },
    ['supports_terminal raises an error'] = { supports = function() error('broken') end, warnings = 1,
      expected = '[Image output - snacks.nvim could not ask the terminal]' },
    ['the terminal never answers'] = { detect = function() end, supports = function() return false end,
      expected = "[Image output - this terminal can't show images]", warnings = 0 },
  }) do
    local warnings = {}
    vim.notify_once = function(message) warnings[message] = true end
    local ok, err = pcall(with_slow_images, function()
      local image = package.loaded.snacks.image
      local supports = image.supports_terminal
      image.terminal.detect = case.detect or image.terminal.detect
      image.supports_terminal = case.supports or supports
      local state = open_with_outputs({ 'A', 'B' })
      vim.defer_fn(function() receive(state, 2, figure) end, 10)
      local start = vim.uv.now()
      receive(state, 1, figure)
      vim.wait(3000, function() return drawn(state):match('B/') ~= nil end, 5)
      h.assert_eq(drawn(state), ('A/%s, B/%s'):format(case.expected, case.expected), name)
      h.assert_eq(vim.tbl_count(warnings), case.warnings, 'Warnings when ' .. name)
      vim.uv.update_time()
      h.assert_true(vim.uv.now() - start < 3000, 'It should not wait again for each figure when ' .. name)

      image.supports_terminal = supports
      receive(state, 1, figure)
      h.assert_eq(drawn(state):match('^A/.-, '), 'A/FIGURE/FIGURE, ', 'Figures should work again after ' .. name)
      h.close_all_notebooks()
    end)
    vim.notify_once = notify_once
    assert(ok, err)
  end
end)

h.run_test('a_figure_that_raises_an_error_does_not_stop_the_ones_after_it', function()
  with_slow_images(function()
    local state = open_with_outputs({ 'A', 'B', 'C' })
    local new, notify, errors = package.loaded.snacks.image.image.new, vim.notify, {}
    local loads = 0
    package.loaded.snacks.image.image.new = function(...)
      loads = loads + 1
      if loads == 2 then error('no space left on device') end
      return new(...)
    end
    vim.notify = function(message) table.insert(errors, message) end
    vim.defer_fn(function()
      receive(state, 2, figure)
      receive(state, 3, figure)
    end, 10)
    local ok, err = pcall(receive, state, 1, figure)
    vim.wait(1000, function() return drawn(state):match('C/') ~= nil and #errors > 0 end, 5)
    vim.notify = notify
    assert(ok, err)
    h.assert_eq(drawn(state), 'A/FIGURE, B, C/FIGURE')
    h.assert_eq(#errors, 1)
    h.assert_true(errors[1]:match('no space left') ~= nil, errors[1])
  end)
end)

h.run_test('output_is_drawn_again_after_a_figure_raised_an_error', function()
  with_slow_images(function()
    local state = open_with_outputs({ 'A' })
    package.loaded.snacks.image.image.new = function() error('no space left on device') end
    h.assert_false(pcall(receive, state, 1, figure), 'The error should be reported')

    h.feedkeys('\\kc')
    receive(state, 1, stream('stdout', 'next run'))
    h.assert_eq(drawn(state), 'next run')
  end)
end)

---What is drawn of an output with more than 60 numbered lines
---@param text string In front of each number
---@param count number
---@param notice string|nil Row that says how much is missing
local function long_output(text, count, notice)
  local rows = {}
  for i = 1, count do
    if i <= 20 or i > count - 20 then rows[#rows + 1] = text .. i end
    if i == 20 then rows[#rows + 1] = ('┄┄┄ %d lines hidden, <leader>ko shows them ┄┄┄'):format(count - 40) end
    if i == 20 then rows[#rows + 1] = notice end
  end
  return table.concat(rows, '/')
end

---Start a stand-in for the kernel bridge
---@return fun(cell_id: string, message: table) deliver Passes on an output message, which is handled when the event loop runs
local function connect(state)
  local jobstart, deliver = vim.fn.jobstart, nil
  vim.fn.jobstart = function(_, opts)
    local job = jobstart({ 'cat' }) -- ends when the notebook is closed
    deliver = function(cell_id, message)
      opts.on_stdout(job, { vim.json.encode({ type = 'output', cell_id = cell_id, output = message }), '' })
    end
    return job
  end
  local ok, started = pcall(require('ipynb.kernel').start_bridge, state, vim.v.progpath)
  vim.fn.jobstart = jobstart
  assert(ok and started, 'The bridge should start')
  return deliver
end

---Wait for output to be drawn, without pressing a key
local function wait_until_drawn(state, expected, message)
  vim.wait(5000, function() return drawn(state) == expected end, 5)
  h.assert_eq(drawn(state), expected, message)
end

h.run_test('output_in_many_pieces_is_drawn_a_few_times', function()
  for _, ending in ipairs({ '\n', ' ' }) do
    local state = open_with_outputs({ 'A', 'B' })
    local deliver = connect(state)
    h.feedkeys('\\kc')

    local set_extmark, ns, draws = vim.api.nvim_buf_set_extmark, vim.api.nvim_create_namespace('notebook_outputs'), 0
    vim.api.nvim_buf_set_extmark = function(buf, namespace, ...)
      draws = draws + (namespace == ns and 1 or 0)
      return set_extmark(buf, namespace, ...)
    end
    local start, text = vim.uv.hrtime(), {}
    for i = 1, 1000 do
      text[i] = 'piece ' .. i .. ending
      deliver('cell-1', stream('stdout', text[i]))
      vim.wait(0) -- handle it before the next one comes
    end
    -- At most one in 50 ms is expected, however many pieces come. Twice that allows for timers that are early.
    local allowed = (vim.uv.hrtime() - start) / 1e6 / 25 + 1
    vim.api.nvim_buf_set_extmark = set_extmark

    h.assert_true(draws >= 1 and draws <= allowed, ('Drawn %d times, %.1f allowed'):format(draws, allowed))
    h.assert_eq(state.cells[1].outputs[1].text, table.concat(text))
    local expected = ending == '\n' and long_output('piece ', 1000) or table.concat(text)
    wait_until_drawn(state, expected .. ', B', 'The last piece should appear')
    h.close_all_notebooks()
  end
end)

h.run_test('adding_a_piece_does_not_process_all_earlier_output', function()
  for name, line in pairs({
    ['many lines'] = ('x'):rep(35) .. '\n',
    ['one long line'] = ('x'):rep(36),
    ['many colored lines'] = ('\27[32mx\27[0m'):rep(4) .. '\n',
    ['one long colored line'] = ('\27[32mx\27[0m'):rep(4),
  }) do
    local cell, printed = {}, line:rep(3000)
    output.append_output(cell, stream('stdout', printed))

    -- Memory use is a measure of the work that does not depend on the speed of the machine.
    -- The new text itself needs one copy, and a list of its characters takes at least eight.
    collectgarbage()
    collectgarbage('stop')
    local before = collectgarbage('count')
    for _ = 1, 10 do
      output.append_output(cell, stream('stdout', line))
    end
    local copies = (collectgarbage('count') - before) * 1024 / 10 / #printed
    collectgarbage('restart')

    h.assert_true(copies < 4, ('%s: each piece needed the memory of %.1f copies'):format(name, copies))
    h.assert_eq(cell.outputs[1].text, printed .. line:rep(10))
  end
end)

---Apply carriage returns and so on to one character at a time. Escape sequences are just characters here.
local function expected_text(chars)
  local done, line, cursor = {}, {}, 0
  for _, char in ipairs(chars) do
    if char == '\n' then
      table.insert(done, table.concat(line) .. char)
      line, cursor = {}, 0
    elseif char == '\r' then
      cursor = 0
    elseif char == '\b' then
      if cursor > 0 then
        table.remove(line, cursor)
        cursor = cursor - 1
      end
    elseif char ~= '\0' then
      cursor = cursor + 1
      line[cursor] = char
    end
  end
  return table.concat(done) .. table.concat(line)
end

h.run_test('text_does_not_depend_on_how_it_is_split_into_pieces', function()
  local alphabet = { 'a', 'b', ' ', '\t', 'é', '█', '日', '👩', '\226\128\141', '\204\129', '\r', '\r', '\b', '\n', '\0' }
  for seed = 1, 2000 do
    math.randomseed(seed)
    local cell, chars, piece = {}, {}, ''
    for i = 1, 40 do
      chars[i] = alphabet[math.random(#alphabet)]
      piece = piece .. chars[i]
      if i == 40 or math.random(4) == 1 then
        output.append_output(cell, stream('stdout', piece))
        piece = ''
      end
    end
    h.assert_eq(cell.outputs[1].text, expected_text(chars), vim.inspect(chars))
  end
end)

---A slow and simple terminal: shows rows of characters, each with its color
---@param text string
---@return string
local function on_a_terminal(text)
  local codes = {
    [''] = { color = '', bold = '' }, ['0'] = { color = '', bold = '' }, ['1'] = { bold = '!' }, ['22'] = { bold = '' },
    ['31'] = { color = 'red' }, ['32'] = { color = 'green' }, ['orange'] = { color = 'orange' }, ['39'] = { color = '' },
  }
  local rows, row, cursor, style = {}, {}, 0, { color = '', bold = '' }
  while text ~= '' do
    local sequence, last = text:match('^\27%[([%d;]*)([A-Za-z])')
    local link = text:match('^\27%][^\a]*\a')
    local char = vim.fn.strcharpart(text, 0, 1)
    text = text:sub(1 + #(link or sequence and '\27[' .. sequence .. last or char))
    if last == 'm' then
      for _, code in ipairs(vim.split(sequence:gsub('38;5;214', 'orange'), ';')) do
        style = vim.tbl_extend('force', style, codes[code] or { color = code })
      end
    elseif last == 'K' then
      row = vim.list_slice(row, 1, cursor)
    elseif char == '\n' then
      table.insert(rows, table.concat(row, ' '))
      row, cursor = {}, 0
    elseif char == '\r' then
      cursor = 0
    elseif char == '\b' then
      table.remove(row, cursor)
      cursor = math.max(cursor - 1, 0)
    elseif not sequence and not link then
      cursor = cursor + 1
      row[cursor] = char .. style.color .. style.bold
    end
  end
  return table.concat(rows, '\n') .. '\n' .. table.concat(row, ' ')
end

h.run_test('colored_text_is_saved_as_a_terminal_shows_it', function()
  local parts = {
    'a', 'bc', ' ', '█', '日', '\27[31m', '\27[1;32m', '\27[38;5;214m', '\27[39m', '\27[22m', '\27[0m', '\27[m',
    '\27[31mr\27[0m', '\27[1;32mg\27[39m', '\27[K', '\r\27[K', '\27[A', '\27]8;;http://a.b\a', '\r', '\r', '\r', '\b', '\n',
  }
  local right, same = 0, 0
  for seed = 1, 1000 do
    math.randomseed(seed)
    local text = ''
    for _ = 1, 12 do text = text .. parts[math.random(#parts)] end
    local chars = vim.fn.split(text, '\\zs')

    -- In one piece, with a cut in any place, and in as many pieces as possible
    local saved
    for cut = 0, #chars do
      local cell = {}
      local pieces = cut == 0 and chars or { table.concat(chars, '', 1, cut), table.concat(chars, '', cut + 1) }
      for _, piece in ipairs(pieces) do output.append_output(cell, stream('stdout', piece)) end
      saved = saved or cell.outputs[1].text
      h.assert_eq(cell.outputs[1].text, saved, ('%s, cut %d'):format(vim.inspect(text), cut))
    end
    h.assert_eq(on_a_terminal(saved), on_a_terminal(text), vim.inspect(text))

    -- Treating codes as characters is right too when they cover codes of the same length
    local as_characters = expected_text(chars)
    if on_a_terminal(as_characters) == on_a_terminal(text) then
      right, same = right + 1, same + (saved == as_characters and 1 or 0)
    end
  end
  -- The others differ in codes that have no effect, because the text they were for is gone
  h.assert_true(right > 300 and same / right > 0.9, ('%d of %d streams are saved in the same way'):format(same, right))
end)

h.run_test('only_text_that_is_overwritten_loses_its_color', function()
  for _, case in ipairs({
    { '2/9 \27[32m####\27[0m', '1/9 \27[32m####\27[0m', '\r2/9' },
    { '/ Installing \27[1mnumpy\27[0m', '| Installing \27[1mnumpy\27[0m', '\r/' },
    { 'X\27[31m123456789\27[0m', '\27[31m0123456789\27[0m\r', 'X' },
    { '\27[1mNO\27[0m \27[31mfail\27[0m', '\27[32mOK\27[0m \27[31mfail\27[0m', '\r\27[1mNO\27[0m' },
    { '\27[31mX\27[0m\27[31med\n\27[0mnext', '\27[31mred\r', 'X\27[0m\n', 'next' }, -- X is red, "next" is not
    { 'XY\27]8;;http://a.b\27\\nk\27]8;;\27\\ end', '\27]8;;http://a.b\27\\link\27]8;;\27\\ end\r', 'X', 'Y' },
    { '\27[Kstep 11 ok\n', 'step 10 done\r', '\27[Kstep 11 ok\n' },
    { '\27[2KDone', 'Downloading \27[32m100%\27[0m\r\27', '[2KDone' },
  }) do
    local cell = {}
    for i = 2, #case do output.append_output(cell, stream('stdout', case[i])) end
    h.assert_eq(cell.outputs[1].text, case[1])
  end

  local cell = { outputs = { stream('stdout', '\27[31m| Installing\27[39m \27[1mnumpy\27[0m') } }
  for i = 1, 100 do
    output.append_output(cell, stream('stdout', '\r' .. (i % 2 == 0 and '\27[31m|\27[39m' or '\27[32m/\27[0m')))
  end
  h.assert_eq(cell.outputs[1].text, '\27[31m|\27[39m\27[31m Installing\27[39m \27[1mnumpy\27[0m', 'The codes of earlier updates should not add up')
end)

h.run_test('pieces_continue_text_that_was_not_streamed', function()
  local cell = { outputs = { stream('stdout', { 'saved\n', 'line' }) } }
  output.append_output(cell, stream('stdout', '\bk\rL'))
  h.assert_eq(cell.outputs[1].text, 'saved\nLink')

  cell.outputs = { stream('stdout', 'x') } -- the cursor is not where it was in the text above
  output.append_output(cell, stream('stdout', '\by'))
  h.assert_eq(cell.outputs[1].text, 'y')
end)

h.run_test('nul_in_printed_text_does_nothing', function()
  local state = open_with_outputs({ 'A', 'B' })
  local deliver = connect(state)
  h.feedkeys('\\kc')
  deliver('cell-1', stream('stdout', 'before\0after\n'))
  wait_until_drawn(state, 'beforeafter, B')
  deliver('cell-1', stream('stdout', 'next\0\n'))
  wait_until_drawn(state, 'beforeafter/next, B')
end)

h.run_test('output_goes_to_its_cell_when_cells_change_meanwhile', function()
  local state = open_with_outputs({ 'A', 'B', 'C' })
  local deliver = connect(state)
  h.feedkeys(']]')
  deliver('cell-2', stream('stdout', '1'))
  h.feedkeys('<M-j>')
  wait_until_drawn(state, 'A, C, B1', 'Moved before the output was added')

  deliver('cell-2', stream('stdout', '2'))
  vim.wait(0)
  h.feedkeys('<M-k>')
  wait_until_drawn(state, 'A, B12, C', 'Moved after the output was added')

  deliver('cell-2', stream('stdout', '3'))
  vim.wait(0)
  h.feedkeys('\\kc')
  vim.wait(150)
  h.assert_eq(drawn(state), 'A, , C', 'Cleared output should not come back')
  deliver('cell-2', stream('stdout', '4'))
  wait_until_drawn(state, 'A, 4, C')

  deliver('cell-2', stream('stdout', '5'))
  vim.wait(0)
  deliver('cell-2', stream('stdout', '6'))
  h.feedkeys('dd')
  vim.wait(150)
  h.assert_eq(drawn(state), 'A, C')
end)

h.run_test('pieces_that_arrive_together_are_added_together', function()
  local state = open_with_outputs({ 'A', 'B' })
  local deliver = connect(state)
  h.feedkeys('\\kC')

  local append_output, added = output.append_output, 0
  output.append_output = function(...)
    added = added + 1
    return append_output(...)
  end
  for _, piece in ipairs({
    { 1, 'stdout', 'a' }, { 1, 'stdout', 'b' }, { 1, 'stderr', 'c' }, { 1, 'stdout', 'd' }, { 2, 'stdout', 'e' }, { 1, 'stdout', 'f\n' },
  }) do
    deliver('cell-' .. piece[1], stream(piece[2], piece[3]))
  end
  deliver('cell-1', { output_type = 'execute_result', data = { ['text/plain'] = '42' } })
  deliver('cell-1', stream('stdout', 'g'))
  vim.wait(200)
  output.append_output = append_output

  h.assert_eq(drawn(state), 'ab/c/df/Out: 42/g, e', 'Other output in between keeps pieces apart')
  h.assert_eq(added, 7, 'Only "a" and "b" can be added together')
end)

h.run_test('slow_drawings_are_further_apart', function()
  local state = open_with_outputs({ 'A' })
  local deliver = connect(state)
  local clock, defer_fn, cpu_time, delay = os.clock, vim.defer_fn, 0, nil
  os.clock = function()
    cpu_time = cpu_time + 0.1 -- a drawing seems to take 100 ms
    return cpu_time
  end
  vim.defer_fn = function(fn, ms)
    delay = ms
    return defer_fn(fn, 0)
  end
  deliver('cell-1', stream('stdout', '1'))
  vim.wait(1000, function() return delay end)
  os.clock, vim.defer_fn = clock, defer_fn
  h.assert_true(delay and delay > 300, 'Neovim should be free most of the time, but the delay was ' .. tostring(delay))
end)

h.run_test('output_window_shows_output_that_is_not_drawn_yet', function()
  local state = open_with_outputs({ 'A' })
  local deliver = connect(state)
  deliver('cell-1', stream('stdout', '\n1'))
  vim.wait(0)
  deliver('cell-1', stream('stdout', '\n2'))
  vim.wait(0)
  h.feedkeys('\\ko')
  h.assert_eq(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '/'), 'A/1/2')
end)

h.run_test('figure_followed_by_thousands_of_pieces', function()
  with_slow_images(function()
    local state = open_with_outputs({ 'A', 'B' })
    local deliver = connect(state)
    h.feedkeys('\\kc')
    deliver('cell-1', figure)
    for i = 1, 3000 do
      deliver('cell-1', stream('stdout', 'piece ' .. i .. '\n'))
    end
    wait_until_drawn(state, 'FIGURE/' .. long_output('piece ', 3000) .. ', B')
  end)
end)

---Press the keys that open the output window and copy its text
---@return string shown Rows of the window, joined by "/"
---@return string copied
local function output_window()
  h.feedkeys('\\ko')
  local shown = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '/')
  vim.fn.setreg('"', '')
  h.feedkeys('Y')
  h.feedkeys('q')
  return shown, vim.fn.getreg('"')
end

h.run_test('every_line_of_an_error_or_result_has_its_own_row', function()
  local state = open_with_outputs({
    {
      output_type = 'error',
      ename = 'ValueError',
      evalue = 'first\nsecond',
      traceback = {
        '\27[31m-----\27[39m',
        '\27[36mCell In[1], line 2\27[39m\n\27[32m      1\27[39m x = 1\n\27[32m----> 2\27[39m f(x)\n',
        '\27[31mValueError\27[39m: first\nsecond',
      },
    },
    { output_type = 'error', ename = 'KeyError', evalue = '1', traceback = {} },
    { output_type = 'execute_result', metadata = vim.empty_dict(), data = { ['text/html'] = { '<b>1</b>', '2' } } },
  })
  local rows = {
    'ValueError: first/second/-----/Cell In[1], line 2/      1 x = 1/----> 2 f(x)//ValueError: first/second',
    'KeyError: 1',
    'Out: {/       ["text/html"] = { "<b>1</b>", "2" }/     }',
  }
  h.assert_eq(drawn(state), table.concat(rows, ', '))

  local shown, copied = output_window()
  h.assert_eq(shown, rows[1], 'The output window should show the same rows')
  h.assert_eq(copied, (rows[1]:gsub('/', '\n')))
end)

h.run_test('escape_sequences_are_hidden_but_saved', function()
  local printed = '\27[31mRED\27[0m plain \27[1;38;5;2mGREEN\27[m\n'
    .. '\27[?25l\27[2K\27[1Gline\27[A \27]8;;http://a.b\alink\27]8;;\a \27]8;;http://a.b\27\\two\27]8;;\27\\ \27(Bend\27[?25h\n'
    .. 'a\27[31\nb\27[\nc\27\n\27é' -- not complete
  local shown = 'RED plain GREEN/line link two end/a/b/c/é'
  for _, message in ipairs({
    stream('stdout', printed),
    { output_type = 'display_data', data = { ['text/plain'] = printed } },
    { output_type = 'execute_result', data = { ['text/plain'] = printed } },
    { output_type = 'error', ename = 'E', evalue = '\27[1mbold\27[0m', traceback = { printed } },
  }) do
    message.metadata = message.output_type ~= 'error' and message.output_type ~= 'stream' and vim.empty_dict() or nil
    local state = open_with_outputs({ 'A' })
    local deliver = connect(state)
    h.feedkeys('\\kc')
    deliver('cell-1', vim.deepcopy(message))
    local rows = shown
    if message.output_type == 'execute_result' then rows = 'Out: ' .. shown:gsub('/', '/     ') end
    if message.output_type == 'error' then rows = 'E: bold/' .. shown end
    wait_until_drawn(state, rows)

    local window, copied = output_window()
    h.assert_eq(window, rows, 'The output window should show the same rows')
    h.assert_eq(copied, ((message.output_type == 'error' and rows or shown):gsub('/', '\n')))

    vim.cmd('silent write')
    local saved = vim.json.decode(table.concat(vim.fn.readfile(state.source_path), '\n')).cells[1].outputs[1]
    local text = saved.text or saved.traceback or saved.data['text/plain']
    h.assert_eq(type(text) == 'table' and table.concat(text) or text, printed, 'The file should keep the escape sequences')
    h.close_all_notebooks()
  end
end)

h.run_test('colored_progress_bars_stay_on_one_clean_row', function()
  local function bar(step)
    return ('\27[1m%d/9\27[0m \27[32m%s\27[0m\27[37m%s\27[0m'):format(step, ('━'):rep(step), ('━'):rep(9 - step))
  end
  for name, back in pairs({ tqdm = '\r', keras = ('\b'):rep(13) .. '\r', spinner = ('\b'):rep(13) }) do
    local cell = {}
    for step = 1, 9 do
      for piece in (back .. bar(step)):gmatch('..?.?') do -- cuts through sequences, and through characters
        output.append_output(cell, stream('stderr', piece))
      end
    end
    output.append_output(cell, stream('stderr', '\n'))
    h.assert_eq(cell.outputs[1].text, bar(9) .. '\n', name .. ': only the last state should be kept')
    h.assert_eq(output.build_output_text(cell)[1], '9/9 ━━━━━━━━━')
  end

  local cell = {}
  for _, piece in ipairs({ '\27[31m0123456789\27[0m\r', '\27[3', '1mAB\27[0m' }) do
    output.append_output(cell, stream('stdout', piece))
  end
  h.assert_eq(output.build_output_text(cell)[1], 'AB23456789', 'Only two characters should be overwritten')
end)

h.run_test('rows_of_a_result_line_up', function()
  local function result(text)
    return { output_type = 'execute_result', metadata = vim.empty_dict(), data = { ['text/plain'] = text } }
  end
  local frame = { '     名前  b\n', '0  日本語  3\n', '1       x  4' }
  local state = open_with_outputs({ result(frame), result('42'), result('a = ' .. ('x'):rep(300) .. '\nb = 1') })
  h.assert_eq(drawn(state), 'Out:      名前  b/     0  日本語  3/     1       x  4, Out: 42, Out: a = '
    .. ('x'):rep(300) .. '/     b = 1')

  -- Where the last column ends on screen, and where rows start that are cut at the window edge
  vim.cmd('redraw')
  local ends, starts = {}, {}
  for row = 1, vim.o.lines do
    local line = ''
    for col = 1, vim.o.columns do
      local char = vim.fn.screenstring(row, col)
      if char == '=' and line:match('^[Out: │]*[ab] $') then table.insert(starts, col) end
      line = line .. char
    end
    if line:find('名前') or line:find('日本語') or line:find(' x  4') then
      table.insert(ends, vim.fn.strdisplaywidth((line:match('^(.-[b34])%s*$'))))
    end
  end
  h.assert_eq(#ends, 3)
  h.assert_true(ends[1] == ends[2] and ends[2] == ends[3], 'Columns should line up: ' .. vim.inspect(ends))
  h.assert_eq(#starts, 2)
  h.assert_eq(starts[1], starts[2])

  local shown, copied = output_window()
  h.assert_eq(shown, 'Out:      名前  b/     0  日本語  3/     1       x  4')
  h.assert_eq(copied, table.concat(frame), 'Only the result itself should be copied')
end)

h.run_test('output_of_a_notebook_that_was_closed_is_not_drawn_in_the_next_one', function()
  local state = open_with_outputs({ 'A' })
  local deliver = connect(state)
  deliver('cell-1', stream('stdout', '1'))
  vim.wait(0)
  deliver('cell-1', stream('stdout', '2')) -- waits for the next drawing
  vim.wait(0)
  vim.cmd('bdelete! | edit ' .. vim.fn.fnameescape(state.source_path))
  vim.wait(150)

  local reopened = h.get_state()
  h.assert_eq(reopened.facade_buf, state.facade_buf, 'Neovim should use the same buffer again')
  h.assert_eq(drawn(reopened), 'A')
  h.feedkeys('\\kc')
  h.assert_eq(drawn(reopened), '', 'Clearing the cell should leave nothing')
end)

---Number of screen rows that show a row of the long output
local function visible_rows()
  vim.cmd('redraw')
  local count = 0
  for row = 1, vim.o.lines do
    local text = ''
    for col = 1, 20 do
      text = text .. vim.fn.screenstring(row, col)
    end
    if text:find('row %d') then count = count + 1 end
  end
  return count
end

h.run_test('cleared_output_leaves_the_screen_when_it_ran_past_the_window', function()
  local rows = {}
  for i = 1, vim.o.lines * 2 do
    rows[i] = 'row ' .. i
  end
  for _, clear in ipairs({ '\\kc', '\\kC', '<CR>\\kc' }) do
    local state = open_with_outputs({ 'A', table.concat(rows, '\n'), 'C' })
    h.feedkeys(']]')
    h.assert_true(visible_rows() > 0, 'The output should be on screen')
    h.feedkeys(clear)
    h.assert_eq(visible_rows(), 0, 'Rows left on screen after ' .. clear)
    h.assert_eq(#state.cells[2].outputs, 0)
    h.close_all_notebooks()
  end
end)

h.run_test('output_of_a_cell_that_redo_converts_leaves_the_screen', function()
  local rows = {}
  for i = 1, vim.o.lines do
    rows[i] = 'row ' .. i
    local state = open_with_outputs({ 'A', table.concat(rows, '\n'), 'C' })
    h.feedkeys(']]\\km')
    h.undo()
    h.assert_true(visible_rows() > 0, 'The output should be on screen')
    h.redo()
    h.assert_eq(state.cells[2].type, 'markdown')
    h.assert_eq(visible_rows(), 0, 'Rows left on screen of ' .. i)
    h.close_all_notebooks()
  end
end)

---Get numbered lines
local function numbered(text, first, last)
  local lines = {}
  for i = first, last do lines[#lines + 1] = text .. i .. '\n' end
  return table.concat(lines)
end

h.run_test('only_the_first_and_last_lines_of_a_long_output_are_drawn', function()
  local lines = numbered('line ', 1, 61)
  local state = open_with_outputs({
    numbered('line ', 1, 60), lines,
    { output_type = 'execute_result', metadata = vim.empty_dict(), data = { ['text/plain'] = lines } },
    { output_type = 'error', ename = 'E', evalue = 'line 1', traceback = { (lines:gsub('^line 1\n', ''):gsub('^', '\27[31m')) } },
    ('é'):rep(100000),
  })
  local rows = vim.split(drawn(state), ', ')
  h.assert_eq(rows[1], (numbered('line ', 1, 60):gsub('\n', '/'):gsub('/$', '')), '60 lines are drawn')
  h.assert_eq(rows[2] .. ', ' .. rows[3], long_output('line ', 61))
  local result = rows[4] .. ', ' .. rows[5]
  h.assert_eq(result, 'Out: ' .. long_output('line ', 61):gsub('/line', '/     line'))
  h.assert_eq(rows[6] .. ', ' .. rows[7], 'E: ' .. long_output('line ', 61))
  h.assert_true(#rows[8] < 11000, 'The part of a row that fits in no window should not be drawn')
  h.assert_true(rows[8]:find('^[é]+$') ~= nil and vim.fn.strchars(rows[8]) * 2 == #rows[8], 'A character was cut in half')

  for cell, expected in pairs({ [2] = lines, [3] = lines, [5] = ('é'):rep(100000) }) do
    vim.api.nvim_win_set_cursor(0, { require('ipynb.cells').get_content_range(state, cell) + 1, 0 })
    local shown, copied = output_window()
    h.assert_eq(copied, (expected:gsub('\n$', '')), 'Y should copy all of it')
    if cell == 3 then expected = 'Out: ' .. expected:gsub('\n', '\n     '):gsub(' +$', '') end
    h.assert_eq(shown, (expected:gsub('\n$', ''):gsub('\n', '/')), 'The output window should show all of it')
  end
end)

h.run_test('hidden_lines_name_the_command_if_there_is_no_key', function()
  local keymaps = require('ipynb.config').get().keymaps
  local key = keymaps.open_output
  for _, disabled in ipairs({ false, '' }) do
    keymaps.open_output = disabled
    local state = open_with_outputs({ numbered('line ', 1, 201) })
    keymaps.open_output = key
    h.assert_eq(drawn(state), (long_output('line ', 201):gsub('<leader>ko', ':NotebookOutput')))
  end
end)

h.run_test('output_window_shows_hidden_text_and_figures_in_order', function()
  with_slow_images(function()
    local state = open_with_outputs({ numbered('a', 1, 300) })
    receive(state, 1, figure)
    receive(state, 1, stream('stdout', 'between'))
    receive(state, 1, figure)
    receive(state, 1, stream('stdout', numbered('b', 1, 400)))
    h.assert_eq(drawn(state), long_output('a', 300) .. '/FIGURE/between/FIGURE/' .. long_output('b', 400))

    h.feedkeys('\\ko')
    local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    local groups = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_create_namespace('notebook_outputs'), 0, -1, { details = true })) do
      groups[#groups + 1] = (mark[2] + 1) .. ' ' .. mark[4].hl_group:gsub('%d+', '')
    end
    h.feedkeys('q')
    h.assert_eq(table.concat(groups, ', '), '1 IpynbOutput, 301 IpynbImage, 302 IpynbOutput, 303 IpynbImage, 304 IpynbOutput')
    lines[301], lines[303] = 'FIGURE', 'FIGURE'
    h.assert_eq(table.concat(lines, '\n') .. '\n', numbered('a', 1, 300) .. 'FIGURE\nbetween\nFIGURE\n' .. numbered('b', 1, 400))
  end)
end)

---Add up what a cell keeps and what it says is missing
---@return number lines, number bytes, number outputs, number notices
local function printed(cell)
  local lines, bytes, outputs, notices = 0, 0, 0, 0
  for _, out in ipairs(cell.outputs) do
    local missing = out.output_type == 'stream' and out.text:match('^%[Too much output. Missing here: (.*)%]\n$')
    if missing then
      notices = notices + 1
      lines = lines + (missing:match('(%d+) lines') or 0)
      bytes = bytes + (missing:match('([%d.]+) MB') or 0) * 1e6
      outputs = outputs + (missing:match('(%d+) outputs') or 0)
    elseif out.output_type == 'stream' then
      lines = lines + select(2, out.text:gsub('\n', ''))
      bytes = bytes + #out.text
    else
      outputs = outputs + 1
    end
  end
  return lines, bytes, outputs, notices
end

---Get what a cell has printed, from one of its outputs on
local function text_from(cell, first)
  local texts = {}
  for i = first, #cell.outputs do texts[#texts + 1] = cell.outputs[i].text end
  return table.concat(texts)
end

h.run_test('a_cell_that_prints_without_end_keeps_the_start_and_the_end', function()
  local cell, count = {}, 0
  for _ = 1, 25 do
    -- The last line of each piece is not complete
    local piece = (count == 0 and '' or '\n') .. numbered('', count + 1, count + 50000):sub(1, -2)
    output.append_output(cell, stream('stdout', piece))
    count = count + 50000
    if count == 1000000 then
      h.assert_eq(text_from(cell, 1), (numbered('', 1, count):sub(1, -2)), 'A million lines should be complete')
      h.assert_false(output.is_cut(cell))
    end
    if count == 150000 then h.assert_eq(#cell.outputs, 1) end
  end
  h.assert_true(output.is_cut(cell))
  local lines, _, _, notices = printed(cell)
  h.assert_eq(notices, 1)
  h.assert_eq(lines, count - 1, 'Every line should be there or be counted as missing')
  h.assert_eq(cell.outputs[1].text:sub(1, 4), '1\n2\n')
  local notice = 1
  while cell.outputs[notice].name ~= 'stderr' do notice = notice + 1 end
  local kept_end = text_from(cell, notice + 1)
  local first = tonumber(kept_end:match('^%d+'))
  h.assert_eq(kept_end, (numbered('', first, count):sub(1, -2)), 'The end should have no gap')
  h.assert_true(count - first > 40000, 'More than 40000 lines of the end should be kept')
end)

h.run_test('every_kind_of_endless_output_is_cut_once', function()
  local wide = ('é'):rep(500) .. '\n'
  for name, case in pairs({
    ['wide lines'] = { times = 60, message = function() return stream('stdout', wide:rep(1000)) end, bytes = 60 * 1001000 },
    ['one line'] = { times = 60, message = function() return stream('stdout', ('é'):rep(500000)) end, bytes = 60 * 1000000 },
    ['both streams'] = { times = 12000, message = function(i) return stream(i % 2 == 0 and 'stdout' or 'stderr', 'x\n') end, lines = 12000 },
    ['displays'] = { times = 12000, message = function(i)
      return { output_type = 'display_data', data = { ['text/plain'] = tostring(i) }, metadata = {} }
    end, outputs = 12000 },
    ['figures'] = { times = 300, message = function()
      return { output_type = 'display_data', data = { ['image/png'] = ('A'):rep(1000000) .. math.random() }, metadata = {} }
    end, outputs = 300 },
  }) do
    local cell = {}
    for i = 1, case.times do output.append_output(cell, case.message(i)) end
    output.append_output(cell, { output_type = 'error', ename = 'KeyboardInterrupt', evalue = '', traceback = {} })
    local lines, bytes, outputs, notices = printed(cell)
    h.assert_eq(notices, 1, name)
    h.assert_eq(cell.outputs[#cell.outputs].ename, 'KeyboardInterrupt', name)
    h.assert_eq(outputs - 1, case.outputs or 0, name)
    if case.lines then h.assert_eq(lines, case.lines, name) end
    if case.bytes then h.assert_true(math.abs(bytes - case.bytes) < 60000, ('%s: %d bytes'):format(name, bytes)) end
    local size = #vim.json.encode(cell.outputs)
    h.assert_true(size < 130e6 and (name == 'figures' or size < 30e6), ('%s: %d bytes are kept'):format(name, size))
    for _, out in ipairs(cell.outputs) do
      if out.output_type == 'stream' then h.assert_eq(vim.str_utf_pos(out.text:sub(1, 2))[1], 1, name) end
    end
  end
end)

h.run_test('a_progress_bar_after_too_much_output_stays_on_one_row', function()
  local cell = {}
  output.append_output(cell, stream('stderr', ('\n'):rep(1000001) .. '  0%'))
  for percent = 1, 100 do output.append_output(cell, stream('stderr', ('\r%3d%%'):format(percent))) end
  h.assert_eq(#cell.outputs, 2)
  h.assert_eq(cell.outputs[2].text, '100%')
end)

h.run_test('what_the_bridge_dropped_is_counted_and_shown', function()
  local state = open_with_outputs({ 'A' })
  local cell = state.cells[1]
  h.feedkeys('\\kc')
  output.append_output(cell, stream('stdout', numbered('start ', 1, 300)))
  output.append_output(cell, stream('stdout', 'half a line, more\n' .. numbered('middle ', 1, 5)), { lines = 41, text = 1500000 })
  output.append_output(cell, stream('stderr', numbered('end ', 1, 300)), { lines = 100, text = 500000, outputs = 7 })
  output.render_outputs(state, 1)
  local notice = '[Too much output. Missing here: 7 outputs, 148 lines, 2.0 MB of text]'
  local rows = vim.split(drawn(state), '/')
  h.assert_eq(#rows, 42)
  h.assert_eq(rows[21], '┄┄┄ 560 lines hidden, <leader>ko shows them ┄┄┄')
  h.assert_eq(rows[22], notice)
  h.assert_eq(rows[42], 'end 300')
  h.assert_eq(#cell.outputs, 3, 'There should be one notice, which nothing is added to')

  vim.cmd('silent write')
  local saved = vim.json.decode(table.concat(vim.fn.readfile(state.source_path), '\n')).cells[1].outputs
  h.assert_eq(table.concat(saved[2].text), notice .. '\n' .. numbered('end ', 2, 300))
  h.feedkeys('\\kc')
  output.append_output(cell, stream('stdout', 'next run'))
  output.render_outputs(state, 1)
  h.assert_eq(drawn(state), 'next run')
end)

h.run_test('long_text_goes_on_in_a_new_output_only_after_a_whole_line', function()
  local cell = {}
  for _ = 1, 100 do output.append_output(cell, stream('stdout', ('x'):rep(99999) .. '\n')) end
  h.assert_eq(#cell.outputs, 3)
  h.assert_eq(text_from(cell, 1), (('x'):rep(99999) .. '\n'):rep(100))
  h.assert_eq(cell.outputs[1].text:sub(-2), 'x\n')

  cell = { outputs = { stream('stdout', 'first\n') } }
  for i = 1, 100 do output.append_output(cell, stream('stdout', ('x'):rep(i < 100 and 100000 or 5))) end
  h.assert_eq(table.concat(output.build_output_text(cell), '/'), 'first/' .. ('x'):rep(9900005), 'A line should stay whole')
end)

h.run_test('nothing_is_said_to_be_missing_while_everything_is_there', function()
  local cell = {}
  output.append_output(cell, stream('stdout', ('\n'):rep(1000001)))
  output.append_output(cell, { output_type = 'display_data', data = { ['image/png'] = ('A'):rep(20000000) }, metadata = {} })
  h.assert_eq(#cell.outputs, 2)
  output.append_output(cell, stream('stdout', 'after the figure\n'))
  h.assert_eq(#cell.outputs, 3)
  h.assert_eq(cell.outputs[3].text, 'after the figure\n')
end)

h.run_test('an_error_stays_when_a_thread_goes_on_printing', function()
  local cell = {}
  output.append_output(cell, stream('stdout', ('\n'):rep(1000001)))
  output.append_output(cell, stream('stdout', 'before\n'))
  output.append_output(cell, { output_type = 'error', ename = 'ValueError', evalue = '', traceback = {} })
  for _ = 1, 20 do output.append_output(cell, stream('stdout', ('late\n'):rep(10000))) end
  output.append_output(cell, stream('stdout', 'last\n'), { lines = 5, text = 25 })
  local lines, _, outputs, notices = printed(cell)
  h.assert_eq(notices, 1)
  h.assert_eq(lines, 1000001 + 1 + 200000 + 5 + 1)
  h.assert_eq(outputs, 1, 'The error should be there, and not be counted as missing')
  h.assert_eq(#vim.tbl_filter(function(out) return out.ename == 'ValueError' end, cell.outputs), 1)
end)

h.run_test('the_end_is_kept_if_the_bridge_drops_output_before_the_cell_is_full', function()
  local cell = {}
  output.append_output(cell, stream('stdout', ('\n'):rep(900000)))
  output.append_output(cell, stream('stdout', 'a\nb\n'), { lines = 10, text = 100 })
  output.append_output(cell, stream('stdout', 'c\n'))
  output.append_output(cell, { output_type = 'error', ename = 'KeyboardInterrupt', evalue = '', traceback = {} })
  h.assert_eq(#cell.outputs, 4)
  h.assert_eq(cell.outputs[3].text, 'b\nc\n')
  h.assert_true(output.is_cut(cell))
end)

h.run_test('saved_progress_bars_show_only_their_last_state', function()
  local bar = '\r  0%|          | 0/3\r 33%|###       | 1/3\r 67%|######    | 2/3\r100%|##########| 3/3\n'
  for name, text in pairs({ string = bar, list = { bar:sub(1, 30), bar:sub(31) } }) do
    local saved = { output_type = 'stream', name = 'stderr', text = text }
    local state = open_with_outputs({ saved, 'a\r\nabc\b\bB\r\n' })
    h.assert_eq(drawn(state), '100%|##########| 3/3, a/aB', name)
    local shown, copied = output_window()
    h.assert_eq(shown, '100%|##########| 3/3')
    h.assert_eq(copied, '100%|##########| 3/3')
    vim.bo.modified = true
    vim.cmd('silent write')
    local written = vim.json.decode(table.concat(vim.fn.readfile(state.source_path), '\n')).cells[1].outputs[1]
    h.assert_true(vim.deep_equal(written, saved), 'The file should not change')
    h.close_all_notebooks()
  end
end)

h.run_test('the_screen_follows_output_that_runs_past_the_window', function()
  local state = open_with_outputs({ numbered('row ', 1, 100), 'B' })
  h.assert_true(visible_rows() > 10, 'The output should be on screen')
  state.cells[1].outputs = { stream('stdout', numbered('new ', 1, 100)) }
  output.render_outputs(state, 1)
  h.assert_eq(visible_rows(), 0, 'Old rows are still on screen')
end)

local success = h.summary()
if success then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

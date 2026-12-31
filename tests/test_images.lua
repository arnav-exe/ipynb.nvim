-- Tests for figures: the size they are drawn at, and the ids that link them to their images

local h = require('tests.helpers')

print('=' .. string.rep('=', 59))
print('Running figure tests')
print('=' .. string.rep('=', 59))

-- Stand-in for the parts of snacks.nvim that talk to the terminal and load images.
-- A cell on screen is 10x20 pixels.
local GENERATION = 100000
local requests, loads, sizes = {}, 0, {}
local placed = {} -- the images in the terminal, by "image id/placement id"
local sent, freed = {}, {} -- images that the terminal has, and how often it was told to forget one, by id without generation
local sent_paths = {} -- snacks.nvim sends the image in a file only once
local loading = false -- whether images need time to load
package.loaded.snacks = { image = {
  placement = {},
  terminal = {
    env = function() return { placeholders = true } end,
    size = function() return { cell_width = 10, cell_height = 20 } end,
    request = function(request)
      table.insert(requests, request)
      if request.p then
        placed[request.i .. '/' .. request.p] = request.a == 'p' and sent[request.i] or nil
        return
      end
      sent[request.i] = nil
      freed[request.i % GENERATION] = (freed[request.i % GENERATION] or 0) + 1
      for key in pairs(placed) do
        if vim.startswith(key, request.i .. '/') then placed[key] = nil end
      end
    end,
  },
  image = { new = function(path)
    loads = loads + 1
    local width, height = unpack(sizes[vim.fn.readfile(path)[1]])
    -- The same image is a new one for snacks.nvim after it was freed, because it is in another file
    local id = GENERATION * tonumber(path:match('%-(%d+)%.png$') or 0) + 1000 + width
    sent[id] = sent[id] or not sent_paths[path] or nil
    sent_paths[path] = true
    return {
      id = id, info = { size = { width = width, height = height } },
      failed = function() return false end, ready = function() return not loading end,
    }
  end },
} }

local function text(s)
  return { output_type = 'stream', name = 'stdout', text = s }
end

---@param columns number Width on screen
---@param rows number Height on screen
local function figure(columns, rows)
  local content = columns .. 'x' .. rows
  sizes[content] = { columns * 10, rows * 20 }
  return {
    output_type = 'display_data',
    metadata = vim.empty_dict(),
    data = { ['image/png'] = vim.base64.encode(content) },
  }
end

---Open a notebook with one code cell for each given list of outputs, in the only window
---@param outputs Output[][]
---@param prefix string|nil Of the cell ids
local function open_with_outputs(outputs, prefix)
  vim.cmd('silent! tabonly | silent! only')
  local cells = {}
  for i, cell_outputs in ipairs(outputs) do
    cells[i] = {
      cell_type = 'code', id = (prefix or 'cell-') .. i, metadata = vim.empty_dict(), execution_count = i,
      source = 'x = ' .. i, outputs = cell_outputs,
    }
  end
  local path = vim.fn.tempname() .. '.ipynb'
  local notebook = { cells = cells, metadata = vim.empty_dict(), nbformat = 4, nbformat_minor = 5 }
  vim.fn.writefile({ vim.json.encode(notebook) }, path)
  local state = h.open_notebook_path(path)
  requests, loads = {}, 0
  return state
end

---What is drawn under each cell. A figure is its size in columns x rows.
local function drawn(state)
  local ns = vim.api.nvim_create_namespace('notebook_outputs')
  local cells = {}
  for i, cell in ipairs(state.cells) do
    local mark = vim.api.nvim_buf_get_extmark_by_id(state.facade_buf, ns, cell.output_extmark, { details = true })
    local parts, last = {}, nil
    for row = 2, #mark[3].virt_lines do -- the first row is the separator
      local content, group = unpack(mark[3].virt_lines[row][1])
      if group:match('^IpynbImage') then
        if group ~= last then table.insert(parts, { vim.fn.strdisplaywidth(content), 0 }) end
        parts[#parts][2] = parts[#parts][2] + 1
      else
        table.insert(parts, { content })
      end
      last = group
    end
    cells[i] = table.concat(vim.tbl_map(function(part) return table.concat(part, 'x') end, parts), '/')
  end
  return table.concat(cells, ', ')
end

---The highlight group, and the image and placement id in its colors, of all figures
local function ids(state)
  local result = {}
  for _, cell in ipairs(state.cells) do
    for _, entry in ipairs(state.images[cell.id] or {}) do
      local group = 'IpynbImage' .. entry.placement_id
      local hl = vim.api.nvim_get_hl(0, { name = group })
      table.insert(result, ('%s %s %s'):format(group, hl.fg, hl.sp))
    end
  end
  return table.concat(result, ', ')
end

h.run_test('figures_keep_their_ids_when_the_color_scheme_changes', function()
  local state = open_with_outputs({ { text('A'), figure(20, 5), figure(30, 6) }, { figure(20, 5) } })
  local before = ids(state)
  h.assert_true(before:match('^IpynbImage(%d+) 1200 %1, IpynbImage(%d+) 1300 %2, IpynbImage(%d+) 1200 %3$') ~= nil, before)
  for _, command in ipairs({ 'colorscheme habamax', 'set background=light', 'colorscheme default' }) do
    vim.cmd(command)
    h.assert_eq(ids(state), before, 'After :' .. command)
  end
end)

local function count_groups()
  return #vim.tbl_filter(function(name)
    return name:match('^IpynbImage%d') ~= nil
  end, vim.fn.getcompletion('IpynbImage', 'highlight'))
end

h.run_test('drawing_figures_again_makes_no_new_highlight_groups', function()
  local state = open_with_outputs({ { figure(20, 5), figure(30, 6) }, { figure(20, 5) } })
  local groups, before = count_groups(), ids(state)
  for _ = 1, 20 do
    require('ipynb.output').render_all(state)
    h.assert_eq(ids(state), before, 'Each figure should keep its ids')
  end
  for _, wait in ipairs({ function() end, h.wait_until_settled }) do
    for _, keys in ipairs({ 'ggdd', 'P', 'ggdd', 'dd', 'u', 'u', 'dd', 'p' }) do
      h.feedkeys(keys)
      wait()
    end
    h.assert_eq(count_groups(), groups)
  end
  h.feedkeys('\\kc')
  vim.cmd('silent write | edit!')
  h.assert_eq(count_groups(), groups)
end)

h.run_test('an_output_window_never_shows_the_figure_of_another_cell', function()
  local state = open_with_outputs({ { figure(20, 5) }, {} })
  local output = require('ipynb.output')
  local shown = state.images['cell-1'][1].placement_id
  output.open_output_float(state, 1)
  output.clear_outputs(state, 1)
  output.append_output(state.cells[2], figure(30, 6))
  output.render_outputs(state, 2)
  local id = state.images['cell-2'][1].placement_id
  vim.cmd('close')
  h.assert_true(id ~= shown, 'The figure of cell 2 would appear in the output window of cell 1')
end)

---The figures that the terminal shows, from top to bottom, by their full width
local function shown(state)
  local ns = vim.api.nvim_create_namespace('notebook_outputs')
  local result = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(state.facade_buf, ns, 0, -1, { details = true })) do
    local last
    for _, row in ipairs(mark[4].virt_lines) do
      local group = row[1][2]
      if group:match('^IpynbImage') and group ~= last then
        local hl = vim.api.nvim_get_hl(0, { name = group })
        table.insert(result, placed[hl.fg .. '/' .. hl.sp] and (hl.fg % GENERATION - 1000) / 10 or 'blank')
      end
      last = group
    end
  end
  return table.concat(result, ', ')
end

h.run_test('a_new_figure_is_only_shown_under_the_cell_that_drew_it', function()
  local output = require('ipynb.output')
  for name, prepare in pairs({
    ['undoing a cut'] = function() h.feedkeys('ggddu') end,
    ['giving two cells the same id'] = function(state)
      state.cells[1].id = state.cells[2].id
      output.render_all(state)
    end,
  }) do
    local state = open_with_outputs({ { figure(20, 5) }, { figure(30, 6) }, { figure(40, 7) } })
    h.assert_eq(shown(state), '20, 30, 40')
    prepare(state)
    h.feedkeys('gg]]')
    local idx = require('ipynb.cells').get_cell_at_line(state, vim.fn.line('.') - 1)
    h.assert_eq(idx, 2)
    -- What running the cell does
    output.clear_outputs(state, idx)
    output.append_output(state.cells[idx], figure(50, 8))
    output.render_outputs(state, idx)
    local first, second = unpack(vim.split(shown(state), ', '))
    h.assert_true(first == '20' or first == 'blank', ('Cell 1 shows figure %s after %s'):format(first, name))
    h.assert_eq(second, '50', 'Cell 2 after ' .. name)
    h.close_all_notebooks()
  end
end)

h.run_test('max_width_limits_the_width_of_figures', function()
  local images = require('ipynb.config').get().images
  images.max_width = 25
  local ok, err = pcall(function()
    h.assert_eq(drawn(open_with_outputs({ { figure(50, 10), figure(20, 5) } })), '25x5/20x5')
    images.max_width = 1000
    h.assert_eq(drawn(open_with_outputs({ { figure(200, 10) } })), '78x4', 'The window is still a limit')
  end)
  images.max_width = nil
  assert(ok, err)
end)

---Press keys that change the windows, and wait until the figures have been fitted
local function change_windows(keys)
  h.feedkeys(keys)
  -- Neovim fires this before it waits for the next key, which it never does in a test
  vim.api.nvim_exec_autocmds('WinResized', {})
  h.wait_until_settled()
end

h.run_test('figures_follow_the_size_of_the_windows', function()
  h.assert_eq(vim.o.columns .. 'x' .. vim.o.lines, '80x24')
  local state = open_with_outputs({
    { text('A'), figure(100, 20), text('B'), figure(10, 5), text('C') },
    { figure(60, 22) },
  })
  local ids_before = ids(state)
  h.wait_until_settled()
  h.assert_eq(drawn(state), 'A/78x16/B/10x5/C, 57x21')
  h.assert_eq(#requests, 0, 'Opening a notebook should not draw the figures twice')

  for _, case in ipairs({
    { ':vsplit<CR>', 'A/35x7/B/10x5/C, 35x13', 'It should fit a window of 39 columns' },
    { '20<C-w><lt>', 'A/16x3/B/10x5/C, 16x6', 'It should fit the narrower window' },
    { '<C-w>|', 'A/74x15/B/10x5/C, 57x21', 'A window with no room for a figure should not count' },
    { ':only<CR>', 'A/74x15/B/10x5/C, 57x21', 'Two columns more should not matter' },
    { ':split<CR>', 'A/46x9/B/10x5/C, 25x9', 'It should fit the lower window' },
    { '<C-w>c', 'A/76x15/B/10x5/C, 57x21', 'It should grow again' },
    { ':tab split<CR>', 'A/76x15/B/10x5/C, 55x20', 'The tab line takes one row' },
    { ':vsplit<CR>', 'A/35x7/B/10x5/C, 35x13', 'It should fit the windows of the second tab page' },
    { 'gt', 'A/76x15/B/10x5/C, 55x20', 'Windows in another tab page should not count' },
  }) do
    change_windows(case[1])
    h.assert_eq(drawn(state), case[2], case[3] .. ' after ' .. case[1])
  end
  h.assert_eq(ids(state), ids_before, 'The figures should keep their ids')
  h.assert_eq(loads, 0, 'The images should not be loaded again')
end)

h.run_test('scrolloff_takes_at_most_half_the_window_from_figures', function()
  h.assert_eq(vim.api.nvim_win_get_height(0), 22)
  local ok, err = pcall(function()
    for scrolloff, expected in pairs({ [0] = '30x8, 21x21', [8] = '30x8, 13x13', [10] = '30x8, 11x11',
      [11] = '30x8, 10x10', [22] = '30x8, 10x10', [999] = '30x8, 10x10' }) do
      vim.o.scrolloff = scrolloff
      local state = open_with_outputs({ { figure(30, 8) }, { figure(50, 50) } })
      h.assert_eq(drawn(state), expected, 'scrolloff=' .. scrolloff)
      h.close_all_notebooks()
    end
    vim.o.scrolloff = 999
    local state = open_with_outputs({ { figure(50, 50) } })
    change_windows(':split | enew<CR><C-w>p:resize 11<CR>')
    h.assert_eq(vim.api.nvim_win_get_height(0), 11)
    h.assert_eq(drawn(state), '5x5', 'A window with an odd number of lines')
  end)
  vim.cmd('set scrolloff&')
  assert(ok, err)
end)

h.run_test('figures_are_fitted_once_after_a_window_edge_was_dragged', function()
  local state = open_with_outputs({ { figure(100, 20) }, { figure(10, 5) } })
  change_windows(':vsplit | enew<CR><C-w>p')
  requests = {}
  -- The time between two events depends on the machine, so let the timers end only after the last one
  local timer_start, timer_stop, timers = vim.fn.timer_start, vim.fn.timer_stop, {}
  vim.fn.timer_start = function(delay, callback)
    table.insert(timers, { delay = delay, callback = callback })
    return #timers
  end
  vim.fn.timer_stop = function(id)
    if not timers[id] then return timer_stop(id) end -- it was started before
    timers[id].stopped = true
  end
  local ok, err = pcall(function()
    for _ = 1, 10 do
      h.feedkeys('2<C-w><lt>')
      vim.api.nvim_exec_autocmds('WinResized', {})
    end
  end)
  vim.fn.timer_start, vim.fn.timer_stop = timer_start, timer_stop
  assert(ok, err)
  h.assert_eq(#requests, 0, 'Nothing should be sent while the edge is moving')
  timers = vim.tbl_filter(function(timer) return not timer.stopped and timer.delay >= 100 end, timers)
  h.assert_eq(#timers, 1, 'Each event should start the time again')
  timers[1].callback()
  h.assert_eq(drawn(state), '15x3, 10x5')
  h.assert_eq(#requests, 1, 'Only the wide figure has to change')
  local request = requests[1]
  h.assert_eq(
    ('%s i=%d p=%d %dx%d'):format(request.a, request.i, request.p, request.c, request.r),
    ('p i=2000 p=%d 15x3'):format(state.images['cell-1'][1].placement_id)
  )
end)

h.run_test('figures_fit_the_window_that_a_hidden_notebook_is_shown_in', function()
  local state = open_with_outputs({ { figure(100, 20) } })
  change_windows(':vsplit | enew<CR>')
  h.assert_eq(drawn(state), '35x7')
  change_windows(':only<CR>')
  h.assert_eq(drawn(state), '35x7', 'The notebook is not on screen')
  h.feedkeys(':buffer ' .. state.facade_buf .. '<CR>')
  h.wait_until_settled()
  h.assert_eq(drawn(state), '76x15')
end)

h.run_test('figures_wait_until_the_output_window_is_closed', function()
  local state = open_with_outputs({ { figure(100, 20) } })
  change_windows(':vsplit | enew<CR>')
  local other = vim.api.nvim_get_current_win()
  h.feedkeys('<C-w>p\\ko')
  h.assert_eq(vim.bo.filetype, 'notebook_output')
  vim.api.nvim_win_close(other, true)
  change_windows('')
  h.assert_eq(drawn(state), '35x7', 'The output window shows the figure at this size')
  change_windows('q')
  h.assert_eq(drawn(state), '76x15')
end)

---The width of the figure in the output window, and how many columns the window has for it
local function in_output_window()
  h.assert_eq(vim.bo.filetype, 'notebook_output')
  local win = vim.api.nvim_get_current_win()
  return vim.fn.strdisplaywidth(vim.api.nvim_buf_get_lines(0, 0, 1, false)[1]),
    vim.api.nvim_win_get_width(win) - vim.fn.getwininfo(win)[1].textoff
end

h.run_test('the_output_window_shows_the_whole_width_of_a_figure', function()
  for _, case in ipairs({ { 200, 78, false }, { 75, 75, false }, { 74, 74, true }, { 20, 20, true } }) do
    open_with_outputs({ { figure(case[1], 5) } })
    h.feedkeys('\\ko')
    local width, room = in_output_window()
    h.assert_eq(width, case[2], 'The figure should be as wide as in the notebook')
    h.assert_true(width <= room, ('The window shows %d of %d columns'):format(room, width))
    h.assert_eq(vim.wo.number, case[3], ('Line numbers beside a figure of %d columns'):format(width))
    h.feedkeys('q')
    h.close_all_notebooks()
  end
end)

h.run_test('the_output_window_shows_the_whole_figure_after_the_terminal_got_a_little_narrower', function()
  open_with_outputs({ { figure(200, 20) } })
  vim.o.columns = 78
  local ok, err = pcall(function()
    change_windows('')
    h.feedkeys('\\ko')
    local width, room = in_output_window()
    h.assert_true(width <= room, ('The window shows %d of %d columns'):format(room, width))
    h.feedkeys('q')
  end)
  vim.o.columns = 80
  assert(ok, err)
end)

h.run_test('a_figure_drawn_again_keeps_its_size_in_an_open_output_window', function()
  local state = open_with_outputs({ { figure(100, 20) } })
  local output = require('ipynb.output')
  h.feedkeys('\\ko')
  local width = in_output_window()
  h.assert_eq(width, 78)
  h.feedkeys('<C-w>p')
  change_windows(':vsplit<CR>')
  requests = {}
  -- What running the cell does
  output.clear_outputs(state, 1)
  output.append_output(state.cells[1], figure(100, 20))
  output.render_outputs(state, 1)
  local request = requests[#requests]
  h.assert_eq(request.a .. ' ' .. request.c, 'p 78', 'The window shows the same placement, 78 columns wide')
  vim.cmd('fclose')
  change_windows('')
  h.assert_eq(drawn(state), '35x7', 'It should fit the windows when the output window is closed')
end)

h.run_test('a_cell_whose_output_mark_is_gone_is_left_alone', function()
  local state = open_with_outputs({ { figure(100, 20) }, { figure(100, 20) } })
  vim.api.nvim_buf_del_extmark(
    state.facade_buf, vim.api.nvim_create_namespace('notebook_outputs'), state.cells[1].output_extmark)
  vim.cmd('vsplit')
  require('ipynb.output').refit_images(state)
  h.assert_true(state.images['cell-2'][1].width < 40, 'The other figures should still be fitted')
end)

h.run_test('the_cell_editor_moves_with_the_figures_above_it', function()
  local state = open_with_outputs({ { figure(60, 10) }, { text('B') } })
  change_windows(':vsplit | enew<CR>')
  local other = vim.api.nvim_get_current_win()
  h.feedkeys('<C-w>pG<CR>')
  local editor = state.edit_state.win
  local row = vim.api.nvim_win_get_config(editor).row
  h.assert_eq(drawn(state), '35x6, B')
  vim.api.nvim_win_close(other, true)
  change_windows('')
  h.assert_eq(drawn(state), '60x10, B')
  h.assert_eq(vim.api.nvim_win_get_config(editor).row, row + 4)
end)

h.run_test('figures_get_their_ids_back_when_an_autocommand_changed_the_color_scheme', function()
  local state = open_with_outputs({ { figure(20, 5) } })
  local before = ids(state)
  -- Neovim fires no ColorScheme event here, because the autocommand is not `nested`
  vim.api.nvim_create_autocmd('CursorMoved', { once = true, command = 'colorscheme habamax' })
  vim.cmd('doautocmd CursorMoved')
  h.assert_true(ids(state) ~= before)
  h.feedkeys(':split<CR>')
  h.wait_until_settled()
  h.assert_eq(ids(state), before)
end)

---What clear_output(wait=True) and then new outputs do
local function replace_outputs(state, idx, outputs)
  local output = require('ipynb.output')
  output.empty_outputs(state.cells[idx])
  for _, new in ipairs(outputs) do output.append_output(state.cells[idx], new) end
  output.render_new_output(state, state.cells[idx].id)
end

---What a figure is shown as, once the ones before it have been freed
local function wait_shown(state, expected)
  vim.wait(1000, function() return shown(state) == expected end, 5)
  h.assert_eq(shown(state), expected)
  h.wait_until_settled()
  h.assert_eq(shown(state), expected, 'After the old figures were freed')
end

h.run_test('figures_that_are_cut_keep_their_ids_and_are_not_freed', function()
  local state = open_with_outputs({ { figure(20, 5) }, { figure(20, 5) }, { figure(30, 6) } })
  h.wait_until_settled()
  local groups = count_groups()
  freed = {}
  -- Cutting the first cell draws the others again, just before the next one is cut
  h.feedkeys('ggdddd')
  h.wait_until_settled()
  h.assert_eq(next(freed), nil, 'Undo and paste bring them back')
  h.feedkeys('uu')
  wait_shown(state, '20, 20, 30')

  h.feedkeys('gg]]dd')
  h.wait_until_settled()
  replace_outputs(state, 1, { figure(40, 7) })
  h.wait_until_settled()
  h.assert_eq(freed[1200], 1, 'Only the cut cell had the same figure')
  h.feedkeys('P')
  wait_shown(state, '40, 20, 30')
  h.assert_eq(count_groups(), groups, 'A figure that is loaded again should get its old id')
end)

h.run_test('a_live_plot_keeps_only_its_last_figure', function()
  local state = open_with_outputs({ { figure(20, 5) }, { figure(30, 6) } })
  local groups, before = count_groups(), ids(state)
  freed = {}
  for i = 1, 20 do
    replace_outputs(state, 1, { figure(40 + i % 10, 5) })
    h.wait_until_settled()
    require('ipynb.output').append_output(state.cells[1], text('frame ' .. i)) -- draws the figure again
    require('ipynb.output').render_new_output(state, 'cell-1')
    h.wait_until_settled()
  end
  wait_shown(state, '40, 30')
  h.assert_eq(drawn(state), '40x5/frame 20, 30x6')
  h.assert_eq(count_groups(), groups, 'Neovim has room for a limited number of highlight groups')
  h.assert_eq(ids(state):match(', (.*)'), before:match(', (.*)'), 'The other cell should be left alone')
  h.assert_eq(vim.tbl_count(placed), 2)
  h.assert_eq(freed[1300], nil)
  local count = 0
  for _, times in pairs(freed) do count = count + times end
  h.assert_eq(count, 20, 'Each old figure should be freed once')
  local files = vim.fn.glob(vim.fs.dirname(state.images['cell-1'][1].image.path) .. '/*', true, true)
  for _, entries in pairs(state.images) do
    for _, entry in ipairs(entries) do
      files = vim.tbl_filter(function(file) return file ~= entry.image.path end, files)
    end
  end
  for _, file in ipairs(files) do
    h.assert_true(not vim.fn.readfile(file)[1]:match('^4%dx5$'), 'The file of an old figure should be gone: ' .. file)
  end
end)

h.run_test('figures_that_are_still_shown_elsewhere_or_shown_again_are_not_freed', function()
  local state = open_with_outputs({ { figure(20, 5) }, { figure(20, 5) } })
  replace_outputs(state, 1, { figure(30, 6) })
  wait_shown(state, '30, 20')
  h.assert_eq(vim.tbl_count(placed), 2, 'Only the placement in cell 1 should be gone')
  replace_outputs(state, 2, { figure(40, 7) })
  vim.wait(1000, function() return shown(state) == '30, 40' end, 5) -- the first one is not freed yet
  replace_outputs(state, 2, { figure(20, 5) })
  wait_shown(state, '30, 20')
  replace_outputs(state, 2, { text('no figure') })
  wait_shown(state, '30')
  replace_outputs(state, 2, { figure(20, 5), figure(20, 5) }) -- it was freed, so it has to be loaded again
  wait_shown(state, '30, 20, 20')
end)

---Draw a figure in cell 1 that takes 60 ms to load, and do something in the meantime
local function while_loading(state, action)
  loading = true
  vim.defer_fn(action, 30)
  vim.defer_fn(function() loading = false end, 60)
  local ok, err = pcall(replace_outputs, state, 1, { figure(40, 7) })
  loading = false
  assert(ok, err)
end

h.run_test('the_old_figure_stays_until_the_new_one_is_loaded', function()
  local state = open_with_outputs({ { figure(20, 5) }, { figure(30, 6) } })
  local meanwhile
  while_loading(state, function() meanwhile = shown(state) end)
  h.assert_eq(meanwhile, '20, 30')
  wait_shown(state, '40, 30')
end)

h.run_test('a_figure_that_was_loading_goes_with_its_cell', function()
  local output, facade = require('ipynb.output'), require('ipynb.facade')
  for name, case in pairs({
    ['moving the cell'] = { function(state) facade.move_cell(state, 1, 1) end, '30x6, 40x7' },
    ['inserting a cell above'] = { function(state) facade.insert_cell(state, 0, 'code') end, ', 40x7, 30x6' },
    ['deleting the cell'] = { function(state) facade.delete_cell(state, 1) end, '30x6' },
    ['converting the cell'] = { function(state) facade.set_cell_type(state, 1, 'markdown') end, ', 30x6' },
    ['clearing the cell'] = { function(state) output.clear_outputs(state, 1) end, ', 30x6' },
    ['printing'] = { function(state) output.append_output(state.cells[1], text('more')) end, '40x7/more, 30x6' },
    ['another figure'] = { function(state) replace_outputs(state, 1, { figure(50, 8) }) end, '50x8, 30x6' },
  }) do
    local state = open_with_outputs({ { figure(20, 5) }, { figure(30, 6) } })
    while_loading(state, function() case[1](state) end)
    local function result()
      local cells = {}
      for i, cell in ipairs(state.cells) do
        local row = cell.output_extmark and vim.api.nvim_buf_get_extmark_by_id(
          state.facade_buf, vim.api.nvim_create_namespace('notebook_outputs'), cell.output_extmark, {})[1]
        local _, last = require('ipynb.cells').get_cell_range(state, i)
        cells[i] = not row and '' or row ~= last and 'under another cell' or vim.split(drawn({
          facade_buf = state.facade_buf, cells = { cell } }), ', ')[1]
      end
      return table.concat(cells, ', ')
    end
    h.wait_until_settled()
    h.assert_eq(result(), case[2], name)
    h.assert_true(not shown(state):match('blank'), name)
    h.close_all_notebooks()
  end
end)

h.run_test('a_display_that_is_updated_while_its_figure_loads_shows_the_new_figure', function()
  local output = require('ipynb.output')
  local state = open_with_outputs({ { figure(20, 5) } })
  local display = {}
  output.empty_outputs(state.cells[1])
  output.append_output(state.cells[1], setmetatable(figure(30, 6), display))
  loading = true
  vim.defer_fn(function() output.update_display(state, display, figure(40, 7).data, {}) end, 30)
  vim.defer_fn(function() loading = false end, 60)
  output.render_outputs(state, 1) -- as after moving a cell
  loading = false
  wait_shown(state, '40')
end)

h.run_test('a_display_in_two_cells_ends_with_the_same_figure_in_both', function()
  local output = require('ipynb.output')
  local state = open_with_outputs({ { figure(20, 5) }, { figure(20, 5) } })
  local display = {}
  for _, cell in ipairs(state.cells) do setmetatable(cell.outputs[1], display) end
  local first, last = figure(30, 6).data, figure(40, 7).data
  loading = true
  vim.defer_fn(function() output.update_display(state, display, last, {}) end, 20) -- while the first cell is drawn
  vim.defer_fn(function() loading = false end, 60)
  output.update_display(state, display, first, {})
  loading = false
  wait_shown(state, '40, 40')
  for i, cell in ipairs(state.cells) do h.assert_true(cell.outputs[1].data == last, 'What is saved for cell ' .. i) end
end)

h.run_test('the_id_of_a_replaced_figure_is_never_given_to_another_cell', function()
  local state = open_with_outputs({ { figure(20, 5) }, { figure(30, 6) }, {} })
  h.feedkeys('\\ko') -- shows the figure of cell 1 by its id
  local in_window = vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_create_namespace('notebook_outputs'), 0, -1, { details = true })[1]
  local ids_of_cell = { {}, {}, {} }
  local function note()
    for i, cell in ipairs(state.cells) do
      for _, entry in ipairs(state.images[cell.id] or {}) do ids_of_cell[i][entry.placement_id] = true end
    end
  end
  note()
  replace_outputs(state, 1, { text('no figure') })
  h.wait_until_settled()
  for i = 1, 6 do
    replace_outputs(state, 2 + i % 2, { figure(40 + i, 5), figure(50 + i, 5) })
    h.wait_until_settled()
    note()
    replace_outputs(state, 2 + i % 2, { i % 3 == 0 and figure(60 + i, 5) or text('no figure') })
    h.wait_until_settled()
    note()
  end
  for a = 1, 2 do
    for b = a + 1, 3 do
      for id in pairs(ids_of_cell[a]) do
        h.assert_false(ids_of_cell[b][id], ('Cells %d and %d both had the id %d'):format(a, b, id))
      end
    end
  end
  local hl = vim.api.nvim_get_hl(0, { name = in_window[4].hl_group })
  h.assert_eq(hl.fg % GENERATION, 1200, 'The output window of cell 1 should not show a figure of another cell')
  replace_outputs(state, 1, { figure(70, 5) })
  h.wait_until_settled()
  note()
  h.assert_eq(vim.tbl_count(ids_of_cell[1]), 1, 'Cell 1 should use its own id again')
end)

h.run_test('a_figure_that_is_freed_while_another_one_loads_is_loaded_again', function()
  local state = open_with_outputs({ { figure(20, 5) }, { figure(30, 6) } })
  h.wait_until_settled()
  freed = {}
  local image = package.loaded.snacks.image.image
  local new = image.new
  image.new = function(path)
    local img, is_slow = new(path), vim.fn.readfile(path)[1] == '43x5'
    img.ready = function() return not is_slow or freed[1200] ~= nil end
    return img
  end
  local ok, err = pcall(function()
    replace_outputs(state, 1, { text('no figure') }) -- so the first figure will be freed
    replace_outputs(state, 2, { figure(20, 5), figure(43, 5) })
    h.assert_eq(freed[1200], 1, 'It should be freed while the slow one loads')
    wait_shown(state, '20, 43')
  end)
  image.new = new
  assert(ok, err)
end)

---The figures that the terminal shows in an output window, by their full width
local function shown_in_window(buf)
  local result = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, vim.api.nvim_create_namespace('notebook_outputs'), 0, -1, { details = true })) do
    local group = mark[4].hl_group
    if group:match('^IpynbImage') and group ~= result.group then
      local hl = vim.api.nvim_get_hl(0, { name = group })
      table.insert(result, placed[hl.fg .. '/' .. hl.sp] and (hl.fg % GENERATION - 1000) / 10 or 'blank')
      result.group = group
    end
  end
  return table.concat(result, ', ')
end

---Open the output window of a cell, and leave it open
---@return number buf
local function leave_window_open(state, idx)
  require('ipynb.output').open_output_float(state, idx)
  local buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_set_current_win(vim.fn.bufwinid(state.facade_buf))
  return buf
end

h.run_test('an_output_window_shows_no_figure_of_another_cell', function()
  local output = require('ipynb.output')
  local function clear(state, idx) output.clear_outputs(state, idx) end
  local B, C, D, E = figure(44, 5), figure(45, 5), figure(46, 5), figure(47, 5)
  local function live(state, idx)
    for _, frame in ipairs({ B, C, D, E }) do
      replace_outputs(state, idx, { frame })
      h.wait_until_settled()
    end
  end
  for name, case in pairs({
    -- What to do, and what the windows of cells 1 and 2 can show then
    ['another cell shows the same figure first'] = { function(state)
      clear(state, 1)
      live(state, 3)
    end, '', '44' },
    ['both cells of two windows are cleared'] = { function(state)
      clear(state, 1)
      clear(state, 2)
      replace_outputs(state, 3, { B, B })
      h.wait_until_settled()
      replace_outputs(state, 3, { D, E })
    end, '', '' },
    ['a live plot runs again in another cell'] = { function(state)
      clear(state, 1)
      for _ = 1, 3 do
        live(state, 3)
        clear(state, 3)
      end
    end, '', '44' },
    ['a cell is cut, and comes back with undo'] = { function(state)
      h.feedkeys('ggdd')
      live(state, 2)
      h.feedkeys('u')
      h.wait_until_settled()
      live(state, 2)
    end, '44', '47' }, -- the plot of cell 2 itself goes on in its window
    ['a cell is cut and pasted'] = { function(state)
      h.feedkeys('ggddP')
      live(state, 1)
    end, '', '44' },
    ['the notebook is loaded again'] = { function(state)
      vim.cmd('silent write | silent edit!')
      live(state, 3)
      live(state, 2)
    end, '44', '44 47' },
    ['a display in two cells is updated'] = { function(state)
      local display = {}
      for i = 1, 2 do setmetatable(state.cells[i].outputs[1], display) end
      output.update_display(state, display, C.data, {})
      h.wait_until_settled()
      clear(state, 1)
      replace_outputs(state, 3, { C })
      h.wait_until_settled()
      live(state, 3)
    end, '45', '45' },
    ['a copy of the notebook has a cell with the same id'] = { function(state)
      clear(state, 1)
      local copy = vim.fn.tempname() .. '.ipynb'
      vim.fn.writefile(vim.fn.readfile(state.source_path), copy)
      vim.cmd('silent write | silent split ' .. copy)
      local other = require('ipynb.state').get()
      h.assert_eq(other.cells[1].id, state.cells[1].id)
      live(other, 1)
      vim.cmd('close')
    end, '', '44' },
  }) do
    -- With ids of their own, because the cells of other tests can have left placement ids for theirs
    local state = open_with_outputs({ { B }, { B }, {} }, name:gsub(' ', '-') .. '-')
    local windows = { leave_window_open(state, 1), leave_window_open(state, 2) }
    h.assert_eq(shown_in_window(windows[1]) .. ' ' .. shown_in_window(windows[2]), '44 44')
    case[1](state)
    h.wait_until_settled()
    for i, buf in ipairs(windows) do
      local figures = shown_in_window(buf)
      h.assert_true(figures == 'blank' or vim.list_contains(vim.split(case[1 + i], ' '), figures),
        ('Window %d shows %s after: %s'):format(i, figures, name))
    end
    h.close_all_notebooks()
  end
end)

h.run_test('an_open_output_window_costs_at_most_one_highlight_group', function()
  ---Run a live plot in cell 2 several times, after clearing the same figure in cell 1
  ---@return number groups How many highlight groups that took
  local function run(first_width, window_open)
    local state = open_with_outputs({ { figure(first_width, 4) }, {} })
    if window_open then leave_window_open(state, 1) end
    require('ipynb.output').clear_outputs(state, 1)
    local before = count_groups()
    for _ = 1, 4 do
      for _ = 1, 3 do
        for i = 0, 2 do
          replace_outputs(state, 2, { figure(first_width + i, 4) })
          h.wait_until_settled()
        end
      end
      require('ipynb.output').clear_outputs(state, 2)
    end
    h.close_all_notebooks()
    return count_groups() - before
  end
  local without, with = run(50, false), run(60, true)
  h.assert_true(without <= 3, 'Each new run takes one, and the first none, but these took ' .. without)
  h.assert_true(with <= without + 1, ('%d instead of %d'):format(with, without))
end)

h.run_test('figures_that_come_faster_than_they_load_are_still_shown', function()
  local state = open_with_outputs({ { figure(20, 5) } })
  local image = package.loaded.snacks.image.image
  local new, stop, seen, frame = image.new, false, {}, 0
  image.new = function(path)
    local img, ready = new(path), false
    vim.defer_fn(function() ready = true end, 40)
    img.ready = function() return ready end
    return img
  end
  local function next_frame()
    if stop then return end
    frame = frame + 1
    replace_outputs(state, 1, { figure(30 + frame % 40, 5) })
    vim.defer_fn(next_frame, 10)
  end
  vim.schedule(next_frame)
  vim.wait(10000, function()
    seen[shown(state)] = true
    seen.blank = nil
    return vim.tbl_count(seen) > 4
  end, 5)
  stop, image.new = true, new
  h.assert_true(vim.tbl_count(seen) > 4, 'Seen: ' .. table.concat(vim.tbl_keys(seen), ' '))
end)

h.run_test('the_output_window_follows_a_live_plot', function()
  local state = open_with_outputs({ { figure(41, 5) } })
  -- The live plot will come to this figure again. It has an id of its own then, but must not use it.
  require('ipynb.output').clear_outputs(state, 1)
  replace_outputs(state, 1, { figure(20, 5) })
  h.feedkeys('\\ko')
  local mark = vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_create_namespace('notebook_outputs'), 0, -1, { details = true })[1]
  replace_outputs(state, 1, { figure(41, 5) })
  h.wait_until_settled()
  local hl = vim.api.nvim_get_hl(0, { name = mark[4].hl_group })
  h.assert_eq(hl.fg % GENERATION, 1410)
  h.assert_true(placed[hl.fg .. '/' .. hl.sp], 'The terminal should have the figure')
  local request = requests[#requests].a == 'p' and requests[#requests] or requests[#requests - 1]
  h.assert_eq(request.c, 20, 'At the size it has in the window')
end)

local success = h.summary()
if success then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

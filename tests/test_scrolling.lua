-- Scrolling and fast typing in a cell. A cell that is taller than the window scrolls like a file with the same text, the
-- editor always lies exactly over its cell, and typed text ends up in the order in which it was typed.
-- These tests type in a second Neovim, because feedkeys() cannot stay in Insert mode.
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_scrolling.lua

local h = require('tests.helpers')

print('')
print(string.rep('=', 60))
print('Running scrolling tests')
print(string.rep('=', 60))
print('')

local child, dir

local function lua(code, ...)
  return vim.rpcrequest(child, 'nvim_exec_lua', code, { ... })
end

---Wait until the keys sent before are handled, and what they scheduled as well
local function settle()
  lua('vim.g.handled = 0')
  vim.rpcrequest(child, 'nvim_input', '<F12>')
  assert(vim.wait(5000, function()
    return not vim.rpcrequest(child, 'nvim_get_mode').blocking and lua('return vim.g.handled') == 1
  end, 2), 'Neovim did not handle the keys: ' .. vim.inspect(vim.rpcrequest(child, 'nvim_get_mode')))
  for _ = 1, 3 do lua('') end
end

---Press keys. They all arrive at once, faster than anyone types.
local function press(keys)
  vim.rpcrequest(child, 'nvim_input', keys)
  settle()
end

local function wheel(direction)
  vim.rpcrequest(child, 'nvim_input_mouse', 'wheel', direction, '', 0, 3, 10)
  settle()
end

local function rows(count)
  local text = {}
  for i = 1, count do text[i] = ('row %d\n'):format(i) end
  return { { output_type = 'stream', name = 'stdout', text = table.concat(text) } }
end

---Text for a cell. Each line starts with its number.
---@param count number
---@param wide boolean|nil Whether some lines are longer than the window
local function text(count, wide)
  local lines = {}
  for i = 1, count do lines[i] = ('L%03d = 1%s'):format(i, wide and i % 5 == 0 and (' + x'):rep(40) or '') end
  return table.concat(lines, '\n')
end

---@param init string|nil Lua code that runs first
local function start(init)
  dir = vim.fn.tempname()
  vim.fn.mkdir(dir)
  child = vim.fn.jobstart({ vim.v.progpath, '--headless', '--embed', '-u', vim.fn.fnamemodify('tests/minimal_init.lua', ':p') },
    { rpc = true, cwd = dir, env = { NVIM_LOG_FILE = dir .. '/log', IPYNB_TEST_LSP_SERVER = 'none' } })
  lua([[
    vim.o.columns, vim.o.lines = 100, 24
    vim.keymap.set({ '', '!' }, '<F12>', '<Cmd>let g:handled = 1<CR>')
  ]] .. (init or ''))
end

---Open a notebook in the second Neovim
---@param cells (string|table)[] Code cells, or whole cells
local function open(cells)
  for i, cell in ipairs(cells) do
    if type(cell) == 'string' then cell = { source = cell } end
    cells[i] = vim.tbl_extend('keep', cell, { cell_type = 'code', id = 'cell-' .. i, metadata = vim.empty_dict(), outputs = {} })
  end
  vim.fn.writefile({ vim.json.encode({ nbformat = 4, nbformat_minor = 5, metadata = vim.empty_dict(), cells = cells }) },
    dir .. '/one.ipynb')
  lua([[
    vim.cmd.edit('one.ipynb')
    _G.state = require('ipynb.state').get()
  ]])
  settle()
end

---Open a notebook with a tall cell between others, and edit that cell
local function open_tall(count, wide)
  open({ { source = 'a = 1', outputs = rows(3) }, { source = text(count or 100, wide), outputs = rows(9) }, 'b = 1\nc = 1', 'd = 1' })
  press('/L001<CR><CR>')
end

local function run_test(name, fn)
  h.run_test(name, function()
    local ok, err = pcall(fn)
    if child then vim.fn.jobstop(child) end
    child = nil
    if dir then vim.fn.delete(dir, 'rf') end
    if not ok then error(err, 0) end
  end)
end

local function assert_same(actual, expected, msg)
  h.assert_eq(vim.inspect(actual), vim.inspect(expected), msg)
end

---Where the cursor is and which line is on top, counted from the first line of the cell or file. Fails if the editor
---does not lie exactly over the text that it covers in the notebook, or if a line is not on screen where it belongs.
local function view(msg)
  local result = lua([[
    vim.cmd('redraw')
    local view = vim.fn.winsaveview()
    local edit = _G.state and state.edit_state
    if not edit then return { line = view.lnum, col = view.col, top = view.topline, left = view.leftcol } end
    local parent = vim.api.nvim_win_call(edit.parent_win, vim.fn.winsaveview)
    local info = vim.fn.getwininfo(edit.win)[1]
    -- In Visual mode, the cursor can be behind the last character
    local col = vim.api.nvim_get_mode().mode == 'v' and math.min(view.col, #vim.fn.getline('.') - 1) or view.col
    local shown = {}
    if not vim.wo.wrap and view.leftcol == 0 then
      for row = info.winrow, info.winrow + info.height - 1 do
        local chars = {}
        for col = info.wincol, info.wincol + 3 do chars[#chars + 1] = vim.fn.screenstring(row, col) end
        shown[#shown + 1] = table.concat(chars)
      end
    end
    return {
      cell = edit.cell_idx, line = view.lnum, col = view.col, top = parent.topline - edit.start_line, left = parent.leftcol,
      editor = { edit.start_line + view.lnum, col, math.max(view.topline + edit.start_line, parent.topline), view.leftcol },
      notebook = { parent.lnum, parent.col, math.max(edit.start_line + 1, parent.topline), parent.leftcol },
      row = info.winrow, text_row = vim.fn.screenpos(edit.parent_win, edit.start_line + view.topline, 1).row,
      shown = shown, text = vim.api.nvim_buf_get_lines(0, view.topline - 1, view.topline - 1 + #shown, false),
    }
  ]])
  if result.cell then
    assert_same(result.editor, result.notebook, (msg or '') .. ': line, column, first line and first column of the editor and the notebook')
    if result.left == 0 and result.text_row > 0 then h.assert_eq(result.row, result.text_row, (msg or '') .. ': row of the editor') end
    for i, line in ipairs(result.text) do h.assert_eq(result.shown[i], line:sub(1, 4), (msg or '') .. ': row ' .. i .. ' of the editor') end
  end
  return { cell = result.cell, line = result.line, col = result.col, top = result.top, left = result.left }
end

local function no_error()
  h.assert_eq(lua('return vim.v.errmsg'), '')
end

-- Scrolling (issue #34)

---Press keys one after the other in a plain file and in a cell with the same text
---@param options string
---@param wide boolean Whether some lines are longer than the window
---@param sequences string[][] First the keys that go to the starting point
local function compare_with_file(options, wide, sequences)
  start(options)
  vim.fn.writefile(vim.split(text(100, wide), '\n'), dir .. '/plain.py')
  local expected = {}
  lua([[
    vim.cmd.edit('plain.py')
    vim.wo[0][0].signcolumn = 'yes' -- a notebook has the borders of its cells there
  ]])
  for i, keys in ipairs(sequences) do
    lua([[vim.cmd('set scroll=0')]])
    expected[i] = vim.tbl_map(function(key)
      press(key)
      return view()
    end, keys)
  end
  open_tall(100, wide)
  for i, keys in ipairs(sequences) do
    lua([[vim.api.nvim_win_call(state.edit_state.parent_win, function() vim.cmd('set scroll=0') end)]])
    for j, key in ipairs(keys) do
      press(key)
      local msg = table.concat(keys, ' ', 1, j)
      local actual = view(msg)
      h.assert_eq(actual.cell, 2, msg .. ': cell')
      actual.cell = nil
      assert_same(actual, expected[i][j], msg)
    end
  end
  no_error()
end

for _, scrolloff in ipairs({ 0, 8, 999 }) do
  for _, wrap in ipairs({ 'wrap', 'nowrap' }) do
    run_test(('scroll_keys_do_the_same_as_in_a_file scrolloff=%d %s'):format(scrolloff, wrap), function()
      compare_with_file(('vim.cmd("set scrolloff=%d %s")'):format(scrolloff, wrap), true, {
        { '50Gzt', '<C-f>', '<C-b>', '<C-b>', '<PageDown>', '<PageUp>', '<S-Down>', '<S-Up>' },
        { '30Gzt', '2<C-f>', '2<C-b>', '<C-d>', '<C-d>', '<C-u>', '5<C-d>', '<C-d>', '3<C-u>', '<C-u>' },
        { '50Gzt', '<C-e>', '4<C-e>', '<C-y>', '4<C-y>' },
        -- With 'scrolloff' at 999, `zb` leaves a view that the next redraw may move by a line
        scrolloff < 999 and { '50Gzz', 'zt', 'zz', 'zb', 'z<CR>', 'z.', 'z-', '60zt', '45zz', '55zb', "''" }
          or { '50Gzz', 'zt', 'z<CR>', 'z.', '60zt', '45zz', "''" },
        { '50Gzz', 'z^', 'z+' },
        { '75Gzt', '<C-f>', '<C-b>' },
        { '50Gzz', 'H', 'zz', 'M', 'L', 'zz', '3H', '3L' },
        { '50Gzz', '/L07<CR>', 'n', 'n', 'N', '?L04<CR>', '55%', '30j', '30k' },
        { '50Gzz', 'v', '<C-d>', 'zt', '<C-u>', 'zz', '<C-f>', '<Esc>' },
        { '50Gzz$', '<C-d>', '<C-d>', '<C-u>', 'zt', '0' },
        { '45G30|', 'j', 'j', '3j', 'zz', '4j', '$', 'j', '4j', 'zt', 'k', '4k', '5<C-e>', '4j' },
        { '50Gzt', 'i<C-o>zt<Esc>', 'i<C-o>zz<Esc>', 'i<PageDown><Esc>', 'i<PageUp><Esc>' },
        { '50Gzt', 'qqjzzq', '3@q', ':normal! zt<CR>', ':normal! 3zb<CR>50G' },
      })
    end)
  end
end

run_test('scroll_keys_at_the_ends_of_a_cell', function()
  compare_with_file('', false, {
    { 'G', '<C-b>', '<C-b>', 'G', '<C-u>', '<C-u>', 'G', '<C-d>', '<C-f>', '<C-f>', '<C-b>', '<C-d>' },
    { '90Gzt', '<C-f>', '<C-f>', '<C-u>', '<C-d>', 'zz', 'zb', 'zt', '<C-b>' },
    { '10Gzt', '<C-b>', '<C-b>', '<C-u>', '<C-u>', '<C-f>', 'gg', '<C-d>', 'G', 'gg' },
    { '10Gzt', '<C-u>', '<C-u>', '<C-d>', '9<C-f>', '9<C-b>' },
    { '95Gzt', 'z^' },
  })
end)

run_test('pages_from_the_start_of_a_cell_skip_no_line', function()
  for _, above in ipairs({ 3, 14 }) do
    for _, key in ipairs({ '<C-f>', '<PageDown>', '<C-d>' }) do
      start()
      open({ { source = 'a = 1', outputs = rows(above) }, text(100), 'b = 1' })
      press('/L001<CR><CR>')
      local top = view().top
      local last_shown = lua([[return vim.fn.line('w$')]])
      h.assert_true(last_shown < 22, 'The cell should start further down in the window')
      press(key)
      local v = view(key)
      h.assert_eq(v.cell, 2)
      local msg = ('%s below %d lines of output: line %d is on top after line %d'):format(key, above, v.top, last_shown)
      if key == '<C-d>' then
        h.assert_true(v.top > top and v.top <= last_shown + 1, msg)
      else
        h.assert_eq(v.top, math.max(last_shown - 1, 2), msg)
      end
      vim.fn.jobstop(child)
    end
  end
end)

-- In a cell that starts or ends in the middle of the window, the editor has only a part of its height
run_test('jumps_from_the_start_of_a_cell', function()
  start()
  open_tall()
  local top = view().top
  for key, line in pairs({ ['/L070<CR>'] = 70, ['60%'] = 60, ['55G'] = 55 }) do
    press('gg20<C-y>')
    h.assert_eq(view().top, top, 'The cell should start further down in the window')
    press(key)
    assert_same({ view(key).line, view(key).top }, { line, line - 10 }, key .. ': line in the middle of the window')
  end
  press('gg20<C-y>G')
  h.assert_eq(view('G').top, 100 - 21, 'G: last line at the bottom of the window')

  -- Mappings, plugins and `:normal!` scroll the editor itself
  press('gg20<C-y>')
  press(':normal! 3<C-v><C-e><CR>')
  h.assert_eq(view(':normal! 3<C-e>').top, top + 3)
end)

run_test('scroll_keys_stay_in_a_short_cell', function()
  for _, scrolloff in ipairs({ 0, 8 }) do
    start('vim.o.scrolloff = ' .. scrolloff)
    open({ text(30), 'a = 1\nb = 2\nc = 3\nd = 4', text(30) })
    for _, line in ipairs({ 1, 4 }) do
      for _, key in ipairs({ '<C-f>', '<C-b>', '<C-d>', '<C-u>', '<PageDown>', '<PageUp>', 'zt', 'zz', 'zb', 'z<CR>', 'z.', 'z-', 'H', 'M', 'L',
        '3<C-f>', '3<C-b>', '99zz' }) do
        press('<Esc><Esc>gg/a = 1<CR><CR>' .. line .. 'G' .. key)
        local v = view(line .. key)
        h.assert_eq(v.cell, 2, ('%s in line %d, scrolloff %d: cell'):format(key, line, scrolloff))
        press('dd')
        h.assert_eq(#lua('return state.cells'), 3, 'number of cells after dd')
        press('u')
      end
    end
    no_error()
    vim.fn.jobstop(child)
  end
end)

run_test('zz_and_zt_scroll_the_notebook', function()
  start()
  open({ text(30), 'a = 1\nb = 2\nc = 3\nd = 4', text(30) })
  for key, row in pairs({ zt = 1, zz = 11, zb = 22 }) do
    press('gg/d = 4<CR><CR>' .. key)
    view(key)
    h.assert_eq(lua([[return vim.fn.screenpos(0, vim.fn.line('.'), 1).row]]), row, 'row of the line after ' .. key)
    press('<Esc>')
  end
end)

-- <C-e>, <C-y> and the wheel scroll the notebook, also past the end of the cell
run_test('scrolling_past_the_cell_ends_cell_mode', function()
  for _, scrolloff in ipairs({ 0, 8 }) do
    for name, scroll in pairs({
      ['<C-e>'] = function() press('<C-e>') end,
      ['wheel'] = function() wheel('down') end,
      ['wheel in Insert mode'] = function() wheel('down') end,
    }) do
      start('vim.o.scrolloff = ' .. scrolloff)
      open_tall(30)
      press(name:find('Insert') and 'Gi' or 'G')
      local msg, steps = ('%s, scrolloff %d'):format(name, scrolloff), 0
      while lua('return state.edit_state ~= nil') do
        steps = steps + 1
        h.assert_true(steps < 40, msg .. ': the cell should leave the window')
        local before = view(msg)
        scroll()
        local v = view(msg)
        if v.cell then
          h.assert_eq(v.line, 30, msg .. ': line')
          h.assert_eq(v.top, before.top + (name == '<C-e>' and 1 or 3), msg .. ': first line of the window')
        end
      end
      h.assert_eq(vim.rpcrequest(child, 'nvim_get_mode').mode, 'n', msg)
      h.assert_eq(lua('return vim.wo.scrolloff'), scrolloff, msg .. ": 'scrolloff'")
      no_error()
      vim.fn.jobstop(child)
    end
  end
end)

run_test('esc_after_scrolling_leads_to_the_line_that_was_edited', function()
  start('vim.o.scrolloff = 8')
  open_tall(30)
  press('G<C-e><C-e><C-e>')
  local line = lua('return state.edit_state.start_line') + 30
  press('<Esc>')
  h.assert_eq(lua('return vim.api.nvim_win_get_cursor(0)[1]'), line)
end)

-- A tall output above the line: Neovim's `zt` can put the line below the window
run_test('zt_below_a_tall_output', function()
  start('vim.o.scrolloff = 8')
  open({ { source = 'a = 1', outputs = rows(40) }, 'b = 1', 'c = 1' })
  for _, key in ipairs({ 'zt', 'zz', 'zb', 'z<CR>' }) do
    press('gg/b = 1<CR><CR>' .. key)
    h.assert_eq(view(key).cell, 2, key .. ': cell')
    press('<Esc>')
  end
end)

run_test('end_of_the_line_in_visual_mode', function()
  compare_with_file('', false, { { '50Gzz', 'v$', '<C-d>', '<C-f>', 'zz', '<C-u>', '<C-e>', 'j', '<Esc>' } })
end)

run_test('scrolling_sideways', function()
  start('vim.o.wrap = false')
  open_tall(100, true)
  press('50G$')
  local left = view('$').left
  h.assert_true(left > 0, '$ should scroll to the end of a wide line')
  press('5zl')
  h.assert_eq(view('5zl').left, left + 5)
  press('hh')
  h.assert_eq(view('hh').left, left + 5)
  press('3zh')
  h.assert_eq(view('3zh').left, left + 2)
  press('0')
  h.assert_eq(view('0').left, 0)
end)

-- `zb` then puts the line closer to the edge than 'scrolloff' allows, and Neovim keeps that until the next key
run_test('large_scrolloff_in_a_small_window', function()
  start('vim.o.lines, vim.o.scrolloff = 10, 8')
  open_tall()
  press('50G')
  for _, key in ipairs({ 'zz', 'j', 'zt', 'j', 'zb', 'k', 'z<CR>', 'z-', '<C-f>', 'zb', '<C-e>', '<C-u>', 'zb', '<C-y>' }) do
    press(key)
    h.assert_eq(view(key).cell, 2, key)
  end
end)

run_test('opening_a_cell_from_its_border', function()
  start()
  open({ 'a = 1', 'b = 1', 'c = 1' })
  local first = lua([[return (require('ipynb.cells').get_content_range(state, 2)) + 1]])
  for _, line in ipairs({ first - 1, first + 1 }) do
    lua('vim.api.nvim_win_set_cursor(0, { ..., 0 })', line)
    press('<CR>')
    h.assert_eq(view('line ' .. line).cell, 2)
    press('<Esc>')
    h.assert_eq(lua('return vim.api.nvim_win_get_cursor(0)[1]'), first, 'line after <Esc>')
  end
end)

run_test('second_window_does_not_scroll', function()
  start('vim.o.splitbelow = true')
  open_tall()
  press('<Esc><C-w>s')
  local other = lua([[return vim.fn.win_getid(vim.fn.winnr('#'))]])
  local other_view = function() return lua('return vim.api.nvim_win_call(..., vim.fn.winsaveview)', other) end
  local before = other_view()
  press('<CR>50Gzt')
  for _, key in ipairs({ '<C-f>', 'zz', '<C-u>', '<C-e>', 'zb', 'M', 'G' }) do
    press(key)
    h.assert_eq(view(key).cell, 2)
    h.assert_eq(other_view().topline, before.topline, key .. ': the other window')
  end
end)

run_test('scrolling_with_a_folded_cell_above', function()
  start()
  open({ text(30), text(60), 'a = 1' })
  press('gg:NotebookFoldCell<CR>]]<CR>')
  for _, key in ipairs({ 'zz', 'zt', '<C-f>', '<C-b>', '<C-d>', '<C-u>', '<C-b>', 'zb', '<C-e>', '<C-y>' }) do
    press(key)
    h.assert_eq(view(key).cell, 2, key)
  end
  h.assert_true(lua('return vim.api.nvim_win_call(state.edit_state.parent_win, function() return vim.fn.foldclosed(2) end)') > 0,
    'the cell above should stay folded')
end)

-- Users map scroll keys, for example to keep the cursor in the middle or for smooth scrolling. Those mappings press
-- Neovim's own keys in the editor.
run_test('mappings_of_the_user', function()
  compare_with_file([[
    for lhs, rhs in pairs({ ['<C-d>'] = '<C-d>zz', ['<C-u>'] = '<C-u>zz', n = 'nzzzv', H = '^', L = '$' }) do vim.keymap.set('n', lhs, rhs) end
    -- Plugins turn events off while they scroll
    vim.keymap.set('n', '<C-f>', function()
      vim.o.eventignore = 'WinScrolled,CursorMoved'
      vim.cmd('normal! ' .. vim.keycode('5<C-e>'))
      vim.defer_fn(function() vim.o.eventignore = '' end, 20)
      vim.wait(30)
    end)
  ]], false, {
    { '40Gzt', '<C-d>', '<C-d>', '<C-u>', '<C-f>', '<C-f>', 'zt', '<C-f>' },
    { '50Gzz', '/L07<CR>', 'n', 'n', '10k', 'n', 'L', 'H' },
  })
end)

run_test('scroll_keys_after_opening_the_notebook_again', function()
  start()
  open_tall()
  press('<Esc>:bdelete<CR>')
  lua([[
    vim.cmd.edit('one.ipynb')
    _G.state = require('ipynb.state').get()
  ]])
  settle()
  press('/L001<CR><CR>50Gzt')
  for key, top in pairs({ ['<C-f>'] = 70, zz = 40, ['<C-d>'] = 61 }) do
    press('50Gzt' .. key)
    h.assert_eq(view(key).top, top, key)
  end
end)

run_test('snacks_scrolls_only_the_editor', function()
  start()
  open_tall()
  local flag = function() return lua([[return tostring(vim.b[state.facade_buf].snacks_scroll)]]) end
  h.assert_eq(flag(), 'false')
  press('<Esc>')
  h.assert_eq(flag(), 'nil')
  press('<CR>')
  lua([[require('ipynb.edit').discard(state)]])
  h.assert_eq(flag(), 'nil', 'after a reload')
  lua([[vim.b[state.facade_buf].snacks_scroll = true]])
  press('<CR><Esc>')
  h.assert_eq(flag(), 'true', "the user's setting")
end)

run_test('resizing_keeps_the_editor_over_the_cell', function()
  start()
  open_tall()
  press('50Gzt')
  for _, lines in ipairs({ 40, 12, 24 }) do
    lua('vim.o.lines = ...', lines)
    settle()
    local v = view(lines .. ' lines')
    assert_same({ v.cell, v.line }, { 2, 50 }, lines .. ' lines')
  end
end)

-- With the other values of 'splitkeep', Neovim does not keep the cursor of the notebook's window in view
for _, splitkeep in ipairs({ 'cursor', 'screen', 'topline' }) do
  run_test('cell_stays_open_and_in_view_when_the_screen_gets_lower splitkeep=' .. splitkeep, function()
    start(('vim.o.splitkeep, vim.o.lines = %q, 40'):format(splitkeep))
    local cells = {}
    for i = 1, 9 do cells[i] = { source = 'a = 1\nb = 1', outputs = rows(3) } end
    cells[10] = text(40)
    open(cells)
    for _, keys in ipairs({ 'gg', 'gg2]]', 'gg4]]', 'gg4]]zt', 'gg4]]zb', 'gg7]]', 'gg9]]20jzb', 'G' }) do
      for _, lines in ipairs({ 30, 20, 12 }) do
        press('<Esc><Esc>' .. keys .. '<CR>i')
        local before = view(keys)
        lua('vim.o.lines = ...', lines)
        settle()
        local msg = ('%s with %d lines'):format(keys, lines)
        local after = view(msg)
        assert_same({ after.cell, after.line, lua('return vim.fn.mode()') }, { before.cell, before.line, 'i' }, msg)
        lua('vim.o.lines = 40')
        settle()
      end
    end
    no_error()
  end)

  run_test('cell_stays_open_when_long_lines_take_more_rows splitkeep=' .. splitkeep, function()
    start(('vim.o.splitkeep, vim.o.wrap, vim.o.lines, vim.o.columns = %q, true, 40, 150'):format(splitkeep))
    local cells = {}
    for i = 1, 10 do cells[i] = 'a = "' .. ('word '):rep(50) .. '"\nb = 1' end
    open(cells)
    press('gg6]]<CR>i')
    lua('vim.o.columns = 60')
    settle()
    local v = view()
    assert_same({ v.cell, v.line, lua('return vim.fn.mode()') }, { 7, 1, 'i' })
  end)

  run_test('leaving_a_cell_after_a_split_keeps_the_cursor splitkeep=' .. splitkeep, function()
    local cells = {}
    for i = 1, 8 do cells[i] = { source = 'a = 1', outputs = rows(25) } end
    for _, keys in ipairs({ ']]', '3]]' }) do
      start(('vim.o.splitkeep, vim.o.scrolloff, vim.o.lines = %q, 4, 36'):format(splitkeep))
      open(vim.deepcopy(cells))
      press('gg<CR>')
      press(':split<CR>')
      press(keys)
      press('Ax<Esc>')
      local before = lua('return vim.api.nvim_win_call(state.edit_state.parent_win, vim.fn.winsaveview)')
      press('<Esc>')
      h.assert_true(lua('return state.edit_state == nil'), 'the cell should be closed')
      local after = lua('return vim.fn.winsaveview()')
      assert_same({ after.lnum, after.topline }, { before.lnum, before.topline }, keys .. ': line and first line')
      vim.fn.jobstop(child)
      vim.fn.delete(dir, 'rf')
    end
  end)
end

-- In Notebook mode, Neovim itself moves the cursor of a window that has changed its height. It counts lines of the buffer, and
-- not the rows of outputs, so it went to another cell (issue #220)

local HEIGHTS = { 3, 0, 25, 12, 40, 1, 8, 30, 0, 12 }
local PLACES = { 'gg', 'gg]]j', 'gg2]]$', 'gg3]]zt', 'gg4]]zb', 'gg6]]jzz', 'gg8]]zt', 'G' }

local function open_mixed(splitkeep, scrolloff)
  start(('vim.o.splitkeep, vim.o.scrolloff, vim.o.lines = %q, %d, 40'):format(splitkeep, scrolloff))
  local cells = {}
  for i, height in ipairs(HEIGHTS) do cells[i] = { source = 'a = 1\nb = 1\nc = 1', outputs = height > 0 and rows(height) or {} } end
  open(cells)
end

---The line and column of the cursor, and the column for `j` and `k`
local function position()
  return lua('local v = vim.fn.winsaveview() return { v.lnum, v.col, v.curswant }')
end

local function set_lines(count)
  return function()
    lua('vim.o.lines = ...', count)
    settle()
  end
end

-- After each step in the notebook, the cursor has to be where it was
local WAYS = {
  ['a lower screen'] = { set_lines(26), set_lines(14), set_lines(40) },
  ['a window below'] = { ':botright 12new<CR>', '<C-w>p', ':only<CR>' },
  ['help'] = { ':help<CR>', ':q<CR>' },
  ['help and back'] = { ':help<CR>', '<C-w>p' },
  ['the quickfix window'] = { ':copen<CR>', '<C-w>p', ':cclose<CR>' },
  ['a terminal'] = { ':botright 12split | terminal<CR>', ':bd!<CR>' },
  ['two windows'] = { ':split<CR>', '<C-w>w', set_lines(30), '<C-w>w', set_lines(40), ':q<CR>' },
  ['a tab'] = { ':tab split<CR>', set_lines(24), 'gt', set_lines(40), ':tabclose<CR>' },
}
for _, case in ipairs({ { 'cursor', 4 }, { 'screen', 0 }, { 'screen', 4 }, { 'screen', 999 }, { 'topline', 8 } }) do
  run_test(('cursor_stays_when_the_window_changes_its_height splitkeep=%s scrolloff=%d'):format(unpack(case)), function()
    open_mixed(unpack(case))
    for way, steps in vim.spairs(WAYS) do
      for _, place in ipairs(PLACES) do
        press(place .. ':clearjumps<CR>')
        local before = position()
        for _, step in ipairs(steps) do
          if type(step) == 'string' then press(step) else step() end
          if lua('return vim.bo.filetype') == 'ipynb' then
            assert_same(position(), before, ('%s, %s, after %s'):format(way, place, type(step) == 'string' and step or 'another height'))
          end
        end
        h.assert_true(lua('return #vim.fn.getjumplist()[1]') <= 1, way .. ', ' .. place .. ': jumps')
        assert_same(lua([[return { vim.o.scrolloff, vim.api.nvim_get_option_value('scrolloff', { scope = 'local' }) }]]),
          { case[2], -1 }, way .. ", " .. place .. ": 'scrolloff'")
        press(':only<CR>')
      end
    end
    no_error()
  end)
end

run_test('cursor_that_a_command_moved_stays_there_when_the_window_changes_its_height', function()
  open_mixed('screen', 4)
  lua('vim.fn.setqflist({ { bufnr = vim.api.nvim_get_current_buf(), lnum = 50 } })')
  for name, steps in vim.spairs({
    ['jump and open'] = { ':50 | copen<CR>', '<C-w>p' },
    ['jump and split'] = { ':50 | split<CR>' },
    ['open, back, close and jump'] = { ':copen<CR>', '<C-w>p', ':cclose | 50<CR>' },
    ['resize and jump, typed ahead'] = { ':resize 14<CR>:50<CR>' },
    ['jump, close'] = { ':copen<CR>', '<C-w>p', ':50 | cclose<CR>' },
    ['quickfix'] = { ':copen<CR>', '<CR>', ':cclose<CR>' },
    ['quickfix at once'] = { ':copen<CR>', ':.cc | cclose<CR>' },
    ['another window'] = { ':help<CR>', ":call win_execute(win_getid(winnr('#')), '50')<CR>", ':q<CR>' },
    ['a higher screen'] = { set_lines(24), '50G', set_lines(40) },
  }) do
    press('gg3]]')
    for _, step in ipairs(steps) do
      if type(step) == 'string' then press(step) else step() end
    end
    h.assert_eq(position()[1], 50, name)
    press(':only<CR>')
  end
  no_error()
end)

-- Keys that are typed ahead, and one command that changes the window and also moves the cursor: Neovim is not idle in between
run_test('cursor_moves_right_after_the_window_has_changed_its_height', function()
  open_mixed('screen', 4)
  lua([[
    vim.keymap.set('n', 'g1', '<C-w>ojj')
    vim.keymap.set('n', 'g2', '<Cmd>only<CR><Cmd>normal! 2j<CR>')
    vim.keymap.set('n', 'g3', function()
      vim.cmd.only()
      vim.api.nvim_win_set_cursor(0, { vim.fn.line('.') + 2, 0 })
    end)
    vim.fn.setreg('q', vim.keycode(':only<CR>jj'))
  ]])
  for _, other in ipairs({ ':topleft new<CR>', ':botright 12new<CR>' }) do
    for _, place in ipairs({ 'gg]]', 'gg2]]zt', 'gg3]]zt', 'gg4]]', 'gg4]]zb', 'gg6]]zz', 'gg8]]zb' }) do
      local function go(keys)
        press(':only<CR>')
        press(place)
        press(other)
        press('<C-w>p')
        press(keys)
        return position()[1]
      end
      local start = go('<Esc>')
      h.assert_eq(go('<C-w>o'), start, ('%s, %s, <C-w>o'):format(other, place))
      for _, keys in ipairs({
        'g1', 'g2', 'g3', '@q', '<C-w>o2j', ':only<CR>:+2<CR>', ':only | normal! 2j<CR>', ':only | +2<CR>',
        [[:call feedkeys("\<lt>C-w>ojj")<CR>]], [[:call feedkeys("\<lt>C-w>ojj", "x")<CR>]], [[:call feedkeys("\<lt>C-w>ojj", "nt")<CR>]],
      }) do
        h.assert_eq(go(keys), start + 2, ('%s, %s, %s'):format(other, place, keys))
      end
      for _, distance in ipairs({ -7, -4, -3, -2, -1, 0, 1, 2, 4, 7 }) do
        local line = math.max(start + distance, 1)
        for _, keys in ipairs({ '<C-w>o%dG', ':only<CR>:%d<CR>', ':only | %d<CR>', '<Cmd>only | %d<CR>', ':lua vim.cmd.only() vim.api.nvim_win_set_cursor(0, { %d, 0 })<CR>' }) do
          h.assert_eq(go(keys:format(line)), line, ('%s, %s, %s'):format(other, place, keys:format(line)))
        end
      end
    end
  end
  no_error()
end)

-- While another window closes, the notebook's window has no 'scrolloff' for a moment. Nothing may keep that.
local SAME_COMMAND = {
  'only', 'only | vsplit', 'only | split', 'only | split | split', 'only | noautocmd vsplit', 'only | tab split', 'only | vnew',
  'only | vsplit other.txt', 'only | vsplit other.txt | b one.ipynb', 'only | e other.txt | b one.ipynb', 'only | noautocmd b other.txt',
  'only | noautocmd b other.txt | b one.ipynb', 'only | vsplit | only', 'only | vsplit | close', 'only | vsplit | wincmd p | close',
  'only | noautocmd vsplit | noautocmd wincmd p | close', 'only | enew', 'only | e!', 'only | NoSuchCommand', 'close | close',
  'only | tabnew | tabclose', 'bdelete! other.txt', 'only | help | only', 'only | lua error("x")', 'only | bdelete | e one.ipynb',
  'only | lua vim.api.nvim_open_win(0, false, { split = "right" })', 'only | lua vim.api.nvim_open_win(0, true, { split = "below" })',
  'only | lua vim.api.nvim_open_win(vim.fn.bufnr("other.txt"), false, { split = "right" })',
  'only | lua vim.api.nvim_open_win(vim.fn.bufnr("other.txt"), false, { split = "right", noautocmd = true })',
  'only | lua vim.api.nvim_open_win(0, false, { relative = "editor", row = 1, col = 1, width = 20, height = 5 })',
}
---The local values of 'scrolloff' in all windows after a command, and after the notebook has come back to each of them
local function scrolloffs(splitkeep, own, before, command)
  start(('vim.o.splitkeep, vim.o.scrolloff, vim.o.hidden = %q, 4, true'):format(splitkeep))
  open({ { source = 'a = 1', outputs = rows(12) }, 'b = 1', { source = 'c = 1', outputs = rows(12) }, 'd = 1' })
  lua([[
    local own, before, command = ...
    vim.api.nvim_set_option_value('scrolloff', own, { scope = 'local' })
    vim.cmd(before)
    vim.keymap.set('n', 'gz', function() pcall(vim.cmd, command) end)
  ]], own, before, command)
  settle()
  press('gz')
  local values = {}
  for _ = 1, 2 do
    table.insert(values, lua([[
      return vim.tbl_map(function(win)
        return { vim.fn.bufname(vim.api.nvim_win_get_buf(win)), vim.api.nvim_get_option_value('scrolloff', { scope = 'local', win = win }) }
      end, vim.api.nvim_list_wins())
    ]]))
    lua([[for _, win in ipairs(vim.api.nvim_list_wins()) do vim.api.nvim_win_set_buf(win, vim.fn.bufnr('one.ipynb')) end]])
    press('<C-w>w<C-w>p')
  end
  table.insert(values, lua('return vim.go.scrolloff'))
  vim.fn.jobstop(child)
  vim.fn.delete(dir, 'rf')
  return values
end

for before, owns in pairs({
  ['topleft new other.txt | wincmd p'] = { -1, 7, 0 }, ['botright new other.txt | wincmd p'] = { -1 },
  ['split | botright new other.txt | 1wincmd w'] = { -1, 7 },
}) do
  for _, own in ipairs(owns) do
    run_test(('scrolloff_is_as_usual_after_another_window_has_closed local=%d %s'):format(own, before), function()
      for _, command in ipairs(SAME_COMMAND) do
        -- With `cursor`, the plugin does not have to do anything
        assert_same(scrolloffs('screen', own, before, command), scrolloffs('cursor', own, before, command), command)
      end
    end)
  end
end

run_test('scrolloff_that_a_person_sets_while_a_window_closes_stays', function()
  open_mixed('screen', 4)
  for command, value in pairs({ ['only | setlocal scrolloff=2'] = 2, ['only | vsplit | setlocal scrolloff=3'] = 3 }) do
    press(':botright new<CR>')
    press('<C-w>p')
    press(':' .. command .. '<CR>')
    h.assert_eq(lua("return vim.api.nvim_get_option_value('scrolloff', { scope = 'local' })"), value, command)
    press(':only<CR>:setlocal scrolloff=-1<CR>')
  end
end)

-- One of these lines is where Neovim would put the cursor if nobody had moved it
run_test('jump_in_the_command_that_opens_a_window_or_changes_the_screen_counts', function()
  open_mixed('screen', 4)
  for _, place in ipairs({ 'gg3]]zb', 'gg4]]zb', 'gg6]]zb' }) do
    for distance = -9, 9 do
      press(place)
      local line = position()[1] + distance
      for _, keys in ipairs({ ':%d | botright new<CR>', ':exe "normal! %dG" | botright new<CR>', ':%d | copen<CR>', ':set lines=26 | %d<CR>' }) do
        press(place)
        press(keys:format(line))
        h.assert_eq(lua('return vim.fn.line(".", vim.fn.bufwinid("one.ipynb"))'), line, place .. ' ' .. keys:format(line))
        press(':exe bufwinnr("one.ipynb") .. "wincmd w" | only<CR>')
        set_lines(40)()
      end
    end
  end
  no_error()
end)

run_test('last_jump_is_still_known_after_the_window_has_changed_its_height', function()
  open_mixed('screen', 4)
  press('50G20Gzb')
  for _, change in ipairs({ set_lines(20), set_lines(40) }) do change() end
  h.assert_eq(position()[1], 20)
  press("''")
  h.assert_eq(position()[1], 50)
end)

run_test('no_events_when_only_the_screen_gets_lower', function()
  open_mixed('screen', 4)
  press('gg4]]')
  lua([[vim.g.moved = 0 vim.api.nvim_create_autocmd('CursorMoved', { callback = function() vim.g.moved = vim.g.moved + 1 end })]])
  set_lines(20)()
  h.assert_eq(lua('return vim.g.moved'), 0, 'the cursor did not move')
end)

run_test('notebook_follows_the_cursor_after_reading_the_cell_again', function()
  start()
  open_tall(60)
  for _, command in ipairs({ ':e!', ':e' }) do
    press(command .. '<CR>')
    for key, line in pairs({ G = 60, gg = 1 }) do
      press(key)
      h.assert_eq(view(command .. ' ' .. key).line, line, command .. ' ' .. key)
    end
  end
end)

-- Text in the order in which it is typed (issue #35)

---The text of the tall cell, in the notebook, the editor and the list of cells
local function typed()
  local all = lua([[
    local first, last = require('ipynb.cells').get_content_range(state, 2)
    return { vim.api.nvim_buf_get_lines(state.facade_buf, first, last + 1, false), vim.split(state.cells[2].source, '\n'),
      state.edit_state and vim.api.nvim_buf_get_lines(state.edit_state.buf, 0, -1, false) or nil }
  ]])
  assert_same(all[2], all[1], 'the list of cells and the notebook')
  if all[3] then assert_same(all[3], all[1], 'the editor and the notebook') end
  return vim.tbl_filter(function(line) return not line:match('^L%d') end, all[1])
end

-- The key arrives when the notebook has just scrolled, before the plugin reacts to that
for _, scrolloff in ipairs({ 0, 4 }) do
  run_test('key_that_arrives_while_the_notebook_scrolls scrolloff=' .. scrolloff, function()
    start('vim.o.scrolloff = ' .. scrolloff)
    open_tall(40)
    press('30Gzb')
    lua([[
      vim.api.nvim_create_autocmd('WinScrolled', { callback = function()
        if _G.waiting and _G.waiting ~= '' then
          vim.api.nvim_input(_G.waiting:sub(1, 1))
          _G.waiting = _G.waiting:sub(2)
        end
      end })
    ]])
    local expected = {}
    for i = 1, 12 do
      lua('_G.waiting = "bc"')
      vim.rpcrequest(child, 'nvim_input', 'oa')
      settle()
      press(lua('local rest = _G.waiting; _G.waiting = nil; return rest') .. 'd<Esc>')
      expected[i] = 'abcd'
    end
    assert_same(typed(), expected)
    view()
    no_error()
  end)
end

for _, gap in ipairs({ 0, 1, 2, 5, 15, 30 }) do
  run_test(('text_typed_fast_at_the_bottom_of_the_window %d ms'):format(gap), function()
    start()
    open_tall(40)
    press('30Gzb')
    -- A cell above prints while the text is typed
    lua([[
      local count = 0
      _G.timer = vim.uv.new_timer()
      _G.timer:start(5, 11, vim.schedule_wrap(function()
        count = count + 1
        state.cells[1].outputs = { { output_type = 'stream', name = 'stdout', text = ('row\n'):rep(count % 9 + 1) } }
        require('ipynb.output').render_outputs(state, 1)
      end))
    ]])
    local expected = {}
    for _ = 1, gap > 8 and 8 or 20 do
      for key in ('o,a,b,c,d,e,f,<CR>,x,y,<CR>,z'):gmatch('[^,]+') do
        vim.rpcnotify(child, 'nvim_input', key)
        if gap > 0 then vim.uv.sleep(gap) end
      end
      vim.rpcnotify(child, 'nvim_input', '<Esc>')
      settle()
      vim.list_extend(expected, { 'abcdef', 'xy', 'z' })
    end
    lua('_G.timer:close()')
    settle()
    assert_same(typed(), expected)
    view()
    no_error()
  end)
end

run_test('macro_at_the_bottom_of_the_window', function()
  start()
  open_tall(40)
  press('30Gzbqqoab<CR>cd<Esc>q')
  press('20@q')
  assert_same(typed(), vim.split(vim.trim(('ab\ncd\n'):rep(21)), '\n'), 'macro')
  view('macro')
  no_error()
end)

run_test('paste_at_the_bottom_of_the_window', function()
  start()
  open_tall(40)
  press('30Gzbo')
  local lines = {}
  for i = 1, 60 do lines[i] = 'paste ' .. i end
  -- In pieces, like a terminal does it
  local all = table.concat(lines, '\n')
  for i = 1, #all, 50 do
    vim.rpcrequest(child, 'nvim_paste', all:sub(i, i + 49), true, i == 1 and 1 or i + 50 > #all and 3 or 2)
  end
  vim.rpcnotify(child, 'nvim_input', '!<CR>end<Esc>')
  settle()
  lines[60] = 'paste 60!'
  lines[61] = 'end'
  assert_same(typed(), lines)
  view()
  no_error()
end)

run_test('typing_while_the_wheel_scrolls', function()
  start()
  open_tall(60)
  press('30Gzzo')
  for i = 1, 40 do
    vim.rpcnotify(child, 'nvim_input', i % 10 == 0 and '<CR>' or tostring(i % 10))
    vim.rpcnotify(child, 'nvim_input_mouse', 'wheel', i % 4 < 2 and 'down' or 'up', '', 0, 3, 10)
    vim.uv.sleep(2)
  end
  press('<Esc>')
  assert_same(typed(), { '123456789', '123456789', '123456789', '123456789', '' })
  view()
end)

run_test('esc_right_after_a_motion_keeps_the_line', function()
  start()
  open_tall(40)
  local first = lua('return state.edit_state.start_line')
  for _, case in ipairs({ { '5G', 5 }, { '20Gjj', 22 }, { 'G', 40 }, { 'ggzz', 1 }, { '10G3<C-d>', 13 } }) do
    press(case[1] .. '<Esc>')
    h.assert_eq(lua('return vim.api.nvim_win_get_cursor(0)[1]'), first + case[2], case[1])
    press('<CR>')
  end
  press('7G<Esc>iZ<Esc>')
  h.assert_eq(lua('return vim.api.nvim_get_current_line()'), 'ZL007 = 1')
end)

run_test('click_right_after_a_motion', function()
  start()
  open_tall()
  press('5j<LeftMouse><10,1>')
  h.assert_eq(view().cell, nil, 'cell')
  h.assert_eq(view().line, 2, 'the line that was clicked')
end)

-- With a completion menu open, Neovim does not fire TextChangedI
run_test('text_that_the_notebook_does_not_have_yet', function()
  start()
  open({ 'a = 1' })
  press('<CR>A')
  lua([[vim.o.eventignore = 'TextChangedI']])
  press('<CR><CR><CR><CR><CR><CR>x')
  no_error()
  lua([[vim.o.eventignore = '']])
  press('y<Esc>')
  assert_same(lua('return state.cells[1].source'), 'a = 1\n\n\n\n\n\nxy')
  view()
  no_error()
end)

run_test('undo_after_scrolling', function()
  start()
  open_tall()
  press('50Gztdd<C-f>')
  local before = view()
  press('u')
  assert_same(view('u'), before)
  h.assert_eq(#lua('return vim.api.nvim_buf_get_lines(0, 0, -1, false)'), 100)
  no_error()
end)

if h.summary() then vim.cmd('qa!') else vim.cmd('cquit 1') end

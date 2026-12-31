-- A fold covers exactly the text of its cell, and a cell is folded or open until the user changes that.
-- These tests type in a second Neovim, because folds are updated differently in Insert mode, in which feedkeys() cannot
-- stay, and because g- is only noticed from the main loop.
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_folds.lua

local h = require('tests.helpers')

print('')
print(string.rep('=', 60))
print('Running fold tests')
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
  end, 5), 'Neovim did not handle the keys')
  for _ = 1, 3 do lua('') end
end

---Press keys one after the other. Those in one string arrive at once, faster than anyone types.
local function press(...)
  for _, keys in ipairs({ ... }) do
    vim.rpcrequest(child, 'nvim_input', keys)
    settle()
  end
end

---The cells in a window of the notebook: the first letter of their text, in upper case if they are folded.
---Also checks that there is a fold for the text of each cell that can be folded, and for nothing else.
local function folds(win)
  local shown, wrong = unpack(lua([[
    local states = require('ipynb.state')
    local _, state = next(states.notebooks)
    local hide_output = require('ipynb.config').get().folding.hide_output
    local win = ... or vim.fn.bufwinid(state.facade_buf)
    return vim.api.nvim_win_call(win, function()
      local shown, wrong, level, first = {}, {}, {}, nil
      for line, text in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
        if text:find('^# <<ipynb_nvim:') then
          first = line + 1
        elseif text == '# <</ipynb_nvim>>' then
          local last = hide_output and line or line - 1
          for l = first, last do level[l] = last > first and 1 or 0 end
          local from, to = vim.fn.foldclosed(first), vim.fn.foldclosedend(first)
          local name = vim.fn.getline(first):sub(1, 1)
          shown[#shown + 1] = from == -1 and name or name:upper()
          if from ~= -1 and (from ~= first or to ~= last) then
            wrong[#wrong + 1] = ('lines %d-%d are folded instead of %d-%d'):format(from, to, first, last)
          end
        end
      end
      for line = 1, vim.fn.line('$') do
        if vim.fn.foldlevel(line) ~= (level[line] or 0) then wrong[#wrong + 1] = 'fold level of line ' .. line end
      end
      return { table.concat(shown, ' '), table.concat(wrong, ', ') }
    end)
  ]], win))
  h.assert_eq(wrong, '')
  return shown
end

---@param sources string[]
local function write_cells(sources)
  local cells = {}
  for i, source in ipairs(sources) do
    cells[i] = { cell_type = 'code', id = 'cell-' .. i, metadata = vim.empty_dict(), source = source, execution_count = i,
      outputs = { { output_type = 'stream', name = 'stdout', text = 'output ' .. i .. '\n' } } }
  end
  vim.fn.writefile({ vim.json.encode({
    cells = cells, metadata = { language_info = { name = 'python' } }, nbformat = 4, nbformat_minor = 5,
  }) }, dir .. '/one.ipynb')
end

---Open a notebook with the cells a, b, c (all with several lines) and d (one line) in a second Neovim
local function start(opts)
  dir = vim.fn.tempname()
  vim.fn.mkdir(dir)
  write_cells({ 'a = 1\na2 = 1', 'b = 2\nb2 = 2\nb3 = 2', 'c = 3\nc2 = 3', 'd = 4' })
  child = vim.fn.jobstart({ vim.v.progpath, '--headless', '--embed', '-u', vim.fn.fnamemodify('tests/minimal_init.lua', ':p') },
    { rpc = true, cwd = dir, env = { NVIM_LOG_FILE = dir .. '/log', IPYNB_TEST_LSP_SERVER = 'none' } })
  lua([[
    vim.o.columns, vim.o.lines = 100, 40
    vim.keymap.set({ '', '!', 't' }, '<F12>', '<Cmd>let g:handled = 1<CR>')
    vim.notify = function(msg) vim.g.notice = msg end
    if ... then require('ipynb').setup(...) end
    vim.cmd.edit('one.ipynb')
  ]], opts)
  settle()
end

local function run_test(name, fn, opts)
  h.run_test(name, function()
    start(opts)
    local ok, err = pcall(fn)
    vim.fn.jobstop(child)
    vim.fn.delete(dir, 'rf')
    assert(ok, err)
  end)
end

-- Before the fold is closed, the levels are already checked
for name, keys in pairs({
  undo_of_five_added_lines = { ']]<CR>', 'yy5p', '<Esc>', 'u' },
  undo_of_one_added_line = { ']]<CR>', 'yyp', '<Esc>', 'u' },
  undo_of_deleted_lines = { ']]<CR>', '2dd', '<Esc>', 'u' },
  redo = { ']]<CR>', 'yyp', '<Esc>', 'u', '<C-r>' },
  undo_in_cell_mode = { ']]<CR>', 'Gonew<Esc>', 'u', '<Esc>' },
  undo_with_g_minus = { ']]<CR>', 'yy5p', '<Esc>', 'g-' },
  earlier = { ']]<CR>', 'yy5p', '<Esc>', ':earlier 1<CR>' },
  typed_line = { ']]<CR>', 'onew', '<Esc>', '<Esc>' },
  typed_word = { ']]<CR>', 'A x', '<Esc>', '<Esc>' },
  typed_at_once = { ']]<CR>onew<Esc><Esc>' },
  left_insert_mode_with_ctrl_c = { ']]<CR>', 'onew', '<C-c>', '<Esc>' },
  left_insert_mode_with_shift_enter = { ']]<CR>', 'onew', '<S-CR>', 'gg]]' },
  changed_to_replace_mode = { ']]<CR>', 'onew', '<Insert>', '<Esc>', '<Esc>' },
  one_command_from_insert_mode = { ']]<CR>', 'onew', '<C-o>h', 'x<Esc>', '<Esc>' },
}) do
  run_test('fold_covers_its_cell_after_' .. name, function()
    press(unpack(keys))
    h.assert_eq(folds(), 'a b c d')
    press('\\kf')
    h.assert_eq(folds(), 'a B c d')
    press('\\kf')
    h.assert_eq(folds(), 'a b c d')
  end)
end

-- The wheel closes a cell that it scrolls out of the window, and a click leaves it. Both can come before the cell reacts to
-- the text.
for name, mouse in pairs({
  wheel = function() for _ = 1, 12 do vim.rpcrequest(child, 'nvim_input_mouse', 'wheel', 'down', '', 0, 5, 20) end end,
  click = function() vim.rpcrequest(child, 'nvim_input_mouse', 'left', 'press', '', 0, 1, 20) end,
}) do
  run_test('fold_covers_its_cell_after_typing_and_a_' .. name, function()
    lua('vim.o.lines = 16')
    -- As from another plugin: Neovim then keeps track of the mode, and scrolling makes it report the end of Insert mode early
    lua("vim.api.nvim_create_autocmd('ModeChanged', { callback = function() end })")
    press(']]<CR>')
    vim.rpcrequest(child, 'nvim_input', 'onew')
    mouse()
    settle()
    h.assert_true(lua("return not vim.b.ipynb_is_edit_buffer"), 'The cell should be left')
    press('<Esc>', 'gg]]\\kf')
    h.assert_eq(folds(), 'a B c d')
  end)
end

run_test('folds_stay_with_their_cells_after_adding_cells_in_insert_mode', function()
  press('gg]]\\kf', 'gg<CR>', 'i')
  lua([[
    local _, state = next(require('ipynb.state').notebooks)
    for _ = 1, 2 do require('ipynb.facade').insert_cell(state, 2, 'code') end
  ]])
  press('<Esc>', '<Esc>')
  h.assert_eq(folds(), 'a B   c d')
end)

run_test('typing_leaves_no_autocommands_behind', function()
  local function count() return lua("return #vim.api.nvim_get_autocmds({ event = { 'InsertLeave', 'ModeChanged' } })") end
  press('<CR>')
  local before = count()
  press('onew', '<Esc>', 'onew', '<C-c>')
  h.assert_eq(count(), before)
end)

-- Undo of each of these is checked as well, and redo
for name, case in pairs({
  add_below = { 'gg]]]]\\kb', 'a B c  d', leave = true },
  add_above = { 'gg]]\\ka', 'a  B c d', leave = true },
  cut_other_cell = { 'gg]]]]dd', 'a B d' },
  cut_first_cell = { 'ggdd', 'B c d' },
  cut_folded_cell = { 'gg]]dd', 'a c d' },
  delete_folded_cell = { 'gg]]:NotebookDeleteCell<CR>', 'a c d' },
  move_folded_cell = { 'gg]]<M-j>', 'a c B d' },
  move_other_cell_over_it = { 'gg]]]]<M-k>', 'a c B d' },
  convert_folded_cell = { 'gg]]\\km', 'a B c d' },
  convert_other_cell = { 'gg]]]]\\kr', 'a B c d' },
  type_in_cell_below = { 'gg]]]]<CR>onew<Esc>', 'a B c d', leave = true },
  type_in_cell_above = { 'gg<CR>onew<Esc>', 'a B c d', leave = true },
  replace_cell_below = { 'gg]]]]<CR>ggdGic<CR>new<Esc>', 'a B c d', leave = true },
}) do
  run_test('folds_stay_with_their_cells_after_' .. name, function()
    press('gg]]\\kf')
    h.assert_eq(folds(), 'a B c d')
    press(case[1])
    if case.leave then press('<Esc>') end
    h.assert_eq(folds(), case[2])
    -- Not once more than needed: 'foldopen' makes Neovim open the cell at the cursor if g- finds nothing to undo
    local steps = lua('return vim.api.nvim_buf_call(select(2, next(require("ipynb.state").notebooks)).facade_buf, vim.fn.undotree).seq_last')
    for _, keys in ipairs({ { 'u', '<C-r>' }, { 'g-', 'g+' } }) do
      for _ = 1, steps do press(keys[1]) end
      h.assert_eq(folds(), 'a B c d', 'After ' .. keys[1])
      for _ = 1, steps do press(keys[2]) end
      h.assert_eq(folds(), case[2], 'After ' .. keys[2])
    end
  end)
end

-- Neovim updates only the folds around the lines that changed. What it does with the fold below depends on how long that is,
-- and on where the cursor was.
for _, keys in ipairs({
  { 'dd' }, { 'dd', 'P' }, { 'dd', 'P', 'P' }, { 'dd', 'p', 'p' }, { 'dd', 'u', 'P' }, { '<M-j>' }, { '<M-k>' }, { '\\km' },
  { '\\ka', '<Esc>' }, { '\\kb', '<Esc>' },
}) do
  run_test('folds_of_all_sizes_are_right_after ' .. table.concat(keys, ' '), function()
    local function lines(letter, count)
      return letter .. (' = 1\n' .. letter):rep(count - 1)
    end
    for _, above in ipairs({ 1, 9 }) do
      for _, count in ipairs({ 1, 4, 7, 20 }) do
        for _, below in ipairs({ 2, 9 }) do
          for _, position in ipairs({ 'gg]]', 'gg]]]]kkk' }) do -- the first and the last line of cell b
            write_cells({ lines('a', above), lines('b', count), lines('c', below) })
            press(':silent edit!<CR>', 'zR', 'gg]]]]zc', position)
            local case = ('cells with %d, %d and %d lines, after %s'):format(above, count, below, position)
            local function check(when)
              local ok, shown = pcall(folds)
              h.assert_true(ok, ('%s, %s: %s'):format(case, when, shown))
              h.assert_true(shown:find('C') ~= nil, ('%s, %s: cell c is not folded: %s'):format(case, when, shown))
            end
            check('before')
            press(unpack(keys))
            check('after the keys')
            local steps = lua('return vim.fn.undotree().seq_cur')
            for i = 1, steps do press('u') check('undo ' .. i) end
            for i = 1, steps do press('<C-r>') check('redo ' .. i) end
          end
        end
      end
    end
  end)
end

run_test('cell_does_not_fold_by_itself_below_a_folded_one', function()
  press('gg\\kf', '3G]]dd', 'u')
  h.assert_eq(folds(), 'A b c d', 'After dd and u')
  press('gg]]<CR>', 'onew<Esc>', 'u')
  h.assert_eq(folds(), 'A b c d', 'After undo in Cell mode')
  press('yyp', 'x', '<Esc>')
  h.assert_eq(folds(), 'A b c d', 'After an edit in Normal mode')
  press('gg]]]]\\kf', 'gg]]\\kb', 'inew<CR>line<Esc>', '<Esc>')
  h.assert_eq(folds(), 'A b n C d', 'After typing in a new cell')
end)

run_test('cut_cell_is_pasted_as_it_was', function()
  press('gg]]\\kf', 'dd', 'p')
  h.assert_eq(folds(), 'a c B d')
  press('ggdd', 'P')
  h.assert_eq(folds(), 'a c B d')
  press('u', 'u', 'u', 'u', 'u', 'u')
  h.assert_eq(folds(), 'a B c d')
end)

run_test('folds_changed_with_vim_keys_are_kept', function()
  press('zM', 'gg]]zo', 'gg]]]]dd')
  h.assert_eq(folds(), 'A b d')
  press('zR', 'gg]]zc', 'g-')
  h.assert_eq(folds(), 'a B C d', 'Cell c was folded when it was cut')
  press('zR', 'gg]]]]zcgg]]dd')
  h.assert_eq(folds(), 'a C d', 'After keys that arrive at once')
  press('zn', 'u', 'zN')
  h.assert_eq(folds(), 'a b C d', 'After an undo while folds are turned off')
  press('gg]]zc', 'dd', 'zn', 'p', 'ggdd', 'zN')
  h.assert_eq(folds(), 'C B d', 'After pasting a folded cell while folds are turned off')
  press('zn', 'gg]]<CR>', 'onew<Esc>', '<Esc>', 'zN')
  h.assert_eq(folds(), 'C b d', 'After editing a folded cell while folds are turned off')
end)

run_test('fold_method_is_not_set_for_other_files', function()
  press(':setglobal foldmethod=marker<CR>', '<CR>', 'onew', '<Esc>', '<Esc>')
  h.assert_eq(folds(), 'a b c d')
  h.assert_eq(lua('return vim.go.foldmethod'), 'marker')
end)

-- Neovim is not idle between these keys
run_test('folds_are_kept_when_keys_arrive_at_once', function()
  press('gg]]zcdd', 'u')
  h.assert_eq(folds(), 'a B c d', 'After cutting a cell that was just folded')
  press('gg]]]]zc]]<CR>Anew<Esc><Esc>')
  h.assert_eq(folds(), 'a B C d', 'After typing')
  press('gg]]zou')
  h.assert_eq(folds(), 'a b C d', 'After undo')
end)

run_test('other_fold_methods_are_left_alone', function()
  press(':setlocal foldmethod=manual<CR>zE', '3G]]zfj', 'gg<CR>', 'onew', '<Esc>', '<Esc>')
  h.assert_eq(lua("return vim.wo.foldmethod .. ' ' .. vim.fn.foldclosed(8) .. '-' .. vim.fn.foldclosedend(8)"), 'manual 8-9')
end)

-- In Cell mode, because in Notebook mode TextChanged would also restore the folds, but later
run_test('folds_stay_with_their_cells_after_a_language_server_edit', function()
  press('gg<CR>')
  lua([[
    local _, state = next(require('ipynb.state').notebooks)
    vim.api.nvim_win_call(state.edit_state.parent_win, function() vim.cmd('13foldclose') end)
    require('ipynb.lsp.cell_edits').apply(state, { [2] = { 'b = 5' }, [4] = { 'd = 5', 'd2 = 5' } })
  ]])
  h.assert_eq(folds(), 'a b C d')
  press('u')
  h.assert_eq(folds(), 'a b C d', 'After undo')
  press('<C-r>')
  h.assert_eq(folds(), 'a b C d', 'After redo')
end)

run_test('folds_survive_a_reload', function()
  press('gg]]\\kf', ':e!<CR>')
  h.assert_eq(folds(), 'a B c d', 'After :e!')
  press('gg]]]]<CR>', 'onew<Esc>', '<Esc>', ':w<CR>', ':e<CR>')
  h.assert_eq(folds(), 'a B c d', 'After :w and :e')

  local path = dir .. '/one.ipynb'
  local notebook = vim.json.decode(table.concat(vim.fn.readfile(path), '\n'))
  notebook.cells[1].source = 'a = 1\nchanged = 2\nby = 3'
  vim.fn.writefile({ vim.json.encode(notebook) }, path)
  vim.uv.fs_utime(path, os.time() + 5, os.time() + 5)
  press(':checktime<CR>')
  h.assert_true(lua("return vim.fn.search('changed = 2', 'nw')") > 0, 'The file should be read again')
  h.assert_eq(folds(), 'a B c d', 'After another program changed the file')
end)

run_test('each_window_has_its_own_folds', function()
  press(':split<CR>')
  local wins = lua('return vim.api.nvim_list_wins()')
  local first, second = wins[1], wins[2]
  local function assert_folds(in_first, in_second, msg)
    h.assert_eq(folds(first), in_first, msg)
    h.assert_eq(folds(second), in_second, msg)
  end
  lua('vim.api.nvim_set_current_win(...)', first)
  press('gg]]\\kf')
  lua('vim.api.nvim_set_current_win(...)', second)
  press('gg]]]]\\kf')
  assert_folds('a B c d', 'a b C d', 'Folded')
  press('gg]]<CR>', 'Gonew', 'er', '<Esc>', '<Esc>')
  assert_folds('a B c d', 'a b C d', 'After typing')
  press('gg<M-j>')
  assert_folds('B a c d', 'b a C d', 'After a move')
  press('u', 'u')
  assert_folds('a B c d', 'a b C d', 'After undo')
end)

run_test('opening_a_folded_cell_unfolds_it', function()
  for _, keys in ipairs({ '<CR>', 'i<Esc>', 'A<Esc>' }) do
    press('gg]]\\kf')
    h.assert_eq(folds(), 'a B c d')
    press(keys)
    h.assert_eq(lua('return vim.api.nvim_win_get_height(0)'), 3, 'Rows of the editor after ' .. keys)
    press('$x')
    h.assert_eq(folds(), 'a b c d', 'After an edit')
    press('u', '<Esc>')
    h.assert_eq(folds(), 'a b c d', 'After ' .. keys)
  end
end)

run_test('fold_keys_do_not_move_the_cursor', function()
  for _, line in ipairs({ 6, 10 }) do -- The borders of cell b
    for _, expected in ipairs({ 'a B c d', 'a b c d' }) do
      press(line .. 'G\\kf')
      h.assert_eq(folds(), expected)
      h.assert_eq(lua("return vim.fn.line('.')"), line)
    end
  end
end)

run_test('fold_commands_skip_cells_with_one_line', function()
  press('G\\kf')
  h.assert_eq(folds(), 'a b c d')
  h.assert_eq(lua('return vim.g.notice'), 'Cell has no content to fold (single line or empty)')
  press(':NotebookFoldAll<CR>')
  h.assert_eq(folds(), 'A B C d')
  press(':NotebookUnfoldAll<CR>')
  h.assert_eq(folds(), 'a b c d')
end)

run_test('fold_commands_fold_cells_with_one_line_to_hide_their_output', function()
  press('G\\kf')
  h.assert_eq(folds(), 'a b c D')
  press('gg]]<CR>onew<Esc><Esc>', 'u', 'gg]]\\kf')
  h.assert_eq(folds(), 'a B c D')
  press(':NotebookUnfoldAll<CR>')
  h.assert_eq(folds(), 'a b c d')
  press(':NotebookFoldAll<CR>')
  h.assert_eq(folds(), 'A B C D')
end, { folding = { hide_output = true } })

local success = h.summary()
if success then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

-- Every way into a cell: the cursor lands where Vim would put it, keys that follow at once go into the cell, and one
-- undo undoes one thing. Also what belongs to a cell from the moment it is open: its keys and its "modified" flag.
-- These tests type in a second Neovim, because feedkeys() cannot stay in Insert mode.
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_enter_cell.lua

local h = require('tests.helpers')

print('')
print(string.rep('=', 60))
print('Running enter cell tests')
print(string.rep('=', 60))
print('')

local leader = vim.g.mapleader or '\\'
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

---Press keys one by one. Neovim is idle in between.
local function press_slowly(keys)
  local rest = keys
  while rest ~= '' do
    local key = rest:match('^<[^>]+>') or rest:sub(1, 1)
    rest = rest:sub(#key + 1)
    press(key)
  end
end

local function rows(count)
  local text = {}
  for i = 1, count do text[i] = ('row %d\n'):format(i) end
  return { { output_type = 'stream', name = 'stdout', text = table.concat(text) } }
end

---Open a notebook in a second Neovim
---@param cells (string|table)[] Code cells, or whole cells
---@param opts { keymaps: table?, lines: number? }|nil
local function start(cells, opts)
  opts = opts or {}
  dir = vim.fn.tempname()
  vim.fn.mkdir(dir)
  for i, cell in ipairs(cells) do
    if type(cell) == 'string' then cell = { source = cell } end
    cells[i] = vim.tbl_extend('keep', cell, { cell_type = 'code', id = 'cell-' .. i, metadata = vim.empty_dict() })
    if cells[i].cell_type == 'code' then cells[i].outputs = cells[i].outputs or {} end
  end
  vim.fn.writefile({ vim.json.encode({ nbformat = 4, nbformat_minor = 5, metadata = vim.empty_dict(), cells = cells }) },
    dir .. '/one.ipynb')
  child = vim.fn.jobstart({ vim.v.progpath, '--headless', '--embed', '-u', vim.fn.fnamemodify('tests/minimal_init.lua', ':p') },
    { rpc = true, cwd = dir, env = { NVIM_LOG_FILE = dir .. '/log', IPYNB_TEST_LSP_SERVER = 'none' } })
  lua([[
    local keymaps, lines = ...
    vim.o.columns, vim.o.lines = 100, lines
    vim.keymap.set({ '', '!' }, '<F12>', '<Cmd>let g:handled = 1<CR>')
    _G.notices = {}
    vim.notify = function(msg) table.insert(_G.notices, msg) end
    if keymaps ~= vim.NIL then require('ipynb').setup({ keymaps = keymaps }) end
    vim.cmd.edit('one.ipynb')
    _G.state = require('ipynb.state').get()
  ]], opts.keymaps or vim.NIL, opts.lines or 40)
  settle()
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

---The text of all cells, as the notebook shows it. Fails if the plugin's list of cells differs.
local function cells()
  local shown, listed = unpack(lua([[
    local shown, listed = {}, {}
    for i, cell in ipairs(state.cells) do
      local first, last = require('ipynb.cells').get_content_range(state, i)
      shown[i] = table.concat(vim.api.nvim_buf_get_lines(state.facade_buf, first, last + 1, false), '\n')
      listed[i] = cell.source
    end
    return { shown, listed }
  ]]))
  assert_same(listed, shown, 'the list of cells and the text on screen')
  return shown
end

---Where the cursor is: the cell being edited (nil in Notebook mode), line and column (from 0) there, and the mode
local function where()
  return lua([[
    local pos, edit = vim.api.nvim_win_get_cursor(0), state.edit_state
    return { cell = edit and edit.win == vim.api.nvim_get_current_win() and edit.cell_idx or nil,
      line = pos[1], col = pos[2], mode = vim.api.nvim_get_mode().mode }
  ]])
end

local function no_error(msg)
  h.assert_eq(lua('return vim.v.errmsg'), '', msg)
end

-- The keys that open a cell (issues #64 and #65)

local FUNCTION = 'def f(x):\n    y = 1\n\n    # note\n    return y\nz'
local LIST = '- one\n  two'

---What Vim makes of the same keys in an ordinary file: the text, and the cursor before <Esc>
local function in_vim(filetype, text, line, col, keys)
  return unpack(lua([[
    local filetype, text, line, col, keys = ...
    vim.cmd('tabnew')
    vim.bo.buftype, vim.bo.filetype = 'nofile', filetype
    vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.split(text, '\n'))
    vim.api.nvim_win_set_cursor(0, { line, col })
    local cursor
    vim.keymap.set('i', '<F11>', function() cursor = vim.api.nvim_win_get_cursor(0) end, { buffer = true })
    vim.cmd('normal ' .. vim.keycode(keys .. '<F11><Esc>'))
    local result = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
    vim.cmd('bwipeout!')
    return { result, cursor }
  ]], filetype, text, line, col, keys))
end

for _, speed in ipairs({ 'burst', 'slow' }) do
  for _, key in ipairs({ 'i', 'I', 'a', 'A', 'o', 'O' }) do
    run_test(('key_that_opens_a_cell_does_what_it_does_in_vim %s %s'):format(key, speed), function()
      local before = { 'a', FUNCTION, '', LIST }
      start({ 'a', FUNCTION, '', { cell_type = 'markdown', source = LIST } })
      for idx = 2, 4 do
        local first, last = unpack(lua([[return { require('ipynb.cells').get_content_range(state, ...) }]], idx))
        local lines = vim.split(before[idx], '\n')
        -- From the top border (row 0) to the bottom border, at the start, in the middle and at the end of each line
        for row = 0, #lines + 1 do
          local text = lines[row] or '# <<ipynb'
          local cols = {}
          for _, col in ipairs({ 0, math.floor(#text / 2), math.max(#text - 1, 0) }) do cols[col] = true end
          for col in pairs(cols) do
            h.assert_eq(last - first + 1, #lines)
            lua('vim.api.nvim_win_set_cursor(0, { ... })', first + row, col)
            -- On a border, `o` and `O` add a line inside the cell
            local vim_key = key
            if row == 0 and key == 'o' then vim_key = 'O' elseif row > #lines and key == 'O' then vim_key = 'o' end
            local line = math.min(math.max(row, 1), #lines)
            local typed = row % 2 == 0 and 'Q' or 'Q W'
            local text_in_vim, cursor = in_vim(idx == 4 and 'markdown' or 'python', before[idx], line,
              math.min(col, #lines[line]), vim_key .. typed)

            local msg = ('cell %d, line %d, column %d'):format(idx, row, col)
            local type_keys = speed == 'burst' and press or press_slowly
            type_keys(key .. typed)
            assert_same(where(), { cell = idx, line = cursor[1], col = cursor[2], mode = 'i' }, msg)
            type_keys('<Esc>')
            local expected = vim.deepcopy(before)
            expected[idx] = text_in_vim
            assert_same(cells(), expected, msg)
            type_keys('<Esc>u')
            assert_same(cells(), before, msg .. ', after one undo')
            h.assert_eq(where().cell, nil, msg .. ', after <Esc>')
          end
        end
      end
      no_error()
    end)
  end
end

run_test('count_before_a_key_that_opens_a_cell', function()
  local text = 'one\n  two'
  start({ 'a', text, 'c' })
  for _, key in ipairs({ 'i', 'I', 'a', 'A', 'o', 'O' }) do
    for _, count in ipairs({ '1', '3', '12' }) do
      press('gg]]j')
      press(count .. key .. 'x<Esc>')
      assert_same(cells(), { 'a', (in_vim('python', text, 2, 0, count .. key .. 'x')), 'c' }, count .. key)
      press('<Esc>u')
      assert_same(cells(), { 'a', text, 'c' }, 'undo after ' .. count .. key)
    end
  end
  -- A count for another command must not be used again
  press('gg3jgg]]ix<Esc>')
  h.assert_eq(cells()[2], 'xone\n  two')
  no_error()
end)

-- Keys that run a cell and close it while text is being typed (issue #130)

for keys, expected in pairs({
  ['<S-CR>'] = { 'a\nif a:\n', '    \nb' },
  ['<M-CR>'] = { 'a\nif a:\n', '', '    \nb' },
}) do
  run_test('key_that_closes_a_cell_removes_automatic_indentation ' .. keys, function()
    start({ 'a', '    \nb' })
    press('ggjoif a:<CR>')
    h.assert_eq(lua('return vim.api.nvim_get_current_line()'), '    ')
    press(keys)
    assert_same(cells(), expected)
    h.assert_eq(where().mode, 'n')
    no_error()

    -- What is typed next goes where it belongs
    press('<Esc>gg<CR>')
    press('A # x' .. keys .. 'Ay<Esc>')
    local text = cells()
    h.assert_eq(text[1], 'a # x\nif a:\n')
    h.assert_eq(text[2]:gsub('%s', '') .. text[#text]:gsub('%s', ''), keys == '<S-CR>' and 'ybyb' or 'yb')
    no_error()
  end)
end

-- Keys that follow at once (issue #66)

for keys, expected in pairs({
  ['<leader>kb'] = { 'a', 'X', 'b', 'c' },
  ['<leader>ka'] = { 'X', 'a', 'b', 'c' },
  ['<M-CR>'] = { 'a', 'X', 'b', 'c' },
  [':NotebookInsertCellBelow<CR>'] = { 'a', 'X', 'b', 'c' },
  ['<CR><leader>kb'] = { 'a', 'X', 'b', 'c' },
  ['<CR><leader>ka'] = { 'X', 'a', 'b', 'c' },
  ['<CR><M-CR>'] = { 'a', 'X', 'b', 'c' },
  ['i<M-CR>'] = { 'a', 'X', 'b', 'c' },
  ['<CR><C-j>'] = { 'a', 'Xb', 'c' },
  ['<CR><C-j><C-k>'] = { 'Xa', 'b', 'c' },
  ['<CR>2<C-j>'] = { 'a', 'b', 'Xc' },
}) do
  run_test('keys_right_after_a_cell_opens_go_into_it ' .. keys, function()
    start({ 'a', 'b', 'c' })
    press('gg' .. keys:gsub('<leader>', leader) .. 'iX<Esc>')
    assert_same(cells(), expected)
    h.assert_eq(where().cell, vim.fn.index(vim.tbl_map(function(text) return text:find('X') ~= nil end, expected), true) + 1)
    no_error()

    -- In Notebook mode, this would cut the cell
    press('dd')
    h.assert_eq(#cells(), #expected, 'number of cells after dd')
    no_error()
  end)
end

run_test('macros_that_add_or_visit_cells', function()
  start({ 'a', 'b', 'c', 'd' })
  press('gg<CR>qqA;<Esc><C-j>q2@q')
  assert_same(cells(), { 'a;', 'b;', 'c;', 'd' })
  h.assert_eq(where().cell, 4)
  press('<Esc>ggqw' .. leader .. 'kbiN<Esc><Esc>q2@w')
  assert_same(cells(), { 'a;', 'N', 'N', 'N', 'b;', 'c;', 'd' })
  press('uu')
  assert_same(cells(), { 'a;', 'N', 'N', 'b;', 'c;', 'd' }, 'undoing the text and the cell')
  no_error()
end)

-- A cell that is not on screen (issue #119)

for _, keys in ipairs({ '<leader>kb', '<M-CR>', 'i<M-CR>' }) do
  run_test('new_cell_below_the_window_is_opened ' .. keys, function()
    for count = 8, 16 do
      start({ 'a', { source = 'print()', outputs = rows(count) }, 'c', 'd', 'e' }, { lines = 24 })
      press('gg]]')
      press((keys:gsub('<leader>', leader)))
      h.assert_eq(where().cell, 3, count .. ' lines of output')
      press_slowly('iadd = 1<Esc>')
      assert_same(cells(), { 'a', 'print()', 'add = 1', 'c', 'd', 'e' }, count .. ' lines of output')
      vim.fn.jobstop(child)
    end
  end)
end

run_test('cell_pushed_off_screen_by_output_is_opened', function()
  start({ 'a', 'b', 'c', 'd', 'e' }, { lines = 24 })
  press('ggjG')
  local before = cells()
  for count = 1, 30 do
    lua([[
      state.cells[2].outputs = ...
      require('ipynb.output').render_outputs(state, 2)
    ]], rows(count))
    settle()
    press('<CR>')
    h.assert_eq(where().cell, 5, count .. ' lines of output')
    press('<Esc>')
  end
  assert_same(cells(), before)
end)

run_test('window_too_small_for_a_cell_says_so', function()
  start({ 'a', 'b' })
  press(':set winminheight=0<CR>:new<CR><C-w>p<C-w>_<C-w>p')
  lua('vim.api.nvim_win_set_height(vim.fn.bufwinid(state.facade_buf), 0)')
  lua([[vim.api.nvim_win_call(vim.fn.bufwinid(state.facade_buf), function() require('ipynb.edit').open(state) end)]])
  h.assert_eq(where().cell, nil)
  h.assert_true(table.concat(lua('return _G.notices')):find('too small', 1, true), 'no message')
end)

-- Keys that arrive while a cell closes

for name, close in pairs({
  ['scrolling the cell off screen'] = function()
    lua([[vim.api.nvim_create_autocmd('WinClosed', { once = true, callback = function() vim.api.nvim_input('   ') end })]])
    for _ = 1, 4 do
      vim.rpcrequest(child, 'nvim_input_mouse', 'wheel', 'down', '', 0, 2, 8)
      settle()
    end
  end,
  ['a click on another cell'] = function() press('<LeftMouse><8,8>   ') end,
  ['<C-o>:q'] = function() press('<C-o>:q<CR>   ') end,
}) do
  run_test('typing_while_a_cell_closes_leaves_the_notebook_alone, ' .. name, function()
    start({ 'a', 'b', 'c', 'd', 'e', 'f' }, { lines = 14 })
    press('ggiX')
    local before = lua('return vim.api.nvim_buf_get_lines(state.facade_buf, 0, -1, false)')
    h.assert_eq(before[2], 'Xa')
    close()
    assert_same(lua('return vim.api.nvim_buf_get_lines(state.facade_buf, 0, -1, false)'), before)
    h.assert_eq(where().cell, nil)
    h.assert_eq(where().mode, 'n')
    assert_same(cells(), { 'Xa', 'b', 'c', 'd', 'e', 'f' })
    -- The next cell can be edited as usual
    press('oY<Esc>')
    h.assert_eq(table.concat(cells(), '\n'):gsub('[^Y]', ''), 'Y')
    no_error()
  end)
end

-- :NotebookDeleteCell (issue #155)

run_test('deleting_cells_one_after_another', function()
  local tall = {}
  for i = 1, 12 do tall[i] = 's' .. i end
  for _, command in ipairs({ ':NotebookDeleteCell<CR>', 'dd' }) do
    for _, line in ipairs({ 1, 6, 11, 12 }) do
      start({ '1', table.concat(tall, '\n'), '3', '4', '5', '6' })
      press('gg]]' .. ('j'):rep(line - 1))
      press(command)
      press(command)
      assert_same(cells(), { '1', '4', '5', '6' }, command .. ' from line ' .. line)
      press('G' .. command .. command)
      assert_same(cells(), { '1', '4' }, command .. ' from the last cell')
      vim.fn.jobstop(child)
    end
  end
end)

-- Keys set to false (issue #137)

---The configured keys that are mapped in the notebook and in the cell being edited
local function mapped(keys)
  return lua([[
    local found = {}
    for name, key in pairs(...) do
      for _, mode in ipairs({ 'notebook', 'cell' }) do
        local buf = mode == 'cell' and state.edit_state.buf or state.facade_buf
        vim.api.nvim_buf_call(buf, function()
          local map = vim.fn.maparg(key, 'n', false, true)
          -- Without a callback it belongs to a filetype plugin
          if map.buffer == 1 and map.callback then table.insert(found, name .. ' ' .. mode) end
        end)
      end
    end
    table.sort(found)
    return found
  ]], keys)
end

run_test('key_set_to_false_is_not_mapped_and_the_others_are', function()
  local keys = require('ipynb.config').defaults.keymaps
  start({ 'a' })
  press('<CR>')
  local all = mapped(keys)
  h.assert_true(#all > vim.tbl_count(keys), vim.inspect(all))
  vim.fn.jobstop(child)
  local off = { every_key = vim.tbl_map(function() return false end, keys) }
  for name in pairs(keys) do off[name] = { [name] = false } end
  for name, keymaps in pairs(off) do
    start({ 'a' }, { keymaps = keymaps })
    press('<CR>')
    h.assert_eq(where().cell, 1, name)
    assert_same(mapped(keys), vim.tbl_filter(function(entry) return keymaps[entry:match('%S+')] == nil end, all), name)
    no_error(name)
    vim.fn.jobstop(child)
  end
end)

run_test('which_key_gets_no_entry_for_a_key_set_to_false', function()
  start({ 'a' }, { keymaps = { add_cell_below = false, jump_to_cell = false } })
  local described = lua([[
    package.loaded['which-key'] = { add = function(specs) _G.specs = specs end }
    require('ipynb.keymaps').setup_facade_keymaps(state)
    return vim.tbl_map(function(spec) return { type(spec[1]), type(spec.desc or spec.group) } end, { unpack(specs) })
  ]])
  h.assert_true(#described > 15, 'entries: ' .. #described)
  for i, spec in ipairs(described) do h.assert_eq(spec[1], 'string', 'entry ' .. i) end
end)

-- Saving with a command that skips a buffer without changes (issue #148)

local function add_output()
  lua([[
    require('ipynb.output').append_output(state.cells[1], { output_type = 'stream', name = 'stdout', text = 'new' })
    require('ipynb.state').mark_if_unsaved(state)
  ]])
  settle()
end

---Check what the file has, how often it was written (`:silent` does not say it), and that nothing is left to save
local function assert_saved(key, expected, msg)
  local saved = vim.json.decode(table.concat(vim.fn.readfile(dir .. '/one.ipynb'), '\n')).cells[1][key]
  if key == 'outputs' then saved = #saved elseif type(saved) == 'table' then saved = table.concat(saved) end
  h.assert_eq(saved, expected, msg)
  h.assert_eq(#lua([[return vim.tbl_filter(function(text) return text:find('Saved') ~= nil end, notices)]]), msg:find(':silent', 1, true) and 0 or 1, msg)
  h.assert_false(lua('return vim.bo[state.facade_buf].modified'), msg .. ': the notebook is still marked as changed')
  no_error(msg)
end

run_test('commands_that_save_only_changes_save_the_notebook', function()
  for keys, cell in pairs({
    [':x<CR>'] = false, [':exit<CR>'] = false, ZZ = false, ['2ZZ'] = false, [':up<CR>'] = 1, [':silent update<CR>'] = 1,
    [':wa<CR>'] = 1, [':w<CR>'] = 1,
  }) do
    start({ 'a', 'b' })
    press('gg<CR>')
    add_output()
    press(keys)
    assert_saved('outputs', 1, 'new output, ' .. keys)
    h.assert_eq(where().cell or false, cell, 'cell being edited after ' .. keys)
    vim.fn.jobstop(child)

    start({ 'a', 'b' })
    add_output()
    press('gg<CR>' .. keys)
    assert_saved('outputs', 1, 'output from before the cell was opened, ' .. keys)
    vim.fn.jobstop(child)

    start({ 'a', 'b' })
    press('gg<CR>Ax<Esc><C-j>' .. keys)
    assert_saved('source', 'ax', 'change in another cell, ' .. keys)
    vim.fn.jobstop(child)

    start({ 'a', 'b' })
    press('gg<CR>' .. leader .. 'km')
    press(keys)
    assert_saved('cell_type', 'markdown', 'other cell type, ' .. keys)
    vim.fn.jobstop(child)
  end
end)

run_test('up_and_x_do_not_write_a_saved_notebook', function()
  for _, keys in ipairs({ ':up<CR>', ':x<CR>' }) do
    start({ 'a', 'b' })
    press('gg<CR>Ax<Esc>:w<CR>')
    press(keys)
    assert_saved('source', 'ax', keys)
    vim.fn.jobstop(child)
  end
end)

-- Neovim refuses to close or reload a modified buffer without `!`. NvChad's <leader>x runs `:bw` in a floating window.
for keys, still_open in pairs({
  [':bw<CR>'] = false, [':bd<CR>'] = false, [':q<CR>'] = false, [':e<CR>'] = true, [':up copy2.ipynb | bw!<CR>'] = false,
}) do
  run_test('unsaved_output_does_not_keep_a_cell_open ' .. keys, function()
    for name, before in pairs({
      nothing = function() end,
      -- These two return keys to press in one go with the ones that close the cell
      ['a cancelled :x'] = function() return ':x<Esc>' end,
      ['a search for x'] = function() return '/x<CR>' end,
      [':up with another file'] = function() press(':up copy.ipynb<CR>') end,
      ['a failed :up'] = function()
        vim.fn.writefile(vim.fn.readfile(dir .. '/one.ipynb'), dir .. '/one.ipynb', 'a')
        press(':silent! up<CR>')
      end,
    }) do
      start({ 'x', 'b' })
      press('gg<CR>')
      add_output()
      local first = before() or ''
      h.assert_eq(where().cell, 1, name)
      lua('vim.v.errmsg = ""')
      press(first .. keys)
      no_error('after ' .. name)
      h.assert_eq(where().cell ~= nil, still_open, 'cell open after ' .. name)
      assert_same(cells(), { 'x', 'b' }, 'after ' .. name)
      h.assert_true(lua('return vim.bo[state.facade_buf].modified'), 'the notebook is still unsaved after ' .. name)
      vim.fn.jobstop(child)
    end
  end)
end

-- Converting a cell sets its keys again

run_test('converted_cell_keeps_its_keys_and_gets_nothing_twice', function()
  local function count()
    return lua([[
      local buf, result = vim.api.nvim_get_current_buf(), { autocmds = {} }
      for _, mode in ipairs({ 'n', 'i', 'x', 's' }) do result[mode] = #vim.api.nvim_buf_get_keymap(buf, mode) end
      for _, autocmd in ipairs(vim.api.nvim_get_autocmds({ buffer = buf })) do
        result.autocmds[autocmd.event] = (result.autocmds[autocmd.event] or 0) + 1
      end
      return result
    ]])
  end
  for _, keys in ipairs({ ':x<CR>', 'ZZ', ':up<CR>' }) do
    start({ 'a', 'b' })
    press('gg<CR>')
    press(leader .. 'km' .. leader .. 'ky')
    local once = count()
    h.assert_eq(once.autocmds.CmdlineLeave, 1)
    for _ = 1, 5 do press(leader .. 'km' .. leader .. 'ky') end
    assert_same(count(), once, 'after ten more conversions')

    for _, key in ipairs({ 'i', 'I', 'a', 'A', 'o', 'O' }) do
      press('<Esc>gg' .. key .. 'Q<Esc>')
      h.assert_eq(where().cell, 1, key)
      h.assert_eq(select(2, cells()[1]:gsub('Q', '')), 1, 'text typed with ' .. key)
      press('u')
      h.assert_eq(cells()[1], 'a', 'one undo after ' .. key)
    end

    press(':w<CR>')
    -- A filetype plugin that is switched off removes its keys with `silent!`
    lua([[_G.notices, vim.v.errmsg = {}, '']])
    add_output()
    press(keys)
    assert_saved('outputs', 1, keys .. ' in a converted cell')
    vim.fn.jobstop(child)
  end
end)

run_test('own_mapping_of_ZZ_works_in_a_cell', function()
  start({ 'a', 'b' })
  lua([[vim.keymap.set('n', 'ZZ', '<Cmd>let g:own = 1<CR>')]])
  press('gg<CR>ZZ')
  h.assert_eq(lua('return vim.g.own'), 1)
  h.assert_eq(where().cell, 1)
end)

run_test('deleting_the_notebook_of_an_open_cell_gives_no_error', function()
  start({ 'a', 'b' })
  press(':vnew<CR><C-w>pgg<CR>')
  h.assert_eq(where().cell, 1)
  press((':%dbwipeout!<CR>:up<CR>'):format(lua('return state.facade_buf')))
  h.assert_false(lua('return vim.api.nvim_buf_is_valid(state.facade_buf)'))
  no_error()
end)

if h.summary() then vim.cmd('qa!') else vim.cmd('cquit 1') end

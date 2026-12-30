-- The window of a cell shows only that cell, no other window shows a cell's buffer, and the notebook is never in Insert
-- mode. Otherwise the cursor is trapped, or typed text never reaches the notebook.
-- These tests type and click in a second Neovim, because feedkeys() cannot stay in Insert mode or use the mouse.
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_cell_window.lua

local h = require('tests.helpers')

print('')
print(string.rep('=', 60))
print('Running cell window tests')
print(string.rep('=', 60))
print('')

local CELL = 2
local TEXT = '# Cell 2\nb = 2'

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
  end, 5), 'Neovim did not handle the keys: ' .. vim.inspect(vim.rpcrequest(child, 'nvim_get_mode')))
  for _ = 1, 3 do lua('') end
end

---Press keys. They all arrive at once, faster than anyone types.
local function press(keys)
  vim.rpcrequest(child, 'nvim_input', keys)
  settle()
end

local function mouse(button, action, row, col)
  vim.rpcrequest(child, 'nvim_input_mouse', button, action, '', 0, row, col)
  settle()
end

---What is on screen: the kind of the current buffer, its name, and everything that must never be the case
local function look()
  return lua([[
    local api, states = vim.api, require('ipynb.state')
    local function name(buf) return vim.fn.fnamemodify(api.nvim_buf_get_name(buf), ':t') end
    local wrong, editors = {}, {}
    local win, buf, mode = api.nvim_get_current_win(), api.nvim_get_current_buf(), api.nvim_get_mode().mode
    local result = { where = 'file', name = name(buf), mode = mode, line = api.nvim_get_current_line(),
      float = api.nvim_win_get_config(win).relative ~= '', height = api.nvim_win_get_height(win), wins = #api.nvim_list_wins() }
    for facade_buf, state in pairs(states.notebooks) do
      if facade_buf == buf then
        result.where = 'notebook'
        result.cell = require('ipynb.cells').get_cell_at_line(state, api.nvim_win_get_cursor(win)[1] - 1)
        if mode:find('^[iR]') then table.insert(wrong, 'Insert mode in the notebook') end
      end
      local edit = state.edit_state
      if edit then
        editors[edit.win] = true
        if edit.win == win then result.where, result.cell = 'cell', edit.cell_idx end
        local shown = api.nvim_win_get_buf(edit.win)
        if shown ~= edit.buf then table.insert(wrong, 'the window of a cell shows ' .. name(shown)) end
      end
    end
    for _, w in ipairs(api.nvim_list_wins()) do
      local b = api.nvim_win_get_buf(w)
      if vim.b[b].ipynb_is_edit_buffer and not editors[w] then table.insert(wrong, 'a window shows ' .. name(b)) end
    end
    for _, b in ipairs(api.nvim_list_bufs()) do
      if vim.b[b].ipynb_is_edit_buffer and vim.bo[b].buflisted then table.insert(wrong, name(b) .. ' is listed') end
    end
    result.wrong = table.concat(wrong, ', ')
    return result
  ]])
end

local function assert_where(where, expected, msg)
  local seen = look()
  h.assert_eq(seen.wrong, '', msg)
  h.assert_eq(seen.where, where, (msg or '') .. ' ' .. vim.inspect(seen))
  for key, value in pairs(expected or {}) do h.assert_eq(seen[key], value, (msg or '') .. ' ' .. key) end
  return seen
end

---The text of a cell as the notebook has it
local function notebook_text(idx)
  return lua([[
    for _, state in pairs(require('ipynb.state').notebooks) do
      if vim.api.nvim_buf_get_name(state.facade_buf):match('one%.ipynb$') then
        local first, last = require('ipynb.cells').get_content_range(state, ...)
        return table.concat(vim.api.nvim_buf_get_lines(state.facade_buf, first, last + 1, false), '\n')
      end
    end
  ]], idx or CELL)
end

local function saved_text(idx)
  local source = vim.json.decode(table.concat(vim.fn.readfile(dir .. '/one.ipynb'), '\n')).cells[idx or CELL].source
  return type(source) == 'table' and table.concat(source) or source
end

local function cell_buf()
  return lua([[for _, b in ipairs(vim.api.nvim_list_bufs()) do if vim.b[b].ipynb_is_edit_buffer then return b end end]])
end

---Open one.ipynb in a second Neovim, with two.ipynb and other.py beside it
local function start()
  dir = vim.fn.tempname()
  vim.fn.mkdir(dir)
  local notebook = vim.fn.readfile(h.fixture_path('three_cells.ipynb'))
  vim.fn.writefile(notebook, dir .. '/one.ipynb')
  vim.fn.writefile(notebook, dir .. '/two.ipynb')
  vim.fn.writefile(vim.fn['repeat']({ 'line' }, 60), dir .. '/other.py')
  local init = vim.fn.fnamemodify('tests/minimal_init.lua', ':p')
  child = vim.fn.jobstart({ vim.v.progpath, '--headless', '--embed', '-u', init, 'one.ipynb' },
    { rpc = true, cwd = dir, env = { NVIM_LOG_FILE = dir .. '/log', IPYNB_TEST_LSP_SERVER = 'none' } })
  lua([[
    vim.o.columns, vim.o.lines = 100, 40
    vim.o.number, vim.wo.number = true, true
    vim.keymap.set({ '', '!', 't' }, '<F12>', '<Cmd>let g:handled = 1<CR>')
    _G.notices = {}
    vim.notify = function(msg) table.insert(_G.notices, msg) end
  ]])
  settle()
end

local function run_test(name, fn)
  h.run_test(name, function()
    start()
    local ok, err = pcall(fn)
    vim.fn.jobstop(child)
    vim.fn.delete(dir, 'rf')
    assert(ok, err)
  end)
end

---Open the cell with the cursor on its first line
local function enter_cell(keys)
  press(']]' .. (keys or '<CR>'))
  assert_where('cell', { cell = CELL })
end

for _, case in ipairs({
  { ':e other.py<CR>' },
  { ':e other.py<CR>', before = ':set nohidden<CR>' },
  { ':b two.ipynb<CR>', 'notebook', 'two.ipynb', before = ':badd two.ipynb<CR>' },
  { ':bprevious<CR>', before = ':badd other.py<CR>' },
  { '4<C-o>', before = ':e other.py<CR>5G:b one.ipynb<CR>' },
  { ':cc 1<CR>', before = [[:call setqflist([{'filename': 'other.py', 'lnum': 5}])<CR>]] },
  { ':enew<CR>', 'file', '' },
  { ':NotebookCreate new<CR>', 'notebook', 'new.ipynb' },
  { [[:lua b = vim.api.nvim_create_buf(false, true); vim.bo[b].bufhidden = 'wipe'; vim.api.nvim_win_set_buf(0, b)<CR>]], 'file', '' },
}) do
  local keys, where, name = case[1], case[2] or 'file', case[3] or 'other.py'
  run_test(('file_opened_from_a_cell_gets_the_window_of_the_notebook %s%s'):format(case.before or '', keys), function()
    if case.before then press(case.before) end
    local height = look().height
    enter_cell()
    press('A # typed<Esc>')
    press(keys)
    assert_where(where, { name = name, float = false, height = height, wins = 1 }, 'after ' .. keys)
    h.assert_eq(notebook_text(), '# Cell 2 # typed\nb = 2')
    h.assert_true(lua('return vim.wo.number'), 'the file should have line numbers, as when opened from the notebook')

    press('<C-o>')
    assert_where('notebook', { name = 'one.ipynb', cell = CELL }, 'after <C-o>')
    press('<CR>')
    assert_where('cell', { cell = CELL })
  end)
end

run_test('tag_stack_leads_back_from_a_definition_to_the_cell', function()
  enter_cell('jA')
  press('<Esc>')
  -- The steps of vim.lsp.buf.definition()
  lua([[
    local win = vim.api.nvim_get_current_win()
    local buf, from = vim.fn.bufadd('other.py'), vim.fn.getpos('.')
    from[1] = vim.api.nvim_get_current_buf()
    vim.fn.settagstack(win, { items = { { tagname = 'b', from = from } } }, 't')
    vim.api.nvim_win_set_buf(win, buf)
    vim.api.nvim_win_set_cursor(win, { 30, 0 })
  ]])
  settle()
  assert_where('file', { name = 'other.py' })
  h.assert_eq(lua('return vim.fn.line(".")'), 30)
  press('<C-t>')
  assert_where('notebook', { cell = CELL, line = 'b = 2' })
end)

run_test('window_pinned_to_the_notebook_opens_no_file_from_a_cell', function()
  press(':setlocal winfixbuf<CR>')
  enter_cell()
  press(':silent! e other.py<CR>')
  assert_where('cell', { cell = CELL })
  press('<Esc>')
  assert_where('notebook', { cell = CELL })
end)

for _, keys in ipairs({ '<C-w>v', '<C-w>s', ':tab split<CR>', '<C-w>T', ':vsplit | wincmd p<CR>' }) do
  run_test('split_of_a_cell_shows_the_notebook ' .. keys, function()
    enter_cell()
    press('j' .. keys)
    assert_where('notebook', { cell = CELL, line = 'b = 2', float = false, wins = 2 }, 'after ' .. keys)
    press('oc = 3<Esc>:w<CR>')
    assert_where('cell', { cell = CELL })
    h.assert_eq(saved_text(), TEXT .. '\nc = 3')
    press('<Esc>')
    assert_where('notebook', { cell = CELL })
  end)
end

for _, case in ipairs({
  { ':b %d<CR>' }, { ':sbuffer %d<CR>' }, { "'A" }, { '<C-^>', before = ':noautocmd b %d<CR>:noautocmd b one.ipynb<CR>' },
  { '2<C-o>', before = ':noautocmd b %d<CR>gg:noautocmd b one.ipynb<CR>' },
  { ':cc 1<CR>', before = [[:call setqflist([{'bufnr': %d, 'lnum': 2}])<CR>]] },
}) do
  run_test('buffer_of_a_closed_cell_shows_the_notebook ' .. case[1], function()
    enter_cell('<CR>jmA')
    press('<Esc>')
    if case.before then press(case.before:format(cell_buf())) end
    press('G')
    press(case[1]:format(cell_buf()))
    assert_where('notebook', { cell = CELL }, 'after ' .. case[1])
    press('Oc = 3<Esc>:w<CR>')
    assert_where('cell', { cell = CELL })
    h.assert_true(saved_text():find('c = 3', 1, true), 'typed text should be in the file: ' .. saved_text())
  end)
end

run_test('buffer_of_a_deleted_cell_shows_the_notebook', function()
  enter_cell()
  press('<Esc>dd')
  press(':b ' .. cell_buf() .. '<CR>')
  assert_where('notebook', { name = 'one.ipynb' })
end)

run_test('buffer_of_a_cell_opens_its_closed_notebook', function()
  enter_cell()
  press('<Esc>:e other.py<CR>')
  press(':bdelete one.ipynb<CR>')
  press(':b ' .. cell_buf() .. '<CR>')
  assert_where('notebook', { name = 'one.ipynb' })
end)

for _, keys in ipairs({ ':e<CR>', ':e!<CR>', ':set buflisted<CR>', ':lua vim.bo.buflisted = true<CR>' }) do
  run_test('buffer_of_a_cell_stays_out_of_the_buffer_list ' .. keys, function()
    press(':badd other.py<CR>')
    -- A tab line that keeps its own list of buffers
    lua([[
      _G.tabs = {}
      vim.api.nvim_create_autocmd({ 'BufAdd', 'BufDelete' }, {
        callback = function(ev) _G.tabs[tostring(ev.buf)] = ev.event == 'BufAdd' or nil end,
      })
    ]])
    enter_cell()
    press(keys)
    assert_where('cell', { cell = CELL }, 'after ' .. keys)
    h.assert_true(lua('return _G.tabs[...] == nil', tostring(cell_buf())), 'entry in a tab line')
    press(':mksession session.vim<CR>')
    h.assert_false(table.concat(vim.fn.readfile(dir .. '/session.vim'), '\n'):find('[one.ipynb', 1, true), 'entry in a session')

    press('<Esc>:bnext<CR>')
    assert_where('file', { name = 'other.py' })
    press(':bnext<CR>')
    assert_where('notebook', { name = 'one.ipynb', cell = CELL })
    press('oc = 3<Esc>:w<CR>')
    h.assert_eq(saved_text(), '# Cell 2\nc = 3\nb = 2')
  end)
end

run_test('cell_opened_before_the_window_moves_gets_the_typed_text', function()
  press(':e two.ipynb<CR>')
  enter_cell()
  press(':b one.ipynb<CR>oc = 3<Esc>:w<CR>')
  assert_where('notebook', { mode = 'n' })
  h.assert_true(notebook_text(1):find('c = 3', 1, true), notebook_text(1))
  h.assert_eq(saved_text(1), notebook_text(1))
end)

for _, keys in ipairs({ '<C-w>v', '<C-w>v<Esc>', '<C-w>T', ':e<CR><Esc>:b %d<CR>' }) do
  run_test('text_typed_before_the_notebook_appears_is_not_lost_silently ' .. keys, function()
    enter_cell()
    lua('vim.v.errmsg = ""')
    press(keys:format(cell_buf()) .. 'oc = 3<Esc>:w<CR>')
    assert_where('notebook', { cell = CELL })
    if notebook_text() == TEXT then
      h.assert_true(lua('return vim.v.errmsg'):find('E21', 1, true), 'the text was dropped without an error')
    else
      h.assert_eq(notebook_text(), '# Cell 2\nc = 3\nb = 2')
      h.assert_eq(saved_text(), '# Cell 2\nc = 3\nb = 2')
    end
    local lines = lua('return vim.api.nvim_buf_get_lines(..., 0, -1, false)', cell_buf())
    h.assert_eq(table.concat(lines, '\n'), notebook_text(), 'the buffer of the cell')
  end)
end

run_test('writing_the_buffer_of_a_closed_cell_saves_the_notebook_or_says_no', function()
  enter_cell()
  press('A # typed<Esc><C-w>s<Esc>:w<CR>')
  h.assert_eq(saved_text(), '# Cell 2 # typed\nb = 2')

  press(':only | e other.py | bdelete one.ipynb | noautocmd b ' .. cell_buf() .. '<CR>')
  lua('_G.notices = {}')
  press(':w<CR>')
  h.assert_true(table.concat(lua('return _G.notices')):find('Nothing was saved', 1, true), 'no message')
end)

run_test('leaving_a_cell_while_typing_ends_insert_mode', function()
  press(':vsplit two.ipynb<CR>')
  local other_col = lua('return vim.fn.win_screenpos(0)[2] + 8')
  press('<C-w>p')
  local function assert_can_move(msg)
    assert_where('notebook', { mode = 'n' }, msg)
    local line = lua('return vim.fn.line(".")')
    press('gg')
    h.assert_eq(lua('return vim.fn.line(".")'), 1, msg .. ', gg from line ' .. line)
  end

  local col = lua('return vim.fn.win_screenpos(0)[2] + 8')
  enter_cell('i')
  h.assert_eq(look().mode, 'i')
  mouse('left', 'press', 10, col)
  h.assert_eq(look().name, 'one.ipynb')
  assert_can_move('click on another cell')

  enter_cell('i')
  mouse('left', 'press', 5, other_col)
  h.assert_eq(look().name, 'two.ipynb')
  assert_can_move('click on another notebook')
  press('<C-w>p')
  if look().where == 'cell' then press('<Esc>') end
  h.assert_eq(look().name, 'one.ipynb')

  press('gg')
  enter_cell('i')
  press('<C-o>:q<CR>')
  assert_can_move('<C-o>:q')

  press(':startinsert<CR>')
  assert_can_move(':startinsert')

  enter_cell('i')
  press('<C-o>:b two.ipynb<CR>')
  h.assert_eq(look().name, 'two.ipynb')
  assert_can_move('<C-o>:b')
  press(':b one.ipynb<CR>')

  lua('vim.o.lines = 14')
  press('gg')
  enter_cell('i')
  for _ = 1, 4 do mouse('wheel', 'down', 2, col) end
  assert_can_move('wheel until the cell is off screen')
end)

run_test('insert_mode_goes_on_while_a_preview_shows_the_notebook', function()
  enter_cell('i')
  lua([[
    local buf = vim.fn.bufnr('one.ipynb')
    local win = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false,
      { relative = 'editor', row = 1, col = 60, width = 30, height = 5 })
    vim.api.nvim_win_set_buf(win, buf)
  ]])
  press('zz ')
  assert_where('cell', { cell = CELL, mode = 'i' })
  h.assert_eq(notebook_text(), 'zz ' .. TEXT)
end)

run_test('preview_of_a_cell_by_another_plugin_is_left_alone', function()
  enter_cell()
  press('<Esc>')
  local buf = cell_buf()
  lua([[
    local win = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false,
      { relative = 'editor', row = 1, col = 60, width = 30, height = 5 })
    vim.api.nvim_win_set_buf(win, ...)
  ]], buf)
  settle()
  h.assert_eq(lua('return vim.api.nvim_win_get_buf(vim.fn.win_getid(2))'), buf)
  h.assert_eq(look().where, 'notebook')
end)

if h.summary() then vim.cmd('qa!') else vim.cmd('cquit 1') end

-- The borders around the cells as they are on the screen, and the window options that belong to the notebook only.
-- These tests use a second Neovim, because `nvim -l` does not draw all of the screen and feedkeys() cannot stay in
-- Insert mode.
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_notebook_window.lua

local h = require('tests.helpers')

print('')
print(string.rep('=', 60))
print('Running notebook window tests')
print(string.rep('=', 60))
print('')

local child, dir

-- The user's own, all different from those of the plugin. After minimal_init.lua, but before files are opened.
local OWN_OPTIONS = 'autocmd SourcePost *minimal_init.lua set concealcursor=v signcolumn=yes foldmethod=marker foldlevel=3 nofoldenable'
  .. ' wrap fillchars=eob:\\ ,fold:x'

local function lua(code, ...)
  return vim.rpcrequest(child, 'nvim_exec_lua', code, { ... })
end

---Press keys one after the other, and wait until they are handled, and what they scheduled as well
local function press(...)
  for _, keys in ipairs({ ... }) do
    lua('vim.g.handled = 0')
    vim.rpcrequest(child, 'nvim_input', keys .. '<F12>')
    assert(vim.wait(5000, function()
      return not vim.rpcrequest(child, 'nvim_get_mode').blocking and lua('return vim.g.handled') == 1
    end, 5), 'Neovim did not handle the keys')
    for _ = 1, 3 do lua('') end
  end
end

---@param sources string[]
local function write_cells(sources)
  local cells = {}
  for i, source in ipairs(sources) do
    cells[i] = { cell_type = i == 1 and 'markdown' or 'code', id = 'cell-' .. i, metadata = vim.empty_dict(), source = source }
    if i > 1 then
      cells[i].execution_count = i
      cells[i].outputs = { { output_type = 'stream', name = 'stdout', text = 'output ' .. i .. '\n' } }
    end
  end
  vim.fn.writefile({ vim.json.encode({
    cells = cells, metadata = { language_info = { name = 'python' } }, nbformat = 4, nbformat_minor = 5,
  }) }, dir .. '/one.ipynb')
end

---Create a notebook and start a second Neovim
local function start(args)
  dir = vim.fn.tempname()
  vim.fn.mkdir(dir)
  write_cells({ '# Some **bold** text', 'a = 1\na2 = 1', 's = "漢字 é 🎉"\nlong = "' .. ('word '):rep(40) .. '"', 'd = 4' })
  vim.fn.writefile({ 'Some **bold** text', 'line 2', 'line 3' }, dir .. '/other.txt')
  child = vim.fn.jobstart({ vim.v.progpath, '--headless', '--embed', '-u', vim.fn.fnamemodify('tests/minimal_init.lua', ':p'),
    '--cmd', OWN_OPTIONS, unpack(args or {}) },
    { rpc = true, cwd = dir, env = { NVIM_LOG_FILE = dir .. '/log', IPYNB_TEST_LSP_SERVER = 'none' } })
  lua([[
    vim.o.columns, vim.o.lines = 100, 40
    vim.keymap.set({ '', '!', 't' }, '<F12>', '<Cmd>let g:handled = 1<CR>')
    vim.notify = function(msg) vim.g.notice = msg end
  ]])
end

local function run_test(name, fn, args)
  h.run_test(name, function()
    start(args)
    local ok, err = pcall(fn)
    vim.fn.jobstop(child)
    vim.fn.delete(dir, 'rf')
    assert(ok, err)
  end)
end

--------------------------------------------------------------------------------
-- Borders
--------------------------------------------------------------------------------

---Check the borders of all cells in every window of the notebook in this tab page
local function assert_borders(when)
  local wrong = lua([[
    vim.cmd.redraw()
    local wrong = {}
    local _, state = next(require('ipynb.state').notebooks)
    local shown = vim.tbl_filter(function(win) return vim.api.nvim_win_get_buf(win) == state.facade_buf end, vim.api.nvim_tabpage_list_wins(0))
    for _, win in ipairs(shown) do
      local info = vim.fn.getwininfo(win)[1]
      local text_col, last_col = info.wincol + info.textoff, info.wincol + info.width - 1
      local content = false
      for line = info.topline, info.botline do
        local text = vim.fn.getbufline(state.facade_buf, line)[1]
        local row = vim.fn.screenpos(win, line, 1).row
        local gutter = ''
        for col = info.wincol, text_col - 1 do gutter = gutter .. vim.fn.screenstring(row, col) end
        local edges = vim.fn.screenstring(row, text_col) .. vim.fn.screenstring(row, last_col)
        local expected
        if text:find('^# <<ipynb_nvim:') then
          content, expected = true, '╭╮'
        elseif text == '# <</ipynb_nvim>>' then
          content, expected = false, '╰╯'
        end
        if expected and edges ~= expected then
          wrong[#wrong + 1] = ('window %d line %d: %s instead of %s'):format(win, line, edges, expected)
        end
        local border = ''
        for col = text_col, last_col do border = border .. vim.fn.screenstring(row, col) end
        if expected and (border:find('   ', 1, true) or select(2, border:gsub('%[', '')) ~= select(2, border:gsub('%]', ''))) then
          wrong[#wrong + 1] = ('window %d line %d: gap or cut hint in %s'):format(win, line, border)
        end
        if (gutter:find('│', 1, true) ~= nil) ~= (content and not expected) then
          wrong[#wrong + 1] = ('window %d line %d: %q to the left of the text'):format(win, line, gutter)
        end
      end
    end
    return table.concat(wrong, '\n')
  ]])
  h.assert_eq(wrong, '', when)
end

run_test('left_border_stays_while_a_cell_is_edited', function()
  press(':e one.ipynb<CR>', ']]<CR>')
  assert_borders('before')
  for _, keys in ipairs({ 'o', 'b', '<CR>', 'c', '<Esc>', 'x', 'dd', 'u', '<C-r>', 'Go', '漢', '<Esc>', '<Esc>' }) do
    press(keys)
    assert_borders('after ' .. keys)
  end
end)

run_test('new_cell_has_borders_when_it_opens', function()
  press(':e one.ipynb<CR>', ']]')
  for _, keys in ipairs({ 'i<M-CR>', 'ib', '<M-CR>', 'ic<CR>d', '<Esc>', '<Esc>', '<Bslash>ka', 'oe', '<Esc><Esc>' }) do
    press(keys)
    assert_borders('after ' .. keys)
  end
  local sources = lua([[
    local _, state = next(require('ipynb.state').notebooks)
    return vim.tbl_map(function(cell) return cell.source end, vim.list_slice(state.cells, 3, 5))
  ]])
  h.assert_eq(table.concat(sources, '|'), 'b|\ne|c\nd')
end)

run_test('left_border_stays_after_undo_with_a_status_column_that_remembers_signs', function()
  -- Like that of snacks.nvim, which looks for signs once in 50 ms. This one does it once for each text.
  lua([[
    local seen = {}
    function _G.StatusColumn()
      local buf = vim.api.nvim_win_get_buf(vim.g.statusline_winid)
      local key = table.concat({ buf, vim.b[buf].changedtick, vim.v.lnum }, ' ')
      if not seen[key] then
        local marks = vim.api.nvim_buf_get_extmarks(buf, -1, { vim.v.lnum - 1, 0 }, { vim.v.lnum - 1, -1 }, { details = true, type = 'sign' })
        seen[key] = marks[1] and marks[1][4].sign_text or '  '
      end
      return vim.v.virtnum == 0 and seen[key] or '  '
    end
    vim.o.statuscolumn = '%!v:lua.StatusColumn()'
  ]])
  press(':e one.ipynb<CR>', ']]<CR>', 'x', 'u')
  assert_borders('after u in a cell')
  press('<Esc>', 'u', '<C-r>')
  assert_borders('after <C-r> in the notebook')
end)

run_test('left_border_stays_when_a_cell_is_formatted', function()
  press(':e one.ipynb<CR>', ']]')
  -- A server that adds text to the first line, with a line break every second time
  lua([[
    local _, state = next(require('ipynb.state').notebooks)
    local text, other = '  # formatted', '\nb = 1'
    vim.lsp.start({ name = 'fake', root_dir = '/', cmd = function()
      return {
        request = function(method, params, callback)
          if method == 'textDocument/rangeFormatting' then
            local first = params.range.start.line
            local start = { line = first, character = #vim.api.nvim_buf_get_lines(state.shadow_buf, first, first + 1, false)[1] }
            callback(nil, { { range = { start = start, ['end'] = vim.deepcopy(start) }, newText = text } })
            text, other = other, text
          else
            callback(nil, { capabilities = { documentRangeFormattingProvider = true } })
          end
          return true, 1
        end,
        notify = function() return true end,
        is_closing = function() return false end,
        terminate = function() end,
      }
    end }, { bufnr = state.shadow_buf })
  ]])
  for _, keys in ipairs({ ':NotebookFormatCell<CR>', '<CR>:NotebookFormatCell<CR>' }) do
    for _ = 1, 2 do
      lua('vim.g.notice = nil')
      press(keys)
      h.assert_eq(lua('return vim.g.notice'), 'Cell formatted')
      assert_borders('after ' .. keys)
    end
  end
end)

run_test('right_border_is_at_the_edge_when_a_notebook_opens', function()
  press(':e one.ipynb<CR>')
  assert_borders('opened')
  press(':e!<CR>')
  assert_borders('reloaded')
end)

run_test('right_border_is_at_the_edge_with_all_kinds_of_columns', function()
  press(':e one.ipynb<CR>')
  for _, option in ipairs({ 'number', 'relativenumber', 'numberwidth=8', 'signcolumn=yes:3', 'foldcolumn=2', 'nonumber', 'signcolumn=auto',
    'statuscolumn=%l\\ %s\\ \\ ', 'statuscolumn=%30(%s%l%)', 'statuscolumn=', 'norelativenumber', 'foldcolumn=0', 'columns=70', 'columns=110' }) do
    press(':set ' .. option .. '<CR>')
    assert_borders('after :set ' .. option)
  end
end)

run_test('right_border_is_at_the_edge_in_windows_of_different_widths', function()
  press(':e one.ipynb<CR>', ']]', ':vsplit<CR>')
  assert_borders('split')
  press(':setlocal number<CR>')
  for width = 50, 28, -1 do
    press((':vertical resize %d<CR>'):format(width))
    assert_borders('window of ' .. width .. ' columns')
  end
  press(']]', '<CR>', 'ob', '<Esc>')
  assert_borders('edited in the narrow window')
  press('<Esc>', '<C-w>l', ':setlocal foldcolumn=2<CR>', 'j')
  assert_borders('in the wide window')
end)

run_test('scrollbar_of_another_plugin_does_not_move_the_right_border', function()
  press(':e one.ipynb<CR>')
  -- Like nvim-scrollbar: the bar on two lines, and a diagnostic on the third. The border shows through the bar.
  local corners = lua([[
    local ns, corners = vim.api.nvim_create_namespace('scrollbar'), {}
    vim.api.nvim_set_hl(0, 'Bar', { bg = '#444444', blend = 30 })
    local bar = { virt_text = { { ' ', 'Bar' } }, virt_text_pos = 'right_align', hl_mode = 'blend' }
    local mark = { virt_text = { { '-' } }, virt_text_pos = 'right_align' }
    for i, line in ipairs({ 1, 3, 5 }) do vim.api.nvim_buf_set_extmark(0, ns, line - 1, 0, i < 3 and bar or mark) end
    vim.cmd.redraw()
    for i, line in ipairs({ 1, 3, 5 }) do
      local row = vim.fn.screenpos(0, line, 1).row
      corners[i] = vim.fn.screenstring(row, vim.o.columns - 1) .. vim.fn.screenstring(row, vim.o.columns)
    end
    return table.concat(corners, ' ')
  ]])
  h.assert_eq(corners, '─╮ ─╯ ─-')
end)

run_test('borders_stay_when_a_cell_is_added_while_the_status_column_gets_wider', function()
  lua([[
    vim.g.width = 3
    vim.o.statuscolumn = '%{repeat(" ", g:width)}%s'
  ]])
  -- Of what is drawn again, the mark that the window's first line had belongs to another border, depending on this number
  for lines = 1, 5 do
    write_cells({ 'a', 'b', 'c', 'd' .. ('\n'):rep(lines - 1) })
    press(':e! one.ipynb<CR>')
    lua([[
      local visuals, _, state = require('ipynb.visuals'), next(require('ipynb.state').notebooks)
      visuals.render_visible(state) -- as after moving the cursor
      vim.g.width = vim.g.width + 1
      vim.cmd('redraw!')
      require('ipynb.facade').insert_cell(state, 3, 'code')
    ]])
    press('') -- lets Neovim draw the first line again
    assert_borders('last cell with ' .. lines .. ' lines')
  end
end)

-- The columns to the left of the text get wider with the number of lines. With a 'statuscolumn', Neovim notices that while it
-- draws the first line. Plugins such as snacks.nvim draw the screen for a notification, in the middle of a command.
for name, setup in pairs({
  ['no line numbers'] = 'set nonumber',
  number = 'set number numberwidth=1',
  statuscolumn = 'set number numberwidth=1 statuscolumn=%l\\ %s',
  ['statuscolumn without line numbers'] = 'set nonumber statuscolumn=%{line(\'$\')}\\ %s',
}) do
  run_test('borders_stay_complete_when_the_number_of_lines_gets_longer: ' .. name, function()
    press(':' .. setup .. '<CR>')
    lua('vim.notify = function() vim.cmd.redraw() end')
    for _, count in ipairs({ 20, 200 }) do -- 99 and 999 lines
      local sources = vim.fn['repeat']({ 'a = 1\nb = 2' }, count)
      sources[count] = 'c = 3'
      write_cells(sources)
      press(':e! one.ipynb<CR>')
      h.assert_eq(lua([[return vim.fn.line('$')]]), 5 * count - 1)
      for _, place in ipairs({ 'gg', 'G' }) do
        press(place)
        for _, keys in ipairs({ 'ddPP', 'u', '<C-r>', 'u', 'uu', '<Bslash>kb<Esc><Esc>', 'u', '<CR>yyp<Esc>', 'u', '<C-r>u', 'ddPPuuu' }) do
          -- As a moment after moving the cursor
          lua([[require('ipynb.visuals').render_visible(select(2, next(require('ipynb.state').notebooks)))]])
          press(keys)
          assert_borders(('%d cells, %s, %s'):format(count, place, keys))
        end
      end
    end
  end)
end

--------------------------------------------------------------------------------
-- Window options
--------------------------------------------------------------------------------

---Get all options of the current window, the local and the global value
local function options()
  return lua([[
    local options = {}
    for name, info in pairs(vim.api.nvim_get_all_options_info()) do
      if info.scope == 'win' and name ~= 'scroll' then
        options[name] = { vim.api.nvim_get_option_value(name, { scope = 'local' }), vim.api.nvim_get_option_value(name, { scope = 'global' }) }
      end
    end
    return options
  ]])
end

local function assert_options(expected, when)
  for name, value in pairs(options()) do
    h.assert_eq(vim.inspect(value), vim.inspect(expected[name]), when .. ': local and global value of ' .. name)
  end
end

local VARIABLES = ':lua require("ipynb.inspector").show_variables_float({ "x: int = 1" }, 1)<CR>'
local INPUT = ':lua require("ipynb.input").request(require("ipynb.state").get(), { prompt = "Name" }, print, print)<CR>'
-- The user's options, all different from those of the output window and of the input prompt
local ALL_OFF, ALL_ON = ':set nonumber nocursorline nowrap<CR>', ':set number relativenumber cursorline wrap<CR>'

-- The keys that show other.txt or an empty buffer when they are pressed in the notebook
for name, keys in pairs({
  edit = { ':e other.txt<CR>' },
  edit_after_reopening = { ':bd<CR>', ':e one.ipynb<CR>', ':e other.txt<CR>' },
  edit_after_coming_back = { ':new<CR>', ':b one.ipynb<CR>', ':e other.txt<CR>' },
  edit_from_a_split = { '<C-w>v', ':e other.txt<CR>' },
  edit_from_a_cell = { ']]<CR>', ':e other.txt<CR>' },
  edit_after_setlocal = { ':setlocal nowrap signcolumn=no conceallevel=1 foldmethod=indent<CR>', ':e other.txt<CR>' },
  edit_after_a_plugin_set_foldmethod_again = { ':lua vim.opt.foldmethod = "expr"<CR>', ':e other.txt<CR>' },
  bdelete = { ':bd<CR>' },
  split = { ':split other.txt<CR>' },
  split_from_a_cell = { ':setlocal smoothscroll<CR>', ']]<CR>', ':split other.txt<CR>' },
  tab = { ':tabnew other.txt<CR>' },
  tab_from_the_output_window = { ']]:NotebookOutput<CR>', ':tabnew other.txt<CR>', user = ALL_OFF },
  tab_from_the_variables_window = { VARIABLES, ':tabnew other.txt<CR>', user = ALL_OFF },
  tab_from_the_input_prompt = { INPUT, ':tabnew other.txt<CR>' },
}) do
  run_test('other_files_do_not_get_the_options_of_the_notebook: ' .. name, function()
    press(keys.user or ALL_ON)
    local expected = options()
    press(':e one.ipynb<CR>')
    for _, key in ipairs(keys) do
      press(key)
      if key == INPUT then
        assert(vim.wait(5000, function() return lua('return vim.w.ipynb_input_prompt') == true end), 'There should be a prompt')
        press('<C-\\><C-n>')
      end
    end
    h.assert_eq(lua('return vim.bo.filetype .. vim.fn.getline(1)'), name == 'bdelete' and '' or 'textSome **bold** text')
    assert_options(expected, name)
  end)
end

run_test('output_window_has_no_folds', function()
  press(':e one.ipynb<CR>', ']]:NotebookOutput<CR>')
  h.assert_eq(lua('return vim.bo.filetype .. " " .. vim.wo.foldmethod .. " " .. vim.go.foldmethod'), 'notebook_output manual marker')
end)

for name, action in pairs({ error = 'error("from the user")', split = 'vim.cmd("belowright new")' }) do
  run_test('other_files_do_not_get_the_options_after_an_autocommand_of_the_output_window: ' .. name, function()
    local expected = options()
    press(':e one.ipynb<CR>', ']]')
    lua(([[
      vim.api.nvim_create_autocmd('BufEnter', { callback = function()
        if vim.bo.filetype == 'notebook_output' and not vim.g.output then
          vim.g.output = vim.api.nvim_get_current_win()
          %s
          vim.g.split = vim.api.nvim_get_current_win()
        end
      end })
      pcall(vim.cmd, 'NotebookOutput')
    ]]):format(action))
    for _, win in ipairs({ 'output', 'split' }) do
      if lua('return vim.g[...] ~= nil', win) then
        press((':call win_gotoid(g:%s)<CR>'):format(win), ':tabnew other.txt<CR>')
        assert_options(expected, 'from the window ' .. win)
        press(':tabclose<CR>')
      end
    end
    h.assert_eq(lua('return vim.g.split ~= nil'), name == 'split')
  end)
end

run_test('foldmethod_can_be_set_in_other_files', function()
  press(':e one.ipynb<CR>', ':split other.txt<CR>', ':set foldmethod=expr<CR>')
  h.assert_eq(lua('return vim.wo.foldmethod .. " " .. vim.go.foldmethod'), 'expr expr')
end)

run_test('folded_cells_stay_folded_while_another_file_is_shown', function()
  press(':e one.ipynb<CR>', ']]:NotebookFoldCell<CR>', ':e other.txt<CR>', ':b one.ipynb<CR>')
  h.assert_eq(lua('return vim.fn.foldclosed(6) .. " " .. vim.fn.foldclosed(10)'), '6 -1')
end)

run_test('files_seen_before_get_their_options_back', function()
  press(':e other.txt<CR>', ':setlocal conceallevel=1 foldmethod=manual<CR>')
  local expected = options()
  press(':e one.ipynb<CR>', '<C-^>')
  assert_options(expected, 'after <C-^>')
  press('<C-o>', '<C-i>')
  assert_options(expected, 'after <C-o> and <C-i>')
end)

run_test('notebook_keeps_its_options_and_those_changed_by_hand', function()
  press(':e one.ipynb<CR>')
  for _, change in ipairs({ '', ':setlocal conceallevel=0 signcolumn=yes:2 foldlevel=1 nowrap<CR>' }) do
    press(change)
    local expected = options()
    press(':e!<CR>')
    assert_options(expected, 'after ' .. change .. ':e!')
    for _, keys in ipairs({ ':e other.txt<CR>', ':vsplit other.txt<CR>', ':set nohidden | e other.txt<CR>', ']]<CR>:e other.txt<CR>' }) do
      press(keys, ':b one.ipynb<CR>')
      assert_options(expected, 'after ' .. change .. keys)
    end
    press('<C-w>s')
    assert_options(expected, 'after ' .. change .. ' and a split')
  end
  h.assert_eq(lua("return vim.wo.foldmethod .. ' ' .. vim.wo.concealcursor"), 'expr nc')
end)

run_test('preview_of_a_picker_does_not_change_the_notebook', function()
  press(':e one.ipynb<CR>', ':setlocal conceallevel=1<CR>')
  local by_hand = options()
  local function preview()
    lua([[
      local win = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false,
        { relative = 'editor', row = 1, col = 1, width = 50, height = 9 })
      vim.api.nvim_win_set_buf(win, vim.fn.bufnr('one.ipynb'))
      for name, value in pairs({ signcolumn = 'no', foldmethod = 'manual', foldenable = false, conceallevel = 0 }) do
        vim.api.nvim_set_option_value(name, value, { scope = 'local', win = win })
      end
      vim.api.nvim_win_close(win, true)
    ]])
  end
  press(':tabnew other.txt<CR>', ':tabnew<CR>')
  preview()
  press(':b one.ipynb<CR>')
  h.assert_eq(lua([[return table.concat({ vim.wo.signcolumn, vim.wo.foldmethod, vim.wo.conceallevel }, ' ')]]), 'auto expr 2')
  press(':1tabonly<CR>', ':e other.txt<CR>')
  preview()
  press(':b one.ipynb<CR>')
  assert_options(by_hand, 'in the window where they were changed by hand')
  press('<C-w>s', ':e other.txt<CR>', ':b one.ipynb<CR>')
  assert_options(by_hand, 'in a window split from it')
end)

local EDIT, BUFFER, BACK = ':e one.ipynb<CR>', ':b one.ipynb<CR>', ':e other.txt<CR>'
local PREVIEW = [[:lua local win = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, { relative = 'editor', row = 1, col = 1, width = 50, height = 9 })
  vim.api.nvim_win_set_buf(win, vim.fn.bufnr('one.ipynb'))
  for name, value in pairs({ signcolumn = 'no', foldmethod = 'manual', foldenable = false, conceallevel = 0 }) do vim.wo[win][0][name] = value end
  vim.api.nvim_win_close(win, true)]]

-- Ways to get the notebook into a window that shows other.txt. `before` is done once, the rest in each window.
local WAYS_IN = {
  ['command line'] = { args = { 'other.txt', 'one.ipynb' }, BUFFER },
  ['first on the command line'] = { args = { 'one.ipynb', 'other.txt' }, BUFFER },
  [':next'] = { args = { 'other.txt', 'one.ipynb' }, ':2argument<CR>' },
  [':argadd'] = { before = ':argadd one.ipynb<CR>', ':1argument<CR>' },
  [':e'] = { EDIT },
  [':badd and :b'] = { before = ':badd one.ipynb<CR>', BUFFER },
  [':sb'] = { before = ':badd one.ipynb<CR>', ':sb one.ipynb<CR>' },
  [':split'] = { ':split one.ipynb<CR>' },
  [':tabe'] = { ':tabe one.ipynb<CR>' },
  [':tabe after :ball'] = { before = ':badd one.ipynb | vertical ball<CR>' .. BACK, ':tabe one.ipynb<CR>' },
  ['<C-o>'] = { EDIT .. BACK .. '<C-o>' },
  ['<C-^>'] = { EDIT .. BACK .. '<C-^>' },
  [':vimgrep'] = { before = ':vimgrep /a2/ *.ipynb<CR>' .. BACK, ':cfirst<CR>' },
  [':vimgrep with j'] = { before = ':vimgrep /a2/j *.ipynb<CR>', ':cfirst<CR>' },
  ['bufload()'] = { before = ':call bufload(bufadd("one.ipynb"))<CR>', BUFFER },
  ['nvim_win_set_buf() from another window'] = { before = ':badd one.ipynb<CR>',
    ':lua local win = vim.api.nvim_get_current_win() vim.cmd.wincmd("p") vim.api.nvim_win_set_buf(win, vim.fn.bufnr("one.ipynb")) vim.api.nvim_set_current_win(win)<CR>' },
  ['picker with a preview'] = { before = ':badd one.ipynb<CR>', PREVIEW:gsub('\n%s*', ' ') .. '<CR>', BUFFER },
  -- With the notebook in one window and other.txt in the next
  ['session'] = { before = ':only | e one.ipynb | vsplit other.txt | mksession s.vim | silent %bw | source s.vim<CR>' .. BACK .. '<C-w>v', BUFFER },
}

-- Ways out of it, and back. The last one closes it.
local WAYS_OUT = {
  { BACK, BUFFER }, { ':b other.txt<CR>', '<C-^>' }, { '<C-^>', '<C-^>' }, { ':enew<CR>', BUFFER }, { ':e other.txt<CR>', '<C-o>' },
  { ':split other.txt<CR>', ':close<CR>' }, { ':vnew<CR>', ':close<CR>' }, { ':tabnew<CR>', ':tabclose<CR>' }, { '<C-w>s' .. BACK, ':close<CR>' },
  { ']]<CR>:e other.txt<CR>', BUFFER }, { ':bd<CR>' },
}

---Check that the current window shows the notebook with its options, and folds that work
local function assert_notebook(expected, when)
  local shown = lua([=[
    vim.cmd('normal gg]]')
    local values = { vim.bo.filetype }
    for _, name in ipairs({ 'conceallevel', 'concealcursor', 'signcolumn', 'foldmethod', 'foldlevel', 'foldenable', 'fillchars' }) do
      values[#values + 1] = tostring(vim.wo[name])
    end
    local folded = vim.fn.foldclosed(6) ~= -1
    vim.cmd('6foldclose')
    values[#values + 1] = vim.fn.foldtextresult(6)
    if not folded then vim.cmd('6foldopen') end
    return table.concat(values, ' ')
  ]=])
  h.assert_eq(shown:gsub('%(%S+', '('), 'ipynb ' .. expected .. ' eob: ,fold:  a = 1  ( 2 lines)', when)
  assert_borders(when)
end

for name, way in pairs(WAYS_IN) do
  run_test('every_window_has_the_options_of_what_it_shows: ' .. name, function()
    press(BACK)
    local own = options()
    press(':vsplit other.txt<CR>', way.before or '')
    local wins = {}
    for i, when in ipairs({ 'first window', 'second window' }) do
      if i == 2 then press(':call win_gotoid(' .. wins.other .. ')<CR>') end
      wins.other = lua('return vim.fn.win_getid(vim.fn.winnr("#"))')
      press(unpack(way))
      assert_notebook('2 nc auto expr 99 true', when)
      wins[i] = lua('return vim.api.nvim_get_current_win()')
      if i == 1 then press(':setlocal conceallevel=1 signcolumn=yes:2 foldlevel=0<CR>') end
    end
    for i, expected in ipairs({ '1 nc yes:2 expr 0 true', '2 nc auto expr 99 true' }) do
      press(':call win_gotoid(' .. wins[i] .. ')<CR>')
      for _, out in ipairs(WAYS_OUT) do
        local when = 'window ' .. i .. ' after ' .. out[1]
        press(out[1])
        h.assert_eq(lua('return vim.bo.filetype'):gsub('text', ''), '', when)
        assert_options(own, when)
        if not out[2] then break end
        press(out[2])
        assert_notebook(expected, when .. out[2])
      end
      press(EDIT)
    end
  end, way.args)
end

run_test('filetype_autocommand_sees_the_options_of_the_user_and_can_change_folds', function()
  -- render-markdown.nvim takes the values that it finds when it is loaded for those to go back to
  lua([[
    vim.o.conceallevel = 1
    vim.api.nvim_create_autocmd('FileType', { pattern = 'ipynb', callback = function()
      vim.g.found = table.concat({ vim.o.conceallevel, vim.o.concealcursor, vim.o.signcolumn }, ' ')
      vim.opt_local.foldlevel = 0
    end })
  ]])
  press(':e one.ipynb<CR>')
  h.assert_eq(lua('return vim.g.found'), '1 v yes')
  h.assert_eq(lua('return vim.wo.foldlevel'), 0)
end)

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

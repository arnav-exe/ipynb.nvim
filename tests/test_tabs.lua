-- Floating windows that are closed while another tab page is shown. Neovim 0.11 goes on using the memory of such a
-- window if it was both the current and the previous one of its tab page, and crashes. So these tests use a second Neovim.
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_tabs.lua

local h = require('tests.helpers')

print('')
print(string.rep('=', 60))
print('Running tab page tests')
print(string.rep('=', 60))
print('')

-- Afterwards, the window that had the focus before is also the previous window of the tab page
local FLOAT = '<Cmd>lua vim.api.nvim_win_close(vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), true,'
  .. ' { relative = "editor", row = 1, col = 1, width = 10, height = 2 }), true)<CR>'

---Press keys in a notebook. The last ones close the floating window that has the focus in the first tab page, from another
---one. The notebook's window should then have the focus there.
---@param name string
---@param keys string[]
---@param opts { focus: string|nil, change: boolean|nil }|nil focus: the file that has it instead, change: write another
---notebook to the disk before the last keys
local function run_test(name, keys, opts)
  opts = opts or {}
  h.run_test(name, function()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir)
    local cell = { cell_type = 'code', id = 'a', metadata = vim.empty_dict(), source = 'a = 1', execution_count = 1,
      outputs = { { output_type = 'stream', name = 'stdout', text = 'row\n' } } }
    local function write()
      vim.fn.writefile({ vim.json.encode({
        cells = { cell }, metadata = { language_info = { name = 'python' } }, nbformat = 4, nbformat_minor = 5,
      }) }, dir .. '/nb.ipynb')
    end
    write()
    -- MALLOC_PERTURB_: glibc overwrites memory that is freed, so Neovim crashes at once if it goes on using it
    local child = vim.fn.jobstart({ vim.v.progpath, '--headless', '--embed', '-u', vim.fn.fnamemodify('tests/minimal_init.lua', ':p'), 'nb.ipynb' },
      { rpc = true, cwd = dir, env = { NVIM_LOG_FILE = dir .. '/log', IPYNB_TEST_LSP_SERVER = 'none', MALLOC_PERTURB_ = '165' } })
    local function lua(code) return vim.rpcrequest(child, 'nvim_exec_lua', code, {}) end

    local ok, err = pcall(function()
      lua("vim.keymap.set({ '', '!' }, '<F12>', '<Cmd>let g:handled += 1<CR>') vim.g.handled = 0 vim.o.autoread = true")
      local float
      for i, key in ipairs(keys) do
        if lua('return vim.fn.tabpagenr()') == 1 then float = lua('return vim.api.nvim_get_current_win()') end
        if i == #keys and opts.change then
          cell.source = 'a = 10'
          write()
        end
        vim.rpcrequest(child, 'nvim_input', key .. '<F12>')
        assert(vim.wait(5000, function() return lua('return vim.g.handled') == i end, 5), 'Neovim did not handle ' .. key)
        for _ = 1, 3 do lua('') end
      end
      h.assert_false(lua('return vim.api.nvim_win_is_valid(' .. float .. ')'), 'the window should be closed')
      -- 0 if it is a window that does not exist any more
      h.assert_true(lua('return vim.fn.tabpagewinnr(1)') > 0, 'the first tab page should have a current window')
      lua("vim.cmd('redrawtabline | redraw!')")
      local file = lua("vim.cmd('tabfirst') return vim.fn.expand('%:t')")
      h.assert_eq(file, opts.focus or 'nb.ipynb', 'the window with the focus in the first tab page')
    end)
    vim.fn.jobstop(child)
    vim.fn.delete(dir, 'rf')
    assert(ok, err)
  end)
end

for name, keys in pairs({
  tab_split = { '<CR>', ':NotebookOutput<CR>', 'q', ':tab split<CR>' },
  tabnew_and_buffer = { '<CR>', ':NotebookOutput<CR>', 'q', ':tabnew<CR>', ':buffer nb.ipynb<CR>' },
  tabnew_and_edit = { '<CR>', FLOAT, ':tabnew<CR>', ':edit nb.ipynb<CR>' },
  tabedit = { '<CR>', FLOAT, ':tabedit nb.ipynb<CR>' },
  not_the_first_window = { ':leftabove vsplit other<CR>', '<C-w>p', '<CR>', FLOAT, ':tab split<CR>' },
}) do
  run_test('cell_closes_when_the_notebook_is_shown_in_another_tab: ' .. name, keys)
end

run_test('cell_closes_when_the_notebook_is_read_again_in_another_tab', { '<CR>', FLOAT, ':tabnew<CR>', ':checktime<CR>' }, { change = true })

run_test('cell_closes_when_the_notebook_is_deleted_in_another_tab',
  { ':vsplit other<CR>', '<C-w>p', '<CR>', FLOAT, ':tabnew<CR>', ':bdelete! nb.ipynb<CR>' }, { focus = 'other' })

-- Here Neovim closes the window, and the plugin has no part in it
local CHANGE = { '<CR>', 'ob = 1<Esc>', '<Esc>', '<CR>', ':NotebookOutput<CR>', 'q' }
for name, keys in pairs({
  bdelete_all = { ':tabnew<CR>', ':silent! %bdelete<CR>' },
  bwipeout_all = { ':tabnew<CR>', ':silent! %bwipeout<CR>' },
  tab_opened_without_events = { ':noautocmd tabnew<CR>', ':silent! %bdelete<CR>' },
  buffer_deleted = { ':tabnew<CR>', "<Cmd>lua vim.api.nvim_buf_delete(vim.fn.bufnr('nb.ipynb:a'), { force = true })<CR>" },
}) do
  run_test('cell_closed_by_neovim_in_another_tab_while_the_notebook_stays_open: ' .. name, vim.list_extend(vim.deepcopy(CHANGE), keys))
end

-- The cell then becomes the current window of its tab page while that is not shown
run_test('cell_closes_when_the_notebook_is_read_again_after_its_output_window_was_closed_from_another_tab',
  { '<CR>', ':NotebookOutput<CR>', ':tab split<CR>', 'q', ':checktime<CR>' }, { change = true })

run_test('output_window_closed_by_neovim_in_another_tab',
  { '<CR>', 'ob = 1<Esc>', '<Esc>', ':NotebookOutput<CR>', FLOAT, ':tabnew<CR>', ':silent! %bdelete<CR>' })

run_test('output_window_closes_from_its_split_in_another_tab', { ':NotebookOutput<CR>', FLOAT, ':tab split<CR>', 'q' })

for name, close in pairs({
  plugin = { ':tab split<CR>', 'q' },
  neovim = { '<Cmd>lua buf = vim.api.nvim_get_current_buf()<CR>', ':tabnew<CR>', '<Cmd>lua vim.api.nvim_buf_delete(buf, {})<CR>' },
}) do
  run_test('focus_goes_to_the_notebook_and_not_to_the_first_window: closed by ' .. name,
    vim.list_extend({ ':leftabove vsplit other<CR>', '<C-w>p', ':NotebookOutput<CR>', FLOAT }, close))
end

run_test('list_of_variables_closes_from_its_split_in_another_tab', {
  "<Cmd>lua require('ipynb.inspector').show_variables_float({ 'a: int = 1' }, 1, { a = { string_form = '1' } })<CR>",
  'K', 'q', ':tab split<CR>', 'q',
})

run_test('inspection_closes_from_its_split_in_another_tab', {
  "<Cmd>lua require('ipynb.inspector').show_inspect_float('a', { string_form = '1' })<CR>", FLOAT, ':tab split<CR>', 'q',
})

run_test('input_prompt_closes_while_another_tab_is_shown', {
  "<Cmd>lua state = require('ipynb.state').get() require('ipynb.input').request(state, {}, print)<CR>",
  '<Cmd>lua vim.wait(3000, function() return state._input_state.win end)<CR>', '<Cmd>stopinsert<CR>', FLOAT,
  ':tabnew<CR>', "<Cmd>lua require('ipynb.input').close(state)<CR>",
})

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

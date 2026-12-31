-- A cell that was open before its notebook was closed must work when the notebook is opened again.
-- Run with: nvim --headless -u tests/minimal_init.lua -l tests/test_reopen.lua

local h = require('tests.helpers')
local CELL = 2

-- Not needed here, and with a real server opening a notebook again raises an error (issue #77).
vim.lsp.enable({ 'basedpyright', 'pyright', 'ruff' }, false)

local function press(keys)
  h.feedkeys(keys)
  vim.wait(50)
end

---Copy a fixture and open the copy. Saving it puts the cell ids into the file: a cell gets its old
---buffer back only if it still has the same id.
local function open_copy()
  local path = vim.fn.tempname() .. '.ipynb'
  vim.fn.writefile(vim.fn.readfile(h.fixture_path('three_cells.ipynb')), path)
  local state = h.open_notebook_path(path)
  vim.cmd('silent write')
  return path, state
end

---Open a cell, leave it, close the notebook with a command and open it again
local function reopen(path, close)
  h.enter_cell(CELL)
  press('<Esc>')
  vim.cmd(close)
  return h.open_notebook_path(path)
end

local function saved_text(path, idx)
  local source = vim.json.decode(table.concat(vim.fn.readfile(path), '\n')).cells[idx or CELL].source
  return type(source) == 'table' and table.concat(source) or source
end

---The open cell, the notebook and, after saving, the file must have the same text
local function assert_saved(state, path, expected)
  h.assert_eq(h.get_edit_buffer_content(), expected, 'in the cell')
  press(':silent write<CR>')
  h.assert_eq(saved_text(path), expected, 'in the file')
  press('<Esc>')
  h.assert_eq(state.edit_state, nil, '<Esc> should leave the cell')
  h.assert_eq(vim.api.nvim_get_current_buf(), state.facade_buf)
  h.assert_eq(h.get_cell_content(CELL), expected, 'in the notebook')
end

for _, close in ipairs({ 'bdelete', 'bdelete!', 'bwipeout' }) do
  for _, edit in ipairs({ 'A # typed<Esc>', ':s/$/ # typed/<CR>' }) do
    h.run_test(('edits_are_saved_after_reopening :%s %s'):format(close, edit), function()
      local path, state = open_copy()
      local text = state.cells[CELL].source
      for _ = 1, 2 do
        state = reopen(path, close)
        h.enter_cell(CELL)
        press(edit)
        -- Neovim does not fire it while a script feeds the keys
        vim.api.nvim_exec_autocmds('TextChanged', { buffer = h.get_edit_buf() })
        text = text:gsub('^[^\n]*', '%0 # typed')
        assert_saved(state, path, text)
      end
    end)
  end
end

-- `:bdelete` keeps the buffer of the cell, but without its options, variables and keys
for _, close in ipairs({ 'bdelete', 'bdelete!', 'bwipeout!' }) do
  h.run_test(('cell_works_as_before_after_closing_it_with :%s'):format(close), function()
    local path, state = open_copy()
    local text = state.cells[CELL].source
    local function describe()
      local buf = vim.api.nvim_get_current_buf()
      local keys = vim.tbl_map(function(map) return map.lhs end, vim.api.nvim_buf_get_keymap(buf, 'n'))
      table.sort(keys)
      return vim.inspect({
        vim.fn.bufname(), vim.bo.filetype, vim.bo.buftype, vim.bo.bufhidden, vim.bo.indentexpr, vim.bo.buflisted,
        vim.treesitter.highlighter.active[buf] ~= nil, keys,
      })
    end
    h.enter_cell(CELL)
    local before = describe()
    for _ = 1, 2 do
      press('A # typed<Esc>')
      text = text:gsub('^[^\n]*', '%0 # typed')
      if close == 'bdelete' then vim.cmd('silent write') end -- or it refuses to
      vim.cmd('silent ' .. close)
      h.assert_eq(vim.api.nvim_get_current_buf(), state.facade_buf)
      h.enter_cell(CELL)
      h.assert_eq(describe(), before)
      assert_saved(state, path, text)
      h.enter_cell(CELL)
    end
    press('A # typed<Esc>')
    h.undo()
    assert_saved(state, path, text)
  end)
end

h.run_test('edits_are_saved_after_closing_the_notebook_from_inside_the_cell', function()
  local path, state = open_copy()
  local original = state.cells[CELL].source
  -- Neovim does not close the buffer in the only window from a float.
  vim.cmd('botright vnew | wincmd p')
  h.enter_cell(CELL)
  vim.cmd.bdelete(state.facade_buf)
  vim.wait(100)
  local reopened = h.open_notebook_path(path)
  h.assert_true(reopened ~= state, 'the notebook should have been closed')
  h.enter_cell(CELL)
  press('A # typed<Esc>')
  assert_saved(reopened, path, (original:gsub('^[^\n]*', '%0 # typed')))
  vim.cmd('only')
end)

h.run_test('keys_of_a_cell_act_on_the_reopened_notebook', function()
  local path, state = open_copy()
  local original = state.cells[CELL].source
  state = reopen(path, 'bdelete')

  h.enter_cell(CELL)
  press('A # typed<Esc>')
  h.undo()
  h.assert_eq(h.get_edit_buffer_content(), original, 'after undo')
  h.redo()
  press('<C-j>')
  h.assert_eq(state.edit_state.cell_idx, CELL + 1, '<C-j> should open the next cell')
  press('<C-k>')
  h.assert_eq(state.edit_state.cell_idx, CELL, '<C-k> should open the previous cell')

  local kernel = require('ipynb.kernel')
  local connect, started = kernel.connect, nil
  kernel.connect = function(for_state) started = for_state end
  press(require('ipynb.config').get().keymaps.kernel_start)
  kernel.connect = connect
  h.assert_true(started == state, 'the kernel should start for the open notebook')
  assert_saved(state, path, (original:gsub('^[^\n]*', '%0 # typed')))
end)

for _, close in ipairs({ 'bdelete', 'bwipeout' }) do
  h.run_test('closed_notebooks_do_not_stay_in_memory :' .. close, function()
    local path, state = open_copy()
    local closed = setmetatable({}, { __mode = 'k' })
    local autocmds
    for round = 1, 10 do
      local count = #vim.api.nvim_get_autocmds({ buffer = state.facade_buf })
      -- Neovim adds one of its own when it first shows diagnostics in the buffer
      if round <= 2 then autocmds = count end
      h.assert_eq(count, autocmds, 'Autocommands in round ' .. round)
      h.enter_cell(round % #state.cells + 1)
      press('A;<Esc>')
      vim.cmd('silent write')
      press('<Esc>')
      for _, cell in ipairs(state.cells) do closed[cell] = true end
      vim.cmd(close)
      vim.wait(20)
      state = nil
      collectgarbage()
      collectgarbage()
      h.assert_eq(vim.tbl_count(closed), 0, 'Cells of closed notebooks in round ' .. round)
      state = h.open_notebook_path(path)
    end
  end)
end

h.run_test('two_notebooks_reopened_in_another_order_keep_their_own_edits', function()
  local first, state = open_copy()
  local original = state.cells[CELL].source
  h.enter_cell(CELL)
  press('<Esc>')
  local second = open_copy()
  h.enter_cell(CELL)
  press('<Esc>')
  vim.cmd.bdelete(vim.fn.fnameescape(first))
  vim.cmd.bdelete(vim.fn.fnameescape(second))
  for _, path in ipairs({ second, first }) do
    state = h.open_notebook_path(path)
    h.enter_cell(CELL)
    press('A # ' .. vim.fs.basename(path) .. '<Esc>')
    assert_saved(state, path, (original:gsub('^[^\n]*', '%0 # ' .. vim.fs.basename(path))))
  end
end)

-- With shadow.location = 'workspace', as in these tests, the hidden file is named after the notebook.
h.run_test('original_opened_after_saveas_gets_its_own_shadow_file', function()
  vim.v.errmsg = ''
  local path, copy = open_copy()
  vim.cmd('silent saveas ' .. path:gsub('%.ipynb$', '_copy.ipynb'))
  local original = h.open_notebook_path(path)
  h.assert_true(copy.shadow_path ~= original.shadow_path, 'Each notebook should have its own file: ' .. original.shadow_path)
  for name, state in pairs({ copy = copy, original = original }) do
    vim.api.nvim_set_current_buf(state.facade_buf)
    h.assert_eq(require('ipynb.state').get(), state)
    h.assert_true(vim.api.nvim_buf_is_valid(state.shadow_buf), name .. ': shadow buffer')
    h.assert_eq(vim.fn.filereadable(state.shadow_path), 1, name .. ': shadow file')
    h.enter_cell(CELL)
    press('<Esc>')
    h.assert_eq(vim.v.errmsg, '', name)
  end
  -- Each file goes with its notebook, and the name is free again
  vim.cmd('bdelete! ' .. copy.facade_buf)
  h.assert_eq(vim.fn.filereadable(original.shadow_path), 1, 'File of the original')
  vim.cmd('bdelete! ' .. original.facade_buf)
  local name = vim.fn.fnamemodify(path, ':t:r') .. '_shadow.py'
  h.assert_eq(vim.fs.basename(h.open_notebook_path(path).shadow_path), name)
end)

h.run_test('lsp_keys_of_the_user_still_win_in_a_reopened_cell', function()
  local function server()
    return {
      request = function(method, _, callback)
        vim.schedule(function() callback(nil, method == 'initialize' and { capabilities = {} } or nil) end)
        return true, 1
      end,
      notify = function() return true end,
      is_closing = function() return false end,
      terminate = function() end,
    }
  end
  local autocmd = vim.api.nvim_create_autocmd('LspAttach', {
    callback = function(args)
      vim.keymap.set('n', '<C-k>', '<Nop>', { buffer = args.buf, desc = 'Signature help' })
    end,
  })
  local path, state = open_copy()
  local function open_cell_with_server()
    vim.lsp.start({ name = 'fake', cmd = server, root_dir = vim.fs.dirname(path) }, { bufnr = state.shadow_buf })
    vim.wait(1000, function() return #vim.lsp.get_clients({ bufnr = state.shadow_buf }) > 0 end)
    h.enter_cell(CELL)
    return vim.fn.maparg('<C-k>', 'n', false, true).desc
  end
  local before = open_cell_with_server()
  h.exit_cell()
  state = reopen(path, 'bdelete')
  local after = open_cell_with_server()
  vim.api.nvim_del_autocmd(autocmd)
  h.assert_eq(before, 'Signature help')
  h.assert_eq(after, 'Signature help')
end)

if h.summary() then vim.cmd('qa!') else vim.cmd('cquit 1') end

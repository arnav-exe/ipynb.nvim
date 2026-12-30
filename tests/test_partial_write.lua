-- Writing a range or appending must never put the raw buffer text into a notebook file.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_partial_write.lua

local h = require('tests.helpers')
local fixture = h.fixture_path('simple.ipynb')

print(string.rep('=', 60))
print('Running partial write tests')
print(string.rep('=', 60))

---Open a copy of simple.ipynb as good.ipynb in its own directory
local function open()
  h.close_all_notebooks()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir)
  vim.cmd.cd(dir)
  vim.uv.fs_copyfile(fixture, 'good.ipynb')
  h.open_notebook_path('good.ipynb')
end

local function content(path)
  return table.concat(vim.fn.readfile(path, 'b'), '\n')
end

---Type keys, and expect the message that only the whole notebook can be written
local function assert_refused(keys)
  vim.v.errmsg = ''
  h.feedkeys(keys)
  h.assert_true(vim.v.errmsg:find('Only the whole notebook can be written', 1, true) ~= nil,
    keys .. ' should be refused, v:errmsg is "' .. vim.v.errmsg .. '"')
end

-- '<C-u>' removes the range of the selection
for _, keys in ipairs({
  'ggVj:w!<CR>',
  'ggVj:<C-u>w >><CR>',
  ':1,3w! good.ipynb<CR>',
  ':1,3w! %:p<CR>',
  ':cd /<CR>:1,3w!<CR>',
  ':g/x = 1/.w!<CR>',
  ':g/x = 1/.w >><CR>',
}) do
  h.run_test('notebook file is unchanged after ' .. keys, function()
    open()
    local path = vim.api.nvim_buf_get_name(0)
    local before = content(path)
    assert_refused(keys)
    h.assert_eq(content(path), before)
  end)
end

for _, mode in ipairs({ 'Notebook', 'Cell' }) do
  for _, cmd in ipairs({ '1w! other.ipynb', 'w >> other.ipynb' }) do
    h.run_test(('%s mode: another notebook is unchanged after :%s'):format(mode, cmd), function()
      open()
      vim.uv.fs_copyfile('good.ipynb', 'other.ipynb')
      if mode == 'Cell' then h.enter_cell(1) end
      assert_refused(':' .. cmd .. '<CR>')
      h.assert_eq(content('other.ipynb'), content('good.ipynb'))
    end)
  end

  h.run_test(mode .. ' mode: :1w new.ipynb creates no file', function()
    open()
    if mode == 'Cell' then h.enter_cell(1) end
    assert_refused(':1w new.ipynb<CR>')
    h.assert_eq(vim.fn.filereadable('new.ipynb'), 0)
  end)

  h.run_test(mode .. ' mode: a range can still be written to a text file', function()
    open()
    if mode == 'Cell' then h.enter_cell(1) end
    local first = vim.fn.getline(1)
    h.feedkeys(':1w part.txt<CR>')
    h.feedkeys(':1w >> part.txt<CR>')
    h.assert_eq(content('part.txt'), first .. '\n' .. first .. '\n')
  end)
end

h.run_test('a script sees that the write failed', function()
  open()
  h.assert_false((pcall(vim.cmd, '1,3write!')), ':1,3write! should fail')
  h.assert_false((pcall(vim.cmd, 'write >>')), ':write >> should fail')
end)

h.run_test('unsaved edits survive a refused write', function()
  open()
  h.enter_cell(1)
  h.feedkeys('A0<Esc>')
  h.exit_cell()
  assert_refused(':1,3w!<CR>')
  h.assert_true(vim.bo.modified, 'The notebook should still be unsaved')
  h.feedkeys(':w<CR>')
  h.assert_false(vim.bo.modified, ':w should save the notebook')
  h.assert_eq(table.concat(vim.json.decode(content('good.ipynb')).cells[1].source), 'x = 10\ny = 2')
end)

h.run_test('a range of all lines saves the notebook', function()
  open()
  h.enter_cell(1)
  h.feedkeys('A0<Esc>')
  h.exit_cell()
  h.feedkeys(':1,$w!<CR>')
  h.assert_eq(table.concat(vim.json.decode(content('good.ipynb')).cells[1].source), 'x = 10\ny = 2')
end)

h.run_test('Cell mode: writing part of a cell leaves the notebook file alone', function()
  open()
  local before = content('good.ipynb')
  h.enter_cell(1)
  h.feedkeys('ggV:w!<CR>')
  h.feedkeys(':w >><CR>')
  h.assert_eq(content('good.ipynb'), before)
end)

vim.cmd(h.summary() and 'qa!' or 'cquit 1')

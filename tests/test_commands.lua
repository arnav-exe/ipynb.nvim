-- The :Notebook commands on the command line: another command can follow after a `|`, but a file
-- name can still have one in it.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_commands.lua

local h = require('tests.helpers')

print(string.rep('=', 60))
print('Running command tests')
print(string.rep('=', 60))

h.run_test('another_command_can_follow_a_command_without_arguments', function()
  local state = h.open_notebook('three_cells.ipynb')
  vim.cmd('NotebookInsertCellBelow | let g:followed = 1')
  h.assert_eq(#state.cells, 4)
  h.assert_eq(vim.g.followed, 1)

  h.feedkeys('\27gg\r')
  h.assert_true(h.is_in_edit_float(), 'The first cell should be open')
  vim.cmd('NotebookMakeMarkdown | NotebookInsertCellAbove | NotebookMakeRaw')
  h.assert_eq(state.cells[1].type .. ', ' .. state.cells[2].type, 'raw, markdown')

  local commands = vim.tbl_extend('error', vim.api.nvim_buf_get_commands(state.facade_buf, {}),
    { NotebookListKernels = vim.api.nvim_get_commands({}).NotebookListKernels })
  for name, command in pairs(commands) do
    if name:find('^Notebook') then
      h.assert_eq(command.bar, command.nargs == '0', name)
    end
  end
end)

h.run_test('a_file_name_can_have_a_bar_in_it', function()
  h.open_notebook('simple.ipynb')
  local kernel, connect, path = require('ipynb.kernel'), nil, nil
  connect, kernel.connect = kernel.connect, function(_, opts) path = opts.python_path or opts.connection_file end
  vim.cmd('NotebookKernelStart /envs/a | b/python')
  h.assert_eq(path, '/envs/a | b/python')
  vim.cmd('NotebookKernelConnect /tmp/a|b.json')
  h.assert_eq(path, '/tmp/a|b.json')
  kernel.connect = connect

  vim.cmd('NotebookCreate ' .. vim.fn.tempname() .. 'a|b')
  h.assert_eq(vim.fn.expand('%:t'):sub(-9), 'a|b.ipynb')
end)

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

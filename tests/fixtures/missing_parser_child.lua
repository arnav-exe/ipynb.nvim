-- Opens a notebook where Neovim has no parser yet, and prints what came of it. Started by
-- test_parser_update.lua. Arguments: the notebook, and for a start without a working compiler also a
-- PATH that has one. The notebook is then edited, and reloaded with that PATH.
local h = dofile(vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, 'S').source:sub(2))) .. '/helpers.lua')
local path, path_with_cc = arg[1], arg[2]

local messages = {}
vim.notify = function(text)
  messages[#messages + 1] = text
end

local state = h.open_notebook_path(path)
local function is_highlighted()
  return vim.treesitter.highlighter.active[state.facade_buf] ~= nil
end
local result = { cells = #state.cells, highlighted = is_highlighted(), messages = vim.deepcopy(messages) }

if path_with_cc then
  h.enter_cell(1)
  h.feedkeys('Ow = 0<Esc>')
  vim.api.nvim_exec_autocmds('TextChanged', { buffer = h.get_edit_buf() })
  h.exit_cell()
  vim.cmd('NotebookSetKernel python3') -- restarts the highlighter
  assert(vim.wait(20000, function()
    return messages[#messages]:find('^Kernel set to') ~= nil
  end, 10), 'The kernel should be set: ' .. vim.inspect(messages))
  vim.cmd('write')
  vim.cmd('edit')

  vim.env.PATH = path_with_cc
  vim.cmd('edit')
  result.highlighted_after_reload = is_highlighted()
  result.all_messages = messages

  vim.cmd('checkhealth ipynb')
  result.health = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
end

print('result=' .. vim.json.encode(result))

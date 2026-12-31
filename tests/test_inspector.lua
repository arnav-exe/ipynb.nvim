-- The variable inspector finds names with the treesitter parser of the notebook's language. If that
-- is missing, it has to say so.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/test_inspector.lua

local h = require('tests.helpers')

print(string.rep('=', 60))
print('Running inspector tests')
print(string.rep('=', 60))

h.run_test('a_missing_parser_is_named', function()
  local state = h.open_notebook('simple.ipynb')
  state.shadow_lang = 'nosuchlanguage'
  state.kernel = { connected = true, pending_cells = {} }
  local notify, messages = vim.notify, {}
  vim.notify = function(text) table.insert(messages, text) end
  h.feedkeys('\\kh')
  h.feedkeys('\\kv')
  h.feedkeys('\r')
  h.feedkeys('\\kh')
  vim.notify = notify
  state.kernel = nil
  local expected = "Can't find variables without a treesitter parser for nosuchlanguage (:TSInstall)"
  h.assert_eq(table.concat(messages, '\n'), table.concat({ expected, expected, expected }, '\n'))
end)

if h.summary() then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

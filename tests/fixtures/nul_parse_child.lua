-- Parses notebook text with a NUL, using the parser given as argument. Started by test_nul.lua.
-- A parser that takes a NUL for the end of the file never returns and fills the memory, so a second
-- thread kills this process if it gets big or takes long.
local watchdog = vim.uv.new_thread(function()
  local uv = vim.uv
  local start = uv.hrtime()
  while uv.resident_set_memory() < 300e6 and uv.hrtime() - start < 10e9 do
    uv.sleep(10)
  end
  uv.kill(uv.os_getpid(), 'sigkill')
end)
assert(watchdog)

vim.treesitter.language.add('ipynb', { path = arg[1] })

local function parse(text)
  return vim.treesitter.get_string_parser(text, 'ipynb'):parse()[1]:root()
end

for _, source in ipairs({ 'print(1\0002)', '\0', 'a\n\0\nb', '\0a', 'a\0', '# a\0', '#\0' }) do
  local root = parse('# <<ipynb_nvim:code>>\n' .. source .. '\n# <</ipynb_nvim>>\n')
  assert(root:child_count() == 1 and not root:has_error(), root:sexpr())
end

-- The real end of the file inside a cell
for _, rest in ipairs({ '', '\n', '\na', '\na\n', '\na\0', '\n#' }) do
  parse('# <<ipynb_nvim:code>>' .. rest)
end

io.write('parsed')
os.exit(0)

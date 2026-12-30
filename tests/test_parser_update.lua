-- Tests for recompiling the treesitter parser when an update of the plugin has changed its sources

local h = require('tests.helpers')

print('=' .. string.rep('=', 59))
print('Running parser update tests')
print('=' .. string.rep('=', 59))

local root = vim.fs.dirname(vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p')))
local dir = vim.fn.tempname()
local plugin = dir .. '/plugin'
local appname = vim.env.NVIM_APPNAME or 'nvim'
local parser_dir = dir .. '/data/' .. appname .. '/site/parser'
local installed = parser_dir .. '/ipynb.so'
-- nvim-treesitter leaves its build here, and tree-sitter does not always compile it again
local leftover = plugin .. '/tree-sitter-ipynb/parser.so'

vim.fn.mkdir(plugin .. '/tests', 'p')
vim.fn.mkdir(parser_dir, 'p')
vim.fn.system({ 'cp', '-R', root .. '/lua', root .. '/tree-sitter-ipynb', plugin })
vim.fn.system({ 'cp', root .. '/tests/minimal_init.lua', plugin .. '/tests' })
vim.uv.fs_symlink(vim.fn.stdpath('data') .. '/lazy', dir .. '/data/' .. appname .. '/lazy')

-- Folders to use as PATH: tree-sitter without a compiler, or with one that does not make a parser
local function make_path(name, cc)
  local path = dir .. '/' .. name
  vim.fn.mkdir(path)
  vim.uv.fs_symlink(vim.fn.exepath('tree-sitter'), path .. '/tree-sitter')
  if cc then
    vim.fn.writefile(cc, path .. '/cc')
    vim.uv.fs_chmod(path .. '/cc', 493) -- 755
  end
  return path
end
local no_cc = make_path('no_cc')
local failing_cc = make_path('failing_cc', { '#!/bin/sh', 'for last; do :; done', 'echo half > "$last"', 'exit 1' })
-- Like one for another architecture: it succeeds, but Neovim cannot load the result
local wrong_cc = make_path('wrong_cc', { '#!/bin/sh', 'for last; do :; done', 'echo wrong > "$last"' })

vim.fn.writefile({ "print('parser=' .. tostring((pcall(vim.treesitter.language.inspect, 'ipynb'))))" }, dir .. '/check.lua')

---Start another Neovim with the copy of the plugin
local function start(path)
  local init = plugin .. '/tests/minimal_init.lua'
  return vim.system({ vim.v.progpath, '--headless', '-u', init, '-l', dir .. '/check.lua' }, {
    env = {
      PATH = path or vim.env.PATH,
      IPYNB_TEST_SKIP_PARSER_SO = '1',
      XDG_CACHE_HOME = dir .. '/cache',
      XDG_DATA_HOME = dir .. '/data',
    },
    text = true,
  })
end

local function assert_started(process, outdated)
  local result = process:wait(60000)
  local output = result.stdout .. result.stderr
  h.assert_true(output:find('parser=true', 1, true), 'The parser should load: ' .. output)
  h.assert_eq(output:find('Outdated parser', 1, true) ~= nil, outdated, 'Warning in: ' .. output)
end

---Put a parser from before the update in both places
local function put_old_parsers()
  vim.uv.fs_unlink(installed)
  for _, path in ipairs({ installed, leftover }) do
    assert(vim.uv.fs_copyfile(root .. '/parser/ipynb.so', path))
    assert(vim.uv.fs_utime(path, 1, 1))
  end
end

local function assert_installed(is_new)
  h.assert_eq(vim.uv.fs_stat(installed).mtime.sec > 1, is_new, 'New parser installed')
  h.assert_eq(vim.fn.join(vim.fn.readdir(parser_dir)), 'ipynb.so', 'Files next to the parser')
  h.assert_eq(vim.fn.glob(vim.fs.dirname(parser_dir) .. '/*.so'), '', 'Files that the compilation left')
end

h.run_test('outdated_parser_is_recompiled', function()
  put_old_parsers()
  assert_started(start(), false)
  assert_installed(true)
  h.assert_eq(vim.uv.fs_stat(leftover), nil, 'Old build of nvim-treesitter')
end)

for name, path in pairs({ no_compiler = no_cc, failing_compiler = failing_cc, wrong_compiler = wrong_cc }) do
  h.run_test('outdated_parser_stays_with_' .. name, function()
    put_old_parsers()
    for _ = 1, 2 do
      assert_started(start(path), true)
      assert_installed(false)
    end
    assert_started(start(), false)
    assert_installed(true)
  end)
end

h.run_test('parser_that_links_to_the_old_build_survives', function()
  put_old_parsers()
  assert(vim.uv.fs_unlink(installed))
  assert(vim.uv.fs_symlink(leftover, installed))
  assert_started(start(no_cc), true)
  assert_installed(false)
  assert_started(start(), false)
  assert_installed(true)
end)

h.run_test('instances_starting_together_recompile_safely', function()
  for _, path in ipairs({ vim.env.PATH, failing_cc }) do
    put_old_parsers()
    local processes = {}
    for i = 1, 4 do
      processes[i] = start(path)
    end
    for _, process in ipairs(processes) do
      assert_started(process, path == failing_cc)
    end
    assert_installed(path ~= failing_cc)
  end
end)

vim.fn.delete(dir, 'rf')
os.exit(h.summary() and 0 or 1)

-- Tests for compiling the treesitter parser: on a new installation, and again when an update of the
-- plugin has changed its sources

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
local in_plugin = plugin .. '/parser/ipynb.so'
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
-- The compiler driver is gone, but one of its processes hangs and has the output open
local lingering_cc = make_path('lingering_cc', { '#!/bin/sh', vim.fn.exepath('sleep') .. ' 30 &', 'exit 1' })
-- Like one for another architecture: it succeeds, but Neovim cannot load the result
local wrong_cc = make_path('wrong_cc', { '#!/bin/sh', 'for last; do :; done', 'echo wrong > "$last"' })

vim.fn.writefile({ "print('parser=' .. tostring((pcall(vim.treesitter.language.inspect, 'ipynb'))))" }, dir .. '/check.lua')

---Start another Neovim with the copy of the plugin
local function start(path, script, ...)
  local init = plugin .. '/tests/minimal_init.lua'
  return vim.system({ vim.v.progpath, '--headless', '-u', init, '-l', script or (dir .. '/check.lua'), ... }, {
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

local simple = h.fixture_path('simple.ipynb')
local notebooks = 0

---Open a new notebook in another Neovim
---@return vim.SystemObj process
---@return string notebook
local function open(path, path_with_cc)
  notebooks = notebooks + 1
  local notebook = ('%s/%d.ipynb'):format(dir, notebooks)
  assert(vim.uv.fs_copyfile(simple, notebook))
  return start(path, h.fixture_path('missing_parser_child.lua'), notebook, path_with_cc), notebook
end

---@param message string|nil Start of the only message, if there should be one
local function assert_opened(process, highlighted, message)
  local result = process:wait(60000)
  local output = result.stdout .. result.stderr
  local json = output:match('result=(%b{})')
  h.assert_true(json, 'The notebook should open: ' .. output)
  local opened = vim.json.decode(json)
  h.assert_eq(opened.cells, 2, 'Cells')
  h.assert_eq(opened.highlighted, highlighted, 'Highlighting: ' .. output)
  h.assert_eq(#opened.messages, message and 1 or 0, 'Messages: ' .. output)
  h.assert_true(not message or vim.startswith(opened.messages[1], message), 'Message: ' .. output)
  return opened
end

local function remove_parsers()
  vim.fn.delete(vim.fs.dirname(parser_dir), 'rf') -- the whole `site` folder, as on a new installation
  vim.fn.delete(vim.fs.dirname(in_plugin), 'rf')
  vim.fn.delete(leftover)
end

h.run_test('missing_parser_is_compiled_when_a_notebook_opens', function()
  remove_parsers()
  assert_opened(open(), true)
  h.assert_eq(vim.fn.glob(plugin .. '/**/*.so'), in_plugin, 'Compiled files')
  -- Nothing to compile any more, so no message either
  assert_opened(open(no_cc), true)
end)

for name, case in pairs({
  no_compiler = { no_cc, '[ipynb.nvim] Install a C compiler (cc), then :e' },
  failing_compiler = { failing_cc, '[ipynb.nvim] No parser, see :help ipynb-no-parser' },
  compiler_that_leaves_a_process = { lingering_cc, '[ipynb.nvim] No parser, see :help ipynb-no-parser' },
  wrong_compiler = { wrong_cc, '[ipynb.nvim] No parser, see :help ipynb-no-parser' },
}) do
  h.run_test('notebook_works_without_parser_with_' .. name, function()
    remove_parsers()
    local process, notebook = open(case[1])
    assert_opened(process, false, case[2])
    h.assert_eq(vim.fn.readblob(notebook), vim.fn.readblob(simple), 'The notebook file')
    h.assert_eq(vim.fn.glob(dir .. '/**/*.so'), '', 'Compiled files')

    process, notebook = open(case[1], vim.env.PATH)
    local opened = assert_opened(process, false, case[2])
    h.assert_eq(require('ipynb.io').read_ipynb(notebook)[1].source, 'w = 0\nx = 1\ny = 2', 'Saved edit')
    h.assert_true(opened.highlighted_after_reload, 'Highlighting after :edit with a compiler')
  end)
end

h.run_test('missing_parser_in_a_read_only_plugin_folder', function()
  remove_parsers()
  vim.uv.fs_chmod(plugin, 365) -- 555
  local ok, err = pcall(function()
    -- The first Neovim creates the `site` folder, the second one finds the parser in it
    assert_opened(open(), true)
    assert_installed(true)
    assert_opened(open(no_cc), true)
  end)
  vim.uv.fs_chmod(plugin, 493) -- 755
  assert(ok, err)
end)

h.run_test('instances_starting_together_compile_a_missing_parser', function()
  remove_parsers()
  local processes = {}
  for i = 1, 4 do
    processes[i] = open()
  end
  for _, process in ipairs(processes) do
    assert_opened(process, true)
  end
  h.assert_eq(vim.fn.join(vim.fn.readdir(vim.fs.dirname(in_plugin))), 'ipynb.so', 'Files next to the parser')
  h.assert_eq(vim.fn.glob(plugin .. '/*.so'), '', 'Files that the compilation left')
end)

h.run_test('nvim_treesitter_can_install_the_parser', function()
  remove_parsers()
  vim.fn.mkdir(parser_dir, 'p')
  -- The function behind :TSInstall
  local script = dir .. '/install.lua'
  vim.fn.writefile({ "require('nvim-treesitter').install({ 'ipynb' }):wait(60000)" }, script)
  vim.fn.writefile(vim.fn.readfile(dir .. '/check.lua'), script, 'a')
  assert_started(start(nil, script), false)
  assert_installed(true)
end)

for _, query in ipairs({ 'highlights', 'injections' }) do
  h.run_test('broken_' .. query .. '_query_is_reported_once', function()
    remove_parsers()
    local queries = plugin .. '/queries/ipynb'
    vim.fn.mkdir(queries, 'p')
    vim.fn.writefile({ ';; extends', '(no_such_node) @keyword' }, queries .. '/' .. query .. '.scm')
    local process = open(nil, vim.env.PATH)
    process:wait(60000)
    vim.fn.delete(plugin .. '/queries', 'rf')

    local opened = assert_opened(process, false, '[ipynb.nvim] No highlighting: ')
    local all = table.concat(opened.all_messages, '\n')
    h.assert_eq(select(2, all:gsub('No highlighting', '')), 1, 'Messages: ' .. all)
    h.assert_true(all:find('no_such_node', 1, true), 'Error in the message: ' .. all)
    h.assert_true(opened.health:find('no_such_node', 1, true), 'Error in :checkhealth: ' .. opened.health)
  end)
end

vim.fn.delete(dir, 'rf')
os.exit(h.summary() and 0 or 1)

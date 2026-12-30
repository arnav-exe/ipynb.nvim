-- Test auto-compilation of ipynb treesitter parser, and its recompilation after an update
-- Runs a nested Neovim instance with an isolated appname and cleans up after.

local script_path = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h')
local plugin_dir = vim.fn.fnamemodify(script_path, ':h') -- Go up one level from tests/

local check_script = table.concat({
  "local ok = pcall(require, 'nvim-treesitter')",
  "if not ok then print('SKIP: nvim-treesitter not installed'); vim.cmd('qa!'); return end",
  "local function parser_ready()",
  "  local ok_parser = pcall(vim.treesitter.language.inspect, 'ipynb')",
  "  return ok_parser",
  "end",
  -- Usually well under a second, but the tree-sitter CLI flushes a file to disk, which can take long
  -- when a lot has just been written, as on a new CI machine.
  "local ok_parser = vim.wait(60000, parser_ready, 200)",
  "print('IPYNB_AUTOINSTALL_OK=' .. tostring(ok_parser))",
  "if not ok_parser then vim.cmd('cquit') end",
  "vim.cmd('qa!')",
}, '\n')

local tmp_dir = vim.fn.tempname() .. '_ipynb_ts'
vim.fn.mkdir(tmp_dir, 'p')
local check_path = tmp_dir .. '/check_autoinstall.lua'
vim.fn.writefile(vim.split(check_script, '\n'), check_path)

-- Neither this copy of the plugin nor the new data directory has a compiled parser, so the nested
-- Neovim cannot find one left behind by an earlier run.
local plugin_copy = tmp_dir .. '/plugin'
vim.fn.mkdir(plugin_copy .. '/tests', 'p')
vim.fn.system({ 'cp', '-R', plugin_dir .. '/lua', plugin_dir .. '/tree-sitter-ipynb', plugin_copy })
vim.fn.system({ 'cp', plugin_dir .. '/tests/minimal_init.lua', plugin_copy .. '/tests' })
local appname = vim.env.NVIM_APPNAME or 'nvim'
vim.fn.mkdir(tmp_dir .. '/data/' .. appname .. '/site', 'p') -- Neovim ignores it if created after startup
vim.uv.fs_symlink(vim.fn.stdpath('data') .. '/lazy', tmp_dir .. '/data/' .. appname .. '/lazy')

local cmd = {
  vim.v.progpath,
  '--headless',
  '-u',
  plugin_copy .. '/tests/minimal_init.lua',
  '-l',
  check_path,
}

local function run()
  return vim.system(cmd, {
    env = {
      IPYNB_TEST_SKIP_PARSER_SO = '1',
      XDG_DATA_HOME = tmp_dir .. '/data',
    },
    text = true,
  }):wait()
end
local result = run()

-- An update of the plugin leaves a parser that is older than its sources
local parser = tmp_dir .. '/data/' .. appname .. '/site/parser/ipynb.so'
vim.uv.fs_utime(parser, 1, 1)
local update = run()
local installed = vim.uv.fs_stat(parser)
local recompiled = installed and installed.mtime.sec > 1

-- One that nvim-treesitter did not install is not replaced
vim.fn.mkdir(plugin_copy .. '/parser')
vim.uv.fs_copyfile(parser, plugin_copy .. '/parser/ipynb.so')
vim.uv.fs_utime(plugin_copy .. '/parser/ipynb.so', 1, 1)
local manual = run()

local output = {}
if result.stdout and result.stdout ~= '' then
  for _, line in ipairs(vim.split(result.stdout, '\n', { trimempty = true })) do
    table.insert(output, line)
  end
end
if result.stderr and result.stderr ~= '' then
  for _, line in ipairs(vim.split(result.stderr, '\n', { trimempty = true })) do
    table.insert(output, line)
  end
end

pcall(vim.fn.delete, tmp_dir, 'rf')

for _, line in ipairs(output) do
  if line:find('SKIP:') then
    print(line)
    vim.cmd('qa!')
  end
end

local ok_line = nil
for _, line in ipairs(output) do
  if line:match('^IPYNB_AUTOINSTALL_OK=') then
    ok_line = line
    break
  end
end

if ok_line ~= 'IPYNB_AUTOINSTALL_OK=true' then
  print('Auto-install failed or did not run. Output:')
  for _, line in ipairs(output) do
    print(line)
  end
  vim.cmd('cquit')
end

if not recompiled then
  print('The outdated parser was not recompiled. Output:')
  print(update.stdout .. update.stderr)
  vim.cmd('cquit')
end

if not (manual.stdout .. manual.stderr):find('Outdated treesitter parser', 1, true) then
  print('No warning about an outdated parser that stays in use. Output:')
  print(manual.stdout .. manual.stderr)
  vim.cmd('cquit')
end

print('Auto-install succeeded.')
vim.cmd('qa!')

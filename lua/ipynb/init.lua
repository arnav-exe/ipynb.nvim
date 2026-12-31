-- ipynb.nvim - Modal Jupyter notebook editor (see :help ipynb)

local M = {}

local util = require('ipynb.util')

---Check if notebook parser is already available
---@return boolean
local function parser_available()
  local ok = pcall(vim.treesitter.language.inspect, 'ipynb')
  return ok
end

---Check if a compiled parser is older than its sources, as after an update of the plugin
---@param path string|nil
---@param parser_dir string
---@return boolean
local function is_outdated(path, parser_dir)
  local compiled = path and vim.uv.fs_stat(path)
  for _, name in ipairs({ 'parser.c', 'scanner.c' }) do
    local source = vim.uv.fs_stat(parser_dir .. '/src/' .. name)
    if compiled and source and source.mtime.sec > compiled.mtime.sec then
      return true
    end
  end
  return false
end

---Compile the parser. An old file is replaced in one step, and only by one that loads:
---other Neovim instances may be loading or compiling it at the same time.
---@param path string
---@param parser_dir string
---@return boolean success
local function compile_parser(path, parser_dir)
  local src = parser_dir .. '/src'
  -- Not in the parser folder, where nvim-treesitter takes every file for a parser
  local new = ('%s/ipynb-%d.so'):format(vim.fn.fnamemodify(path, ':h:h'), vim.uv.hrtime())
  local cmd = { 'cc', '-O2', '-shared', '-fPIC', '-I', src, src .. '/parser.c', src .. '/scanner.c', '-o', new }
  local ok, compiled = pcall(function()
    -- Without pipes, because wait() waits for all processes that have them open, also after a timeout
    return vim.system(cmd, { stdout = false, stderr = false }):wait(10000).code == 0
  end)
  -- loadlib() does not register the parser with Neovim
  if ok and compiled and package.loadlib(new, 'tree_sitter_ipynb') and vim.uv.fs_rename(new, path) then
    return true
  end
  vim.uv.fs_unlink(new)
  return false
end

---Register custom directive for dynamic language injection
---This allows the injection query to read the language from a buffer variable
local function setup_injection_directive()
  vim.treesitter.query.add_directive('inject-notebook-language!', function(match, pattern, source, pred, metadata)
    local bufnr = type(source) == 'number' and source or source:source()
    -- Read language from buffer variable, default to python
    metadata['injection.language'] = vim.b[bufnr].ipynb_language or 'python'
  end, { force = true })
end

---Setup treesitter parser for notebook filetype
local function setup_treesitter()
  local plugin_root = util.get_plugin_root()
  local parser_dir = plugin_root .. '/tree-sitter-ipynb'

  -- Add queries to runtime path so treesitter can find them
  vim.opt.runtimepath:append(parser_dir)

  -- Register the filetype to language mapping
  vim.treesitter.language.register('ipynb', 'ipynb')

  -- Register custom directive for dynamic language injection
  setup_injection_directive()

  -- Register parser config with nvim-treesitter using local path
  -- Use recommended User TSUpdate autocmd pattern for persistence across updates
  vim.api.nvim_create_autocmd('User', {
    pattern = 'TSUpdate',
    callback = function()
      require('nvim-treesitter.parsers').ipynb = {
        install_info = {
          path = parser_dir,
        },
      }
    end,
  })

  -- Before the parser is loaded, because Neovim cannot replace a loaded one
  local parser = vim.api.nvim_get_runtime_file('parser/ipynb.*', false)[1]
  if is_outdated(parser, parser_dir) and not compile_parser(parser, parser_dir) then
    vim.notify('[ipynb.nvim] Outdated parser, see :help ipynb-outdated-parser', vim.log.levels.WARN)
  end

  -- nvim-treesitter can install its previous build again without compiling. The parser in use may
  -- be a link to it.
  local build = parser_dir .. '/parser.so'
  if parser and vim.uv.fs_realpath(parser) ~= vim.uv.fs_realpath(build) and is_outdated(build, parser_dir) then
    vim.uv.fs_unlink(build)
  end
end

---Compile the parser if Neovim has none that loads, as on a new installation
function M.ensure_parser()
  if parser_available() then
    return
  end
  if vim.fn.executable('cc') == 0 then
    vim.notify('[ipynb.nvim] Install a C compiler (cc), then :e for highlighting', vim.log.levels.WARN)
    return
  end

  local plugin_root = util.get_plugin_root()
  -- The second one is for a plugin folder without write permission
  for _, dir in ipairs({ plugin_root, vim.fn.stdpath('data') .. '/site' }) do
    local path = dir .. '/parser/ipynb.so'
    pcall(vim.fn.mkdir, dir .. '/parser', 'p') -- fails if another instance creates it at the same time
    -- Loaded by its path: Neovim does not search a `site` folder that was created after it started
    if
      compile_parser(path, plugin_root .. '/tree-sitter-ipynb')
      and pcall(vim.treesitter.language.add, 'ipynb', { path = path })
    then
      return
    end
  end
  vim.notify('[ipynb.nvim] No parser, see :help ipynb-no-parser', vim.log.levels.WARN)
end

---Start the highlighter, if there is a parser
---@param buf number
---@return string|nil err
function M.try_highlighter(buf)
  local ok, err = pcall(function()
    vim.treesitter.query.get('ipynb', 'injections') -- start() does not say what is wrong with this one
    vim.treesitter.start(buf, 'ipynb')
  end)
  -- ensure_parser() tells the user about a missing parser
  return not ok and parser_available() and err or nil
end

---Highlight a notebook, which also works without
---@param buf number
function M.start_highlighter(buf)
  local err = M.try_highlighter(buf)
  if err then
    vim.notify_once('[ipynb.nvim] No highlighting: ' .. err, vim.log.levels.ERROR)
  end
end

---Setup the notebook plugin
---@param opts NotebookConfig|nil Configuration overrides (see :help ipynb-config)
function M.setup(opts)
  -- Setup configuration
  local config = require('ipynb.config')
  config.setup(opts)

  -- Setup treesitter parser (must be before highlights for proper TS integration)
  setup_treesitter()

  -- Setup highlights
  require('ipynb.visuals').setup_highlights()

  -- Register autocmds for .ipynb files
  vim.api.nvim_create_autocmd('BufReadCmd', {
    pattern = '*.ipynb',
    group = vim.api.nvim_create_augroup('NotebookRead', { clear = true }),
    callback = function(args)
      -- Skip custom URI schemes (e.g., nb://test.ipynb used for picker previews)
      if args.file:match('^%w+://') then
        return
      end
      require('ipynb.io').open_notebook(args.buf, args.file)
    end,
  })

  vim.api.nvim_create_autocmd('BufWriteCmd', {
    pattern = '*.ipynb',
    group = vim.api.nvim_create_augroup('NotebookWrite', { clear = true }),
    callback = function(args)
      -- :w other.ipynb in a cell: the edit buffer has its own handler (see edit.lua)
      if require('ipynb.state').get_from_edit_buf(args.buf) then return end
      require('ipynb.io').save_notebook(args.buf, args.file)
    end,
  })

  -- With a range or >> Neovim does not trigger BufWriteCmd and would write the raw buffer text
  vim.api.nvim_create_autocmd({ 'FileWriteCmd', 'FileAppendCmd' }, {
    pattern = '*.ipynb',
    group = 'NotebookWrite',
    callback = function()
      -- Not error(), which adds a stack trace. This also makes :write fail in scripts.
      vim.api.nvim_echo({ { 'Only the whole notebook can be written: use :w without a range or >>' } }, true, { err = true })
    end,
  })

  -- Buffers are unloaded but never deleted on exit, so the BufDelete cleanup
  -- in facade.create does not run: clean up every open notebook here.
  vim.api.nvim_create_autocmd('VimLeavePre', {
    group = vim.api.nvim_create_augroup('NotebookCleanup', { clear = true }),
    callback = function()
      local state_mod = require('ipynb.state')
      for buf in pairs(state_mod.notebooks) do
        state_mod.remove(buf)
      end
    end,
  })

  -- As soon as another tab page is shown, and before a window is closed
  vim.api.nvim_create_autocmd({ 'WinEnter', 'BufEnter', 'WinClosed' }, {
    group = vim.api.nvim_create_augroup('NotebookFloats', { clear = true }),
    callback = util.protect_floats,
  })

  -- Setup user commands
  require('ipynb.commands').setup()
end

---Get current notebook state
---@return NotebookState|nil
function M.get_state()
  return require('ipynb.state').get()
end

---Get configuration
---@return NotebookConfig
function M.get_config()
  return require('ipynb.config').get()
end

return M

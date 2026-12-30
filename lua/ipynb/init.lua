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

---Compile the parser again. The old file is replaced in one step, and only by one that loads:
---other Neovim instances may be loading or recompiling it at the same time.
---@param path string
---@param parser_dir string
---@return boolean success
local function recompile_parser(path, parser_dir)
  local src = parser_dir .. '/src'
  -- Not in the parser folder, where nvim-treesitter takes every file for a parser
  local new = ('%s/ipynb-%d.so'):format(vim.fn.fnamemodify(path, ':h:h'), vim.uv.hrtime())
  local cmd = { 'cc', '-O2', '-shared', '-fPIC', '-I', src, src .. '/parser.c', src .. '/scanner.c', '-o', new }
  local ok, result = pcall(function()
    return vim.system(cmd):wait(60000)
  end)
  -- loadlib() does not register the parser with Neovim
  if ok and result.code == 0 and package.loadlib(new, 'tree_sitter_ipynb') and vim.uv.fs_rename(new, path) then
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
  if is_outdated(parser, parser_dir) and not recompile_parser(parser, parser_dir) then
    vim.notify('[ipynb.nvim] Outdated parser, see :help ipynb-outdated-parser', vim.log.levels.WARN)
  end

  -- nvim-treesitter can install its previous build again without compiling. The parser in use may
  -- be a link to it.
  local build = parser_dir .. '/parser.so'
  if parser and vim.uv.fs_realpath(parser) ~= vim.uv.fs_realpath(build) and is_outdated(build, parser_dir) then
    vim.uv.fs_unlink(build)
  end

  -- Check if parser is already compiled and available
  if parser_available() then
    return true
  end

  -- Register with nvim-treesitter for compilation
  local ok, parsers = pcall(require, 'nvim-treesitter.parsers')
  if not ok then
    vim.notify(
      '[ipynb.nvim] Treesitter parser not found. Install nvim-treesitter and run :TSInstall ipynb',
      vim.log.levels.WARN
    )
    return false
  end

  -- Also register immediately for TSInstall to work now
  parsers.ipynb = {
    install_info = {
      path = parser_dir,
    },
  }

  -- Auto-install parser if not available
  vim.defer_fn(function()
    if not parser_available() then
      vim.notify('[ipynb.nvim] Compiling treesitter parser...', vim.log.levels.INFO)
      -- Use pcall in case nvim-treesitter API changes
      local install_ok, install_mod = pcall(require, 'nvim-treesitter.install')
      if install_ok and install_mod.ensure_installed then
        -- ensure_installed returns a function that takes language names
        install_mod.ensure_installed('ipynb')
      else
        -- Fallback to command
        vim.cmd('TSInstall! ipynb')
      end
    end
  end, 100)

  return false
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

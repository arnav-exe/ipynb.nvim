-- ipynb/health.lua - Health check for :checkhealth notebook

local M = {}

local health = vim.health
local util = require('ipynb.util')

---Check Neovim version
local function check_neovim()
  health.start('Neovim')

  local version = vim.version()
  local version_str = string.format('%d.%d.%d', version.major, version.minor, version.patch)

  if version.major > 0 or (version.major == 0 and version.minor >= 10) then
    health.ok('Neovim version ' .. version_str .. ' (>= 0.10 required)')
  else
    health.error('Neovim version ' .. version_str .. ' is too old', {
      'ipynb.nvim requires Neovim 0.10 or later',
      'Upgrade Neovim: https://github.com/neovim/neovim/releases',
    })
  end
end

---Check treesitter and parser
local function check_treesitter()
  health.start('Tree-sitter')

  -- Check nvim-treesitter
  local ts_ok = pcall(require, 'nvim-treesitter')
  if ts_ok then
    health.ok('nvim-treesitter is installed')
  else
    health.error('nvim-treesitter is not installed', {
      'Install nvim-treesitter: https://github.com/nvim-treesitter/nvim-treesitter',
    })
  end

  -- Check ipynb parser
  local parser_ok = pcall(vim.treesitter.language.inspect, 'ipynb')
  if parser_ok then
    health.ok('ipynb tree-sitter parser is installed')

    local buf = vim.api.nvim_create_buf(false, true)
    local err = require('ipynb').try_highlighter(buf)
    vim.api.nvim_buf_delete(buf, { force = true })
    if err then
      health.error('Notebooks cannot be highlighted: ' .. err)
    end
  else
    -- Check if parser source exists
    local plugin_root = util.get_plugin_root()
    local parser_dir = plugin_root .. '/tree-sitter-ipynb'
    local grammar_exists = vim.fn.filereadable(parser_dir .. '/grammar.js') == 1

    if grammar_exists then
      health.warn('ipynb tree-sitter parser not compiled', {
        'It is compiled with `cc` when you open the first notebook',
        'If that fails, see :help ipynb-no-parser',
      })
    else
      health.error('ipynb tree-sitter parser source not found', {
        'The tree-sitter-ipynb directory is missing from the plugin',
        'Try reinstalling the plugin',
      })
    end
  end

  health.info('Install tree-sitter parsers for your notebook languages (e.g., :TSInstall python markdown julia r)')
end

---Check Python and kernel bridge
local function check_python()
  health.start('Python & Kernel')

  -- Check kernel bridge script
  local plugin_root = util.get_plugin_root()
  local bridge_path = plugin_root .. '/python/kernel_bridge.py'
  if vim.fn.filereadable(bridge_path) == 1 then
    health.ok('kernel_bridge.py found')
  else
    health.error('kernel_bridge.py not found', {
      'Expected at: ' .. bridge_path,
      'Try reinstalling the plugin',
    })
  end

  -- :checkhealth has its own buffer, so the notebook is the one it was called from.
  -- Without one, check for a Python notebook in the current folder.
  local states = require('ipynb.state')
  local buf = vim.fn.bufnr('#')
  local state = states.get(buf) or states.get_from_edit_buf(buf)
  local kernel = require('ipynb.kernel')
  local python, source = kernel.get_python_info(state and state.source_path or vim.fn.getcwd() .. '/')
  local current = state and state.kernel
  if current and current.job_id and not current.lost then
    python, source = current.python_path, 'in use' -- :NotebookKernelStart can be given another one
  end

  if not python then
    health.error('No kernel can start: Python not found', {
      'Install Python, or set kernel.python_path in your config',
    })
    return
  elseif vim.fn.executable(python) ~= 1 then
    health.error(('No kernel can start: %s (%s) is not executable'):format(python, source), {
      'Correct kernel.python_path in your config',
    })
    return
  end
  health.ok(('Python for kernels: %s (%s)'):format(python, source))

  if source == 'in use' and current.connected then
    health.ok('A kernel is running')
    return
  elseif not state and source == 'venv' then
    -- It can have come with a downloaded folder, in which somebody only wants to read a file
    health.info('This Python was not run. To see whether a kernel can start with it, open a notebook and run '
      .. '`:checkhealth ipynb` there')
    return
  end

  local name = kernel.get_kernel_name(state or {})
  local cmd = { python, plugin_root .. '/python/check_kernel.py', name }
  local result = { stdout = '', stderr = '' }
  -- In a process group of its own, so that everything it has started can be stopped too
  local started, process = pcall(vim.system, cmd, { text = true, detach = true }, function(r) result = r end)
  if started and not vim.wait(10000, function() return result.code ~= nil end, nil, true) then
    vim.uv.kill(-process.pid, 'sigkill')
  end
  if result.code == 0 then
    health.ok(('jupyter_client and the kernel %s are installed'):format(name))
    return
  end
  local problem, advice = result.stdout:match('^([^\n]+)\n([^\n]+)')
  problem = problem or result.stderr:match('([^\n]+)%s*$')
    or (started and 'Python gave no answer' or "Python can't be run")
  health.error('No kernel can start: ' .. problem, {
    advice or 'Choose another Python with kernel.python_path in your config',
  })
end

---Check optional dependencies
local function check_optional()
  health.start('Optional dependencies')

  -- nvim-web-devicons for language icons
  local devicons_ok = pcall(require, 'nvim-web-devicons')
  if devicons_ok then
    health.ok('nvim-web-devicons installed (language icons in cell borders)')
  else
    health.info('nvim-web-devicons not installed (optional, for language icons)')
  end

  -- snacks.nvim and ImageMagick for figures
  if require('ipynb.config').get().images.enabled == false then
    health.info('Figures are not shown, because images.enabled is false')
    return
  end

  local images = require('ipynb.images')
  local available, reason = images.is_available()
  if available and images.supports_placeholders() then
    health.ok('snacks.nvim and this terminal can show figures')
  else
    health.warn('No figures: ' .. (reason or 'this terminal supports the kitty graphics protocol only in part'), {
      'Use snacks.nvim in a terminal that fully supports the kitty graphics protocol (e.g., kitty, Ghostty)',
    })
  end

  -- snacks.nvim runs one of these on every image, to get its size
  if vim.fn.executable('magick') == 1 or vim.fn.executable('identify') == 1 then
    health.ok('ImageMagick is installed (needed for figures)')
  else
    health.warn('No figures: ImageMagick is not installed. PNG figures need it too', {
      'Install ImageMagick (e.g., `sudo apt install imagemagick` or `brew install imagemagick`) and restart Neovim',
    })
  end
end

---Check plugin configuration
local function check_config()
  health.start('Configuration')

  local config_ok, config = pcall(require, 'ipynb.config')
  if not config_ok then
    health.error('Failed to load notebook.config module')
    return
  end

  local cfg = config.get()
  if cfg then
    health.ok('Configuration loaded')
  else
    health.warn('Configuration not initialized', {
      'Call require("ipynb").setup() in your config',
    })
  end
end

---Main health check function
function M.check()
  check_neovim()
  check_treesitter()
  check_python()
  check_optional()
  check_config()
end

return M

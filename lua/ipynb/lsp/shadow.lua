-- ipynb/lsp/shadow.lua - Shadow buffer creation and management
-- Shadow buffer contains code cells only (markdown cells → blank lines), without magics (see magics.lua)
-- LSP attaches to shadow buffer, positions are 1:1 with facade

local M = {}

local magics = require('ipynb.lsp.magics')

---Get configured shadow-write debounce delay in ms
---@return number
local function get_shadow_debounce_ms()
  local cfg = require('ipynb.config').get()
  local shadow_cfg = (cfg and cfg.shadow) or {}
  local delay = tonumber(shadow_cfg.debounce_ms) or 400
  if delay < 0 then
    delay = 0
  end
  return math.floor(delay)
end

---Write lines to the shadow file. writefile() rejects strings that contain a NUL,
---and writes a newline inside an item as a NUL.
---@param lines string[]
---@param path string
local function write_shadow_file(lines, path)
  vim.fn.writefile(vim.tbl_map(function(line)
    return (line:gsub('%z', '\n'))
  end, lines), path)
end

---Write current shadow buffer content to disk
---@param state NotebookState
---@return boolean
local function write_shadow_to_disk(state)
  if not state.shadow_path then
    state._shadow_write_pending = false
    return false
  end
  if not state.shadow_buf or not vim.api.nvim_buf_is_valid(state.shadow_buf) then
    state._shadow_write_pending = false
    return false
  end

  local lines = vim.api.nvim_buf_get_lines(state.shadow_buf, 0, -1, false)
  local ok = pcall(write_shadow_file, lines, state.shadow_path)
  state._shadow_write_pending = false
  if ok then
    vim.bo[state.shadow_buf].modified = false
  end
  return ok
end

---Stop a pending shadow-write timer without closing it
---@param state NotebookState
local function stop_shadow_write_timer(state)
  if not state then
    return
  end
  if state._shadow_write_timer then
    pcall(state._shadow_write_timer.stop, state._shadow_write_timer)
  end
end

---Get language info from notebook metadata
---@param state NotebookState
---@return string language (e.g., "python", "julia", "r")
---@return string extension (e.g., ".py", ".jl", ".r")
local function get_language_info(state)
  local lang = require('ipynb.kernel').get_language(state)

  -- Map language to file extension
  local ext_map = {
    python = '.py',
    julia = '.jl',
    r = '.r',
    ruby = '.rb',
    rust = '.rs',
    go = '.go',
    javascript = '.js',
    typescript = '.ts',
    lua = '.lua',
    scala = '.scala',
    kotlin = '.kt',
    java = '.java',
    cpp = '.cpp',
    c = '.c',
  }

  local ext = ext_map[lang] or ('.' .. lang)
  return lang, ext
end

---Generate shadow buffer content from cells
---Code cells: actual content, Markdown/raw cells: blank lines
---Maintains exact 1:1 line mapping with facade buffer
---@param state NotebookState
---@param with_magics boolean|nil Keep the lines that language servers do not get
---@return string[]
function M.generate_shadow_lines(state, with_magics)
  local shadow_lines = {}

  -- Mirror the facade structure exactly:
  -- For each cell: optional blank (if not first), start marker, content, end marker
  for i, cell in ipairs(state.cells) do
    -- Blank line before cell (except first)
    if i > 1 then
      table.insert(shadow_lines, '')
    end

    -- Start marker line: always blank in shadow
    table.insert(shadow_lines, '')

    -- Content lines
    local source_lines = vim.split(cell.source, '\n', { plain = true })
    if cell.type == 'code' and not with_magics then
      source_lines = magics.mask(state, source_lines)
    end
    for _, src_line in ipairs(source_lines) do
      if cell.type == 'code' then
        -- Code cell: keep the actual code
        table.insert(shadow_lines, src_line)
      else
        -- Markdown/raw cell: blank line
        table.insert(shadow_lines, '')
      end
    end

    -- End marker line: always blank in shadow
    table.insert(shadow_lines, '')
  end

  return shadow_lines
end

---Create the shadow buffer for LSP
---@param state NotebookState
---@return number shadow_buf
function M.create_shadow(state)
  -- Ensure global proxy is installed
  require('ipynb.lsp').install_global_proxy()

  -- Create unlisted buffer (NOT scratch - scratch sets buftype=nofile which blocks LSP)
  local shadow_buf = vim.api.nvim_create_buf(false, false)

  -- Get language from notebook metadata
  local lang, ext = get_language_info(state)
  state.shadow_lang = lang -- Track language for later use

  -- Create shadow file path for LSP to read (with appropriate extension)
  local shadow_path
  local shadow_cfg = require('ipynb.config').get().shadow
  if shadow_cfg and shadow_cfg.location == 'workspace' and state.facade_path then
    local root = vim.fn.fnamemodify(state.facade_path, ':p:h')
    local dir = vim.fs.joinpath(root, shadow_cfg.dir or '.ipynb.nvim')
    vim.fn.mkdir(dir, 'p')
    local filename = vim.fn.fnamemodify(state.facade_path, ':t')
    local stem = filename:gsub('%.ipynb$', '')
    shadow_path = vim.fs.joinpath(dir, stem .. '_shadow' .. ext)
  else
    shadow_path = vim.fn.tempname() .. '_shadow' .. ext
  end
  -- If a buffer with this name already exists (e.g., reopening notebook),
  -- wipe it to avoid E95 "Buffer with this name already exists".
  local existing = vim.fn.bufnr(shadow_path)
  -- Unless another notebook uses it: one that was opened with this name and then saved with :saveas.
  local base, number = shadow_path:sub(1, -#ext - 1), 1
  while require('ipynb.state').get_by_shadow(existing) do
    number = number + 1
    shadow_path = base .. '_' .. number .. ext
    existing = vim.fn.bufnr(shadow_path)
  end
  if existing ~= -1 and vim.api.nvim_buf_is_valid(existing) then
    pcall(vim.api.nvim_buf_delete, existing, { force = true })
  end
  vim.api.nvim_buf_set_name(shadow_buf, shadow_path)

  -- Generate and set shadow content
  local shadow_lines = M.generate_shadow_lines(state)
  vim.api.nvim_buf_set_lines(shadow_buf, 0, -1, false, shadow_lines)

  -- Write to disk for LSP
  write_shadow_file(shadow_lines, shadow_path)
  state._shadow_write_pending = false

  -- Configure for LSP (don't set buftype - need it to be normal for LSP to attach)
  vim.bo[shadow_buf].filetype = lang
  vim.bo[shadow_buf].bufhidden = 'hide'
  vim.bo[shadow_buf].swapfile = false
  vim.bo[shadow_buf].buflisted = false -- Keep unlisted but allow LSP
  vim.bo[shadow_buf].modified = false  -- Prevent save warnings

  -- Store in state
  state.shadow_buf = shadow_buf
  state.diagnostics, state.diagnostic_pulls, state.sent_text = {}, {}, nil
  -- Use the name Neovim gave the buffer: it resolves symlinks (e.g. macOS's
  -- /var -> /private/var), and requests must use the same URI didOpen sent or
  -- servers like ty reject them ("Document ... is not open in the session").
  state.shadow_path = vim.api.nvim_buf_get_name(shadow_buf)

  -- `:%bdelete` also covers this buffer, and the notebook can stay open, for example because of unsaved changes.
  -- Closing the notebook clears shadow_buf first, or, if it is not in the buffer list, only its variables (see facade.create).
  vim.api.nvim_create_autocmd('BufUnload', {
    buffer = shadow_buf,
    callback = vim.schedule_wrap(function()
      if state.shadow_buf ~= shadow_buf or not vim.b[state.facade_buf].ipynb_language then return end
      M.remove(state)
      M.create_shadow(state)
    end),
  })

  -- Attach LSP to shadow buffer
  M.attach_lsp(state)

  -- When LSP attaches to shadow, emit LspAttach for facade/edit buffers
  -- so keymaps gated by LspAttach (e.g., LazyVim/which-key) are registered.
  local group = vim.api.nvim_create_augroup('ipynb_lsp_attach_' .. shadow_buf, { clear = true })
  vim.api.nvim_create_autocmd('LspAttach', {
    buffer = shadow_buf,
    group = group,
    callback = function(args)
      local client_id = args.data and args.data.client_id
      if not client_id then
        return
      end

      local client = vim.lsp.get_client_by_id(client_id)
      if not client then
        return
      end

      local util = require('ipynb.lsp.util')
      util.attach_client(client, state.facade_buf)
      -- Closed cells follow when they are opened (see edit.lua)
      if state.edit_state and state.cells[state.edit_state.cell_idx].type == 'code' then
        util.attach_client(client, state.edit_state.buf)
        require('ipynb.lsp.references').setup_keys(state)
      end
    end,
  })

  return shadow_buf
end

---Attach LSP to shadow buffer based on its filetype
---@param state NotebookState
function M.attach_lsp(state)
  -- Wait for next event loop to ensure buffer is fully ready
  vim.schedule(function()
    if not state.shadow_buf or not vim.api.nvim_buf_is_valid(state.shadow_buf) then
      return
    end

    -- Trigger FileType autocmd to let user's LSP config (lspconfig, etc.) attach
    -- Must run in buffer context so plugins that check current buffer work correctly
    vim.api.nvim_buf_call(state.shadow_buf, function()
      vim.api.nvim_exec_autocmds('FileType', {
        buffer = state.shadow_buf,
        modeline = false,
      })
    end)

    -- A server that was already running attached when create_shadow set the filetype, before the
    -- LspAttach autocmd for the facade existed.
    for _, client in ipairs(vim.lsp.get_clients({ bufnr = state.shadow_buf })) do
      vim.api.nvim_exec_autocmds('LspAttach', {
        group = 'ipynb_lsp_attach_' .. state.shadow_buf,
        buffer = state.shadow_buf,
        modeline = false,
        data = { client_id = client.id },
      })
    end
  end)
end

---Refresh the entire shadow buffer from state
---@param state NotebookState
function M.refresh_shadow(state)
  if not state.shadow_buf or not vim.api.nvim_buf_is_valid(state.shadow_buf) then
    return
  end

  local shadow_lines = M.generate_shadow_lines(state)
  vim.api.nvim_buf_set_lines(state.shadow_buf, 0, -1, false, shadow_lines)

  -- Cancel pending debounced write before full refresh write.
  stop_shadow_write_timer(state)

  -- Update temp file for LSP
  write_shadow_file(shadow_lines, state.shadow_path)
  state._shadow_write_pending = false

  -- Clear modified to prevent save warnings
  vim.bo[state.shadow_buf].modified = false
end

---Schedule writing the shadow buffer to disk after a debounce delay.
---@param state NotebookState
---@param delay_ms number|nil
function M.schedule_shadow_write(state, delay_ms)
  if not state.shadow_path then
    return
  end
  if not state.shadow_buf or not vim.api.nvim_buf_is_valid(state.shadow_buf) then
    return
  end

  state._shadow_write_pending = true
  delay_ms = delay_ms or get_shadow_debounce_ms()
  if delay_ms <= 0 then
    write_shadow_to_disk(state)
    return
  end

  local timer = state._shadow_write_timer
  if not timer then
    timer = vim.uv.new_timer()
    if not timer then
      write_shadow_to_disk(state)
      return
    end
    state._shadow_write_timer = timer
  end

  stop_shadow_write_timer(state)
  local ok = pcall(timer.start, timer, delay_ms, 0, vim.schedule_wrap(function()
    if state._shadow_write_timer ~= timer then
      return
    end
    write_shadow_to_disk(state)
  end))
  if not ok then
    write_shadow_to_disk(state)
  end
end

---Force a pending shadow write to disk immediately.
---@param state NotebookState
function M.flush_shadow_write(state)
  if not state then
    return
  end
  stop_shadow_write_timer(state)
  if state._shadow_write_pending then
    write_shadow_to_disk(state)
  end
end

---Cleanup shadow-write timer for a notebook state.
---@param state NotebookState
function M.cleanup_shadow_write(state)
  if not state then
    return
  end
  stop_shadow_write_timer(state)
  if state._shadow_write_timer then
    pcall(state._shadow_write_timer.close, state._shadow_write_timer)
    state._shadow_write_timer = nil
  end
  state._shadow_write_pending = false
end

function M.remove(state)
  M.cleanup_shadow_write(state)
  local shadow_buf, shadow_path = state.shadow_buf, state.shadow_path
  -- First, because the servers clear their diagnostics when the buffer goes
  state.shadow_buf, state.shadow_path = nil, nil
  if shadow_buf and vim.api.nvim_buf_is_valid(shadow_buf) then
    vim.api.nvim_buf_delete(shadow_buf, { force = true })
  end
  if shadow_path and vim.fn.filereadable(shadow_path) == 1 then
    vim.fn.delete(shadow_path)
  end
end

---Sync a region of the shadow buffer after an edit
---@param state NotebookState
---@param start_line number 0-indexed start line in facade
---@param old_end_line number 0-indexed old end line (exclusive)
---@param new_lines string[] New content lines
---@param cell_type "code"|"markdown"|"raw" Type of cell being edited
function M.sync_shadow_region(state, start_line, old_end_line, new_lines, cell_type)
  if not state.shadow_buf or not vim.api.nvim_buf_is_valid(state.shadow_buf) then
    return
  end

  local shadow_lines
  if cell_type == 'code' then
    -- Code cell: copy actual content
    shadow_lines = magics.mask(state, new_lines)
  else
    -- Markdown/raw cell: use blank lines to preserve line count
    shadow_lines = {}
    for _ = 1, #new_lines do
      table.insert(shadow_lines, '')
    end
  end

  vim.api.nvim_buf_set_lines(state.shadow_buf, start_line, old_end_line, false, shadow_lines)

  -- Debounce disk writes; LSP still sees immediate in-memory buffer changes.
  M.schedule_shadow_write(state)

  -- Clear modified to prevent save warnings
  vim.bo[state.shadow_buf].modified = false
end

return M

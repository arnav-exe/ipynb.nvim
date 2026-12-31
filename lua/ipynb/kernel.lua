-- ipynb/kernel.lua - Jupyter kernel connection via Python bridge
-- Each notebook has its own kernel state and bridge process

local M = {}

---@class KernelState
---@field job_id number|nil Job handle for Python bridge
---@field connected boolean Whether kernel is connected
---@field starting boolean Whether a start was requested and has not succeeded or failed yet
---@field automatic boolean|nil Whether that start came from kernel.auto_connect, so that nobody waits for its messages
---@field waiting_cells {cell_id: string, source: string}[] Cells that were run during the start, as they were then
---@field python_path string|nil Python that runs the bridge
---@field kernel_id string|nil Kernel ID
---@field kernel_name string Kernel name (e.g., "python3")
---@field attached boolean|nil Whether somebody else started that kernel, and the notebook only connected to it
---@field language string|nil Language of that kernel, as its kernelspec spells it
---@field execution_state string Current state: "idle", "busy", "starting"
---@field pending_cells table<string, {cell_id: string, started_ns: number|nil, run: number|nil, ended: number|nil}> Cells waiting for execution, the last run they wait for, and the last one that has ended
---@field last_run number|nil Number of the run that was requested last. The numbers go on after a restart
---@field cell_index_by_id table<string, number> Cached cell_id -> index map
---@field callbacks table Async operation callbacks
---@field inspecting {request_id: string, callback: fun(reply: table)}|nil The inspection that has no answer yet
---@field next_inspection fun()|nil Starts the inspection that waits for it
---@field waiting_outputs table[]|nil Messages with outputs that are not in their cells yet. cleared: they never will be
---@field received number|nil Size of the outputs that the bridge has not been told about yet
---@field lost boolean|nil Whether the connection to a kernel that somebody else started is broken
---@field restarts number[]|nil For each restart that has not ended yet, the last run that was requested before it
---@field restarting boolean|nil Whether the outputs were cleared for a restart that has not ended yet
---@field displays table<string, table>|nil By display id, the metatable of all outputs with that id

---Create a new kernel state for a notebook
---@return KernelState
local function create_kernel_state()
  return {
    job_id = nil,
    connected = false,
    starting = false,
    waiting_cells = {},
    python_path = nil,
    kernel_id = nil,
    kernel_name = "python3",
    execution_state = "idle",
    pending_cells = {},
    cell_index_by_id = {},
    callbacks = {
      complete = nil,
      ping = nil,
      is_alive = nil,
    },
  }
end

-- Get the path to the Python bridge script
local function get_bridge_path()
  local source = debug.getinfo(1, "S").source:sub(2)
  local plugin_dir = vim.fn.fnamemodify(source, ":h:h:h")
  return plugin_dir .. "/python/kernel_bridge.py"
end

---Send a command to the Python bridge for a notebook
---@param state NotebookState
---@param cmd table Command to send
---@return boolean success
local function send_command(state, cmd)
  if not state.kernel or not state.kernel.job_id then
    vim.notify("Kernel bridge not running", vim.log.levels.ERROR)
    return false
  end

  local json = vim.json.encode(cmd)
  vim.fn.chansend(state.kernel.job_id, json .. "\n")
  return true
end

---Send an input reply to the Python bridge.
---@param state NotebookState
---@param request_id string
---@param value string
---@return boolean success
local function send_input_reply(state, request_id, value)
  return send_command(state, {
    action = "input_reply",
    request_id = request_id,
    value = value,
  })
end

---Close any active notebook input prompt.
---@param state NotebookState
local function close_input_prompt(state)
  local ok, input_mod = pcall(require, "ipynb.input")
  if ok then
    input_mod.close(state)
  end
end

---Rebuild the cell_id -> index cache for fast kernel message routing.
---@param state NotebookState
local function rebuild_cell_index_map(state)
  if not state.kernel then
    return
  end
  local map = {}
  for i, cell in ipairs(state.cells or {}) do
    if cell.id and type(cell.id) == "string" then
      map[cell.id] = i
    end
  end
  state.kernel.cell_index_by_id = map
end

---Find a cell by its stable id.
---@param state NotebookState
---@param msg table
---@return number|nil cell_idx, Cell|nil cell
local function find_message_cell(state, msg)
  if msg.cell_id and type(msg.cell_id) == "string" then
    local map = state.kernel and state.kernel.cell_index_by_id or nil
    local idx = map and map[msg.cell_id] or nil
    if idx then
      local cell = state.cells and state.cells[idx] or nil
      if cell and cell.id == msg.cell_id then
        return idx, cell
      end
    end

    -- Cache may be stale after insert/delete/move/undo; rebuild and retry once.
    rebuild_cell_index_map(state)
    map = state.kernel and state.kernel.cell_index_by_id or nil
    idx = map and map[msg.cell_id] or nil
    if idx then
      local cell = state.cells and state.cells[idx] or nil
      if cell and cell.id == msg.cell_id then
        return idx, cell
      end
    end

    -- Message was keyed by cell_id but target no longer exists (e.g. deleted).
    -- Drop the message to avoid misrouting output to the wrong cell.
    return nil, nil
  end

  return nil, nil
end

---Resolve a kernel message target to the current cell index. A cell only gets messages about the
---run that it shows and the ones it still waits for. The others are from before it was run again,
---cleared, converted or reloaded with other code.
---@param state NotebookState
---@param msg table
---@return number|nil cell_idx, Cell|nil cell
local function resolve_message_cell(state, msg)
  local idx, cell = find_message_cell(state, msg)
  if cell and type(msg.run) == "number"
    and not (cell.run and cell.run <= msg.run and cell.run_sources[msg.run]) then
    return nil, nil
  end
  return idx, cell
end

---When a cell was run again before it had ended, show the new run once it starts, instead of the
---one before it. If that one failed, the kernel skips the new run, and the error stays.
---@param state NotebookState
---@param msg table First message with something to show
local function show_new_run(state, msg)
  local idx, cell = resolve_message_cell(state, msg)
  if cell and type(msg.run) == "number" and msg.run > cell.run then
    cell.run_sources[cell.run] = nil
    require("ipynb.output").clear_outputs(state, idx)
    cell.run = msg.run
    cell.execution_count = nil
    cell.execution_duration_ms = nil
  end
end

-- Only a running request needs a tick. Its pending entry expires on idle or reset.
local function start_execution_clock(state, msg)
  local kernel = state.kernel
  local pending = kernel.pending_cells[msg.cell_id]
  if not pending or pending.started_ns then
    return
  end
  pending.started_ns = vim.uv.hrtime()
  local function tick()
    if state.kernel ~= kernel or not kernel.connected or kernel.pending_cells[msg.cell_id] ~= pending
      or not vim.api.nvim_buf_is_loaded(state.facade_buf) then
      return
    end
    local idx, cell = resolve_message_cell(state, msg)
    if not cell or cell.type ~= "code" then
      return
    end
    if vim.fn.bufwinid(state.facade_buf) ~= -1 then
      require("ipynb.visuals").render_all(state, { idx }, true)
    end
    vim.defer_fn(tick, 1000)
  end
  vim.defer_fn(tick, 1000)
end

---Forget the inspections that have no answer yet
---@param state NotebookState
local function drop_inspections(state)
  state.kernel.inspecting = nil
  state.kernel.next_inspection = nil
end

local function redraw_execution(state)
  vim.schedule(function()
    if state.facade_buf and vim.api.nvim_buf_is_loaded(state.facade_buf) then
      require("ipynb.visuals").render_all(state)
    end
  end)
end

---@param state NotebookState
---@param last_run number|nil Last run that has ended or will not take place, if later ones still will
local function reset_execution(state, last_run)
  local waiting = {}
  for id, pending in pairs(state.kernel.pending_cells or {}) do
    if last_run and pending.run and pending.run > last_run then
      waiting[id] = { cell_id = id, run = pending.run, ended = last_run }
    end
  end
  state.kernel.execution_state = "idle"
  state.kernel.pending_cells = waiting
  state.kernel.waiting_cells = {}
  for _, cell in ipairs(state.cells or {}) do
    if cell.execution_state == "busy" or cell.execution_state == "queued" then
      local pending = waiting[cell.id]
      cell.execution_state = pending and pending.run == cell.last_run and "queued" or "idle"
    end
  end
  redraw_execution(state)
end

local function update_execution(state, msg)
  local _, cell = resolve_message_cell(state, msg)
  if not cell or cell.type ~= "code" then return end
  if msg.type == "status" then
    local run_again = msg.state == "idle" and type(msg.run) == "number" and msg.run < cell.last_run
    cell.execution_state = run_again and "queued" or msg.state
    cell.execution_duration_ms = msg.duration_ms or cell.execution_duration_ms
  else
    cell.execution_count = msg.execution_count
    cell.outputs_unsaved = true
    require("ipynb.state").mark_if_unsaved(state)
  end
  redraw_execution(state)
end

---Get Neovim's name for a language. Its names have only letters, digits and `_.-`.
---@param lang string e.g., "R", "C#" or "C++17"
---@return string filetype
local function to_filetype(lang)
  lang = lang:lower():gsub("^c%+%+.*", "cpp"):gsub("^c#$", "cs"):gsub("^f#$", "fsharp")
  return (lang:gsub("[^%w_.-]", "_"))
end

---Highlight the notebook as this language, and choose the LSP servers for it
---@param state NotebookState
---@param lang string Language name as from get_language()
local function show_language(state, lang)
  -- Update treesitter injection
  local buf = state.facade_buf
  if buf and vim.api.nvim_buf_is_valid(buf) then
    vim.b[buf].ipynb_language = lang
    vim.treesitter.stop(buf)
    require('ipynb').start_highlighter(buf)
  end

  -- Update shadow buffer filetype if language changed (triggers LSP reattach)
  if state.shadow_buf and vim.api.nvim_buf_is_valid(state.shadow_buf) then
    local old_lang = state.shadow_lang
    if old_lang ~= lang then
      -- Only Python notebooks have magics
      state.shadow_lang = lang
      require('ipynb.lsp').refresh_shadow(state)

      -- Changing filetype detaches old LSP servers
      vim.bo[state.shadow_buf].filetype = lang

      -- Trigger FileType to let new LSP attach
      vim.api.nvim_buf_call(state.shadow_buf, function()
        vim.api.nvim_exec_autocmds('FileType', {
          buffer = state.shadow_buf,
          modeline = false,
        })
      end)
    end
  end
end

---Set the notebook language (updates metadata, treesitter, and LSP)
---@param state NotebookState
---@param lang string Language name (e.g., "python", "julia", "r")
local function set_language(state, lang)
  -- Update language_info metadata
  if not state.metadata then
    state.metadata = {}
  end
  if not state.metadata.language_info then
    state.metadata.language_info = { name = lang }
  else
    state.metadata.language_info.name = lang
  end

  -- Also update kernelspec.language if present
  if state.metadata.kernelspec then
    state.metadata.kernelspec.language = lang
  end

  show_language(state, to_filetype(lang))
end

---Describe a failed start: which Python was tried, and what to install if that is the problem
---@param python string
---@param err string Error from the bridge
---@return string
local function start_error(python, err)
  local missing = err:find("jupyter_client not installed", 1, true) and "jupyter_client"
    or err:find("No such kernel named python3$") and "ipykernel"
  if missing then
    return ("Kernel not started: %s is not installed. Run: %s -m pip install jupyter_client ipykernel")
      :format(missing, python)
  end
  return ("Kernel error: %s (Python: %s)"):format(err, python)
end

---Say why a kernel did not start, and that the cells waiting for it will not run
---@param state NotebookState
---@param text string
local function start_failed(state, text)
  local waiting = #state.kernel.waiting_cells
  if waiting > 0 then
    text = (waiting == 1 and "Cell not run. " or waiting .. " cells not run. ") .. text
  end
  -- Nobody asked for an automatic start, so it must not stop Neovim at a hit-enter prompt.
  if state.kernel.automatic and (text:find("\n") or vim.fn.strdisplaywidth(text) > vim.v.echospace) then
    local more = "… Run :NotebookKernelStart for details"
    local width = math.max(vim.v.echospace - vim.fn.strdisplaywidth(more), 0)
    text = vim.fn.printf("%.*S", width, text:match("^[^\n]*")) .. more
  end
  vim.schedule(function()
    vim.notify(text, vim.log.levels.ERROR)
  end)
end

---Send a code cell to the kernel
---@param state NotebookState
---@param cell_idx number
---@param code string
---@return boolean success
local function send_cell(state, cell_idx, code)
  local kernel, cell = state.kernel, state.cells[cell_idx]
  kernel.last_run = (kernel.last_run or 0) + 1
  cell.last_run = kernel.last_run

  if cell.execution_state == "busy" or cell.execution_state == "queued" then
    -- It runs once more after that. Until then it shows what it does now.
    kernel.pending_cells[cell.id] = kernel.pending_cells[cell.id] or { cell_id = cell.id }
    kernel.pending_cells[cell.id].run = cell.last_run
  else
    require("ipynb.output").clear_outputs(state, cell_idx)

    -- The kernel sends the new count when it starts the cell, and none if it skips it.
    cell.run = cell.last_run
    cell.run_sources = {}
    cell.execution_count = nil
    cell.execution_duration_ms = nil
    cell.execution_state = "queued"
    kernel.pending_cells[cell.id] = { cell_id = cell.id, run = cell.last_run }
  end
  cell.run_sources[cell.last_run] = code

  -- Even a run that prints nothing changes the execution count.
  cell.outputs_unsaved = true
  require("ipynb.state").mark_if_unsaved(state)

  require("ipynb.visuals").render_all(state)

  local tags = cell.metadata and cell.metadata.tags
  return send_command(state, {
    action = "execute",
    code = code,
    cell_id = cell.id,
    run = cell.last_run,
    -- As in Jupyter, the cells after an expected error still run
    stop_on_error = not (type(tags) == "table" and vim.list_contains(tags, "raises-exception")),
  })
end

---Run the cells that were waiting for the kernel, except those deleted or converted meanwhile
---@param state NotebookState
local function send_waiting_cells(state)
  local kernel = state.kernel
  local waiting = kernel.waiting_cells
  kernel.waiting_cells = {}
  for _, run in ipairs(waiting) do
    local idx, cell = resolve_message_cell(state, run)
    if not (cell and cell.last_run) then -- else it was run twice, and has just been sent
      kernel.pending_cells[run.cell_id] = nil
    end
    if cell then
      if not cell.last_run then
        cell.execution_state = "idle"
      end
      if cell.type == "code" then
        send_cell(state, idx, run.source)
      end
    end
  end
end

---Before a reload, forget the cells that wait for the kernel to start but were cut or converted.
---The file can bring them back with other code.
---@param state NotebookState
function M.forget_cut_cells(state)
  local kernel = state.kernel
  if not kernel then return end
  kernel.waiting_cells = vim.tbl_filter(function(run)
    local _, cell = find_message_cell(state, run)
    if cell and cell.execution_state == "queued" then return true end
    kernel.pending_cells[run.cell_id] = nil
    return false
  end, kernel.waiting_cells)
end

---Hand what a cell runs and waits for over to the cell that takes its place in a reload. Output
---belongs to the code that was run, so runs of other code are cut off, although the kernel goes on.
---@param state NotebookState
---@param old Cell
---@param cell Cell|nil nil if the file has no such code cell
---@return boolean shown Whether the outputs of the old cell belong to the new one, because their run goes on
---@return boolean dropped Whether a run was cut off
function M.hand_over_runs(state, old, cell)
  if old.execution_state ~= "busy" and old.execution_state ~= "queued" then
    return false, false
  end
  if cell and cell.source == old.source then
    cell.execution_state = old.execution_state
    cell.run, cell.last_run, cell.run_sources = old.run, old.last_run, old.run_sources
    return cell.run ~= nil, false
  end

  local kernel, dropped = state.kernel, false
  local function fits(source)
    local same = cell ~= nil and source == cell.source
    dropped = dropped or not same
    return same
  end

  -- The kernel is still starting, so these can be taken back
  local waits = false
  kernel.waiting_cells = vim.tbl_filter(function(run)
    if run.cell_id ~= old.id then return true end
    local keep = fits(run.source)
    waits = waits or keep
    return keep
  end, kernel.waiting_cells)

  local sources, last_run = {}, nil
  for run, source in pairs(old.run and old.run_sources or {}) do
    if fits(source) then
      sources[run] = source
      last_run = math.max(run, last_run or run)
    end
  end
  local shown = sources[old.run] ~= nil
  if last_run then
    cell.run, cell.last_run, cell.run_sources = old.run, last_run, sources
    local pending = kernel.pending_cells[old.id]
    waits = last_run > (pending and pending.ended or 0)
  end
  if waits then
    cell.execution_state = shown and old.execution_state or "queued"
    kernel.pending_cells[old.id] = shown and kernel.pending_cells[old.id] or { cell_id = old.id }
    kernel.pending_cells[old.id].run = last_run
  else
    kernel.pending_cells[old.id] = nil
  end
  return shown, dropped
end

---Get what tells the outputs with a display id from others: their metatable. So copies of an output
---have it too, wherever the cell goes, and it is not saved.
---@param kernel KernelState
---@param display_id string
---@return table
local function get_display(kernel, display_id)
  kernel.displays = kernel.displays or setmetatable({}, { __mode = "v" }) -- until no output has it any more
  local display = kernel.displays[display_id] or {}
  kernel.displays[display_id] = display
  return display
end

---Change what the outputs with a display id show, after the outputs that arrived before. If the next change
---has arrived by then, it is left to that one, because looking for the outputs takes time.
---@param state NotebookState
---@param display table From get_display
---@param data table
---@param metadata table
local function receive_update(state, display, data, metadata)
  display.waiting = (display.waiting or 0) + 1
  vim.schedule(function()
    display.waiting = display.waiting - 1
    if display.waiting == 0 then
      require("ipynb.output").update_display(state, display, data, metadata)
    end
  end)
end

---Empty a cell if the kernel asks for it, add an output and draw it. Text that arrives faster than that
---can be done is collected first, because adding it takes longer the more text the cell already has.
---@param state NotebookState
---@param msg table Parsed JSON message
local function receive_output(state, msg)
  local kernel, output = state.kernel, msg.output
  if msg.display_id then
    -- As in Jupyter, a display that uses an id again changes the earlier ones too
    local display = get_display(kernel, msg.display_id)
    receive_update(state, display, output.data, output.metadata)
    setmetatable(output, display)
  end
  kernel.waiting_outputs = kernel.waiting_outputs or {}
  if output and output.output_type == "stream" then
    local last = kernel.waiting_outputs[#kernel.waiting_outputs]
    if last and last.output and not last.cleared and last.cell_id == msg.cell_id and last.run == msg.run
      and last.output.name == output.name and not msg.missing and not msg.clear then
      table.insert(last.output.text, output.text)
      return
    end
    output.text = { output.text }
  end
  show_new_run(state, msg)
  table.insert(kernel.waiting_outputs, msg)

  vim.schedule(function()
    table.remove(kernel.waiting_outputs, 1)
    if msg.cleared then
      return
    end
    -- Not sooner, because the cell may have been moved since the message arrived
    local _, cell = resolve_message_cell(state, msg)
    if cell then
      local output_mod = require("ipynb.output")
      if msg.clear then
        output_mod.empty_outputs(cell)
      end
      if output then
        output_mod.append_output(cell, output, msg.missing)
      end
      require("ipynb.state").mark_if_unsaved(state)
      output_mod.render_new_output(state, cell.id)
    end
  end)
end

-- Time between two parts of an output that is cut anyway. It leaves Neovim free for other work.
local CUT_INTERVAL_MS = 100

---Tell the bridge which outputs have arrived. It sends only a little ahead, because Neovim
---would collect without limit what it has no time for.
---@param state NotebookState
---@param msg table Parsed JSON message
local function confirm_output(state, msg)
  local kernel = state.kernel
  local job, waits = kernel.job_id, kernel.received ~= nil
  kernel.received = (kernel.received or 0) + msg.size
  if waits then
    return
  end
  local function is_cut()
    if msg.type == "update_display" then return false end -- it can change any cell
    local _, cell = resolve_message_cell(state, msg)
    return not cell or require("ipynb.output").is_cut(cell)
  end
  vim.defer_fn(function()
    local size = kernel.received
    kernel.received = nil
    if state.kernel == kernel and kernel.job_id == job then
      send_command(state, {
        action = "output_received", size = size, cell_id = msg.cell_id, run = msg.run, cut = is_cut(),
      })
    end
  end, is_cut() and CUT_INTERVAL_MS or 0)
end

---Handle a message from the Python bridge
---@param state NotebookState
---@param msg table Parsed JSON message
local function handle_message(state, msg)
  local msg_type = msg.type
  local kernel = state.kernel
  if not kernel then
    return
  end

  if msg.size then
    confirm_output(state, msg)
  end

  -- The bridge restarts the kernel before it runs another cell, so until then this is about a run
  -- from before the restart, and would come back in a cleared cell.
  if kernel.restarting then
    if msg_type == "output" or msg_type == "execute_input" then
      return
    end
    msg.duration_ms = nil
  end

  if msg_type == "ready" and not kernel.automatic then
    vim.schedule(function()
      vim.notify("Kernel bridge ready", vim.log.levels.INFO)
    end)

  elseif msg_type == "kernel_started" then
    kernel.connected = true
    kernel.starting = false
    kernel.kernel_id = msg.kernel_id
    kernel.kernel_name = msg.kernel_name
    kernel.language = type(msg.language) == "string" and msg.language ~= "" and msg.language or nil
    kernel.execution_state = "idle"
    redraw_execution(state)

    local text = "Kernel started: " .. msg.kernel_name

    -- Update language from kernelspec if provided and different.
    local lang = M.get_language(state)
    if vim.b[state.facade_buf].ipynb_language ~= lang then
      text = text .. " (language: " .. lang .. ")"
      vim.schedule(function()
        -- The metadata of a file stays as it is. A new notebook has only the default language.
        local update = state.disk_hash and show_language or set_language
        update(state, lang)
      end)
    end

    vim.schedule(function()
      vim.notify(text, vim.log.levels.INFO)
    end)
    send_waiting_cells(state)

  elseif msg_type == "kernel_connected" then
    kernel.connected = true
    kernel.starting = false
    kernel.execution_state = "idle"
    redraw_execution(state)
    vim.schedule(function()
      vim.notify("Connected to kernel", vim.log.levels.INFO)
    end)
    send_waiting_cells(state)

  elseif msg_type == "status" then
    kernel.execution_state = msg.state or "idle"
    if msg.state == "busy" and type(msg.cell_id) == "string" then
      start_execution_clock(state, msg)
    end
    update_execution(state, msg)
    if msg.state == "idle" then
      -- A prompt does not wait for output, so it can overtake the end of the cell before
      local prompt = state._input_state
      if prompt and prompt.cell_id == msg.cell_id and prompt.run == msg.run then
        close_input_prompt(state)
      end
      if msg.cell_id and type(msg.cell_id) == "string" then
        local pending = kernel.pending_cells[msg.cell_id]
        local run_again = pending and pending.run and type(msg.run) == "number" and msg.run < pending.run
        kernel.pending_cells[msg.cell_id] = run_again
          and { cell_id = msg.cell_id, run = pending.run, ended = msg.run } or nil
      end
    end

  elseif msg_type == "input_request" then
    if type(msg.request_id) ~= "string" or msg.request_id == "" then
      vim.schedule(function()
        vim.notify("Kernel input request missing request_id", vim.log.levels.ERROR)
      end)
      return
    end

    vim.schedule(function()
      local input_mod = require("ipynb.input")
      input_mod.request(
        state,
        msg,
        function(value)
          send_input_reply(state, msg.request_id, value or "")
        end,
        function()
          send_command(state, { action = "interrupt" })
        end
      )
    end)

  elseif msg_type == "execute_input" then
    show_new_run(state, msg)
    if msg.execution_count then
      update_execution(state, msg)
    end

  elseif msg_type == "output" then
    if msg.output or msg.clear then
      receive_output(state, msg)
    end

  elseif msg_type == "update_display" then
    receive_update(state, get_display(kernel, msg.display_id), msg.data, msg.metadata)

  elseif msg_type == "interrupted" then
    -- The signal was sent, but a cell can catch it and go on. The kernel reports
    -- the end of the running cell and of every cell that it skips after it.
    close_input_prompt(state)
    vim.schedule(function()
      vim.notify("Kernel interrupted", vim.log.levels.INFO)
    end)

  elseif msg_type == "restarted" then
    kernel.restarting = nil
    kernel.displays = nil
    reset_execution(state, table.remove(kernel.restarts or {}, 1))
    close_input_prompt(state)
    vim.schedule(function()
      vim.notify("Kernel restarted", vim.log.levels.INFO)
    end)

  elseif msg_type == "shutdown" then
    kernel.connected = false
    reset_execution(state)
    close_input_prompt(state)

  elseif msg_type == "connection_lost" then
    kernel.lost = true
    vim.schedule(function()
      vim.notify("Lost the connection to the kernel, still trying. If it has ended, use :NotebookKernelStart", vim.log.levels.WARN)
    end)

  elseif msg_type == "connection_back" then
    kernel.lost = nil
    if msg.said_lost then
      vim.schedule(function()
        vim.notify("Connected to the kernel again", vim.log.levels.INFO)
      end)
    end

  elseif msg_type == "settle" then
    send_command(state, { action = "settle" }) -- the bridge may send requests only between two commands

  elseif msg_type == "kernel_died" then
    -- Stop the bridge too: the next start may be given another Python.
    M.shutdown(state)
    vim.schedule(function()
      vim.notify(msg.error, vim.log.levels.ERROR)
    end)

  elseif msg_type == "error" then
    if msg.action == "restart" then -- and not an earlier command that failed before the restart began
      kernel.restarting = nil
      table.remove(kernel.restarts or {}, 1)
    end
    local err = msg.error or "Unknown error"
    if kernel.starting then
      start_failed(state, start_error(kernel.python_path, err))
      -- Stop the bridge, and with it a kernel that was launched but never
      -- answered. The next start may be given another Python.
      M.shutdown(state)
      return
    end
    vim.schedule(function()
      vim.notify("Kernel error: " .. err, vim.log.levels.ERROR)
    end)

  elseif msg_type == "is_alive" then
    if kernel.callbacks.is_alive then
      kernel.callbacks.is_alive(msg.alive)
      kernel.callbacks.is_alive = nil
    end

  elseif msg_type == "complete_reply" then
    if kernel.callbacks.complete then
      kernel.callbacks.complete(msg)
      kernel.callbacks.complete = nil
    end

  elseif msg_type == "inspect_reply" then
    if kernel.inspecting and kernel.inspecting.request_id == msg.request_id then
      kernel.inspecting.callback(msg)
    end

  elseif msg_type == "pong" then
    if kernel.callbacks.ping then
      kernel.callbacks.ping()
      kernel.callbacks.ping = nil
    end
  end
end

---Find a virtual environment python by walking up the directory tree
---@param start_path string Path to start searching from
---@return string|nil python_path
local function find_venv_python(start_path)
  local venv_names = { ".venv", "venv", ".virtualenv", "env" }
  local dir = vim.fn.fnamemodify(start_path, ":p:h")

  while dir ~= "/" and dir ~= "" and dir ~= "." do
    for _, name in ipairs(venv_names) do
      local python = dir .. "/" .. name .. "/bin/python"
      if vim.fn.executable(python) == 1 then
        return python
      end
    end
    local parent = vim.fn.fnamemodify(dir, ":h")
    if parent == dir then
      break
    end
    dir = parent
  end

  return nil
end

---Discover Python executable to use
---@param notebook_path string|nil Path to notebook (for venv discovery)
---@param explicit_path string|nil Explicit python path (highest priority)
---@return string|nil python_path
---@return string source Description of where Python was found
local function discover_python(notebook_path, explicit_path)
  if explicit_path and explicit_path ~= "" then
    return explicit_path, "explicit"
  end

  local config = require("ipynb.config").get()
  if config.kernel and config.kernel.python_path then
    return config.kernel.python_path, "config"
  end

  if notebook_path then
    local venv = find_venv_python(notebook_path)
    if venv then
      return venv, "venv"
    end
  end

  local py3 = vim.fn.exepath("python3")
  if py3 ~= "" then
    return py3, "system"
  end

  local py = vim.fn.exepath("python")
  if py ~= "" then
    return py, "system"
  end

  return nil, "not found"
end

---Get the Python that would be used for a notebook (for display purposes)
---@param notebook_path string Path to the notebook file
---@return string|nil python_path
---@return string source Description of where Python was found
function M.get_python_info(notebook_path)
  return discover_python(notebook_path, nil)
end

---Start the Python bridge process for a notebook
---@param state NotebookState
---@param python_path string|nil Explicit python path (highest priority)
---@return boolean success
function M.start_bridge(state, python_path)
  if state.kernel and state.kernel.job_id then
    return true -- Already running for this notebook
  end

  state.kernel = state.kernel or create_kernel_state()

  local bridge_path = get_bridge_path()
  if vim.fn.filereadable(bridge_path) ~= 1 then
    start_failed(state, "Kernel bridge script not found: " .. bridge_path)
    return false
  end

  local python, source = discover_python(state.source_path, python_path)
  if not python then
    start_failed(state, "Python not found. Install Python or set kernel.python_path in config.")
    return false
  end

  if vim.fn.executable(python) ~= 1 then
    start_failed(state, "Python is not executable: " .. python .. " (" .. source .. "). Check the path.")
    return false
  end

  local automatic = state.kernel.automatic
  if not automatic then
    vim.notify("Using Python: " .. python .. " (" .. source .. ")", vim.log.levels.INFO)
  end

  local cmd = { python, bridge_path }

  -- Unbuffered stdout arrives in chunks: data[1] continues the previous
  -- partial line, the last element starts the next one. A figure can take hundreds of
  -- chunks, so they are only joined when the line is complete.
  local stdout_pending = {}
  local job_id = vim.fn.jobstart(cmd, {
    on_stdout = function(job, data, _)
      table.insert(stdout_pending, data[1])
      if #data < 2 then
        return
      end
      data[1] = table.concat(stdout_pending)
      stdout_pending = { table.remove(data) }
      for _, line in ipairs(data) do
        -- Drop the last words of a bridge being shut down (its "shutdown"
        -- message would mark a newer kernel disconnected).
        if not (state.kernel and state.kernel.job_id == job) then
          return
        end
        if line ~= "" then
          local ok, msg = pcall(vim.json.decode, line)
          if ok and msg then
            require("ipynb.io").keep_numbers(line, msg)
            handle_message(state, msg)
          end
        end
      end
    end,
    on_stderr = function(_, data, _)
      if automatic and state.kernel.starting then
        return -- One message is enough if this start fails
      end
      for _, line in ipairs(data) do
        if line and line ~= "" then
          vim.schedule(function()
            vim.notify("Kernel bridge stderr: " .. line, vim.log.levels.WARN)
          end)
        end
      end
    end,
    on_exit = function(job, code, _)
      -- A bridge being shut down exits after M.shutdown has already let go of
      -- it, possibly after a new kernel was started for the notebook: only
      -- the current bridge may reset the notebook's kernel state.
      if not (state.kernel and state.kernel.job_id == job) then
        return
      end
      local starting = state.kernel.starting
      state.kernel.job_id = nil
      state.kernel.connected = false
      state.kernel.starting = false
      if starting then
        start_failed(state, "Kernel not started: " .. python .. " exited with code " .. code)
      end
      reset_execution(state)
      vim.schedule(function()
        close_input_prompt(state)
        if not starting and code ~= 0 then
          vim.notify("Kernel bridge exited with code " .. code, vim.log.levels.WARN)
        end
      end)
    end,
    stdout_buffered = false,
    stderr_buffered = false,
  })

  if job_id <= 0 then
    start_failed(state, "Failed to start kernel bridge")
    return false
  end

  state.kernel.job_id = job_id
  state.kernel.python_path = python
  state.kernel.restarting = nil
  state.kernel.restarts = nil
  state.kernel.displays = nil
  state.kernel.lost = nil
  drop_inspections(state)
  return true
end

---Get the kernel name from notebook metadata
---@param state NotebookState
---@return string kernel_name
function M.get_kernel_name(state)
  if state.metadata and state.metadata.kernelspec and state.metadata.kernelspec.name then
    return state.metadata.kernelspec.name
  end
  return "python3"
end

---Get the language of the notebook's kernel, known since it was first started
---@param state NotebookState
---@return string|nil language as the kernelspec spells it (e.g., "R")
local function kernel_language(state)
  local kernel = state.kernel
  -- Another kernel can have been chosen since
  return kernel and kernel.kernel_name == M.get_kernel_name(state) and kernel.language or nil
end

---Get the language to show the notebook in. The kernel knows it better than the file.
---@param state NotebookState
---@return string language in lowercase, for treesitter and filetypes
function M.get_language(state)
  local info = state.metadata and state.metadata.language_info
  return to_filetype(kernel_language(state) or info and info.name or "python")
end

---Before saving, add the language of the kernel if the file names none
---@param state NotebookState
function M.fill_language(state)
  local lang = kernel_language(state)
  if lang then
    local info = state.metadata.language_info or {}
    info.name = info.name or lang
    state.metadata.language_info = info
  end
end

---Guess the language of a kernel from its name
---@param kernel_name string Kernel name (e.g., "python3", "julia-1.9")
---@return string|nil language name for treesitter (e.g., "python", "julia"), nil if the name does not tell
local function kernel_to_language(kernel_name)
  if kernel_name:match('^python') then
    return 'python'
  elseif kernel_name:match('^julia') then
    return 'julia'
  elseif kernel_name:match('^i?r%f[%A]') then
    return 'r'
  end
end

---Set the kernel name in notebook metadata
---@param state NotebookState
---@param kernel_name string Kernel name (e.g., "python3", "conda-ml")
---@param spec table|nil Entry of this kernel in list_kernels(), nil if it is not installed or Jupyter could not be asked
function M.set_kernel_name(state, kernel_name, spec)
  local lang = spec and spec.language and spec.language:lower() -- treesitter needs lowercase
  if not lang or lang == '' then
    local info = state.metadata and state.metadata.language_info
    -- A notebook that was never saved has only the default language, so there the name says more.
    lang = not state.disk_hash and kernel_to_language(kernel_name) or info and info.name or kernel_language(state)
  end

  -- Update kernelspec metadata
  if not state.metadata then
    state.metadata = require('ipynb.io').default_metadata(kernel_name)
  elseif not state.metadata.kernelspec then
    state.metadata.kernelspec = {
      display_name = kernel_name,
      language = lang,
      name = kernel_name,
    }
  else
    state.metadata.kernelspec.name = kernel_name
    state.metadata.kernelspec.display_name = spec and spec.display_name or kernel_name
  end

  state.metadata_unsaved = true
  require("ipynb.state").mark_if_unsaved(state)

  -- Update language (metadata, treesitter, LSP)
  if lang then
    set_language(state, lang)
  end

  -- Refresh visuals to update cell borders with new language
  require('ipynb.visuals').render_all(state)

  local text = 'Kernel set to: ' .. kernel_name .. ' (language: ' .. (lang or vim.b[state.facade_buf].ipynb_language) .. ')'
  local kernel = state.kernel
  if kernel and (kernel.connected or kernel.starting) then
    if kernel.attached then
      text = text .. '. The notebook stays connected to its present kernel until :NotebookKernelShutdown'
    elseif kernel.kernel_name ~= kernel_name then
      text = text .. ('. %s keeps running until :NotebookKernelRestart, which clears the variables'):format(kernel.kernel_name)
    end
  end
  vim.notify(text, vim.log.levels.INFO)

  -- It waited for the kernel of a new notebook
  state.choosing_kernel = nil
  M.auto_connect(state)
end

-- The bridge waits up to 30 s for the kernel, but it can itself hang, for example if its Python is on
-- a network drive that does not answer.
local MAX_START_MS = 60000

---Kernel that the next start gives, which :NotebookSetKernel may still be looking up
---@param state NotebookState
---@return string kernel_name
local function chosen_kernel(state)
  return state.choosing_kernel or M.get_kernel_name(state)
end

---Connect to a Jupyter kernel
---@param state NotebookState
---@param opts table|nil Options: connection_file, python_path, automatic
---@return boolean success
function M.connect(state, opts)
  opts = opts or {}

  if state.kernel and state.kernel.lost then
    M.shutdown(state)
  end

  if state.kernel and state.kernel.connected then
    vim.notify('Kernel already running. Use :NotebookKernelRestart to restart.', vim.log.levels.WARN)
    return true
  end

  if state.kernel and state.kernel.starting then
    vim.notify('Kernel is still starting. Use :NotebookKernelShutdown to cancel.', vim.log.levels.WARN)
    return true
  end

  state.kernel = state.kernel or create_kernel_state()
  state.kernel.automatic = opts.automatic
  local ok, started = pcall(M.start_bridge, state, opts.python_path)
  if not ok then
    -- jobstart() throws this if Python is executable but can't be run, e.g. a script whose interpreter is missing
    local reason = assert(started:match("E903: (.*)"), started):gsub("^Process failed to start: ", "")
    start_failed(state, "Kernel not started: Python can't be run: " .. reason)
  end
  if not ok or not started then
    return false
  end
  state.kernel.starting = true
  state.kernel.attached = opts.connection_file ~= nil

  local job = state.kernel.job_id
  local kernel_name = chosen_kernel(state)
  if state.kernel.kernel_name ~= kernel_name then
    state.kernel.kernel_name = kernel_name
    state.kernel.language = nil
  end

  vim.defer_fn(function()
    -- This start failed or was shut down; the current bridge may belong to a newer one.
    if state.kernel.job_id ~= job then
      return
    end
    if opts.connection_file then
      send_command(state, {
        action = "connect",
        connection_file = opts.connection_file,
      })
    else
      send_command(state, {
        action = "start",
        kernel_name = kernel_name,
      })
    end
  end, 100)

  vim.defer_fn(function()
    if state.kernel.job_id == job and state.kernel.starting then
      start_failed(state, ("Kernel not started: no answer from %s after %d s"):format(state.kernel.python_path, MAX_START_MS / 1000))
      M.shutdown(state)
    end
  end, MAX_START_MS)

  return true
end

---Start the kernel of a notebook that the user has gone to, if kernel.auto_connect is on.
---Only once: after that the notebook has a kernel state, also if the start failed or the
---kernel was shut down.
---@param state NotebookState
function M.auto_connect(state)
  local buf = vim.api.nvim_get_current_buf()
  if
    not require("ipynb.config").get().kernel.auto_connect
    or state.kernel
    or state.choosing_kernel
    -- Something only passed through the notebook, like :bufdo or a session
    or (buf ~= state.facade_buf and not (state.edit_state and state.edit_state.buf == buf))
    or #vim.api.nvim_list_uis() == 0 -- a script
  then
    return
  end
  M.connect(state, { automatic = true })
end

---Disconnect from kernel
---@param state NotebookState
function M.disconnect(state)
  if state.kernel and state.kernel.job_id then
    send_command(state, { action = "shutdown" })
  end
end

---Execute a code cell
---@param state NotebookState
---@param cell_idx number
---@return boolean success
function M.execute(state, cell_idx)
  M.auto_connect(state) -- if the cell is run right after opening the notebook
  if not state.kernel or not (state.kernel.connected or state.kernel.starting) then
    vim.notify("No kernel connected. Use :NotebookKernelStart", vim.log.levels.WARN)
    return false
  end

  -- The cell being edited can have text that is not in the notebook yet: while Neovim's completion
  -- menu is open or more keys are waiting, no TextChangedI fires.
  require("ipynb.edit").sync_edit(state, vim.fn.mode():match("^[iR]") ~= nil)

  local cell = state.cells[cell_idx]
  if not cell or cell.type ~= "code" then
    return false
  end

  -- Ensure the cell has a stable ID before execution routing.
  if not cell.id or cell.id == "" then
    local state_mod = require("ipynb.state")
    local id = state_mod.generate_cell_id(state.cell_ids)
    state.cell_ids[id] = true
    cell.id = id
    if state.kernel and state.kernel.cell_index_by_id then
      state.kernel.cell_index_by_id[id] = cell_idx
    end
  end

  require("ipynb.input").expect_prompt(state)

  if state.kernel.starting then
    -- Its outputs stay until it really runs, because the start can fail.
    table.insert(state.kernel.waiting_cells, { cell_id = cell.id, source = cell.source })
    state.kernel.pending_cells[cell.id] = { cell_id = cell.id }
    cell.execution_state = "queued"
    cell.run, cell.last_run = nil, nil -- of an earlier kernel
    require("ipynb.visuals").render_all(state)
    return true
  end
  return send_cell(state, cell_idx, cell.source)
end

---Execute all cells from current to end
---@param state NotebookState
---@param start_idx number|nil Start cell index (defaults to current cell)
function M.execute_all_below(state, start_idx)
  local cells_mod = require("ipynb.cells")

  if not start_idx then
    start_idx = cells_mod.get_current_cell(state) or 1
  end

  local to_execute = {}
  for i = start_idx, #state.cells do
    if state.cells[i].type == "code" then
      table.insert(to_execute, i)
    end
  end

  for _, idx in ipairs(to_execute) do
    M.execute(state, idx)
  end
end

---Interrupt kernel execution
---@param state NotebookState
function M.interrupt(state)
  close_input_prompt(state)
  if state.kernel and state.kernel.starting then
    reset_execution(state) -- nothing runs yet, but cells may be waiting
  elseif state.kernel and state.kernel.job_id then
    drop_inspections(state)
    send_command(state, { action = "interrupt" })
  end
end

---Restart kernel
---@param state NotebookState
---@param clear_outputs boolean|nil Clear all outputs on restart
function M.restart(state, clear_outputs)
  local kernel = state.kernel
  if kernel and kernel.attached and kernel.job_id and not kernel.lost then
    vim.notify("Can't restart this kernel: it was started elsewhere. :NotebookKernelShutdown only disconnects from it", vim.log.levels.WARN)
    return
  end
  -- A kernel that is shut down while it waits for input() prints a long traceback.
  -- During a start, cells may be waiting. Like queued cells, they do not survive a restart.
  if state._input_state or (state.kernel and state.kernel.starting) then
    M.interrupt(state)
  end
  if state.kernel then
    if clear_outputs then
      state.kernel.restarting = state.kernel.connected
      require("ipynb.output").clear_all_outputs(state)
      for _, cell in ipairs(state.cells) do
        if type(cell.execution_count) == "number" then
          cell.outputs_unsaved = true
        end
        cell.execution_count = nil
        cell.execution_duration_ms = nil
      end
      require("ipynb.state").mark_if_unsaved(state)
      require("ipynb.visuals").render_all(state)
    end
    if state.kernel.job_id and not state.kernel.lost and state.kernel.kernel_name == chosen_kernel(state) then
      drop_inspections(state)
      state.kernel.restarts = state.kernel.restarts or {}
      table.insert(state.kernel.restarts, state.kernel.last_run or 0)
      send_command(state, { action = "restart" })
    else -- it died, was shut down or is out of reach, or another kernel was chosen
      M.shutdown(state)
      M.connect(state, { python_path = state.kernel.python_path })
    end
  end
end

---Shutdown kernel
---@param state NotebookState
function M.shutdown(state)
  close_input_prompt(state)
  if state.kernel and state.kernel.job_id then
    local job = state.kernel.job_id
    -- Closing stdin ends the bridge's command loop, and on its way out it
    -- kills the kernel's process group. Stopping only the bridge is not
    -- enough: jupyter_client starts the kernel in its own session, and a
    -- kernel stuck holding the GIL never notices its bridge is gone.
    pcall(vim.fn.chanclose, job, "stdin")
    -- A bridge busy in a blocking call (still starting the kernel, say) reads
    -- the EOF late: SIGTERM it then, which it handles the same way.
    vim.defer_fn(function()
      if vim.fn.jobwait({ job }, 0)[1] == -1 then
        pcall(vim.fn.jobstop, job)
      end
    end, 3000)
    state.kernel.job_id = nil
  end
  if state.kernel then
    state.kernel.connected = false
    state.kernel.starting = false
    reset_execution(state)
  end
end

---Check if kernel is connected for a notebook
---@param state NotebookState
---@return boolean
function M.is_connected(state)
  return state.kernel and state.kernel.connected or false
end

---Check if kernel is busy for a notebook
---@param state NotebookState
---@return boolean
function M.is_busy(state)
  return state.kernel and state.kernel.execution_state == "busy" or false
end

---Get kernel state for a notebook
---@param state NotebookState
---@return KernelState|nil
function M.get_state(state)
  return state.kernel
end

---@class KernelInfo
---@field kernelspec string Kernel name from metadata
---@field python_path string|nil Python path for bridge
---@field python_source string Source of python discovery
---@field connected boolean Whether kernel is connected
---@field execution_state string Current state: "idle", "busy", "starting", "not started"
---@field running_kernel string|nil Name of running kernel

---Get kernel info for display (used by commands and keymaps)
---@param state NotebookState
---@return KernelInfo
function M.get_info(state)
  local kernel_state = state.kernel
  local python_path, python_source = discover_python(state.source_path, nil)

  return {
    kernelspec = M.get_kernel_name(state),
    python_path = python_path,
    python_source = python_source,
    connected = kernel_state and kernel_state.connected or false,
    execution_state = kernel_state and kernel_state.execution_state or 'not started',
    running_kernel = kernel_state and kernel_state.connected and kernel_state.kernel_name or nil,
  }
end

---Get statusline component for kernel status
---@param state NotebookState|nil
---@return string status Status string for statusline
---@return string hl_state State for highlight: "disconnected", "busy", "ready"
function M.statusline(state)
  local config = require('ipynb.config').get()
  if not config.kernel.show_status then
    return '', 'disconnected'
  end

  if not state then
    state = require('ipynb.state').get()
  end
  if not state then
    return '', 'disconnected'
  end

  local lang = state.shadow_lang or 'python' ---@diagnostic disable-line: undefined-field
  local icon = require('ipynb.visuals').get_language_icon(lang) or '󰌠'

  if state.kernel and state.kernel.connected then
    if state.kernel.execution_state == 'busy' then
      return icon .. ' BUSY', 'busy'
    else
      return icon .. ' IDLE', 'ready'
    end
  else
    return icon .. ' DISC', 'disconnected'
  end
end

---Get highlight group for statusline state (for lualine color option)
---@param hl_state string|nil State: "disconnected", "busy", "ready". If nil, auto-detects from current buffer.
---@return table color Lualine color table with fg from highlight group
function M.statusline_color(hl_state)
  if not hl_state then
    local _, state = M.statusline()
    hl_state = state
  end
  local hl_map = {
    disconnected = 'DiagnosticError',
    busy = 'DiagnosticWarn',
    ready = 'DiagnosticOk',
  }
  local hl_group = hl_map[hl_state] or 'Comment'

  local hl = vim.api.nvim_get_hl(0, { name = hl_group, link = false })
  if hl.fg then
    return { fg = string.format('#%06x', hl.fg) }
  end

  return {}
end

---Check if statusline component should be shown (for lualine cond)
---@return boolean
function M.statusline_visible()
  local config = require('ipynb.config').get()
  if not config.kernel.show_status then
    return false
  end
  return require('ipynb.state').get() ~= nil
end

---Request code completion from kernel
---@param state NotebookState
---@param code string Code to complete
---@param cursor_pos number Cursor position in code
---@param callback function Callback with completion results
function M.complete(state, code, cursor_pos, callback)
  if not state.kernel or not state.kernel.connected then
    callback(nil)
    return
  end

  state.kernel.callbacks.complete = callback
  send_command(state, {
    action = "complete",
    code = code,
    cursor_pos = cursor_pos,
  })
end

---Start an inspection as soon as the one before it has been answered. At most one waits, the newest:
---the kernel would work through all of them, and each can take long.
---@param state NotebookState
---@param start fun()
local function inspect_in_turn(state, start)
  if state.kernel.inspecting then
    state.kernel.next_inspection = start
  else
    start()
  end
end

---@param state NotebookState
---@param code string
---@param cursor_pos number
---@param callback fun(reply: table)
local function send_inspection(state, code, cursor_pos, callback)
  local request_id = code .. "_" .. tostring(vim.uv.hrtime())
  state.kernel.inspecting = { request_id = request_id, callback = callback }
  send_command(state, {
    action = "inspect",
    code = code,
    cursor_pos = cursor_pos,
    detail_level = 0,
    request_id = request_id,
  })
end

---@param state NotebookState
local function end_inspection(state)
  local start = state.kernel.next_inspection
  drop_inspections(state)
  if start then
    start()
  end
end

---Check if a variable can be inspected: a busy kernel answers later, unless it is busy with an inspection
---@param state NotebookState
---@return boolean
function M.can_inspect(state)
  return not M.is_busy(state) or state.kernel.inspecting ~= nil
end

---Request variable/object inspection from kernel (language-agnostic)
---@param state NotebookState
---@param code string Code/identifier to inspect
---@param cursor_pos number|nil Cursor position (defaults to end of code)
---@param callback function Callback with inspect result. Not called if a newer inspection or an interrupt comes first
function M.inspect(state, code, cursor_pos, callback)
  if not state.kernel or not state.kernel.connected then
    callback({ found = false, data = {}, metadata = {} })
    return
  end

  inspect_in_turn(state, function()
    send_inspection(state, code, cursor_pos or #code, function(reply)
      end_inspection(state)
      callback(reply)
    end)
  end)
end

---Inspect multiple identifiers, one after the other, and collect results
---@param state NotebookState
---@param identifiers string[] List of identifiers to inspect
---@param callback function Callback with results. Not called if a newer inspection or an interrupt comes first
---@param timeout number|nil Time in ms after which no further identifier is inspected (default 5000)
function M.inspect_batch(state, identifiers, callback, timeout)
  if not state.kernel or not state.kernel.connected or #identifiers == 0 then
    callback({})
    return
  end

  inspect_in_turn(state, function()
    local results = {}
    local last_start = vim.uv.now() + (timeout or 5000)
    local function inspect_next(i)
      local ident = identifiers[i]
      send_inspection(state, ident, #ident, function(reply)
        results[ident] = {
          found = reply.found,
          sections = reply.sections or {},
          data = reply.data or {},
          metadata = reply.metadata or {},
          busy = reply.busy,
          error = reply.error,
        }
        if i < #identifiers and not reply.busy and not reply.error and vim.uv.now() < last_start then
          inspect_next(i + 1)
        else
          end_inspection(state)
          callback(results)
        end
      end)
    end
    inspect_next(1)
  end)
end

---Ping the kernel bridge to check responsiveness
---@param state NotebookState
---@param callback function Callback on pong
function M.ping(state, callback)
  if not state.kernel or not state.kernel.job_id then
    callback(false)
    return
  end

  state.kernel.callbacks.ping = function()
    callback(true)
  end

  vim.defer_fn(function()
    if state.kernel and state.kernel.callbacks.ping then
      state.kernel.callbacks.ping = nil
      callback(false)
    end
  end, 2000)

  send_command(state, { action = "ping" })
end

---List available Jupyter kernels
---@param notebook_path string|nil Path to notebook (for Python discovery)
---@param callback fun(kernels: table[]|nil, error: string|nil) Called with results
function M.list_kernels(notebook_path, callback)
  local python, source = discover_python(notebook_path, nil)
  if not python then
    callback(nil, 'Python not found in PATH or venv')
    return
  end

  local cmd = { python, '-m', 'jupyter', 'kernelspec', 'list', '--json' }

  vim.system(
    cmd,
    { text = true },
    function(result)
      vim.schedule(function()
        if result.code ~= 0 then
          local stderr = result.stderr or ''
          -- Trim and get first line of stderr for cleaner message
          stderr = stderr:gsub('^%s+', ''):gsub('%s+$', '')
          local first_line = stderr:match('^[^\n]*') or ''
          callback(nil, string.format(
            'jupyter command failed (python: %s [%s], exit: %d): %s',
            python, source, result.code, first_line
          ))
          return
        end

        local ok, data = pcall(vim.json.decode, result.stdout)
        if not ok or not data.kernelspecs then
          callback(nil, string.format(
            'Failed to parse kernel list (python: %s [%s])',
            python, source
          ))
          return
        end

        local kernels = {}
        for name, spec in pairs(data.kernelspecs) do
          table.insert(kernels, {
            name = name,
            display_name = spec.spec and spec.spec.display_name or name,
            language = spec.spec and spec.spec.language or nil,
          })
        end

        table.sort(kernels, function(a, b) return a.name < b.name end)
        callback(kernels, nil)
      end)
    end
  )
end

return M

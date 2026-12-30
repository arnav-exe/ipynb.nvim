-- ipynb/input.lua - Kernel stdin input UI

local M = {}

-- A prompt takes the focus only after this long without a key press.
local PAUSE_MS = 400
local CHECK_MS = 50

-- When a prompt was last answered, in vim.uv.now() time.
local answered_at = -PAUSE_MS

local function leave_insert_mode()
  local mode = vim.api.nvim_get_mode().mode
  local head = mode:sub(1, 1)
  if head == "i" or head == "R" then
    pcall(vim.cmd, "stopinsert")
  end
end

---@param prompt string|nil
---@return string
local function normalize_prompt(prompt)
  local p = prompt or "Input: "
  p = p:gsub("\r", "")
  p = p:gsub("\n", " ")
  if p == "" then
    p = "Input: "
  end
  return p
end

---What the user has to do before a prompt can take the focus, or nil if it can now.
---@return string|nil
local function blocked_by()
  local mode = vim.api.nvim_get_mode().mode
  -- getcmdtype() is "@" for input() and "-" for inputsecret().
  if vim.w.ipynb_input_prompt or vim.fn.getcmdtype():find("[@-]") then
    return "answer this prompt first"
  elseif vim.fn.reg_recording() ~= "" then
    -- The answer, even a password, would be recorded in the register.
    return "stop recording to answer"
  elseif vim.fn.getcmdwintype() ~= "" then
    return "close the command-line window to answer"
  elseif mode ~= "n" and mode ~= "nt" then
    return "go to Normal mode to answer"
  end
end

---Keep a line on screen saying that a cell is waiting. A message would be gone
---with the next key typed in Insert mode.
---@param todo string See blocked_by()
---@return integer win
local function open_notice(todo)
  local text = " A cell is waiting for input(): " .. todo .. " "
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { text })
  local win = vim.api.nvim_open_win(buf, false, {
    relative = "editor",
    anchor = "NE",
    row = 0,
    col = vim.o.columns,
    width = #text,
    height = 1,
    style = "minimal",
    focusable = false,
    noautocmd = true,
    zindex = 150,
  })
  vim.wo[win].winhighlight = "NormalFloat:WarningMsg"
  return win
end

---Call open() once the user is in Normal mode and has stopped typing, so that
---the prompt does not catch keys meant for something else.
---@param state NotebookState
---@param prompt_state table The request, dropped when it is no longer state._input_state
---@param open fun()
local function open_when_free(state, prompt_state, open)
  -- Someone answering several prompts in a row may already be typing the next answer.
  local quiet_ms = vim.uv.now() - answered_at < PAUSE_MS and PAUSE_MS or 0
  local notice, shown
  local ns = vim.on_key(function()
    quiet_ms = 0
  end, vim.api.nvim_create_namespace(""))

  local function check()
    local waiting = state._input_state == prompt_state
    local todo = waiting and blocked_by() or nil
    -- Floats belong to one tabpage, so the notice has to follow the user.
    local show = todo and todo .. vim.api.nvim_get_current_tabpage()
    if show ~= shown then
      shown = show
      if notice then
        pcall(vim.api.nvim_win_close, notice, true)
      end
      notice = todo and open_notice(todo)
      vim.cmd("redraw")
    end

    if waiting and (todo or quiet_ms < PAUSE_MS) then
      quiet_ms = quiet_ms + CHECK_MS
      vim.defer_fn(check, CHECK_MS)
      return
    end
    vim.on_key(nil, ns)
    if waiting then
      open()
    end
  end
  check()
end

---@param state NotebookState
local function close_state_prompt(state)
  if not state or not state._input_state then
    return
  end

  local prompt_state = state._input_state
  state._input_state = nil

  if prompt_state.in_cmdline then
    vim.api.nvim_input("<C-c>")
  end

  -- The user may have left the prompt open and be typing somewhere else.
  local focused = prompt_state.win == vim.api.nvim_get_current_win()
  if focused then
    leave_insert_mode()
  end

  if prompt_state.win and vim.api.nvim_win_is_valid(prompt_state.win) then
    pcall(vim.api.nvim_win_close, prompt_state.win, true)
  end
  if prompt_state.buf and vim.api.nvim_buf_is_valid(prompt_state.buf) then
    pcall(vim.api.nvim_buf_delete, prompt_state.buf, { force = true })
  end

  if focused and prompt_state.parent_win and vim.api.nvim_win_is_valid(prompt_state.parent_win) then
    pcall(vim.api.nvim_set_current_win, prompt_state.parent_win)
  end
end

---Close the currently active kernel input prompt, if any.
---@param state NotebookState
function M.close(state)
  close_state_prompt(state)
end

---Open the prompt of a waiting request.
---@param state NotebookState
---@param prompt_state table
---@param request table
---@param on_submit fun(value: string)
---@param on_cancel fun()|nil
local function open_prompt(state, prompt_state, request, on_submit, on_cancel)
  local prompt = normalize_prompt(request and request.prompt or nil)
  local is_password = request and request.password == true

  if is_password then
    prompt_state.in_cmdline = true
    -- A cancelled prompt returns cancelreturn, by default the same "" as an empty password.
    local ok, value = pcall(vim.fn.inputsecret, { prompt = prompt, cancelreturn = vim.NIL })
    if state._input_state ~= prompt_state then
      return -- closed meanwhile, so nobody waits for this answer
    end
    state._input_state = nil
    if ok and value ~= vim.NIL then
      answered_at = vim.uv.now()
      on_submit(value or "")
    else
      if on_cancel then
        on_cancel()
      end
    end
    return
  end

  local parent_win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_create_buf(false, true)

  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "" })

  local min_width = 24
  local max_width = math.max(min_width, math.floor(vim.o.columns * 0.65))
  local prompt_width = vim.fn.strdisplaywidth(prompt)
  local width = math.max(min_width, math.min(max_width, prompt_width + 8))
  local row = math.max(0, math.floor((vim.o.lines - 1) / 2) - 1)
  local col = math.max(0, math.floor((vim.o.columns - width) / 2))

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = row,
    col = col,
    width = width,
    height = 1,
    style = "minimal",
    border = "rounded",
    title = " " .. prompt .. " ",
    title_pos = "left",
    zindex = 45,
  })

  vim.w[win].ipynb_input_prompt = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].wrap = false
  vim.wo[win].cursorline = false

  prompt_state.buf = buf
  prompt_state.win = win
  prompt_state.parent_win = parent_win

  local done = false

  local function finish_cancel()
    if done then
      return
    end
    done = true
    close_state_prompt(state)
    if on_cancel then
      on_cancel()
    end
  end

  local function finish_submit()
    if done then
      return
    end
    done = true
    local line = ""
    if vim.api.nvim_buf_is_valid(buf) then
      line = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ""
    end
    close_state_prompt(state)
    answered_at = vim.uv.now()
    on_submit(line)
  end

  local group = vim.api.nvim_create_augroup("IpynbInput_" .. tostring(buf), { clear = true })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    callback = function(ev)
      -- close_state_prompt() closes the window too, and that is not a cancel.
      if tonumber(ev.match) == win and state._input_state == prompt_state then
        finish_cancel()
      end
    end,
  })

  local opts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set({ "n", "i" }, "<CR>", finish_submit, opts)
  vim.keymap.set({ "n", "i" }, "<C-c>", finish_cancel, opts)
  vim.keymap.set({ "n", "i" }, "<Esc>", finish_cancel, opts)
  vim.keymap.set("n", "q", finish_cancel, opts)

  vim.cmd("startinsert")
end

---Ask the user for kernel stdin input, without interrupting what they are typing.
---@param state NotebookState
---@param request table { request_id: string, prompt: string|nil, password: boolean|nil }
---@param on_submit fun(value: string)
---@param on_cancel fun()|nil
function M.request(state, request, on_submit, on_cancel)
  close_state_prompt(state)

  local prompt_state = { request_id = request and request.request_id or nil }
  state._input_state = prompt_state
  open_when_free(state, prompt_state, function()
    open_prompt(state, prompt_state, request, on_submit, on_cancel)
  end)
end

return M

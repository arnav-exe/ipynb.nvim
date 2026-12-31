-- ipynb/input.lua - Kernel stdin input UI

local M = {}

-- A user who is typing something else has to stop for this long before a prompt takes the focus.
local PAUSE_MS = 400
local CHECK_MS = 50

-- Number of keys pressed so far, to know whether the user has done anything since running a cell.
local keys = 0
vim.on_key(function()
  keys = keys + 1
end, vim.api.nvim_create_namespace("ipynb_input"))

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

---Remember that the user has just run a cell or answered it. Until the next key,
---nobody is typing, and what comes next may well be the answer to a prompt.
---@param state NotebookState
function M.expect_prompt(state)
  state._keys_before_prompt = keys
end

---What the user has to do before a prompt can take the focus, or nil if it can now.
---@param expected boolean Whether no key was pressed since the cell was run or answered
---@return string|nil
local function blocked_by(expected)
  local mode = vim.api.nvim_get_mode().mode
  -- getcmdtype() is "@" for input() and "-" for inputsecret().
  if vim.w.ipynb_input_prompt or vim.fn.getcmdtype():find("[@-]") then
    return "answer this prompt first"
  elseif vim.fn.getcmdwintype() ~= "" then
    return "close the command-line window to answer"
  elseif mode ~= "n" and mode ~= "nt" and not (expected and mode:sub(1, 1) == "i") then
    return "pause in Normal mode to answer"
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

---Call open() at once if the user is not doing anything else, and otherwise when
---they are in Normal mode and have stopped typing, so that the prompt does not
---catch keys meant for something else.
---@param state NotebookState
---@param prompt_state table The request, dropped when it is no longer state._input_state
---@param is_password boolean
---@param open fun()
local function open_when_free(state, prompt_state, is_password, open)
  local seen = keys
  local expected = state._keys_before_prompt == keys
  -- A password typed too early must not run as commands, which soon open a cell and
  -- write the rest into it. So in Normal mode its prompt does not wait for a pause.
  local quiet_ms = (expected or is_password) and PAUSE_MS or 0
  local notice, shown

  local function check()
    if keys ~= seen then
      seen, expected, quiet_ms = keys, false, 0
    end
    local waiting = state._input_state == prompt_state
    local todo
    if waiting then
      todo = blocked_by(expected) or quiet_ms < PAUSE_MS and "pause in Normal mode to answer" or nil
    end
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

    if todo then
      quiet_ms = quiet_ms + CHECK_MS
      vim.defer_fn(check, CHECK_MS)
    elseif waiting then
      open()
    end
  end
  check()
end

---After an answer, leave the next keys in Neovim's input buffer for a moment,
---until the cell asks again or ends. Then an answer typed ahead gets its prompt.
---@param state NotebookState
local function hold_keys(state)
  M.expect_prompt(state)
  state._input_held = true
  vim.cmd("redraw")
  vim.wait(PAUSE_MS, function()
    return state._input_state ~= nil or not state.kernel or state.kernel.execution_state ~= "busy"
  end, 5)
  state._input_held = nil
  if state._input_state then
    state._input_state.start()
  end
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
  local has_parent = prompt_state.parent_win and vim.api.nvim_win_is_valid(prompt_state.parent_win)
  if focused and not (has_parent and prompt_state.from_insert) then
    leave_insert_mode()
  end

  if prompt_state.win and vim.api.nvim_win_is_valid(prompt_state.win) then
    pcall(require("ipynb.util").close_float, prompt_state.win, prompt_state.parent_win)
  end
  if prompt_state.buf and vim.api.nvim_buf_is_valid(prompt_state.buf) then
    pcall(vim.api.nvim_buf_delete, prompt_state.buf, { force = true })
  end

  if focused and has_parent then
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
    -- A recording would keep the password in its register, and Neovim on disk.
    local was_recording = vim.fn.reg_recording() ~= ""
    if was_recording then
      vim.cmd("normal! q")
    end
    -- A cancelled prompt returns cancelreturn, by default the same "" as an empty password.
    local ok, value = pcall(vim.fn.inputsecret, { prompt = prompt, cancelreturn = vim.NIL })
    if was_recording then
      vim.notify("Recording stopped, to keep the password out of the register", vim.log.levels.WARN)
    end
    if state._input_state ~= prompt_state then
      return -- closed meanwhile, so nobody waits for this answer
    end
    state._input_state = nil
    if ok and value ~= vim.NIL then
      on_submit(value or "")
      hold_keys(state)
    else
      if on_cancel then
        on_cancel()
      end
    end
    return
  end

  local parent_win = vim.api.nvim_get_current_win()
  prompt_state.from_insert = vim.api.nvim_get_mode().mode:sub(1, 1) == "i"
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
  vim.wo[win][0].number = false
  vim.wo[win][0].relativenumber = false
  vim.wo[win][0].signcolumn = "no"
  vim.wo[win][0].wrap = false
  vim.wo[win][0].cursorline = false

  prompt_state.buf = buf
  prompt_state.win = win
  prompt_state.parent_win = parent_win

  local done = false

  ---The program gets one line. A paste can have more: they become one, with a space for each line
  ---break, but not for those at the end, because a copied line often has one.
  ---@return string
  local function one_line()
    local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    return (text:gsub("\n+$", ""):gsub("\n", " "))
  end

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
      line = one_line()
    end
    close_state_prompt(state)
    on_submit(line)
    vim.schedule(function() -- when Insert mode has ended
      hold_keys(state)
    end)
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

  -- The prompt is one row high, so show the line that will be sent.
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = group,
    buffer = buf,
    callback = function()
      if vim.api.nvim_buf_line_count(buf) > 1 then
        local cursor = vim.api.nvim_win_get_cursor(win)
        local col = vim.api.nvim_buf_get_offset(buf, cursor[1] - 1) + cursor[2]
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { one_line() })
        vim.api.nvim_win_set_cursor(win, { 1, col })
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
---@param request table { request_id: string, cell_id: string|nil, run: number|nil, prompt: string|nil, password: boolean|nil }
---@param on_submit fun(value: string)
---@param on_cancel fun()|nil
function M.request(state, request, on_submit, on_cancel)
  close_state_prompt(state)

  request = request or {}
  local prompt_state = { request_id = request.request_id, cell_id = request.cell_id, run = request.run }
  function prompt_state.start()
    open_when_free(state, prompt_state, request and request.password == true, function()
      open_prompt(state, prompt_state, request, on_submit, on_cancel)
    end)
  end
  state._input_state = prompt_state
  if not state._input_held then
    prompt_state.start()
  end
end

return M

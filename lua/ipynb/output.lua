-- ipynb/output.lua - Cell output rendering
-- Renders output as virtual lines (virt_lines extmarks)

local M = {}

local output_ns = vim.api.nvim_create_namespace('notebook_outputs')

---Convert Jupyter text to string (handles both string and array formats)
---@param text string|table|nil
---@return string
local function to_string(text)
  if type(text) == 'table' then
    return table.concat(text, '')
  end
  return text or ''
end

---Drop the escape sequence at the start of a text, such as a color, a cursor movement or a link.
---It can be incomplete, because the rest of it is still to come.
---@param text string What follows an escape character, up to the next one
---@return string
local function after_escape(text)
  return text:match('^%[[0-?]*[ -/]*[@-~]?(.*)')
    or text:match('^[%]PX^_][^%c]*\a?(.*)') -- ends with a BEL, or with an escape sequence of its own
    or text:match('^[ -/]*[0-~]?(.*)')
end

---Remove colors and other escape sequences, which only a terminal understands
---@param text string
---@return string
local function remove_escapes(text)
  if not text:find('\27', 1, true) then return text end
  return (text:gsub('\27([^\27]*)', after_escape))
end

---Find the last character that does not belong to an escape sequence
---@param text string
---@return number offset Offset of the end of that character, in bytes, or 0
local function last_character(text)
  local escape = text:find('\27', 1, true)
  if not escape then return #text end
  local offset = escape - 1
  for sequence, next_escape in text:gmatch('\27([^\27]*)()') do
    if after_escape(sequence) ~= '' then offset = next_escape - 1 end
  end
  return offset
end

---Apply terminal-style stream controls to text.
---They only affect the last line, so the rest of the text is not looked at: a cell
---can print thousands of times, and each time must not cost more than the one before.
---Text is overwritten one Unicode codepoint at a time, so progress bars using block
---characters do not leave parts of a character behind. Escape sequences have no width.
---They are dropped along with the text they were for, or a colored progress bar would
---collect those of all its earlier states.
---@param text string Existing normalized text
---@param line_start number Offset of the last line in text, in bytes
---@param cursor number Current cursor offset in the last line, in bytes
---@param new_text string Incoming stream text
---@return string text Normalized text
---@return number line_start Updated offset of the last line
---@return number cursor Updated cursor offset
local function process_stream_text(text, line_start, cursor, new_text)
  local parts = { text:sub(1, line_start) }
  local line = text:sub(line_start + 1)

  -- A NUL does nothing, as in a terminal
  for plain, control in new_text:gmatch('([^%z\b\n\r]*)([%z\b\n\r]?)') do
    local rest = line:sub(cursor + 1)
    if rest ~= '' and plain ~= '' then
      -- An escape sequence may have started in an earlier message
      local started = line:sub(1, cursor):match('\27[^\27]*$') or ''
      local width = vim.fn.strchars(remove_escapes(started .. plain)) - vim.fn.strchars(remove_escapes(started))
      if width > 0 then
        rest = remove_escapes(rest)
        local overwritten = vim.fn.byteidxcomp(rest, width)
        rest = overwritten < 0 and '' or rest:sub(overwritten + 1)
      end
    end
    line = line:sub(1, cursor) .. plain .. rest
    cursor = cursor + #plain

    if control == '\b' then -- remove the character before the cursor
      local stop = last_character(line:sub(1, cursor))
      if stop > 0 then
        local before = line:sub(1, stop + vim.str_utf_start(line, stop) - 1)
        local after = line:sub(stop + 1, cursor)
        -- If its color was reset after it, the color goes too
        if after:find('\27%[0?m') then before = before:sub(1, last_character(before)) end
        line = before .. after .. line:sub(cursor + 1)
        cursor = #before + #after
      end
    elseif control == '\r' then -- return to the beginning of the current line
      cursor = 0
    elseif control == '\n' then -- finish the current logical line
      table.insert(parts, line .. '\n')
      line_start = line_start + #line + 1
      line, cursor = '', 0
    end
  end

  table.insert(parts, line)
  return table.concat(parts), line_start, cursor
end

---Append an output to a cell, coalescing adjacent streams of the same kind.
---Carriage returns update the current logical line, matching Jupyter frontend
---behavior for progress bars and other terminal-style stream output.
---@param cell Cell
---@param output Output
function M.append_output(cell, output)
  cell.outputs = cell.outputs or {}
  cell.outputs_unsaved = true

  if output.output_type ~= 'stream' then
    table.insert(cell.outputs, output)
    cell._stream_state = nil
    return
  end

  local previous = cell.outputs[#cell.outputs]
  local can_coalesce = previous
    and previous.output_type == 'stream'
    and previous.name == output.name

  local text, line_start, cursor = '', 0, 0
  if can_coalesce then
    local stream_state = cell._stream_state
    text = to_string(previous.text)
    if stream_state and stream_state.text == text then
      line_start, cursor = stream_state.line_start, stream_state.cursor
    else
      -- Recover sensibly for pre-existing output or transient state loss.
      text, line_start, cursor = process_stream_text('', 0, 0, text)
    end
  else
    previous = output
    table.insert(cell.outputs, output)
  end

  text, line_start, cursor = process_stream_text(text, line_start, cursor, to_string(output.text))
  previous.text = text
  cell._stream_state = { text = text, line_start = line_start, cursor = cursor }
end

---Split output text into rows, without escape sequences (handles string or table)
---@param text string|table
---@return string[]
local function to_rows(text)
  text = remove_escapes(to_string(text))

  -- Remove single trailing newline (output formatting), but preserve intentional blank lines
  if text:sub(-1) == '\n' then
    text = text:sub(1, -2)
  end

  return vim.split(text, '\n', { plain = true })
end

---Helper to add text/plain data as virtual lines (handles string or table)
---@param lines table[] Virtual lines array to append to
---@param text_plain string|table The text/plain data
---@param prefix string|nil Optional prefix for first line (e.g., "Out: "), other lines are indented to match
---@param hl string|nil Highlight group
local function add_text_plain_lines(lines, text_plain, prefix, hl)
  prefix = prefix or ''
  for _, line in ipairs(to_rows(text_plain)) do
    table.insert(lines, { { prefix .. line, hl } })
    prefix = (' '):rep(#prefix)
  end
end

---Render a single output item as virtual line specs
---@param output table Output object
---@return table[] Virtual line specs
function M.render_output(output)
  local lines = {}
  local images_mod = require('ipynb.images')

  if output.output_type == 'stream' then
    add_text_plain_lines(lines, output.text, nil, 'IpynbOutput')
  elseif output.output_type == 'execute_result' then
    -- Check if this has image data
    local has_image = images_mod.get_image_data(output)

    if has_image then
      -- Image will be rendered by snacks.nvim if available, skip text here to avoid extmark conflict
      if not images_mod.is_available() then
        table.insert(lines, { { '[Image output - install snacks.nvim to view]', 'Comment' } })
      end
    else
      if output.data and output.data['text/plain'] then
        add_text_plain_lines(lines, output.data['text/plain'], 'Out: ', 'IpynbOutput')
      else
        add_text_plain_lines(lines, vim.inspect(output.data), 'Out: ', 'IpynbOutput')
      end
    end
  elseif output.output_type == 'error' then
    local msg = (output.ename or 'Error') .. ': ' .. (output.evalue or 'Unknown error')
    add_text_plain_lines(lines, msg, nil, 'IpynbOutputError')
    -- Include traceback if available
    if output.traceback and #output.traceback > 0 then
      add_text_plain_lines(lines, table.concat(output.traceback, '\n'), nil, 'IpynbOutputError')
    end
  elseif output.output_type == 'display_data' then
    -- Check if this has image data
    local has_image = images_mod.get_image_data(output)

    if has_image then
      -- Image will be rendered inline if snacks.nvim available
      if images_mod.is_available() then
        -- Show text/plain as caption above image (split by newlines)
        if output.data and output.data['text/plain'] then
          add_text_plain_lines(lines, output.data['text/plain'], nil, 'IpynbOutput')
        end
      else
        table.insert(lines, { { '[Image output - install snacks.nvim to view]', 'Comment' } })
      end
    else
      if output.data and output.data['text/plain'] then
        add_text_plain_lines(lines, output.data['text/plain'], nil, 'IpynbOutput')
      else
        table.insert(lines, { { '[Display]', 'IpynbOutput' } })
      end
    end
  end

  return lines
end

---Build plain text lines from cell outputs (for float buffer)
---@param cell table Cell with outputs
---@return string[] lines Plain text lines
function M.build_output_text(cell)
  local lines = {}
  local images_mod = require('ipynb.images')

  if not cell.outputs or #cell.outputs == 0 then
    return lines
  end

  for _, output in ipairs(cell.outputs) do
    if output.output_type == 'stream' then
      vim.list_extend(lines, to_rows(output.text))
    elseif output.output_type == 'execute_result' then
      local has_image = images_mod.get_image_data(output)
      if has_image and not images_mod.is_available() then
        table.insert(lines, '[Image output - install snacks.nvim to view]')
      else
        local text = output.data and output.data['text/plain']
        vim.list_extend(lines, to_rows(text or vim.inspect(output.data)))
      end
    elseif output.output_type == 'error' then
      local ename = output.ename or 'Error'
      local evalue = output.evalue or 'Unknown error'
      vim.list_extend(lines, to_rows(ename .. ': ' .. evalue))
      if output.traceback and #output.traceback > 0 then
        vim.list_extend(lines, to_rows(table.concat(output.traceback, '\n')))
      end
    elseif output.output_type == 'display_data' then
      local has_image = images_mod.get_image_data(output)
      if has_image and not images_mod.is_available() then
        table.insert(lines, '[Image output - install snacks.nvim to view]')
      elseif output.data and output.data['text/plain'] then
        vim.list_extend(lines, to_rows(output.data['text/plain']))
      else
        table.insert(lines, '[Display]')
      end
    end
  end

  return lines
end

---Draw a cell's outputs, replacing what was drawn before (see M.render_outputs)
---@param state NotebookState
---@param cell_idx number
local function draw_outputs(state, cell_idx)
  if not vim.api.nvim_buf_is_loaded(state.facade_buf) then return end
  local cell = state.cells[cell_idx]
  if not cell.outputs or #cell.outputs == 0 then
    return
  end

  local cells_mod = require('ipynb.cells')
  local images_mod = require('ipynb.images')
  local _, end_line = cells_mod.get_cell_range(state, cell_idx)

  -- Clear old extmark for this cell
  if cell.output_extmark then
    pcall(vim.api.nvim_buf_del_extmark, state.facade_buf, output_ns, cell.output_extmark)
    cell.output_extmark = nil
  end

  -- Clear existing images
  if cell.id then
    images_mod.clear_images(state, cell.id)
  end

  -- Build all virt_lines in order with true interleaving
  local virt_lines = {}
  local image_index = 0

  -- Output separator
  table.insert(virt_lines, { { '┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄', 'IpynbBorder' } })

  for _, output in ipairs(cell.outputs) do
    local has_image = images_mod.get_image_data(output)

    if has_image and images_mod.supports_placeholders() then
      -- Get image placeholder lines for true interleaving
      image_index = image_index + 1
      local img_lines, _ = images_mod.get_image_virt_lines(state, cell, output, image_index)
      if img_lines then
        for _, line in ipairs(img_lines) do
          table.insert(virt_lines, line)
        end
      else
        -- Fallback if image loading failed
        table.insert(virt_lines, { { '[Image failed to load]', 'Comment' } })
      end
    elseif has_image and images_mod.is_available() then
      -- Terminal doesn't support placeholders, show placeholder text
      table.insert(virt_lines, { { '[Image - placeholders not supported]', 'Comment' } })
    else
      -- Add text lines to virt_lines array
      local rendered = M.render_output(output)
      for _, line in ipairs(rendered) do
        table.insert(virt_lines, line)
      end
    end
  end

  -- Create single extmark with all virt_lines (text + images interleaved)
  -- Order is guaranteed by array order
  if #virt_lines > 0 then
    cell.output_extmark = vim.api.nvim_buf_set_extmark(state.facade_buf, output_ns, end_line, 0, {
      virt_lines = virt_lines,
      undo_restore = false,
      strict = false,
    })
    require('ipynb.edit').refresh_after_output(state, cell_idx)
  end
end

---Render outputs for a cell as virtual lines with true text/image interleaving
---All outputs (text and images) are combined into a single extmark's virt_lines
---This guarantees correct ordering: text1 → img1 → text2 → img2 → etc.
---@param state NotebookState
---@param cell_idx number
---@param skip_image_render boolean|nil Unused, kept for API compatibility
function M.render_outputs(state, cell_idx, skip_image_render)
  local cell = state.cells[cell_idx]
  -- Detecting the terminal and loading an image run the event loop, where more output of
  -- this cell can arrive. The call that is waiting there goes on to draw that as well.
  if cell._rendering then return end
  cell._rendering = true
  local ok, err = pcall(draw_outputs, state, cell_idx)
  cell._rendering = nil
  if not ok then error(err, 0) end
end

-- Shortest time between two drawings of a cell that keeps printing
local DRAW_INTERVAL_MS = 50

---Draw a cell's outputs after new output arrived. Drawing takes longer the more the cell has
---printed, so output that follows within a moment is drawn together when that moment is over.
---@param state NotebookState
---@param cell_id string
function M.render_new_output(state, cell_id)
  -- Closed in the meantime. Its buffer can belong to the same notebook, opened again.
  if require('ipynb.state').get(state.facade_buf) ~= state then return end

  state.output_draws = state.output_draws or {}
  local draws = state.output_draws
  if draws[cell_id] then
    draws[cell_id] = 'waiting'
    return
  end

  draws[cell_id] = 'drawn'
  local cpu_time = os.clock()
  local ok, err = pcall(function()
    for idx, cell in ipairs(state.cells) do
      if cell.id == cell_id then
        M.render_outputs(state, idx)
      end
    end
  end)
  cpu_time = (os.clock() - cpu_time) * 1000
  vim.defer_fn(function()
    local waiting = draws[cell_id] == 'waiting'
    draws[cell_id] = nil
    if waiting then
      M.render_new_output(state, cell_id)
    end
  end, math.max(DRAW_INTERVAL_MS, 4 * cpu_time)) -- a long output leaves most of the time for other work
  if not ok then error(err, 0) end
end

---Clear outputs for a cell
---@param state NotebookState
---@param cell_idx number
function M.clear_outputs(state, cell_idx)
  local cell = state.cells[cell_idx]
  if not cell then
    return
  end

  local images_mod = require('ipynb.images')

  -- Clear images first (using cell.id)
  if cell.id then
    images_mod.clear_images(state, cell.id)
  end

  -- Clear output extmark
  if cell.output_extmark then
    pcall(vim.api.nvim_buf_del_extmark, state.facade_buf, output_ns, cell.output_extmark)
    cell.output_extmark = nil
    -- Neovim leaves the old rows on screen if they ran past the window's last line.
    -- Redrawing the cell's borders repaints them.
    require('ipynb.visuals').render_all(state, { cell_idx })
    require('ipynb.edit').refresh_after_output(state, cell_idx)
  end

  if cell.outputs and #cell.outputs > 0 then
    cell.outputs_unsaved = true
    require('ipynb.state').mark_if_unsaved(state)
  end
  cell.outputs = {}
  cell._stream_state = nil
end

---Clear all outputs
---@param state NotebookState
function M.clear_all_outputs(state)
  local images_mod = require('ipynb.images')

  -- Clear all images first
  images_mod.clear_all_images(state)

  for i, _ in ipairs(state.cells) do
    M.clear_outputs(state, i)
  end
end

---Render all cell outputs
---@param state NotebookState
function M.render_all(state)
  vim.api.nvim_buf_clear_namespace(state.facade_buf, output_ns, 0, -1)
  -- Ids start again from 1 now, so an id from before can name another cell's new mark
  for _, cell in ipairs(state.cells) do
    cell.output_extmark = nil
  end
  -- Render each cell's outputs fully (including images) before moving to next cell
  -- This maintains correct text/image interleaving within each cell
  for i, cell in ipairs(state.cells) do
    if cell.type == 'code' and cell.outputs and #cell.outputs > 0 then
      M.render_outputs(state, i, false)  -- render images synchronously
    end
  end
end

---Fit the figures to the notebook's windows, after those have changed
---@param state NotebookState
function M.refit_images(state)
  if vim.fn.bufwinid(state.facade_buf) == -1 then return end -- not on screen
  for cell_idx, cell in ipairs(state.cells) do
    local resized = cell.output_extmark and require('ipynb.images').refit_images(state, cell.id) or {}
    local row, col, details
    if next(resized) then
      row, col, details = unpack(vim.api.nvim_buf_get_extmark_by_id(
        state.facade_buf, output_ns, cell.output_extmark, { details = true }))
    end
    if row then
      local virt_lines = {}
      for _, chunks in ipairs(details.virt_lines) do
        local group = chunks[1] and chunks[1][2]
        if resized[group] then
          -- The new rows go where the first old one was
          vim.list_extend(virt_lines, resized[group])
          resized[group] = {}
        else
          table.insert(virt_lines, chunks)
        end
      end
      vim.api.nvim_buf_set_extmark(state.facade_buf, output_ns, row, col, {
        id = cell.output_extmark,
        virt_lines = virt_lines,
        undo_restore = false,
        strict = false,
      })
      require('ipynb.edit').refresh_after_output(state, cell_idx)
    end
  end
end

---Get the rows a cell's outputs render as in the notebook, without the
---separator above them. Image rows hold placeholders for placements that
---already exist, so they show the same images wherever they are drawn.
---@param state NotebookState
---@param cell table Cell object
---@return table[] rows Each a list of { text, hl_group } chunks
local function get_output_rows(state, cell)
  if not cell.output_extmark then
    return {}
  end
  local ok, mark = pcall(vim.api.nvim_buf_get_extmark_by_id, state.facade_buf, output_ns, cell.output_extmark, {
    details = true,
  })
  local rows = ok and mark[3] and mark[3].virt_lines or {}
  local first = rows[1] and rows[1][1]
  if first and first[2] == 'IpynbBorder' then
    rows = vim.list_slice(rows, 2)
  end
  return rows
end

---Write output rows into a buffer, one line per row, keeping their highlights
---@param buf number
---@param rows table[] Rows from get_output_rows
---@return boolean has_images Whether any row is an image placeholder
local function set_rows(buf, rows)
  local lines, marks = { '' }, {}
  local has_images = false
  for row, chunks in ipairs(rows) do
    if row > 1 then lines[#lines + 1] = '' end
    for _, chunk in ipairs(chunks) do
      local groups = type(chunk[2]) == 'table' and chunk[2] or { chunk[2] }
      for index, text in ipairs(vim.split(chunk[1], '\n', { plain = true })) do
        if index > 1 then lines[#lines + 1] = '' end
        local col = #lines[#lines]
        lines[#lines] = lines[#lines] .. text
        for _, group in ipairs(groups) do
          marks[#marks + 1] = { #lines - 1, col, col + #text, group }
          if group:match('^IpynbImage') then has_images = true end
        end
      end
    end
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  for _, mark in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(buf, output_ns, mark[1], mark[2], { end_col = mark[3], hl_group = mark[4] })
  end
  return has_images
end

---Open cell output in a floating buffer for copying/inspection
---@param state NotebookState
---@param cell_idx number|nil Cell index (nil = current cell)
function M.open_output_float(state, cell_idx)
  local cells_mod = require('ipynb.cells')

  -- Get current cell if not specified
  if not cell_idx then
    cell_idx = cells_mod.get_current_cell(state)
  end

  if not cell_idx then
    vim.notify('No cell at cursor', vim.log.levels.WARN)
    return
  end

  local cell = state.cells[cell_idx]
  if not cell then
    vim.notify('Cell not found', vim.log.levels.WARN)
    return
  end

  if not cell.outputs or #cell.outputs == 0 then
    vim.notify('No output for this cell', vim.log.levels.INFO)
    return
  end

  if state.output_draws and state.output_draws[cell.id] == 'waiting' then
    M.render_outputs(state, cell_idx)
  end

  -- Plain text output, for yanking
  local lines = M.build_output_text(cell)

  -- The float shows the rendered rows (text and images) as real lines, so
  -- the cursor can step through output taller than a window: as virtual
  -- lines in the notebook, Neovim skips such output whole when scrolling.
  local rows = get_output_rows(state, cell)
  if #rows == 0 and #lines == 0 then
    vim.notify('No text output for this cell', vim.log.levels.INFO)
    return
  end

  -- Create buffer for output
  local buf = vim.api.nvim_create_buf(false, true)
  local has_images = false
  if #rows > 0 then
    has_images = set_rows(buf, rows)
  else
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  end
  local shown = vim.api.nvim_buf_get_lines(buf, 0, -1, false)

  -- Buffer settings
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = 'notebook_output'

  -- Calculate float dimensions
  local width = math.min(100, math.floor(vim.o.columns * 0.8))
  -- Images are sized to the notebook window, so give them most of the screen
  local height = math.min(#shown + 2, math.floor(vim.o.lines * (has_images and 0.9 or 0.7)))

  -- Find max line width for better sizing
  local max_line_width = 0
  for _, line in ipairs(shown) do
    max_line_width = math.max(max_line_width, vim.fn.strdisplaywidth(line))
  end
  width = math.min(math.max(width, max_line_width + 4), vim.o.columns - 4)

  -- Center the float
  local row = math.floor((vim.o.lines - height) / 2)
  local col = math.floor((vim.o.columns - width) / 2)

  -- Open float window
  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    row = row,
    col = col,
    width = width,
    height = height,
    style = 'minimal',
    border = 'rounded',
    title = ' Cell Output [' .. cell_idx .. '] ',
    title_pos = 'center',
  })

  -- Window settings
  -- A wrapped placeholder row would split its image across two rows
  vim.wo[win].wrap = not has_images
  vim.wo[win].cursorline = true
  vim.wo[win].number = true

  -- Keymaps for the output float
  local close = function()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end

  local opts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set('n', 'q', close, opts)
  vim.keymap.set('n', '<Esc>', close, opts)
  vim.keymap.set('n', '<C-c>', close, opts)

  -- Yank all output
  vim.keymap.set('n', 'Y', function()
    local all_text = table.concat(lines, '\n')
    vim.fn.setreg('+', all_text)
    vim.fn.setreg('"', all_text)
    vim.notify('Output copied to clipboard', vim.log.levels.INFO)
  end, vim.tbl_extend('force', opts, { desc = 'Yank all output' }))
end

return M

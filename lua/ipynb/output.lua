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

---Split a text before its first character that does not belong to an escape sequence
---@param text string
---@return string sequences
---@return string rest
local function split_sequences(text)
  local offset = 1
  while text:byte(offset) == 27 do
    local sequence, stop = text:match('^\27([^\27]*)()', offset)
    offset = stop - #after_escape(sequence)
    if offset < stop then break end
  end
  return text:sub(1, offset - 1), text:sub(offset)
end

---Get the colors and styles (bold and so on) in effect after a text
---@param style string Those in effect before it: the numbers of an escape sequence, '' for none
---@param text string
---@return string style In a fixed order, so that equal styles are equal strings
local function style_after(style, text)
  if not text:find('\27', 1, true) then return style end
  local since_reset = text:match('^.*\27%[0?m(.*)$')
  if since_reset then style, text = '', since_reset end
  if not text:find('\27', 1, true) then return style end

  local set = {} -- 1 to 9 are bold, underline and so on, 10 is the color and 11 the background
  for numbers in ('\27[' .. style .. 'm' .. text):gmatch('\27%[([%d;:]*)m') do
    local offset = 1
    while offset <= #numbers + 1 do
      -- 38, 48 and 58 are followed by the numbers of a color
      local value = numbers:match('^[345]8;5;%d+', offset) or numbers:match('^[345]8;2;%d+;%d+;%d+', offset)
        or numbers:match('^[^;]*', offset)
      local number = tonumber(value:match('^%d+')) or 0
      if number == 0 then set = {}
      elseif number < 10 then set[number] = value
      elseif number == 22 then set[1], set[2] = nil, nil
      elseif number > 22 and number < 30 then set[number - 20] = nil
      elseif number >= 30 and number < 40 or number >= 90 and number < 98 then set[10] = number ~= 39 and value or nil
      elseif number >= 40 and number < 50 or number >= 100 and number < 108 then set[11] = number ~= 49 and value or nil
      end
      offset = offset + #value + 1
    end
  end
  local result = {}
  for i = 1, 11 do table.insert(result, set[i]) end
  return table.concat(result, ';')
end

---Get the escape sequences that change one style into another
---@param from string
---@param to string
---@return string
local function change_style(from, to)
  if from == to then return '' end
  return (from == '' and '' or '\27[0m') .. (to == '' and '' or '\27[' .. to .. 'm')
end

---Replace the escape sequences at the start of a text by those that its first character needs
---@param text string
---@param from string Style in effect before those sequences
---@param to string Style that is in effect there instead
---@return string
local function keep_style(text, from, to)
  local sequences, rest = split_sequences(text)
  if rest == '' then return '' end
  local link = sequences:match('^.*(\27%]8;[^%c]*[\a\27]\\?)') or ''
  return link .. change_style(to, style_after(from, sequences)) .. rest
end

---Write text over the rest of a line, one Unicode codepoint at a time. Escape sequences have no width.
---@param line string What is in front of the cursor
---@param rest string What is after the cursor
---@param new_text string
---@param line_style string Style in effect at the start of the line
---@param style string|nil Style to write in, if it is not the one in effect at the cursor
---@return string line
---@return string rest
---@return string|nil style
local function overwrite(line, rest, new_text, line_style, style)
  local here = style_after(line_style, line)
  style = style or here
  for part in new_text:gmatch('\27?[^\27]*') do
    local plain = part:sub(1, 1) == '\27' and after_escape(part:sub(2)) or part
    local sequence = part:sub(1, #part - #plain)

    if sequence ~= '' then
      local before = here
      here, style = style_after(here, sequence), style_after(style, sequence)
      line = line .. sequence
      if sequence:find('^\27%[[02]?K') then -- erases the rest of the line
        rest = ''
      else
        rest = keep_style(rest, before, here)
      end
    end

    if plain ~= '' then
      if here ~= style then
        line, rest = line .. change_style(here, style), keep_style(rest, here, style)
        here = style
      end
      line = line .. plain
      local width, passed = vim.fn.strchars(plain), ''
      while width > 0 and rest ~= '' do
        local sequences, visible = split_sequences(rest)
        passed = passed .. sequences
        local run = visible:match('^[^\27]*')
        local overwritten = vim.fn.byteidxcomp(run, width)
        if overwritten < 0 then overwritten = #run end
        width = width - vim.fn.strchars(run:sub(1, overwritten))
        rest = visible:sub(overwritten + 1)
      end
      if style_after(here, passed) ~= here or passed:find('\27]8;', 1, true) then
        rest = keep_style(passed .. rest, here, here)
      end
    end
  end
  return line, rest, style ~= here and style or nil
end

---Find the last character that does not belong to an escape sequence
---@param text string
---@return number offset Offset of the end of that character, in bytes, or 0
local function last_character(text)
  local offset = #text
  while text:find('\27', 1, true) do
    local start = offset
    while start > 0 and text:byte(start) ~= 27 do start = start - 1 end
    if start == 0 or after_escape(text:sub(start + 1, offset)) ~= '' then break end
    offset = start - 1
  end
  return offset
end

---Apply terminal-style stream controls to text.
---They only affect the last line, so the rest of the text is not looked at: a cell
---can print thousands of times, and each time must not cost more than the one before.
---Text that is not overwritten or removed keeps its colors.
---@param stream StreamState State after the text so far
---@param new_text string Incoming stream text
---@return StreamState
local function process_stream_text(stream, new_text)
  local parts = { stream.text:sub(1, stream.line_start) }
  local line, line_start, cursor = stream.text:sub(stream.line_start + 1), stream.line_start, stream.cursor
  local line_style, style, unfinished = stream.line_style, stream.style, ''

  -- A NUL does nothing, as in a terminal
  for plain, control in (stream.unfinished .. new_text):gmatch('([^%z\b\n\r]*)([%z\b\n\r]?)') do
    if cursor == #line and not style then
      line = line .. plain
      cursor = #line
    elseif plain ~= '' then
      -- The end of an escape sequence can be in the next message
      local sequence = control == '' and plain:match('\27([^\27]*)$')
      if sequence and after_escape(sequence .. 'm') == '' then
        unfinished = '\27' .. sequence
        plain = plain:sub(1, -#unfinished - 1)
      end
      local rest
      line, rest, style = overwrite(line:sub(1, cursor), line:sub(cursor + 1), plain, line_style, style)
      line, cursor = line .. rest, #line
    end

    if control == '\b' then -- remove the character before the cursor
      local stop = last_character(line:sub(1, cursor))
      if stop > 0 then
        local before = line:sub(1, stop + vim.str_utf_start(line, stop) - 1)
        local after = line:sub(stop + 1, cursor)
        if after ~= '' and not after:find('\27[^%[]') then
          -- Its color goes too, or a colored spinner would collect those of all its earlier states
          local kept = before:sub(1, last_character(before))
          local here = style_after(line_style, kept)
          after = change_style(here, style_after(here, before:sub(#kept + 1) .. after))
          before = kept
        end
        line = before .. after .. line:sub(cursor + 1)
        cursor = #before + #after
      end
    elseif control == '\r' or control == '\n' then
      -- The cursor moves, but text is still printed in the style of the last text
      if style or line:find('\27', 1, true) then
        local here = style_after(line_style, line:sub(1, cursor))
        local current = style or here
        if control == '\n' then line_style = style_after(here, line:sub(cursor + 1)) end
        style = current ~= line_style and current or nil
      end
      cursor = 0
      if control == '\n' then -- finish the current logical line
        table.insert(parts, line .. '\n')
        line_start = line_start + #line + 1
        line = ''
      end
    end
  end

  table.insert(parts, line)
  return {
    text = table.concat(parts), line_start = line_start, cursor = cursor,
    line_style = line_style, style = style, unfinished = unfinished,
  }
end

---@return StreamState
local function new_stream()
  return { text = '', line_start = 0, cursor = 0, line_style = '', unfinished = '' }
end

---Count the line breaks in a text
---@param text string
---@return number
local function count_breaks(text)
  local count, offset = 0, text:find('\n', 1, true)
  while offset do
    count, offset = count + 1, text:find('\n', offset + 1, true)
  end
  return count
end

-- A cell keeps this much output, and of what comes after it only the end. A cell that prints
-- without end would otherwise use up the memory, and everything unsaved would be lost with Neovim.
local MOST_KEPT = {
  text = 24 * 2 ^ 20, -- printed text, in bytes
  lines = 1000000, -- of printed text
  data = 100 * 2 ^ 20, -- figures and other results, in bytes
  outputs = 10000,
}
-- The end is this part of it, or up to twice as much
local END_PART = 1 / 24
-- Text that is longer than this part goes on in a new output, because adding to a text copies it
local TEXT_PART = 1 / 6

---@class KeptOutput
---@field size table<string, number> What the outputs take. If there is an end, only those in it.
---@field start number|nil Number of outputs in front of the end, which stay as they are. nil if nothing had to be cut yet.
---@field notice Output|nil The output after those, which says how much is missing
---@field missing table<string, number> How much that is
---@field closed Output|nil The last output that no text may be added to

-- By list of outputs, so a cell that is cleared starts again
---@type table<Output[], KeptOutput>
local kept_outputs = setmetatable({}, { __mode = 'k' })

---@param size table<string, number>
---@param change table<string, number>
---@param sign number|nil -1 to subtract
---@return table<string, number>
local function add_size(size, change, sign)
  local sum = {}
  for what in pairs(MOST_KEPT) do
    sum[what] = (size[what] or 0) + (sign or 1) * (change[what] or 0)
  end
  return sum
end

---Check if outputs take more than a part of what a cell keeps
---@param size table<string, number>
---@param part number
---@return boolean
local function exceeds(size, part)
  for what, most in pairs(MOST_KEPT) do
    if (size[what] or 0) > part * most then return true end
  end
  return false
end

---Get the length of all strings in the data of an output
---@param data any
---@return number
local function data_size(data)
  if type(data) ~= 'table' then return type(data) == 'string' and #data or 0 end
  local size = 0
  for _, value in pairs(data) do size = size + data_size(value) end
  return size
end

---@param output Output
---@return table<string, number>
local function output_size(output)
  if output.output_type ~= 'stream' then return { outputs = 1, data = data_size(output.data) } end
  local text = to_string(output.text)
  return { outputs = 1, text = #text, lines = count_breaks(text) }
end

---@param cell Cell
---@return KeptOutput
local function get_kept(cell)
  local kept = kept_outputs[cell.outputs]
  if not kept then
    kept = { size = {}, missing = add_size({}, {}) }
    for _, output in ipairs(cell.outputs) do kept.size = add_size(kept.size, output_size(output)) end
    kept_outputs[cell.outputs] = kept
  end
  return kept
end

---Check if a cell has printed so much that only the end of what follows is kept
---@param cell Cell
---@return boolean
function M.is_cut(cell)
  local kept = kept_outputs[cell.outputs or {}]
  return kept ~= nil and kept.start ~= nil
end

---Let the next text start a new output, so that the last one stays as it is. Its last line can
---still change, like a progress bar, and moves to the new one, unless there is no other line.
---@param cell Cell
---@param kept KeptOutput
---@return Output|nil output The new one, if there is an unfinished line
local function close_last_output(cell, kept)
  local last, stream = cell.outputs[#cell.outputs], cell._stream_state
  kept.closed = last
  if not stream or stream.line_start == 0 or stream.line_start == #stream.text then return end
  local output = { output_type = 'stream', name = last.name, text = stream.text:sub(stream.line_start + 1) }
  last.text = stream.text:sub(1, stream.line_start)
  stream.text, stream.line_start = output.text, 0
  table.insert(cell.outputs, output)
  return output
end

---Remove the first outputs of the end of a cell, and count them as missing. An error stays:
---a thread can go on printing after it.
---@param cell Cell
---@param kept KeptOutput
---@param all boolean Whether to leave nothing of the end, instead of its last part
local function cut_end(cell, kept, all)
  local first = kept.start + (kept.notice and 2 or 1)
  while cell.outputs[first] do
    local size = output_size(cell.outputs[first])
    local rest = add_size(kept.size, size, -1)
    if not all and not exceeds(rest, END_PART) then break end
    if cell.outputs[first].output_type == 'error' then
      first = first + 1
    else
      kept.size = rest
      if table.remove(cell.outputs, first).output_type == 'stream' then size.outputs = 0 end -- counted in lines
      kept.missing = add_size(kept.missing, size)
    end
  end
end

---Say in the output how much of it is missing
---@param cell Cell
---@param kept KeptOutput
local function update_notice(cell, kept)
  local missing, parts = kept.missing, {}
  if missing.outputs > 0 then table.insert(parts, ('%d outputs'):format(missing.outputs)) end
  if missing.lines > 0 then table.insert(parts, ('%d lines'):format(missing.lines)) end
  if missing.text > 0 then table.insert(parts, ('%.1f MB of text'):format(missing.text / 1e6)) end
  if #parts == 0 then return end
  if not kept.notice then
    kept.notice = { output_type = 'stream', name = 'stderr' }
    table.insert(cell.outputs, kept.start + 1, kept.notice)
  end
  kept.notice.text = '[Too much output. Missing here: ' .. table.concat(parts, ', ') .. ']\n'
end

---Append an output to a cell, coalescing adjacent streams of the same kind.
---Carriage returns update the current logical line, matching Jupyter frontend
---behavior for progress bars and other terminal-style stream output.
---@param cell Cell
---@param output Output
---@param missing table<string, number>|nil What the bridge dropped before this output, because Neovim was busy
function M.append_output(cell, output, missing)
  cell.outputs = cell.outputs or {}
  cell.outputs_unsaved = true

  local kept = get_kept(cell)
  if missing then
    kept.start = kept.start or #cell.outputs
    cut_end(cell, kept, true)
    kept.size = {}
    cell._stream_state = nil
    kept.missing = add_size(kept.missing, missing)
    local line, rest = to_string(output.text):match('^([^\n]*\n)(.+)')
    if line then -- its start is missing
      output.text = rest
      kept.missing = add_size(kept.missing, { text = #line, lines = 1 })
    end
    update_notice(cell, kept)
  end

  if output.output_type ~= 'stream' then
    table.insert(cell.outputs, output)
    cell._stream_state = nil
    kept.size = add_size(kept.size, output_size(output))
  else
    local previous = cell.outputs[#cell.outputs]
    local can_coalesce = previous
      and previous.output_type == 'stream'
      and previous.name == output.name
      and previous ~= kept.notice
      and previous ~= kept.closed

    local stream_state = new_stream()
    if can_coalesce then
      local text = to_string(previous.text)
      if cell._stream_state and cell._stream_state.text == text then
        stream_state = cell._stream_state
      else
        -- Recover sensibly for pre-existing output or transient state loss.
        stream_state = process_stream_text(stream_state, text)
      end
      kept.size = add_size(kept.size, { text = #text }, -1)
    else
      previous = output
      table.insert(cell.outputs, output)
      kept.size = add_size(kept.size, { outputs = 1 })
    end

    local printed = to_string(output.text)
    cell._stream_state = process_stream_text(stream_state, printed)
    previous.text = cell._stream_state.text
    kept.size = add_size(kept.size, { text = #previous.text, lines = count_breaks(printed) })
  end

  if not kept.start and exceeds(kept.size, 1) then
    kept.start = #cell.outputs
    local line = close_last_output(cell, kept)
    kept.size = line and output_size(line) or {}
  elseif cell._stream_state and (kept.start or cell._stream_state.line_start > 0) then
    -- In the end, the outputs have to be so short that the first of them can be removed
    local most = kept.start and END_PART / 2 or TEXT_PART
    if exceeds(output_size(cell.outputs[#cell.outputs]), most) and close_last_output(cell, kept) then
      kept.size = add_size(kept.size, { outputs = 1 })
    end
  end
  if kept.start and exceeds(kept.size, 2 * END_PART) then
    cut_end(cell, kept, false)
    update_notice(cell, kept)
  end
end

---@param text string
---@return number
local function count_rows(text)
  -- A line break at the end (output formatting) does not start another row
  return count_breaks(text) + (text:sub(-1) == '\n' and 0 or 1)
end

---Get some rows of a text, without escape sequences
---@param text string
---@param first number
---@param last number
---@param max_bytes number|nil Where to cut long rows
---@return string[]
local function get_rows(text, first, last, max_bytes)
  local rows, start = {}, 1
  for _ = 2, first do start = text:find('\n', start, true) + 1 end
  for _ = first, last do
    local line_end = text:find('\n', start, true) or #text + 1
    local stop = line_end - 1
    if max_bytes and stop - start >= max_bytes then
      stop = start + max_bytes
      stop = stop + vim.str_utf_start(text, stop) - 1 -- not in the middle of a character
    end
    rows[#rows + 1] = remove_escapes(text:sub(start, stop))
    start = line_end + 1
  end
  return rows
end

---Split output text into rows, without escape sequences (handles string or table)
---@param text string|table
---@return string[]
local function to_rows(text)
  text = to_string(text)
  return get_rows(text, 1, count_rows(text))
end

-- What the text of a stream looks like, for as long as the text stays the same
---@type table<Output, {source: string|table, text: string, rows: number}>
local stream_texts = setmetatable({}, { __mode = 'k' })

---Get the text of a stream as a terminal shows it. Programs like nbconvert save it as it was printed.
---@param output Output
---@return string text
---@return number rows
local function get_stream_text(output)
  local known = stream_texts[output]
  if not known or known.source ~= output.text then
    local text = to_string(output.text)
    if text:find('\r', 1, true) or text:find('\b', 1, true) then
      text = process_stream_text(new_stream(), text).text
    end
    known = { source = output.text, text = text, rows = count_rows(text) }
    stream_texts[output] = known
  end
  return known.text, known.rows
end

---@class OutputText
---@field text string
---@field rows number
---@field prefix string|nil For the first row (e.g., "Out: "), other rows are indented to match
---@field hl string Highlight group

---Add text to the texts of an output (handles string or table)
---@param texts OutputText[]
---@param text string|table
---@param prefix string|nil
---@param hl string
local function add_text(texts, text, prefix, hl)
  text = to_string(text)
  table.insert(texts, { text = text, rows = count_rows(text), prefix = prefix, hl = hl })
end

---Get some rows of a text as they are shown
---@param text OutputText
---@param first number
---@param last number
---@param max_bytes number|nil Where to cut long rows
---@return string[]
local function get_shown_rows(text, first, last, max_bytes)
  local rows = get_rows(text.text, first, last, max_bytes)
  if text.prefix then
    for i, row in ipairs(rows) do
      rows[i] = (first + i == 2 and text.prefix or (' '):rep(#text.prefix)) .. row
    end
  end
  return rows
end

---Get what a single output item shows as text
---@param output table Output object
---@return OutputText[]
local function get_texts(output)
  local texts = {}
  local images_mod = require('ipynb.images')

  if output.output_type == 'stream' then
    local text, rows = get_stream_text(output)
    table.insert(texts, { text = text, rows = rows, hl = 'IpynbOutput' })
  elseif output.output_type == 'execute_result' then
    -- Check if this has image data
    local has_image = images_mod.get_image_data(output)

    if has_image then
      -- Image will be rendered by snacks.nvim if available, skip text here to avoid extmark conflict
      local replacement = images_mod.get_replacement()
      if replacement then
        add_text(texts, replacement, nil, 'Comment')
      end
    else
      if output.data and output.data['text/plain'] then
        add_text(texts, output.data['text/plain'], 'Out: ', 'IpynbOutput')
      else
        add_text(texts, vim.inspect(output.data), 'Out: ', 'IpynbOutput')
      end
    end
  elseif output.output_type == 'error' then
    local msg = (output.ename or 'Error') .. ': ' .. (output.evalue or 'Unknown error')
    add_text(texts, msg, nil, 'IpynbOutputError')
    -- Include traceback if available
    if output.traceback and #output.traceback > 0 then
      add_text(texts, table.concat(output.traceback, '\n'), nil, 'IpynbOutputError')
    end
  elseif output.output_type == 'display_data' then
    -- Check if this has image data
    local has_image = images_mod.get_image_data(output)

    if has_image then
      -- Image will be rendered inline if snacks.nvim available
      local replacement = images_mod.get_replacement()
      if not replacement then
        -- Show text/plain as caption above image (split by newlines)
        if output.data and output.data['text/plain'] then
          add_text(texts, output.data['text/plain'], nil, 'IpynbOutput')
        end
      else
        add_text(texts, replacement, nil, 'Comment')
      end
    else
      if output.data and output.data['text/plain'] then
        add_text(texts, output.data['text/plain'], nil, 'IpynbOutput')
      else
        add_text(texts, '[Display]', nil, 'IpynbOutput')
      end
    end
  end

  return texts
end

-- Of text with more rows than this only the first and the last few are drawn. Each row needs memory,
-- and Neovim cannot scroll through virtual lines anyway.
local MAX_ROWS, SHOWN_ROWS = 60, 20
-- Rows are cut after this many bytes, which is more than fits in a window
local MAX_ROW_BYTES = 10000

---Draw texts that follow each other as virtual lines
---@param virt_lines table[] Virtual lines array to append to
---@param texts OutputText[]
---@param notice OutputText|nil One of them, a single row that is drawn even if those around it are not
---@return boolean complete Whether everything was drawn
local function draw_texts(virt_lines, texts, notice)
  local function draw(first, last)
    local before = 0 -- rows of the texts before this one
    for _, text in ipairs(texts) do
      local from, to = math.max(first - before, 1), math.min(last - before, text.rows)
      if from <= to then
        for _, row in ipairs(get_shown_rows(text, from, to, MAX_ROW_BYTES)) do
          table.insert(virt_lines, { { row, text.hl } })
        end
      end
      before = before + text.rows
    end
  end

  local rows, bytes, notice_row = 0, 0, 0
  for _, text in ipairs(texts) do
    if text == notice then notice_row = rows + 1 end
    rows, bytes = rows + text.rows, bytes + #text.text
  end
  if rows <= MAX_ROWS then
    draw(1, rows)
    return bytes <= MAX_ROW_BYTES
  end
  draw(1, SHOWN_ROWS)
  local key = require('ipynb.config').get().keymaps.open_output
  if not key or key == '' then key = ':NotebookOutput' end
  table.insert(virt_lines, { { ('┄┄┄ %d lines hidden, %s shows them ┄┄┄'):format(rows - 2 * SHOWN_ROWS, key), 'Comment' } })
  if notice_row > SHOWN_ROWS and notice_row <= rows - SHOWN_ROWS then
    draw(notice_row, notice_row)
  end
  draw(rows - SHOWN_ROWS + 1, rows)
  return false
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
      vim.list_extend(lines, to_rows((get_stream_text(output))))
    elseif output.output_type == 'execute_result' then
      local has_image = images_mod.get_image_data(output)
      local replacement = has_image and images_mod.get_replacement()
      if replacement then
        table.insert(lines, replacement)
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
      local replacement = has_image and images_mod.get_replacement()
      if replacement then
        table.insert(lines, replacement)
      elseif output.data and output.data['text/plain'] then
        vim.list_extend(lines, to_rows(output.data['text/plain']))
      else
        table.insert(lines, '[Display]')
      end
    end
  end

  return lines
end

---@param state NotebookState
---@param cell Cell
---@return number|nil
local function find_cell(state, cell)
  for i, other in ipairs(state.cells) do
    if other == cell then return i end
  end
end

---Draw a cell's outputs, replacing what was drawn before (see M.render_outputs)
---@param state NotebookState
---@param cell Cell
local function draw_outputs(state, cell)
  local images_mod = require('ipynb.images')
  local outputs = cell.outputs or {}

  -- This can take a while. The old outputs stay on screen until the new ones can take their place, and
  -- the cell can be moved, deleted, cleared or printed to.
  local loaded = images_mod.load_images(outputs)
  local cell_idx = find_cell(state, cell)
  if not cell_idx or not vim.api.nvim_buf_is_loaded(state.facade_buf) then return end
  local outdated = cell.outputs ~= outputs
  if outdated and #(cell.outputs or {}) == 0 then
    outputs = {}
  end

  local was_drawn = cell.output_extmark ~= nil
  if #outputs == 0 and not was_drawn then
    return
  end
  local _, end_line = require('ipynb.cells').get_cell_range(state, cell_idx)

  -- Clear old extmark for this cell
  if was_drawn then
    pcall(vim.api.nvim_buf_del_extmark, state.facade_buf, output_ns, cell.output_extmark)
    cell.output_extmark = nil
  end

  -- Clear existing images
  if cell.id then
    images_mod.replace_images(state, cell.id, loaded)
  end

  -- Build all virt_lines in order with true interleaving
  local virt_lines = {}
  local image_index = 0

  -- Output separator
  if #outputs > 0 then
    table.insert(virt_lines, { { '┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄', 'IpynbBorder' } })
  end

  -- All text between two images is drawn together, because a cell can have thousands of outputs
  local texts, blocks, notice = {}, 0, nil
  local hidden_texts, kept = {}, kept_outputs[outputs]
  local function finish_texts()
    if #texts > 0 then
      blocks = blocks + 1
      if not draw_texts(virt_lines, texts, notice) then hidden_texts[blocks] = texts end
      texts = {}
    end
  end

  for _, output in ipairs(outputs) do
    local has_image = images_mod.get_image_data(output)

    if has_image and images_mod.supports_placeholders() then
      -- Get image placeholder lines for true interleaving
      image_index = image_index + 1
      local image = loaded[output] -- nil if the output has just arrived
      local can_draw = image and images_mod.is_current(image)
      outdated = outdated or not can_draw or image.data ~= output.data
      local img_lines = can_draw and images_mod.get_image_virt_lines(state, cell, output, image_index, image)
      if img_lines then
        finish_texts()
        for _, line in ipairs(img_lines) do
          table.insert(virt_lines, line)
        end
      elseif can_draw then
        -- Fallback if image loading failed
        add_text(texts, '[Image failed to load]', nil, 'Comment')
      end
    elseif has_image and images_mod.is_available() then
      -- Terminal doesn't support placeholders, show placeholder text
      add_text(texts, '[Image - placeholders not supported]', nil, 'Comment')
    else
      vim.list_extend(texts, get_texts(output))
      if kept and output == kept.notice then notice = texts[#texts] end
    end
  end
  finish_texts()
  cell._hidden_texts = hidden_texts

  -- Create single extmark with all virt_lines (text + images interleaved)
  -- Order is guaranteed by array order
  if #virt_lines > 0 then
    cell.output_extmark = vim.api.nvim_buf_set_extmark(state.facade_buf, output_ns, end_line, 0, {
      virt_lines = virt_lines,
      undo_restore = false,
      strict = false,
    })
  end
  if was_drawn then
    -- As in clear_outputs(), Neovim would leave the old rows on screen
    require('ipynb.visuals').render_all(state, { cell_idx })
  end
  require('ipynb.edit').refresh_after_output(state, cell_idx)

  if outdated then
    -- Not all at once: a cell can print figures faster than they can be loaded
    vim.schedule(function() M.render_new_output(state, cell.id) end)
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
  -- A call that waits for the terminal's answer also draws the figures of the other cells afterwards
  if require('ipynb.images').postpone(cell, function() M.render_new_output(state, cell.id) end) then return end
  cell._rendering = true
  local ok, err = pcall(draw_outputs, state, cell)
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

---Empty a cell because its code asked for it. The outputs stay on screen until the cell is drawn again,
---so those that follow can take their place without flicker.
---@param cell Cell
function M.empty_outputs(cell)
  cell.outputs = {}
  cell.outputs_unsaved = true
  cell._stream_state = nil
end

---Change what a display shows, in all outputs with its id
---@param state NotebookState
---@param display table Metatable of these outputs (see get_display in kernel.lua)
---@param data table
---@param metadata table
function M.update_display(state, display, data, metadata)
  local changed = {}
  for _, cell in ipairs(state.cells) do
    local found, kept = false, kept_outputs[cell.outputs or {}]
    for i, output in ipairs(cell.outputs or {}) do
      if getmetatable(output) == display then
        found = true
        if kept and i > (kept.start or 0) then
          kept.size = add_size(kept.size, { data = data_size(data) - data_size(output.data) })
        end
        output.data, output.metadata = data, metadata
      end
    end
    if found then
      cell.outputs_unsaved = true
      table.insert(changed, cell.id)
    end
  end
  require('ipynb.state').mark_if_unsaved(state)
  -- Only now, because loading a figure runs the event loop, where the next update can arrive
  for _, cell_id in ipairs(changed) do
    M.render_new_output(state, cell_id)
  end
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
  -- What a thread of a finished run still prints does not come back
  if cell.execution_state ~= 'busy' and cell.execution_state ~= 'queued' then
    cell.run = nil
  end
  cell._hidden_texts = nil
  -- What has arrived but is not in the cell yet
  for _, msg in ipairs(state.kernel and state.kernel.waiting_outputs or {}) do
    msg.cleared = msg.cleared or msg.cell_id == cell.id
  end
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
  local cell_ids = {}
  for _, cell in ipairs(state.cells) do
    cell.output_extmark = nil
    cell_ids[cell.id] = true
  end
  -- A cell that undo took away must not keep the ids of its figures, or pasting it again takes new ones
  for cell_id in pairs(state.images or {}) do
    if not cell_ids[cell_id] then
      require('ipynb.images').clear_images(state, cell_id)
    end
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
---Text of which the notebook shows only a part is returned in full.
---@param state NotebookState
---@param cell table Cell object
---@return (table[]|OutputText)[] rows Each a list of { text, hl_group } chunks, or many rows of text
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
  if not next(cell._hidden_texts or {}) then
    return rows
  end

  local all, blocks, in_text = {}, 0, false
  for _, chunks in ipairs(rows) do
    local is_text = not (type(chunks[1][2]) == 'string' and chunks[1][2]:match('^IpynbImage'))
    if is_text and not in_text then
      blocks = blocks + 1
      vim.list_extend(all, cell._hidden_texts[blocks] or {})
    end
    in_text = is_text
    if not (is_text and cell._hidden_texts[blocks]) then
      table.insert(all, chunks)
    end
  end
  return all
end

---Write output rows into a buffer, one line per row, keeping their highlights
---@param buf number
---@param rows (table[]|OutputText)[] Rows from get_output_rows
---@return number image_width Width of the widest image (0 = no images)
local function set_rows(buf, rows)
  local lines, marks = {}, {}
  local image_width = 0
  for _, chunks in ipairs(rows) do
    if chunks.text then
      -- One mark for all of it, because there can be a million rows
      table.insert(marks, { #lines, 0, 0, chunks.hl, #lines + chunks.rows })
      vim.list_extend(lines, get_shown_rows(chunks, 1, chunks.rows))
    else
      lines[#lines + 1] = ''
    end
    for _, chunk in ipairs(chunks) do
      local groups = type(chunk[2]) == 'table' and chunk[2] or { chunk[2] }
      for index, text in ipairs(vim.split(chunk[1], '\n', { plain = true })) do
        if index > 1 then lines[#lines + 1] = '' end
        local col = #lines[#lines]
        lines[#lines] = lines[#lines] .. text
        for _, group in ipairs(groups) do
          marks[#marks + 1] = { #lines - 1, col, col + #text, group }
          if group:match('^IpynbImage') then
            image_width = math.max(image_width, vim.fn.strdisplaywidth(text))
          end
        end
      end
    end
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  for _, mark in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(buf, output_ns, mark[1], mark[2],
      { end_row = mark[5], end_col = mark[3], hl_group = mark[4], strict = false })
  end
  return image_width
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
  local image_width = 0
  if #rows > 0 then
    image_width = set_rows(buf, rows)
  else
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  end
  local has_images = image_width > 0
  local shown = vim.api.nvim_buf_get_lines(buf, 0, -1, false)

  -- Buffer settings
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = 'notebook_output'
  require('ipynb.images').add_output_window(buf, state, cell.id)

  -- Calculate float dimensions
  local width = math.min(100, math.floor(vim.o.columns * 0.8))
  -- Images are sized to the notebook window, so give them most of the screen
  local height = math.min(#shown + 2, math.floor(vim.o.lines * (has_images and 0.9 or 0.7)))

  -- Find max line width for better sizing
  local max_line_width = 0
  for _, line in ipairs(shown) do
    max_line_width = math.max(max_line_width, vim.fn.strdisplaywidth(line))
  end
  width = math.min(math.max(width, max_line_width + 4), vim.o.columns - (has_images and 2 or 4))

  -- Center the float
  local row = math.floor((vim.o.lines - height) / 2)
  local col = math.floor((vim.o.columns - width) / 2)

  -- Open float window, and put the text into it afterwards
  local parent = vim.api.nvim_get_current_win()
  local empty = vim.api.nvim_create_buf(false, true)
  vim.bo[empty].bufhidden = 'wipe'
  local win = vim.api.nvim_open_win(empty, true, {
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

  vim.api.nvim_win_set_buf(win, buf)
  vim.wo[win][0].foldmethod = 'manual' -- No folds, but other files keep the user's own

  -- Window settings
  -- A wrapped placeholder row would split its image across two rows
  vim.wo[win][0].wrap = not has_images
  vim.wo[win][0].cursorline = true
  vim.wo[win][0].number = true
  -- A figure can need the whole width
  if image_width > width - vim.fn.getwininfo(win)[1].textoff then
    vim.wo[win][0].number = false
  end

  -- Keymaps for the output float
  local close = function()
    if vim.api.nvim_win_is_valid(win) then
      require('ipynb.util').close_float(win, parent)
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

-- ipynb/lsp/magics.lua - Lines that only IPython understands
-- A language server reads the notebook as one Python file. It gets valid Python instead of magics,
-- shell commands and help requests, on the same lines. Whatever it still sees keeps its columns.

local M = {}

-- What a server gets instead. The comment ends with the number of the line in its cell. A comment alone
-- is not enough: servers move it along with the code below it, and a block needs a statement.
local COMMENT = '# ipynb '
local VALUE = 'eval("")' -- can be anything, for `files = !ls`
local STATEMENT = '0_0' -- takes the place of `%time` in `%time run()`

M.REFUSED = 'This would change a magic command, or move code to the other side of one'

---@param text string
---@return string pattern
local function literal(text)
  return (text:gsub('%p', '%%%0'))
end

-- Cell magics that run the rest of the cell as Python code of the notebook
local PYTHON_CELL_MAGICS = { capture = true, debug = true, ipytest = true, prun = true, time = true, timeit = true }

---Follow strings, brackets and comments through one line
---@param line string
---@param open string|nil Quotes of a string that began on an earlier line
---@param depth number Open brackets
---@return {open: string|nil, depth: number, continued: boolean|nil, comment: number|nil, assigned: number|nil} result `comment` is where a comment starts, and `assigned` the magic in `x = !cmd` and `x = %magic`
local function scan(line, open, depth)
  local at, assigned = 1, nil
  while true do
    at = line:find(open and '[\\' .. open:sub(1, 1) .. ']' or '[\\\'"#()%[%]{}=]', at)
    if not at then break end
    local char, length = line:sub(at, at), 1
    if char == '\\' then
      if at == #line then return { open = open, depth = depth, continued = true, assigned = assigned } end
      length = 2
    elseif open then
      if line:sub(at, at + #open - 1) == open then
        length, open = #open, nil
      end
    elseif char == '#' then
      return { depth = depth, comment = at, assigned = assigned }
    elseif char == '"' or char == "'" then
      open = line:sub(at, at + 2) == char:rep(3) and char:rep(3) or char
      length = #open
    elseif char == '=' then
      local magic = line:match('^=%s*()!', at) or line:match('^=%s*()%%[%a_]', at)
      if depth == 0 then assigned = assigned or magic end
    else
      depth = math.max(0, depth + (char:find('[(%[{]') and 1 or -1))
    end
    at = at + length
  end
  -- Only a string in three quotes goes on without a backslash
  return { open = open and #open == 3 and open or nil, depth = depth, assigned = assigned }
end

-- These cannot follow another statement on the same line
local COMPOUND = {
  ['async'] = true, ['class'] = true, ['def'] = true, ['for'] = true, ['if'] = true, ['try'] = true,
  ['while'] = true, ['with'] = true,
}

---Where the code starts in `%time code` and `%timeit -n 10 code`. It can use and define variables.
---@param line string
---@return number|nil
local function timed_code(line)
  local at = line:match('^%s*%%time%s+()') or line:match('^%s*%%timeit%s+()')
  while at and line:match('^%-%a%s*%d*%s+()', at) do
    at = line:match('^%-%a%s*%d*%s+()', at)
  end
  if at and line:find('^[^%s%-%%!?]', at) and not COMPOUND[line:match('^[%w_]*', at)] then return at end
end

---@class HiddenLine
---@field text string What a server gets
---@field code number|nil Where the code starts in `%time code`
---@field assigned number|nil Where the magic starts in `x = !cmd`
---@field rest boolean|nil The line continues the magic of the line before it
---@field fixed boolean|nil The indentation of the magic must stay

---Find the lines to hide in a code cell
---@param state NotebookState
---@param lines string[]
---@return table<number, HiddenLine> hidden By line number
local function find_hidden(state, lines)
  local text = table.concat(lines, '\n')
  if state.shadow_lang ~= 'python' or not text:find('[%%!?]') then return {} end

  local hidden = {}
  local cell_magic = text:match('^%s*%%%%(%S*)')
  if cell_magic and not PYTHON_CELL_MAGICS[cell_magic] then
    for i in ipairs(lines) do
      hidden[i] = { text = VALUE .. '  ' .. COMMENT .. i, rest = i > 1 }
    end
    return hidden
  end

  local at = { depth = 0 }
  local magic_indent, magic_start -- of a magic that goes on in the next line
  for i, line in ipairs(lines) do
    local comment = '  ' .. COMMENT .. i
    if magic_indent then
      hidden[i] = { text = magic_indent .. VALUE .. comment, rest = true }
      -- After a `#`, IPython compares the indentation of the next line with that of the block, and it does not change
      if lines[i - 1]:find('#', 1, true) then hidden[magic_start].fixed = true end
    elseif at.open or at.depth > 0 or at.continued then
      at = scan(line, at.open, at.depth)
    else
      at = scan(line, nil, 0)
      local complete = not at.open and at.depth == 0 and line:sub(-1) ~= '\\'
      local code = complete and not at.assigned and timed_code(line)
      local help = line:find('%?%s*$') and not at.comment and not at.open
      magic_indent, magic_start = line:match('^%s*'), i
      if code and not help then
        local space = (' '):rep(code - 1 - #magic_indent - #STATEMENT - 1)
        hidden[i] = { text = magic_indent .. STATEMENT .. space .. ';' .. line:sub(code) .. comment, code = code }
      elseif help or line:find('^%s*[%%!?]') then
        hidden[i] = { text = magic_indent .. VALUE .. comment }
      elseif at.assigned then
        hidden[i] = { text = line:sub(1, at.assigned - 1) .. VALUE .. comment, assigned = at.assigned }
      end
      if hidden[i] then at = { depth = 0 } end
    end
    if not hidden[i] or line:sub(-1) ~= '\\' then magic_indent = nil end
  end
  return hidden
end

---Get the lines of a code cell as language servers should see them
---@param state NotebookState
---@param lines string[]
---@return string[]
function M.mask(state, lines)
  local masked = vim.list_slice(lines)
  for i, line in pairs(find_hidden(state, lines)) do
    masked[i] = line.text
  end
  return masked
end

---Put one hidden line back
---@param line string The line in the notebook
---@param hidden HiddenLine
---@param edited string What the server made of it
---@param before string[] Edited lines before it
---@return string|nil
local function restore(line, hidden, edited, before)
  if edited == hidden.text then return line end
  local command = line:match('^%s*(.*)')
  edited = edited:gsub('%s*' .. literal(COMMENT) .. '%d+$', '')

  if hidden.code then
    local indent, code = edited:match('^(%s*)' .. STATEMENT .. '%s*;%s*(.*)$')
    if indent then return indent .. line:sub(1, hidden.code - 1):match('^%s*(.*)') .. code end
    -- A formatter moves the code to a line of its own. Leave it as it was.
    for i = #before, 1, -1 do
      indent = before[i]:match('^(%s*)' .. STATEMENT .. '$')
      if indent then
        while before[i] do table.remove(before) end
        return indent .. command
      end
    end
    return nil
  end

  if hidden.fixed and edited:match('^%s*') ~= line:match('^%s*') then return nil end
  local start = edited:match('^(%s*)' .. literal(VALUE) .. '$')
  if hidden.assigned then
    if start then return start .. line:sub(hidden.assigned) end -- it is not assigned any more
    start = edited:match('^(.-)%s*' .. literal(VALUE) .. '$')
    return start and start .. ' ' .. line:sub(hidden.assigned)
  end
  return start and (hidden.rest and line or start .. command)
end

---The parts of the magics that no edit may change, in order
---@param cells string[][] Lines of each cell
---@param hidden table<number, HiddenLine>[] Hidden lines of each cell
---@return string
local function list_magics(cells, hidden)
  local magics = {}
  for c, lines in ipairs(cells) do
    local cell_magic = table.concat(lines, '\n'):match('^%s*(%%%%%S*)')
    for i, line in ipairs(lines) do
      local magic = hidden[c][i]
      if magic then
        table.insert(magics, magic.rest and '\\' .. line or '\n' .. (magic.assigned and line:sub(magic.assigned)
          or line:sub(1, magic.code and magic.code - 1 or -1):match('^%s*(.*)')))
      end
    end
    -- A cell magic works only at the top of its cell
    table.insert(magics, '\n\n' .. (cell_magic or ''))
  end
  return table.concat(magics)
end

---Count the names in each part of the code between two magics
---@param cells string[][]
---@param hidden table<number, HiddenLine>[]
---@return table<string, number>[]
local function count_names(cells, hidden)
  local parts = { {} }
  for c, lines in ipairs(cells) do
    for i, line in ipairs(lines) do
      if hidden[c][i] then
        table.insert(parts, {})
      else
        local part = parts[#parts]
        for name in line:gmatch('[%a_\128-\255][%w_\128-\255]*') do part[name] = (part[name] or 0) + 1 end
      end
    end
  end
  return parts
end

-- Sorting imports can merge or split them
local IMPORT_WORDS = { ['import'] = true, ['from'] = true, ['as'] = true }

---Whether an edit left every magic as it was, and moved no code from one side of a magic to the other
---@param state NotebookState
---@param before string[][] Lines of each code cell
---@param after string[][]
---@return boolean
function M.are_kept(state, before, after)
  local function hidden_in(lines) return find_hidden(state, lines) end
  local old, new = vim.tbl_map(hidden_in, before), vim.tbl_map(hidden_in, after)
  if list_magics(before, old) ~= list_magics(after, new) then return false end

  -- Code was moved if a name is gone from one part and new in another. Renaming does only one of the two to a name.
  local gone, added = {}, {}
  local old_parts, new_parts = count_names(before, old), count_names(after, new)
  for i, part in ipairs(old_parts) do
    for name, count in pairs(part) do
      if (new_parts[i][name] or 0) < count then gone[name] = true end
    end
    for name, count in pairs(new_parts[i]) do
      if (part[name] or 0) < count then added[name] = true end
    end
  end
  for name in pairs(gone) do
    if added[name] and not IMPORT_WORDS[name] then return false end
  end
  return true
end

---Turn the lines that a server made from masked lines into lines for the notebook
---@param state NotebookState
---@param lines string[] The lines of the cell in the notebook
---@param edited string[] `M.mask(state, lines)` with the edits of the server
---@return string[]|nil restored Nil if the edits do not leave the magics alone
function M.unmask(state, lines, edited)
  local hidden = find_hidden(state, lines)
  if not next(hidden) then return edited end
  local restored = {}
  for _, line in ipairs(edited) do
    local i = tonumber(line:match(literal(COMMENT) .. '(%d+)$'))
    if i and hidden[i] then
      line = restore(lines[i], hidden[i], line, restored)
      if not line then return nil end
    end
    table.insert(restored, line)
  end
  return M.are_kept(state, { lines }, { restored }) and restored or nil
end

---Where the code of a cell ends
---@param lines string[] Lines without magics
---@return number|nil row Line of the last character that is not in a comment
---@return number|nil col
---@return boolean|nil in_block Whether the last statement is part of a block
local function code_end(lines)
  local at, row, col, in_block = { depth = 0 }, nil, nil, nil
  for i, line in ipairs(lines) do
    local goes_on = at.open or at.depth > 0 or at.continued
    at = scan(line, at.open, at.depth)
    local code = line:sub(1, at.comment and at.comment - 1 or -1):match('^.*%S')
    if code then
      row, col = i, #code
      if not goes_on then in_block = code:find('^%s') ~= nil end
    end
  end
  return row, col, in_block
end

---Put back the `;` at the end of a cell, which hides the value of its last statement. In a Python file
---it has no meaning, so formatters and Fix All remove it.
---@param state NotebookState
---@param lines string[] The lines of the cell in the notebook
---@param edited string[] `M.mask(state, lines)` with the edits of the server (modified in place)
---@return string[] edited
function M.keep_semicolon(state, lines, edited)
  if state.shadow_lang ~= 'python' then return edited end
  local masked = M.mask(state, lines)
  local row, col = code_end(masked)
  if not row or masked[row]:sub(col, col) ~= ';' then return edited end
  local new_row, new_col, in_block = code_end(edited)
  if new_row and not in_block and edited[new_row]:sub(new_col, new_col) ~= ';' then
    edited[new_row] = edited[new_row]:sub(1, new_col) .. ';' .. edited[new_row]:sub(new_col + 1)
  end
  return edited
end

---Whether servers get nothing of a line
---@param masked string The line of the shadow buffer
---@return boolean
function M.is_magic(masked)
  return masked:find('^%s*' .. literal(VALUE) .. '%s*' .. literal(COMMENT) .. '%d+$') ~= nil
end

---Whether a position is in a part of a line that servers do not get
---@param masked string The line of the shadow buffer
---@param col number 0-indexed byte
---@return boolean
function M.is_hidden(masked, col)
  local comment = masked:find(literal(COMMENT) .. '%d+$')
  if not comment then return false end
  local _, code = masked:find('^%s*' .. STATEMENT .. '%s*;')
  if code then return col < code or col >= comment - 1 end
  local value = masked:find(VALUE, 1, true)
  -- In the space before it, some servers answer for what comes next
  return value ~= nil and not masked:sub(col + 1, value - 1):find('%S')
end

return M

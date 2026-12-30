-- ipynb/lsp/magics.lua - Lines that only IPython understands
-- A language server reads the notebook as one Python file. It gets valid Python instead of magics,
-- shell commands and help requests, on the same lines. Whatever it still sees keeps its columns.

local M = {}

-- What a server gets instead. The comment ends with the number of the line in its cell.
local COMMENT = '# ipynb.nvim: magic '
local VALUE = 'eval("")' -- can be anything, for `files = !ls`
local STATEMENT = '0_0' -- takes the place of `%time` in `%time run()`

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
---@return {open: string|nil, depth: number, continued: boolean|nil, comment: boolean|nil, assigned: number|nil} result `assigned` is where the magic starts in `x = !cmd` and `x = %magic`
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
      return { depth = depth, comment = true, assigned = assigned }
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

---Where the code starts in `%time code` and `%timeit -n 10 code`. It can use and define variables.
---@param line string
---@return number|nil
local function timed_code(line)
  local at = line:match('^%s*%%time%s+()') or line:match('^%s*%%timeit%s+()')
  while at and line:match('^%-%a%s*%d*%s+()', at) do
    at = line:match('^%-%a%s*%d*%s+()', at)
  end
  return at and line:find('^[^%s%-%%!?]', at)
end

---@class HiddenLine
---@field text string What a server gets
---@field code number|nil Where the code starts in `%time code`
---@field assigned number|nil Where the magic starts in `x = !cmd`

---Find the lines to hide in a code cell
---@param state NotebookState
---@param lines string[]
---@return table<number, HiddenLine> hidden By line number
local function find_hidden(state, lines)
  local text = table.concat(lines, '\n')
  if state.shadow_lang ~= 'python' or not text:find('[%%!?]') then return {} end

  local cell_magic = text:match('^%s*%%%%(%S*)')
  local hidden = {}
  local other_language = cell_magic and not PYTHON_CELL_MAGICS[cell_magic]
  local at = { depth = 0 }
  local in_magic = false
  for i, line in ipairs(lines) do
    local comment = COMMENT .. i
    if in_magic or other_language then
      hidden[i] = { text = comment }
    elseif at.open or at.depth > 0 or at.continued then
      at = scan(line, at.open, at.depth)
    else
      at = scan(line, nil, 0)
      local indent = line:match('^%s*')
      local continued = line:sub(-1) == '\\'
      local code = not continued and not at.assigned and timed_code(line)
      local help = line:find('%?%s*$') and not at.comment and not at.open
      if code and not help then
        local space = (' '):rep(code - 1 - #indent - #STATEMENT - 1)
        hidden[i] = { text = indent .. STATEMENT .. space .. ';' .. line:sub(code) .. '  ' .. comment, code = code }
      elseif help or line:find('^%s*[%%!?]') then
        -- A comment is not enough where the magic is all there is in a block
        hidden[i] = { text = indent .. (indent ~= '' and 'pass  ' or '') .. comment }
      elseif at.assigned then
        hidden[i] = { text = line:sub(1, at.assigned - 1) .. VALUE .. '  ' .. comment, assigned = at.assigned }
      end
      if hidden[i] then at = { depth = 0 } end
    end
    in_magic = hidden[i] ~= nil and line:sub(-1) == '\\'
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

  if hidden.assigned then
    local target = edited:match('^(.*%S)%s*' .. literal(VALUE) .. '$')
    return target and target .. ' ' .. line:sub(hidden.assigned)
  elseif hidden.code then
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
  elseif edited:find('^%s*$') then
    return line
  elseif edited:find('^%s*pass$') then
    return edited:match('^%s*') .. command
  end
end

---Turn the lines that a server made from masked lines into lines for the notebook
---@param state NotebookState
---@param lines string[] The lines of the cell in the notebook
---@param edited string[] `M.mask(state, lines)` with the edits of the server
---@return string[]|nil restored Nil if the edits change a line that the server did not get
function M.unmask(state, lines, edited)
  local hidden = find_hidden(state, lines)
  local restored = {}
  for _, line in ipairs(edited) do
    local i = tonumber(line:match(literal(COMMENT) .. '(%d+)$'))
    if i then
      line = hidden[i] and restore(lines[i], hidden[i], line, restored)
      if not line then return nil end
      hidden[i] = nil
    end
    table.insert(restored, line)
  end
  return next(hidden) == nil and restored or nil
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
  return col >= (masked:find(VALUE, 1, true) or 1) - 1
end

return M

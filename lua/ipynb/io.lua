-- ipynb/io.lua - File I/O (ipynb ↔ jupytext conversion)

local M = {}

local state_mod = require('ipynb.state')
local noting_time = false -- see M.note_file_time()

---Force an empty table to encode as a JSON object ({}) rather than an array ([])
---@param t table|nil
---@return table
local function ensure_dict(t)
  t = t or {}
  if next(t) == nil then
    return vim.empty_dict()
  end
  return t
end

-- What the text of a notebook says and Lua tables cannot hold, looked up by table.
-- encode_json() uses it to leave alone what the user did not change.
local weak_keys = { __mode = 'k' }
local key_ranks = setmetatable({}, weak_keys) -- position of each key, if they are not sorted
local number_texts = setmetatable({}, weak_keys) -- numbers as written, since Lua has only doubles
local cell_ranks = setmetatable({}, weak_keys) -- by metadata of a cell: key_ranks of the cell itself
local styles = setmetatable({}, weak_keys) -- by metadata of a notebook: JsonStyle
local file_texts = setmetatable({}, weak_keys) -- by output: its text in the file, or true by data of an output from the file

-- The cell types of the notebook format. A cell of any other type is shown as a raw cell.
local cell_types = { code = true, markdown = true, raw = true }
---@type table<table, { source: string, fields: table }>
local foreign_cells = setmetatable({}, weak_keys) -- such cells as they are in the file, by metadata of the cell

---@class JsonStyle
---@field newline string
---@field indent string
---@field eof string What follows the last bracket
---@field strings table<string, string> Strings with other escapes than encode_string() uses
---@field rank? table<string, integer> key_ranks of the outermost object

---@type JsonStyle
local nbformat_style = { newline = '\n', indent = ' ', eof = '\n', strings = {} }

local empty_dict_mt = getmetatable(vim.empty_dict())
local escapes = { ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b', ['\f'] = '\\f', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }

---@param str string
---@return string
local function encode_string(str)
  return '"' .. str:gsub('[%z\1-\31"\\]', function(char)
    return escapes[char] or ('\\u%04x'):format(char:byte())
  end) .. '"'
end

---@param num number
---@return string
local function encode_number(num)
  if num ~= num then
    return 'NaN'
  elseif math.abs(num) == math.huge then
    return num > 0 and 'Infinity' or '-Infinity'
  elseif num % 1 == 0 and math.abs(num) < 1e16 then
    return ('%.0f'):format(num)
  end
  -- The shortest text that is read back as the same number
  local text
  for precision = 15, 17 do
    text = ('%.' .. precision .. 'g'):format(num)
    if tonumber(text) == num then
      break
    end
  end
  return text
end

-- Python's splitlines(), which nbformat uses, ends lines at more than \n
local line_end = vim.lpeg.P('\r\n') + vim.lpeg.S('\n\r\v\f\28\29\30') + '\194\133' + '\226\128\168' + '\226\128\169'

---@param chars string
---@return string
local function escape(chars)
  return encode_string(chars):sub(2, -2)
end

-- Escapes text for JSON, and puts the first argument of match() between its lines
local special = vim.lpeg.R('\0\31') + vim.lpeg.S('"\\')
local json_lines = vim.lpeg.Cs((
  (1 - special - vim.lpeg.S('\194\226')) ^ 1
  + line_end / escape * (-vim.lpeg.P(1) + vim.lpeg.Carg(1))
  + (special - line_end) ^ 1 / escape
  + 1
) ^ 0)

local lines_mt = {} -- marks { text = string }, which is written as a list of lines

---Encode text as a list of lines. A part at a time, and not with split_source(), because a string for each
---of a million lines would need much memory.
---@param text string
---@param nl string Line break plus the indentation of the lines
---@param out string[]
local function encode_lines(text, nl, out)
  local separator = '",' .. nl .. '"'
  local start = 1
  while start <= #text do
    local stop = text:find('\n', start + 2 ^ 20, true) or #text
    table.insert(out, start == 1 and '[' .. nl .. '"' or separator)
    table.insert(out, json_lines:match(text:sub(start, stop), 1, separator))
    start = stop + 1
  end
end

---Encode like nbformat.write (sorted keys, 1-space indent, compact empty
---containers), except for what the file had in another style
---@param value any
---@param nl string Line break plus the current indentation
---@param style JsonStyle
---@param out string[] Gets the parts of the text. Joining them at each level would copy long output each time
local function encode_json(value, nl, style, out)
  if type(value) == 'string' then
    return table.insert(out, style.strings[value] or encode_string(value))
  elseif type(value) == 'number' then
    return table.insert(out, encode_number(value))
  elseif type(value) ~= 'table' then
    return table.insert(out, vim.json.encode(value))
  elseif next(value) == nil or value.text == '' and getmetatable(value) == lines_mt then
    return table.insert(out, getmetatable(value) == empty_dict_mt and '{}' or '[]')
  end

  local inner = nl .. style.indent
  if getmetatable(value) == lines_mt then
    encode_lines(value.text, inner, out)
    return table.insert(out, '"' .. nl .. ']')
  end

  local texts = number_texts[value] or {}
  local function encode_item(key)
    -- The text is outdated if the number was changed since
    if texts[key] and tonumber(texts[key]) == value[key] then
      return table.insert(out, texts[key])
    end
    encode_json(value[key], inner, style, out)
  end

  if vim.islist(value) then
    for i = 1, #value do
      table.insert(out, (i == 1 and '[' or ',') .. inner)
      encode_item(i)
    end
    return table.insert(out, nl .. ']')
  end

  local keys = vim.tbl_keys(value)
  local rank = key_ranks[value] or {}
  table.sort(keys, function(a, b)
    local rank_a, rank_b = rank[a] or 0, rank[b] or 0
    if rank_a == rank_b then
      return a < b
    end
    return rank_a < rank_b
  end)
  for i, key in ipairs(keys) do
    table.insert(out, (i == 1 and '{' or ',') .. inner)
    encode_json(key, inner, style, out)
    table.insert(out, ': ')
    encode_item(key)
  end
  table.insert(out, nl .. '}')
end

---Record how a notebook is written: fills key_ranks and number_texts
---@param json_str string Valid JSON
---@param notebook table The same, decoded
---@param numbers_only? boolean Leave key_ranks alone
---@return JsonStyle
local function read_style(json_str, notebook, numbers_only)
  local newline, indent = json_str:match('^%s*{(\r?\n)([ \t]*)"')
  -- A file without line breaks gets the layout of nbformat
  local style = { newline = newline or '\n', indent = indent or ' ', strings = {} }
  local pos = 1

  ---Go to the next token. The JSON is valid, so separators say nothing new.
  ---@return string char Its first character
  local function next_token()
    pos = json_str:find('[^%s,:]', pos)
    return json_str:sub(pos, pos)
  end

  ---@return string
  local function read_string()
    local start = pos
    repeat
      pos = json_str:find('["\\]', pos + 1)
      local closed = json_str:sub(pos, pos) == '"'
      pos = pos + 1
    until closed
    local text = json_str:sub(start, pos - 1)
    if not text:find('\\', 1, true) then
      return text:sub(2, -2)
    end
    local str = vim.json.decode(text)
    if text:find('\\[/u]') and encode_string(str) ~= text then
      style.strings[str] = text
    end
    return str
  end

  ---@param parent table
  ---@param key string|integer
  local function read_value(parent, key)
    local char = next_token()
    if char == '"' then
      read_string()
    elseif char == '{' or char == '[' then
      -- If an object has a key twice, only the last value was decoded
      local value = type(parent[key]) == 'table' and parent[key] or {}
      local rank, count, sorted, previous = {}, 0, true, ''
      pos = pos + 1
      while not next_token():find('[%]}]') do
        count = count + 1
        local item = count
        if char == '{' then
          item = read_string()
          rank[item] = count
          sorted = sorted and previous <= item
          previous = item
        end
        read_value(value, item)
      end
      pos = pos + 1
      key_ranks[value] = not sorted and not numbers_only and rank or nil
    else
      local text = json_str:match('^[^%s,%]}]+', pos)
      pos = pos + #text
      local num = type(parent[key]) == 'number' and tonumber(text)
      -- encode_number() writes short integers the same way. They are recorded
      -- too if there is a record, which may be of an earlier value of this key.
      if num and (number_texts[parent] or #text > 15 or text:find('[^%d-]')) then
        number_texts[parent] = number_texts[parent] or {}
        number_texts[parent][key] = text
        parent[key] = num -- vim.json.decode() stops at 2^63
      end
    end
  end

  read_value({ notebook }, 1)
  style.eof = json_str:sub(pos)
  style.rank = key_ranks[notebook]
  return style
end

---@param value any
---@return boolean
local function has_number(value)
  if type(value) ~= 'table' then
    return type(value) == 'number'
  end
  for _, item in pairs(value) do
    if has_number(item) then
      return true
    end
  end
  return false
end

---Remember how the numbers in the data of an output are written, to save them like that
---@param json_str string A message from the kernel
---@param msg table The same, decoded
function M.keep_numbers(json_str, msg)
  local output = msg.output or msg
  if has_number(output.data) or has_number(output.metadata) then
    read_style(json_str, msg, true)
  end
end

---Keep what was recorded for a table when its contents move to another one
---@param from table|nil
---@param to table
local function copy_layout(from, to)
  key_ranks[to] = key_ranks[from]
  number_texts[to] = number_texts[from]
  cell_ranks[to] = cell_ranks[from]
  foreign_cells[to] = foreign_cells[from]
  file_texts[to] = file_texts[from]
end

---vim.deepcopy() for outputs, metadata and attachments, which also keeps their layout
---@generic T
---@param value T
---@return T
function M.deepcopy(value)
  if type(value) ~= 'table' then
    return value
  end
  local copy = setmetatable({}, getmetatable(value))
  copy_layout(value, copy)
  for k, v in pairs(value) do
    copy[k] = M.deepcopy(v)
  end
  return copy
end

---Create default metadata for a new notebook
---@param kernel_name string|nil Kernel name (default: "python3")
---@return table metadata
function M.default_metadata(kernel_name)
  kernel_name = kernel_name or 'python3'
  return {
    kernelspec = {
      display_name = 'Python 3',
      language = 'python',
      name = kernel_name,
    },
    language_info = {
      name = 'python',
    },
    nbformat = 4,
    nbformat_minor = 5,
  }
end

---Create a default empty notebook structure
---@param kernel_name string|nil Kernel name (default: "python3")
---@return Cell[], table metadata, table<string, boolean> cell_ids
function M.create_empty_notebook(kernel_name)
  local id = state_mod.generate_cell_id()
  local cell_ids = { [id] = true }
  local cells = {
    {
      id = id,
      type = 'code',
      source = '',
      metadata = {},
      outputs = {},
    },
  }
  return cells, M.default_metadata(kernel_name), cell_ids
end

---Parse a .ipynb JSON file into cells
---Auto-upgrades to nbformat 4.5 and ensures all loaded cells have unique IDs
---(per JEP 62), repairing missing or duplicate IDs on read.
---Raises an error if the cells would not hold all that is in the file. The message
---is meant for the user, to complete "The file was not opened: ".
---@param path string Path to .ipynb file
---@return Cell[], table metadata, table<string, boolean> cell_ids
---@param json_str? string Contents already read by the caller
function M.read_ipynb(path, json_str)
  json_str = json_str or table.concat(vim.fn.readfile(path, 'b'), '\n')

  local ok, notebook = pcall(vim.json.decode, json_str)
  if not ok then
    if ('\n' .. json_str):find('\n<<<<<<< ', 1, true) then
      error('it has Git conflict markers', 0)
    end
    error('it is not valid JSON' .. (tostring(notebook):match(' at character %d+') or ''), 0)
  end
  local version = type(notebook) == 'table' and notebook.nbformat
  if type(version) == 'number' and version ~= 4 then
    error(('it has notebook format %d, and only 4 is supported. Convert it with: jupyter nbconvert --to notebook --nbformat 4 %s')
      :format(version, vim.fn.fnamemodify(path, ':t:S')), 0)
  elseif type(notebook) ~= 'table' or not vim.islist(notebook.cells) then
    error('it has no list of cells', 0)
  end
  local style = read_style(json_str, notebook)

  -- Assign IDs against a live "already used" set so malformed notebooks with
  -- duplicate IDs are repaired during load. The first valid occurrence wins.
  local existing_ids = {}
  local generated_ids = {}
  local cells = {}
  for i, nb_cell in ipairs(notebook.cells) do
    if type(nb_cell) ~= 'table' then
      error(('cell %d is damaged'):format(i), 0)
    end
    -- Source can be string or array of strings
    -- Trailing \n on last element means trailing blank line - preserve it
    local source = nb_cell.source
    if type(source) == 'table' then
      local is_text, text = pcall(table.concat, source, '')
      source = is_text and text
    end
    local is_foreign = not cell_types[nb_cell.cell_type]
    if is_foreign and source == nil then
      source = ''
    end

    -- Preserve the first valid cell ID, otherwise repair by generating a new one.
    local id = nb_cell.id
    if type(id) ~= 'string' or id == '' or existing_ids[id] then
      id = state_mod.generate_cell_id(existing_ids)
      generated_ids[id] = true
    end
    existing_ids[id] = true

    local cell = {
      id = id,
      type = is_foreign and 'raw' or nb_cell.cell_type,
      source = source,
      metadata = nb_cell.metadata or {},
      outputs = nb_cell.outputs,
      execution_count = nb_cell.execution_count,
      attachments = nb_cell.attachments,
    }
    if type(cell.source) ~= 'string' or type(cell.metadata) ~= 'table'
      or (cell.type == 'code' and type(cell.outputs or {}) ~= 'table') then
      error(('cell %d is damaged'):format(i), 0)
    end
    table.insert(cells, cell)
    for _, output in ipairs(cell.type == 'code' and cell.outputs or {}) do
      file_texts[output] = type(output.text) == 'string' and output.text or nil
      if output.data then
        file_texts[output.data] = true
      end
    end
    cell_ranks[cell.metadata] = key_ranks[nb_cell]
    if is_foreign then
      -- Without the metadata, since a value that refers to its weak key is never freed
      local fields = vim.tbl_extend('force', nb_cell, {})
      fields.metadata = nil
      copy_layout(nb_cell, fields)
      foreign_cells[cell.metadata] = { source = source, fields = fields }
    end
  end

  -- Extract notebook metadata, preserving ALL fields (Colab, Kaggle, widgets, etc.)
  local default = M.default_metadata()
  local nb_meta = notebook.metadata or {}
  local language = type(nb_meta) == 'table' and (nb_meta.language_info or {})
  if type(language) ~= 'table' or type(language.name or '') ~= 'string' then
    error('its metadata is damaged', 0)
  end
  local kernelspec = nb_meta.kernelspec
  if type(kernelspec) == 'table' and kernelspec.name then
    -- The default language is that of the default kernel. For another one it would be a guess.
    local name = kernelspec.language
    default.kernelspec.language = nil
    default.language_info = type(name) == 'string' and name ~= '' and { name = name } or nil
  end

  -- Start with all original metadata, then ensure required fields have defaults
  local metadata = vim.tbl_deep_extend('keep', nb_meta, {
    kernelspec = default.kernelspec,
    language_info = default.language_info,
  })
  styles[metadata] = style
  copy_layout(nb_meta, metadata)
  copy_layout(nb_meta.kernelspec, metadata.kernelspec)
  if metadata.language_info then
    copy_layout(nb_meta.language_info, metadata.language_info)
  end

  -- Auto-upgrade to nbformat 4.5 (cell IDs required per JEP 62)
  metadata.nbformat = notebook.nbformat or default.nbformat
  metadata.nbformat_minor = math.max(notebook.nbformat_minor or 0, 5)

  return cells, metadata, existing_ids, generated_ids
end

local line = vim.lpeg.C((1 - line_end) ^ 0 * line_end + (1 - line_end) ^ 1)
local source_lines = vim.lpeg.Ct(line ^ 0)

---Split source string into array of lines (matches nbformat/splitlines behavior)
---@param source string
---@return string[]
local function split_source(source)
  return source_lines:match(source)
end

---Check if an output has printed text that is not from the file
---@param output Output|nil
---@return boolean
local function is_new_text(output)
  return output ~= nil and output.output_type == 'stream' and type(output.text) == 'string'
    and file_texts[output] ~= output.text
end

---Get outputs as nbformat writes them: text as a list of lines, and text that was kept in parts (see append_output
---in output.lua) as one, unless a part ends without a line break. What is still as it was in the file stays like that.
---@param outputs Output[]
---@return Output[]
local function split_outputs(outputs)
  if #outputs == 0 then
    return outputs
  end
  local result, parts = {}, {}
  for i, output in ipairs(outputs) do
    local changes = {}
    if is_new_text(output) then
      table.insert(parts, output.text)
      if not (is_new_text(outputs[i + 1]) and outputs[i + 1].name == output.name and output.text:sub(-1) == '\n') then
        changes.text = setmetatable({ text = table.concat(parts) }, lines_mt)
        parts = {}
      end
    elseif output.data and not file_texts[output.data] then
      changes.data = vim.empty_dict()
      for mime, value in pairs(output.data) do
        local has_lines = mime:find('^text/') or mime == 'image/svg+xml' or mime == 'application/javascript'
        changes.data[mime] = has_lines and type(value) == 'string' and setmetatable({ text = value }, lines_mt) or value
      end
      copy_layout(output.data, changes.data)
    end
    if #parts == 0 then
      local saved = vim.tbl_extend('force', output, changes)
      copy_layout(output, saved)
      table.insert(result, saved)
    end
  end
  return result
end

---@param path string
---@return string|nil contents nil if the file cannot be read
local function read_all(path)
  local file = io.open(path, 'rb')
  local contents = file and file:read('*a')
  if file then
    file:close()
  end
  return contents
end

---Write a file and check every step. Not with writefile(): if closing the file fails, as with a full quota on a network
---folder, it returns 0 all the same, and under :silent! it raises no error either.
---@param path string
---@param contents string
---@return string|nil err
---@return boolean|nil unopened true if the file could not even be opened, so that nothing has changed
local function write_all(path, contents)
  local fd, err = vim.uv.fs_open(path, 'w', 438) -- 0666
  if not fd then
    return err, true
  end
  local pos = 0
  while not err and pos < #contents do
    local count
    count, err = vim.uv.fs_write(fd, contents:sub(pos + 1)) -- can write less than it was given
    pos = pos + (count or 0)
    err = count == 0 and 'EIO: i/o error' or err
  end
  if not err and vim.go.fsync then
    local _, fsync_err, name = vim.uv.fs_fsync(fd)
    if not vim.list_contains({ 'EINVAL', 'EROFS', 'ENOTSUP' }, name) then -- the file system does not have it
      err = fsync_err
    end
  end
  local _, close_err = vim.uv.fs_close(fd)
  return err or close_err
end

---@param err string an error of vim.uv, like "ENOSPC: no space left on device: /path"
---@return string
local function reason_of(err)
  local reason = err:match('^[^:]*: ([^:]+)') or err
  return (reason:gsub('Unknown system error %-122', 'disk quota exceeded')) -- libuv has no text for EDQUOT
end

---How the names of all backups of a file begin
---@param file string
---@return string
local function backup_prefix(file)
  local name = vim.fs.basename(file)
  -- With the number, a name must stay below 256 bytes
  return (#name > 230 and vim.fn.strcharpart(name, 0, 50) or name) .. '.'
end

---Find the newest backup that is still next to a notebook, because Neovim was killed while saving
---@param path string
---@return string|nil backup
local function find_backup(path)
  local file = vim.uv.fs_realpath(path) or path
  local dir, pattern = vim.fs.dirname(file), '^' .. vim.pesc(backup_prefix(file)) .. '%d+~$'
  local backup, newest = nil, 0
  for name in vim.fs.dir(dir) do
    local stat = name:match(pattern) and vim.uv.fs_stat(dir .. '/' .. name)
    -- An empty one is a backup of the emptied file
    if stat and stat.size > 0 and stat.mtime.sec + stat.mtime.nsec / 1e9 > newest then
      backup, newest = dir .. '/' .. name, stat.mtime.sec + stat.mtime.nsec / 1e9
    end
  end
  return backup and vim.fn.fnamemodify(backup, ':~:.')
end

---Copy a file next to itself, or to Neovim's own backup folder if that fails. Raises an error.
---@param file string
---@return string backup
local function back_up(file)
  local name = ('/%s%d~'):format(backup_prefix(file), vim.uv.hrtime())
  local copied, err
  for _, dir in ipairs({ vim.fs.dirname(file), vim.fn.stdpath('state') .. '/backup' }) do
    pcall(vim.fn.mkdir, dir, 'p')
    copied, err = vim.uv.fs_copyfile(file, dir .. name, { excl = true, ficlone = true })
    if copied then
      return dir .. name
    end
  end
  error(reason_of(err) .. ' for a backup. Free some space, or save elsewhere with :w /other/place.ipynb', 0)
end

---Bring back the old version of a file after a failed write
---@param backup string
---@param file string
---@param unopened boolean|nil see write_all()
---@return boolean success
local function restore(backup, file, unopened)
  local contents = read_all(backup)
  if not contents or unopened then
    return contents ~= nil and read_all(file) == contents
  end
  -- Renaming comes second because it loses hard links and the owner. But it needs no space, which other programs may have
  -- used up in the meantime.
  return not write_all(file, contents) or vim.uv.fs_rename(backup, file) == true
end

---Write a file, and keep a backup of the old version until that has succeeded: a full disk or a lost connection can
---end a write halfway. The file is not replaced by a new one, because that loses hard links, the owner and access
---rights, and programs that watch the file lose sight of it. Raises an error without a stack trace.
---@param path string
---@param contents string
local function write_file(path, contents)
  local target = vim.uv.fs_realpath(path) or vim.fn.resolve(path) -- realpath fails for a link to a missing file
  local old, stat_err, stat_name = vim.uv.fs_stat(target)
  if not old and stat_name ~= 'ENOENT' then
    error(reason_of(stat_err), 0)
  end
  local backup = old and old.type == 'file' and back_up(target)

  -- Like Neovim, :write! makes a read-only file writable for a moment, if it belongs to the user
  local made_writable = old
    and vim.v.cmdbang == 1
    and vim.fn.filewritable(target) == 0
    and vim.uv.fs_chmod(target, bit.bor(old.mode, 128))

  local err, unopened = write_all(path, contents)
  if err then
    err = reason_of(err)
    if not old and not unopened then
      vim.uv.fs_unlink(target)
    elseif backup and restore(backup, target, unopened) then
      err = err .. '. The file on disk is unchanged'
    elseif backup then
      err = ('%s. %s is damaged, its old version is in %s'):format(err, target, backup)
      backup = nil
    end
  end

  if made_writable then
    vim.uv.fs_chmod(target, old.mode)
  end
  if backup then
    vim.uv.fs_unlink(backup)
  end
  if err then
    error(err, 0)
  end
end

---Write cells back to .ipynb format. Raises an error if that fails.
---@param path string Path to write to
---@param cells Cell[]
---@param metadata table|nil Notebook metadata
function M.write_ipynb(path, cells, metadata)
  -- Collect existing IDs for collision avoidance (safety net for missing IDs)
  local existing_ids = {}
  for _, cell in ipairs(cells) do
    if cell.id then
      existing_ids[cell.id] = true
    end
  end

  local nb_cells = {}
  for _, cell in ipairs(cells) do
    -- Use existing ID, or generate if missing (safety net)
    local id = cell.id
    if not id then
      id = state_mod.generate_cell_id(existing_ids)
      existing_ids[id] = true
    end

    local nb_cell = {
      id = id,
      cell_type = cell.type,
      source = split_source(cell.source),
      metadata = ensure_dict(cell.metadata),
    }

    if cell.type == 'code' then
      nb_cell.outputs = split_outputs(cell.outputs or {})
      nb_cell.execution_count = cell.execution_count or vim.NIL -- required by nbformat, null if never run
    else
      -- nbformat does not allow attachments on code cells
      nb_cell.attachments = cell.attachments
    end

    local foreign = cell.type == 'raw' and foreign_cells[cell.metadata]
    if foreign then
      local source = cell.source ~= foreign.source and nb_cell.source or foreign.fields.source
      nb_cell = vim.tbl_extend('force', foreign.fields, { id = id, metadata = nb_cell.metadata, source = source })
      copy_layout(foreign.fields, nb_cell)
    end

    key_ranks[nb_cell] = cell_ranks[cell.metadata]
    table.insert(nb_cells, nb_cell)
  end

  local default = M.default_metadata()

  -- Preserve ALL metadata fields (Colab, Kaggle, widgets, custom fields, etc.)
  -- Only nbformat/nbformat_minor are top-level; everything else goes in metadata
  local nb_metadata = {}
  if metadata then
    for k, v in pairs(metadata) do
      if k ~= 'nbformat' and k ~= 'nbformat_minor' then
        nb_metadata[k] = v
      end
    end
    copy_layout(metadata, nb_metadata)
  end

  -- Ensure required fields have defaults
  if not nb_metadata.kernelspec then
    nb_metadata.kernelspec = default.kernelspec
    nb_metadata.language_info = nb_metadata.language_info or default.language_info
  end

  local notebook = {
    cells = nb_cells,
    metadata = ensure_dict(nb_metadata),
    nbformat = metadata and metadata.nbformat or default.nbformat,
    nbformat_minor = metadata and metadata.nbformat_minor or default.nbformat_minor,
  }

  local style = styles[metadata] or nbformat_style
  key_ranks[notebook] = style.rank
  local parts = {}
  encode_json(notebook, style.newline, style, parts)
  table.insert(parts, style.eof)
  local json_str = table.concat(parts)

  write_file(path, json_str)
  return vim.fn.sha256(json_str)
end

---@param line string
---@return boolean
local function looks_like_marker(line)
  return (line:find('^# <<ipynb_nvim:%w+>> *$') or line:find('^# <</ipynb_nvim>> *$')) ~= nil
end

---Get the lines that the notebook buffer has for the text of a cell. A line that looks like a cell marker gets a
---space at its end there, or one more, so that it is not taken for one.
---@param lines string[]
---@return string[]
function M.to_facade_lines(lines)
  return vim.tbl_map(function(line) return looks_like_marker(line) and line .. ' ' or line end, lines)
end

---Get the text of a cell from its lines in the notebook buffer
---@param lines string[]
---@return string[]
function M.from_facade_lines(lines)
  return vim.tbl_map(function(line) return looks_like_marker(line) and line:gsub(' $', '') or line end, lines)
end

---Convert cells to facade format with explicit start/end delimiters
---Uses custom format: # <<ipynb_nvim:code>>, # <<ipynb_nvim:markdown>>, # <<ipynb_nvim:raw>>
---End marker: # <</ipynb_nvim>>
---@param cells Cell[]
---@return string[]
function M.cells_to_jupytext(cells)
  local lines = {}

  for i, cell in ipairs(cells) do
    -- Add blank line between cells (except before first)
    if i > 1 then
      table.insert(lines, '')
    end

    -- Cell start marker
    table.insert(lines, '# <<ipynb_nvim:' .. cell.type .. '>>')

    -- Cell content (no prefix needed - we have explicit end markers)
    vim.list_extend(lines, M.to_facade_lines(vim.split(cell.source, '\n', { plain = true })))

    -- Cell end marker
    table.insert(lines, '# <</ipynb_nvim>>')
  end

  -- Add trailing blank line so last cell output can be scrolled into view
  table.insert(lines, '')

  return lines
end

---Parse facade format back into cells
---Custom format: # <<ipynb_nvim:code>>, # <<ipynb_nvim:markdown>>, # <<ipynb_nvim:raw>>
---End marker: # <</ipynb_nvim>>
---@param lines string[]
---@return Cell[]
function M.jupytext_to_cells(lines)
  local cells = {}
  local current_cell = nil
  local content_lines = {}

  local function save_current_cell()
    if current_cell then
      -- Join content lines - trailing newline represents a blank last line
      current_cell.source = table.concat(M.from_facade_lines(content_lines), '\n')
      table.insert(cells, current_cell)
    end
  end

  for _, line in ipairs(lines) do
    -- Check for cell start marker: # <<ipynb_nvim:type>>
    local cell_type = line:match('^# <<ipynb_nvim:(%w+)>>$')

    -- Check for cell end marker: # <</ipynb_nvim>>
    local is_end = line:match('^# <</ipynb_nvim>>$')

    if cell_type then
      -- Save previous cell if any
      save_current_cell()

      -- Start new cell
      current_cell = {
        type = cell_type,
        source = '',
        metadata = {},
        outputs = cell_type == 'code' and {} or nil,
      }
      content_lines = {}
    elseif is_end then
      -- End current cell
      save_current_cell()
      current_cell = nil
      content_lines = {}
    elseif current_cell then
      table.insert(content_lines, line)
    end
  end

  -- Save last cell if not properly closed
  save_current_cell()

  return cells
end

---Fill the buffer of an open notebook again, which Neovim empties for a reload.
---@param state NotebookState
local function show_notebook(state)
  -- :edit! unloads the buffer first, which detaches its highlighter.
  if not vim.treesitter.highlighter.active[state.facade_buf] then
    require('ipynb').start_highlighter(state.facade_buf)
  end
  -- Like opening, reloading starts a fresh undo history: undo only restores
  -- text, so undoing past a reload would bring back the old cells without
  -- their outputs and metadata.
  local undolevels = vim.bo[state.facade_buf].undolevels
  vim.bo[state.facade_buf].undolevels = -1
  state.undo = nil
  require('ipynb.facade').refresh(state)
  vim.bo[state.facade_buf].undolevels = undolevels
  state_mod.mark_if_unsaved(state)
end

---Replace the document of an open notebook in place.
---The kernel's message callbacks hold the state object, so reloading must keep
---it rather than build a new one: a fresh state would strand the kernel.
---@param state NotebookState
---@param cells Cell[]
---@param metadata table
---@param cell_ids table<string, boolean>
---@param generated_ids table<string, boolean> IDs generated on read, not in the file
local function reload_notebook(state, cells, metadata, cell_ids, generated_ids)
  -- An open edit float points at a cell index and line range of the outgoing
  -- document. Unsynced edits in it would have marked the facade modified, so
  -- getting here means the user chose to reload over them.
  require('ipynb.edit').discard(state)
  require('ipynb.images').clear_all_images(state)

  local old_by_id = {}
  for _, cell in ipairs(state.cells) do
    if cell.id then
      old_by_id[cell.id] = cell
    end
  end

  -- A file without cell IDs (nbformat < 4.5, until it is first saved from
  -- here) gets fresh random IDs on every read, which would match nothing and
  -- misroute output from cells still running. Give each such cell the ID of
  -- the next unmatched old cell with the same source, in document order.
  -- Generated IDs were never on disk, so replacing them is safe.
  local unmatched = {}
  for _, cell in ipairs(state.cells) do
    if cell.id and not cell_ids[cell.id] then
      unmatched[#unmatched + 1] = cell
    end
  end
  local next_old = 1
  for _, cell in ipairs(cells) do
    if generated_ids[cell.id] then
      for i = next_old, #unmatched do
        if unmatched[i].source == cell.source then
          cell_ids[cell.id] = nil
          cell.id = unmatched[i].id
          cell_ids[cell.id] = true
          next_old = i + 1
          break
        end
      end
    end
  end

  local kernel_mod = require('ipynb.kernel')
  kernel_mod.forget_cut_cells(state)
  local any_dropped = false
  for _, cell in ipairs(cells) do
    local old = cell.id and old_by_id[cell.id]
    if old and old.type == cell.type then
      old_by_id[cell.id] = nil
      local shown, dropped = kernel_mod.hand_over_runs(state, old, cell)
      any_dropped = any_dropped or dropped
      local same_run = old.source == cell.source and old.execution_count == cell.execution_count
      if same_run then
        cell.execution_duration_ms = old.execution_duration_ms
      end
      -- Outputs produced since the last save exist only in memory: keep them
      -- while the code that produced them is unchanged. Otherwise disk wins.
      local keep = shown or (old.outputs_unsaved and old.source == cell.source)
      if keep then
        cell.outputs = old.outputs
        cell.execution_count = old.execution_count
        cell.execution_duration_ms = old.execution_duration_ms
        cell.outputs_unsaved = old.outputs_unsaved or old.source ~= cell.source
        cell._stream_state = old._stream_state
      elseif same_run and #(cell.outputs or {}) == #(old.outputs or {}) then
        -- The kernel can still change what a display shows
        for i, output in ipairs(cell.outputs or {}) do
          setmetatable(output, getmetatable(old.outputs[i]))
        end
      end
      -- A finished run that is still on display can print more
      if not cell.run and (keep or same_run) then
        cell.run, cell.last_run, cell.run_sources = old.run, old.last_run, old.run_sources
      end
    end
  end
  for _, old in pairs(old_by_id) do
    any_dropped = select(2, kernel_mod.hand_over_runs(state, old)) or any_dropped
  end

  state.cells = cells
  state.metadata = metadata
  state.metadata_unsaved = nil
  state.cell_ids = cell_ids

  local language = require('ipynb.kernel').get_language(state)
  vim.b[state.facade_buf].ipynb_language = language
  if language ~= state.shadow_lang then
    local shadow = require('ipynb.lsp.shadow')
    shadow.remove(state)
    shadow.create_shadow(state)
  end

  show_notebook(state)
  if any_dropped then
    vim.notify('Dropped the output of a run: its code is not in the file any more', vim.log.levels.WARN)
  end
end

---Show why a notebook was not read or written. Unlike error(), this adds no stack
---trace, and it also makes the command fail in scripts.
---@param message string
local function show_error(message)
  vim.api.nvim_echo({ { message } }, true, { err = true })
end
M.show_error = show_error

---Run a write command in a buffer. If it fails, get only the reason, without stack traces and the names of
---nested commands.
---@param buf number
---@param cmd table see nvim_cmd()
---@return string|nil err
function M.try_write(buf, cmd)
  local ok, err
  vim.api.nvim_buf_call(buf, function() ok, err = pcall(vim.cmd, cmd) end)
  return not ok and err:gsub('\nstack traceback.*', ''):gsub('^.*Vim%b():', ''):gsub('^Vim:', '') or nil
end

---Run a write command in a buffer, and show why if it fails
---@param buf number
---@param cmd table see nvim_cmd()
function M.run_write(buf, cmd)
  local err = M.try_write(buf, cmd)
  if err then
    show_error(err)
  end
end

---Read a notebook file, or create an empty notebook if there is none. Raises an error
---like M.read_ipynb().
---@param path string Path to .ipynb file
---@param existing NotebookState|nil The notebook, if it is already open
---@return string|nil disk_hash, Cell[], table metadata, table<string, boolean> cell_ids, table<string, boolean> generated_ids
local function load_file(path, existing)
  local contents
  local _, _, missing = vim.uv.fs_stat(path)
  if missing ~= 'ENOENT' then
    local ok, lines = pcall(vim.fn.readfile, path, 'b')
    if not ok then
      error('it cannot be read. Check its permissions', 0)
    end
    contents = table.concat(lines, '\n')
  end
  local disk_hash = contents and vim.fn.sha256(contents)
  if contents and contents:find('%S') then
    return disk_hash, M.read_ipynb(path, contents)
  end

  -- The file of an open notebook can be gone or empty only for a moment, while another program writes it
  if existing and disk_hash ~= existing.disk_hash then
    error(contents and 'it is empty' or 'it no longer exists', 0)
  end
  local backup = contents and find_backup(path)
  if backup then
    -- Not with vim.notify(), because a notification can cut off the name of the backup
    local message = ('%s is empty. An older version is in %s'):format(vim.fn.fnamemodify(path, ':t'), backup)
    vim.api.nvim_echo({ { message, 'WarningMsg' } }, true, {})
  else
    vim.notify('New notebook: ' .. vim.fn.fnamemodify(path, ':t'), vim.log.levels.INFO)
  end
  local cells, metadata, cell_ids = M.create_empty_notebook()
  return disk_hash, cells, metadata, cell_ids, vim.deepcopy(cell_ids)
end

---Open a notebook file (or create new if doesn't exist)
---@param buf number Buffer to populate
---@param path string Path to .ipynb file
function M.open_notebook(buf, path)
  require('ipynb').ensure_parser()

  -- In `:bdelete | edit` the cleanup for an unlisted notebook has not run yet (see facade.create)
  if not vim.b[buf].ipynb_language then
    state_mod.remove(buf)
  end

  -- BufReadCmd re-fires on an open notebook when it is reloaded from disk
  -- (:edit!, or autoread after an external change).
  local existing = state_mod.notebooks[buf]
  local stat = vim.uv.fs_stat(path)
  local ok, disk_hash, cells, metadata, cell_ids, generated_ids = pcall(load_file, path, existing)
  if not ok then
    local reason = vim.fn.fnamemodify(path, ':t') .. (' was not %s: %s'):format(existing and 'reloaded' or 'opened', disk_hash)
    if not existing then
      vim.b[buf].ipynb_load_error = reason
      M.protect(buf)
      local backup = find_backup(path)
      show_error(backup and reason .. '. An older version is in ' .. backup or reason)
      return
    end
    -- Keep the notebook as it was. It counts as modified, because the file is different.
    existing.reload_failed = true
    require('ipynb.images').clear_all_images(existing)
    show_notebook(existing)
    -- Later, because an error now would make :checktime in a script restore the text a second time
    vim.schedule(function()
      show_error(reason .. '. The notebook stays as it was. Use :e! when the file is repaired')
    end)
    return
  end

  if existing then
    existing.disk_hash = disk_hash
    existing.reload_failed = nil
    reload_notebook(existing, cells, metadata, cell_ids, generated_ids)
    M.note_file_time(buf, stat)
    return
  end

  -- Create state
  local state = state_mod.create(path)
  state.disk_hash = disk_hash
  state.cells = cells
  state.metadata = metadata
  state.cell_ids = cell_ids

  -- Create facade buffer
  local facade = require('ipynb.facade')
  facade.create(state, buf)

  -- Register state
  state_mod.register(state)

  -- Setup cells and visuals
  local cells_mod = require('ipynb.cells')
  cells_mod.place_markers(state)

  local visuals = require('ipynb.visuals')
  visuals.render_all(state)

  -- Setup active cell tracking (throttled, once per buffer)
  visuals.setup_active_tracking(state)

  -- Render existing outputs (including images)
  local output = require('ipynb.output')
  output.render_all(state)

  -- Setup keymaps
  local keymaps = require('ipynb.keymaps')
  keymaps.setup_facade_keymaps(state)

  -- Setup buffer-local commands
  local commands = require('ipynb.commands')
  commands.setup_buffer(state)
end

---Let Neovim note the time of the notebook's file, so that it does not take what is there now for a change by another
---program. `:write` does that, and M.save_notebook() leaves the file alone meanwhile. Later, because no autocommand runs
---inside this one.
---@param buf number
---@param stat table|nil Only if the file is still like this
function M.note_file_time(buf, stat)
  vim.schedule(function()
    if not vim.api.nvim_buf_is_loaded(buf) then return end
    local name = vim.api.nvim_buf_get_name(buf)
    local now = vim.uv.fs_stat(name) -- Without a file, Neovim would no longer look if there is one again
    -- M.save_notebook() is only called for these names (see init.lua)
    if now and name:match('%.ipynb$') and (not stat or vim.deep_equal(now.mtime, stat.mtime)) then
      noting_time = true
      pcall(vim.api.nvim_buf_call, buf, function() vim.cmd('silent! lockmarks write') end)
      noting_time = false
    end
  end)
end

---Check if Neovim runs a command with `:silent`. Only its own variable says so.
---@return boolean
local function is_silent()
  local ok, silent = pcall(function()
    local ffi = require('ffi')
    ffi.cdef('int msg_silent;')
    return ffi.C.msg_silent ~= 0
  end)
  return ok and silent
end

---Save a notebook when its text has not changed for half a second
---@param buf number
local function save_after_typing(buf)
  local silent = is_silent()
  vim.schedule(function() -- when Neovim is done with this write, which also changes the tick
    local tick = vim.api.nvim_buf_is_loaded(buf) and vim.api.nvim_buf_get_changedtick(buf)
    vim.defer_fn(function()
      local state = state_mod.get(buf)
      if state and vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified and vim.api.nvim_buf_get_changedtick(buf) == tick then
        M.run_write(state.edit_state and state.edit_state.buf or buf, { cmd = 'write', mods = { silent = silent } })
      end
    end, 500)
  end)
end

---Check if a path is that of the notebook. Neovim passes the short name of the buffer for its own file. Any other name counts
---as a copy, unless it leads to the same existing file (through a symlink).
---@param buf number
---@param path string
---@return boolean
local function is_own_file(buf, path)
  local real = vim.uv.fs_realpath(path)
  return path == vim.fn.bufname(buf) or (real ~= nil and real == vim.uv.fs_realpath(vim.api.nvim_buf_get_name(buf)))
end

---Save a notebook file
---@param buf number Buffer number
---@param path string Path to save to
---@param bang boolean Overwrite the notebook's own file even if another program has changed it
---@return string|nil err Why it was not saved
---@return boolean|nil later It will be saved later
local function save(buf, path, bang)
  local state = state_mod.get(buf)
  if not state then
    local reason = vim.b[buf].ipynb_load_error
    return reason and 'Not saved, because ' .. reason or 'No notebook state found for buffer'
  end

  -- Without its cells, the buffer shows something else, like the raw file after `:noautocmd edit`
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if #M.jupytext_to_cells(lines) == 0 and (#state.cells > 0 or table.concat(lines) ~= '') then
    return 'Not saved, because this buffer does not show the notebook. Load it with :e!'
  end

  local source_file = is_own_file(buf, path)
  if source_file and vim.fn.getfsize(path) > 2e5 and require('ipynb.edit').is_typing() then
    save_after_typing(buf) -- it takes too long to do it for each key
    return nil, true
  end
  if source_file and not bang then
    local current = vim.fn.filereadable(path) == 1
      and vim.fn.sha256(table.concat(vim.fn.readfile(path, 'b'), '\n')) or nil
    if current ~= state.disk_hash then
      return 'Notebook changed on disk. Reload it or use :write! to overwrite.'
    end
  end

  -- Sync cells from facade buffer
  local cells_mod = require('ipynb.cells')
  cells_mod.sync_cells_from_facade(state)
  cells_mod.place_markers(state)  -- Refresh extmarks after sync

  -- Write to file
  require('ipynb.kernel').fill_language(state)
  local ok, hash = pcall(M.write_ipynb, path, state.cells, state.metadata)
  if not ok then
    if source_file then
      -- Otherwise :wq would close a notebook without changes, even if its file is gone
      vim.bo[buf].modified = true
      M.note_file_time(buf) -- restoring the file changed it
    end
    return 'Not saved: ' .. hash
  end

  -- After writing a copy (:w other.ipynb) the notebook itself is still unsaved
  if not source_file then return end
  state.disk_hash = hash

  -- Mark buffer as saved
  vim.bo[buf].modified = false
  for _, cell in ipairs(state.cells) do
    cell.outputs_unsaved = nil
  end
  state.metadata_unsaved = nil
  state.reload_failed = nil
  vim.b[buf].ipynb_not_saved = nil
end

---Save a notebook file for BufWriteCmd
---@param buf number Buffer number
---@param path string|nil Path to save to (defaults to the buffer's name)
function M.save_notebook(buf, path)
  if noting_time then return end
  path = path or vim.fn.bufname(buf)
  local err, later = save(buf, path, vim.v.cmdbang == 1)
  if err then
    vim.b[buf].ipynb_not_saved = err
    show_error(err)
  elseif not later and not is_silent() then -- a plugin for notifications would show it all the same
    vim.notify('Saved notebook: ' .. path, vim.log.levels.INFO)
  end
end

---Check if writing a buffer to a file is to save a notebook
---@param buf number The buffer of a notebook or of a cell
---@param path string The name of the buffer, or another file
---@return boolean
local function is_for_notebook(buf, path)
  return (vim.uv.fs_realpath(path) or path):match('%.ipynb$') ~= nil -- also through a link with another name
    or vim.b[buf].ipynb_is_edit_buffer and path == vim.fn.bufname(buf) or false
end

---@param buf number
---@param encoding string
local function set_encoding(buf, encoding)
  if vim.bo[buf].fileencoding == encoding then return end
  local modified, modifiable = vim.bo[buf].modified, vim.bo[buf].modifiable
  vim.bo[buf].modifiable = true -- or the option cannot be set
  vim.bo[buf].fileencoding = encoding
  vim.bo[buf].modifiable = modifiable
  vim.bo[buf].modified = modified -- another encoding counts as a change
end

-- Only this one value means that the notebook is saved. Neovim would take the result of a function that raised an error for
-- success.
local CONVERT = "v:lua.require'ipynb.io'.convert() isnot# 'saved'"
local user_charconvert = ''

---Set the options that keep Neovim from writing the text of a notebook's buffer to a file again if something has changed them
local function keep_options()
  if vim.o.charconvert ~= CONVERT then
    user_charconvert, vim.o.charconvert = vim.o.charconvert, CONVERT
  end
  for buf, state in pairs(state_mod.notebooks) do
    for _, b in ipairs({ buf, state.edit_state and state.edit_state.buf }) do
      if vim.api.nvim_buf_is_valid(b) then set_encoding(b, 'ipynb-' .. b) end
    end
  end
end

---Make sure that the text of a notebook's buffer never gets into a notebook file. BufWriteCmd does not run inside another
---autocommand, unless that has ++nested, nor after :noautocmd. Neovim then writes the text itself, and many people save
---automatically like that. But it leaves a file in an encoding that it does not know to 'charconvert'.
---@param buf number The buffer of a notebook or of a cell
function M.protect(buf)
  set_encoding(buf, 'ipynb-' .. buf)
  vim.bo[buf].undofile = false -- Nothing reads it
  vim.bo[buf].backupcopy = 'yes' -- With "auto", Neovim can rename a file first, and M.convert() would not see that it exists
  -- write_file() makes its own backup. Neovim's would replace the file even if save() has refused to touch it.
  vim.opt.backupskip:append('*.ipynb')
  keep_options()
  local options = vim.api.nvim_create_augroup('NotebookOptions', { clear = true })
  vim.api.nvim_create_autocmd('OptionSet', { group = options, pattern = { 'charconvert', 'fileencoding' }, callback = keep_options })
  -- OptionSet does not come either inside another autocommand. So look again when Neovim is idle, and before each key, because
  -- it is not idle while more keys are waiting.
  vim.api.nvim_create_autocmd('SafeState', { group = options, callback = keep_options })
  vim.on_key(function() keep_options() end, vim.api.nvim_create_namespace('ipynb_options'))

  -- Any other file gets the text without that detour. For notebooks BufWriteCmd and the like run instead of these events.
  local group = vim.api.nvim_create_augroup('NotebookOtherFile' .. buf, { clear = true })
  local function restore_encoding()
    if vim.api.nvim_buf_is_valid(buf) then set_encoding(buf, 'ipynb-' .. buf) end
  end
  vim.api.nvim_create_autocmd({ 'BufWritePre', 'FileWritePre', 'FileAppendPre' }, {
    group = group,
    buffer = buf,
    callback = function(args)
      if is_for_notebook(buf, args.file) then return end
      set_encoding(buf, '')
      vim.schedule(restore_encoding) -- if the write fails, the events below do not come
    end,
  })
  vim.api.nvim_create_autocmd({ 'BufWritePost', 'FileWritePost', 'FileAppendPost' }, {
    group = group,
    buffer = buf,
    callback = restore_encoding,
  })
end

local unsaved ---@type number|nil

---Called when Neovim has just reset 'modified' of a buffer that is not saved yet, because that changes b:changedtick
function M.on_reset()
  vim.bo[unsaved].modified = true
end

---Let a buffer stay modified, although Neovim takes it for written when M.convert() is done
---@param buf number
local function stay_modified(buf)
  local watcher = "(b:, 'changedtick', \"v:lua.require'ipynb.io'.on_reset\")"
  local function call(name) vim.api.nvim_buf_call(buf, function() vim.cmd('call ' .. name .. watcher) end) end
  unsaved = buf
  call('dictwatcheradd')
  vim.schedule(function()
    if vim.api.nvim_buf_is_valid(buf) then call('dictwatcherdel') end
  end)
end

-- Nothing tells `:write! file` and `:write! >> file` apart here
local EXISTS = 'Not written, because the file exists. Use :write without :noautocmd, or ++nested in an autocommand'

---Check if a file is an older copy of a notebook, which can be overwritten without asking
---@param buf number
---@param path string
---@return boolean
local function is_copy(buf, path)
  local contents, state = read_all(path), state_mod.get(buf)
  for _, cell in ipairs(contents and state and state.cells or {}) do
    if contents:find('"id"%s*:%s*"' .. vim.pesc(cell.id) .. '"') then return true end
  end
  return false
end

---Write what Neovim wants to write from the buffer of a notebook or of a cell
---@param buf number
---@param source string The text of the buffer, or a part of it
---@param path string The file for it
---@return string|nil err
local function write_for_neovim(buf, source, path)
  local count = #vim.fn.readfile(source)
  local part = count > 0 and count < vim.api.nvim_buf_line_count(buf) -- 0 for an empty buffer
  if not is_for_notebook(buf, path) then
    -- Plugins overwrite their files in Neovim's own temporary folder, for example to run a linter
    if vim.uv.fs_stat(path) and not vim.startswith(path, vim.fs.dirname(source) .. '/') then return EXISTS end
    return write_all(path, read_all(source))
  elseif part then
    return 'Only the whole notebook can be written'
  end

  local edit = require('ipynb.edit')
  local state = vim.b[buf].ipynb_is_edit_buffer and edit.find_cell(buf)
  if not state then
    if vim.uv.fs_stat(path) and not is_own_file(buf, path) and not is_copy(buf, path) then return EXISTS end
    local err, later = save(buf, path, false)
    if later then stay_modified(buf) end
    return err
  end
  local own = path == vim.fn.bufname(buf)
  local writable = vim.fn.filewritable(state.source_path) == 1 or not vim.uv.fs_stat(state.source_path)
  if own and (vim.bo[state.facade_buf].readonly or not writable) then
    return 'Not saved, because the notebook is read-only. Use :write! to save it'
  end
  -- With `!`, because Neovim has already checked if it may overwrite another file, and would ask here if the notebook was
  -- changed by another program. save() refuses in that case.
  local err = edit.write(state, buf, path, true, true)
  if err then
    return vim.b[state.facade_buf].ipynb_not_saved or err
  end
  if own and vim.bo[state.facade_buf].modified then stay_modified(buf) end
end

---Write a file for 'charconvert'. Neovim has written the text of a buffer to another file, and wants it to be converted.
---@return "saved"|nil
function M.convert()
  local source, path = vim.v.fname_in, vim.v.fname_out
  local buf = tonumber(vim.v.charconvert_to:match('^ipynb%-(%d+)$'))
  if vim.v.charconvert_from:match('^ipynb%-') then
    return not write_all(path, read_all(source)) and 'saved' or nil -- to compare a file with the buffer
  elseif not buf then
    return user_charconvert ~= '' and vim.api.nvim_eval('0 == (' .. user_charconvert .. ')') == 1 and 'saved' or nil
  elseif noting_time then
    return
  end

  local rights, now = vim.uv.fs_stat(source), vim.uv.fs_stat(path)
  local ok, err = pcall(write_for_neovim, buf, source, path)
  if rights and now and bit.band(rights.mode, 128) == 0 and bit.band(now.mode, 128) ~= 0 then
    vim.uv.fs_chmod(path, bit.band(now.mode, bit.bnot(128))) -- `!` has made a read-only file writable
  end
  if ok and not err then return 'saved' end
  err = ok and err or 'Not saved: ' .. err

  -- Once, because the next automatic save can come with the next key
  local state = vim.b[buf].ipynb_is_edit_buffer and require('ipynb.edit').find_cell(buf)
  local notebook = state and state.facade_buf or buf
  if err ~= vim.b[notebook].ipynb_not_saved then
    vim.b[notebook].ipynb_not_saved = err
    vim.schedule(function() show_error(err) end)
  end
end

return M

-- Tests for figures: the size they are drawn at, and the ids that link them to their images

local h = require('tests.helpers')

print('=' .. string.rep('=', 59))
print('Running figure tests')
print('=' .. string.rep('=', 59))

-- Stand-in for the parts of snacks.nvim that talk to the terminal and load images.
-- A cell on screen is 10x20 pixels.
local requests, loads, sizes = {}, 0, {}
package.loaded.snacks = { image = {
  placement = {},
  terminal = {
    env = function() return { placeholders = true } end,
    size = function() return { cell_width = 10, cell_height = 20 } end,
    request = function(request) table.insert(requests, request) end,
  },
  image = { new = function(path)
    loads = loads + 1
    local width, height = unpack(sizes[vim.fn.readfile(path)[1]])
    return {
      id = 1000 + width, info = { size = { width = width, height = height } },
      failed = function() return false end, ready = function() return true end,
    }
  end },
} }

local function text(s)
  return { output_type = 'stream', name = 'stdout', text = s }
end

---@param columns number Width on screen
---@param rows number Height on screen
local function figure(columns, rows)
  local content = columns .. 'x' .. rows
  sizes[content] = { columns * 10, rows * 20 }
  return {
    output_type = 'display_data',
    metadata = vim.empty_dict(),
    data = { ['image/png'] = vim.base64.encode(content) },
  }
end

---Open a notebook with one code cell for each given list of outputs, in the only window
local function open_with_outputs(outputs)
  vim.cmd('silent! tabonly | silent! only')
  local cells = {}
  for i, cell_outputs in ipairs(outputs) do
    cells[i] = {
      cell_type = 'code', id = 'cell-' .. i, metadata = vim.empty_dict(), execution_count = i,
      source = 'x = ' .. i, outputs = cell_outputs,
    }
  end
  local path = vim.fn.tempname() .. '.ipynb'
  local notebook = { cells = cells, metadata = vim.empty_dict(), nbformat = 4, nbformat_minor = 5 }
  vim.fn.writefile({ vim.json.encode(notebook) }, path)
  local state = h.open_notebook_path(path)
  requests, loads = {}, 0
  return state
end

---What is drawn under each cell. A figure is its size in columns x rows.
local function drawn(state)
  local ns = vim.api.nvim_create_namespace('notebook_outputs')
  local cells = {}
  for i, cell in ipairs(state.cells) do
    local mark = vim.api.nvim_buf_get_extmark_by_id(state.facade_buf, ns, cell.output_extmark, { details = true })
    local parts, last = {}, nil
    for row = 2, #mark[3].virt_lines do -- the first row is the separator
      local content, group = unpack(mark[3].virt_lines[row][1])
      if group:match('^IpynbImage') then
        if group ~= last then table.insert(parts, { vim.fn.strdisplaywidth(content), 0 }) end
        parts[#parts][2] = parts[#parts][2] + 1
      else
        table.insert(parts, { content })
      end
      last = group
    end
    cells[i] = table.concat(vim.tbl_map(function(part) return table.concat(part, 'x') end, parts), '/')
  end
  return table.concat(cells, ', ')
end

---The highlight group, and the image and placement id in its colors, of all figures
local function ids(state)
  local result = {}
  for _, cell in ipairs(state.cells) do
    for _, entry in ipairs(state.images[cell.id] or {}) do
      local group = 'IpynbImage' .. entry.placement_id
      local hl = vim.api.nvim_get_hl(0, { name = group })
      table.insert(result, ('%s %s %s'):format(group, hl.fg, hl.sp))
    end
  end
  return table.concat(result, ', ')
end

h.run_test('figures_keep_their_ids_when_the_color_scheme_changes', function()
  local state = open_with_outputs({ { text('A'), figure(20, 5), figure(30, 6) }, { figure(20, 5) } })
  local before = ids(state)
  h.assert_true(before:match('^IpynbImage(%d+) 1200 %1, IpynbImage(%d+) 1300 %2, IpynbImage(%d+) 1200 %3$') ~= nil, before)
  for _, command in ipairs({ 'colorscheme habamax', 'set background=light', 'colorscheme default' }) do
    vim.cmd(command)
    h.assert_eq(ids(state), before, 'After :' .. command)
  end
end)

local function count_groups()
  return #vim.tbl_filter(function(name)
    return name:match('^IpynbImage%d') ~= nil
  end, vim.fn.getcompletion('IpynbImage', 'highlight'))
end

h.run_test('drawing_figures_again_makes_no_new_highlight_groups', function()
  local state = open_with_outputs({ { figure(20, 5), figure(30, 6) }, { figure(20, 5) } })
  local groups, before = count_groups(), ids(state)
  for _ = 1, 20 do
    require('ipynb.output').render_all(state)
    h.assert_eq(ids(state), before, 'Each figure should keep its ids')
  end
  h.feedkeys('dd')
  h.feedkeys('p')
  h.feedkeys('\\kc')
  vim.cmd('silent write | edit!')
  h.assert_eq(count_groups(), groups)
end)

h.run_test('an_output_window_never_shows_the_figure_of_another_cell', function()
  local state = open_with_outputs({ { figure(20, 5) }, {} })
  local output = require('ipynb.output')
  local shown = state.images['cell-1'][1].placement_id
  output.open_output_float(state, 1)
  output.clear_outputs(state, 1)
  output.append_output(state.cells[2], figure(30, 6))
  output.render_outputs(state, 2)
  local id = state.images['cell-2'][1].placement_id
  vim.cmd('close')
  h.assert_true(id ~= shown, 'The figure of cell 2 would appear in the output window of cell 1')
end)

h.run_test('max_width_limits_the_width_of_figures', function()
  local images = require('ipynb.config').get().images
  images.max_width = 25
  local ok, err = pcall(function()
    h.assert_eq(drawn(open_with_outputs({ { figure(50, 10), figure(20, 5) } })), '25x5/20x5')
    images.max_width = 1000
    h.assert_eq(drawn(open_with_outputs({ { figure(200, 10) } })), '78x4', 'The window is still a limit')
  end)
  images.max_width = nil
  assert(ok, err)
end)

local success = h.summary()
if success then
  vim.cmd('qa!')
else
  vim.cmd('cquit 1')
end

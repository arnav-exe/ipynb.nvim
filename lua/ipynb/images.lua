-- ipynb/images.lua - Image output rendering using snacks.nvim
-- Uses vendored placeholder generation for true text/image interleaving in virt_lines

local M = {}

--------------------------------------------------------------------------------
-- Type definitions for snacks.nvim (for LuaLS)
--------------------------------------------------------------------------------

---@class snacks.Image.Size
---@field width number
---@field height number

---@class snacks.Image.Info
---@field size snacks.Image.Size

---@class snacks.Image
---@field id number Image ID for terminal protocol
---@field info snacks.Image.Info|nil Image metadata (available after ready)
---@field ready fun(self: snacks.Image): boolean Check if image is ready
---@field failed fun(self: snacks.Image): boolean Check if image failed to load

--------------------------------------------------------------------------------

-- Namespace for our image extmarks (separate from snacks)
local ns = vim.api.nvim_create_namespace("ipynb_images")
M.ns = ns

--------------------------------------------------------------------------------
-- Vendored from snacks.nvim for placeholder generation
-- This allows us to generate image placeholder text for use in our own virt_lines
--------------------------------------------------------------------------------

-- Unicode placeholder character used by Kitty Graphics Protocol
local PLACEHOLDER = vim.fn.nr2char(0x10EEEE)

-- Diacritics used to encode row/column positions in placeholder cells
-- stylua: ignore
local diacritics = vim.split("0305,030D,030E,0310,0312,033D,033E,033F,0346,034A,034B,034C,0350,0351,0352,0357,035B,0363,0364,0365,0366,0367,0368,0369,036A,036B,036C,036D,036E,036F,0483,0484,0485,0486,0487,0592,0593,0594,0595,0597,0598,0599,059C,059D,059E,059F,05A0,05A1,05A8,05A9,05AB,05AC,05AF,05C4,0610,0611,0612,0613,0614,0615,0616,0617,0657,0658,0659,065A,065B,065D,065E,06D6,06D7,06D8,06D9,06DA,06DB,06DC,06DF,06E0,06E1,06E2,06E4,06E7,06E8,06EB,06EC,0730,0732,0733,0735,0736,073A,073D,073F,0740,0741,0743,0745,0747,0749,074A,07EB,07EC,07ED,07EE,07EF,07F0,07F1,07F3,0816,0817,0818,0819,081B,081C,081D,081E,081F,0820,0821,0822,0823,0825,0826,0827,0829,082A,082B,082C,082D,0951,0953,0954,0F82,0F83,0F86,0F87,135D,135E,135F,17DD,193A,1A17,1A75,1A76,1A77,1A78,1A79,1A7A,1A7B,1A7C,1B6B,1B6D,1B6E,1B6F,1B70,1B71,1B72,1B73,1CD0,1CD1,1CD2,1CDA,1CDB,1CE0,1DC0,1DC1,1DC3,1DC4,1DC5,1DC6,1DC7,1DC8,1DC9,1DCB,1DCC,1DD1,1DD2,1DD3,1DD4,1DD5,1DD6,1DD7,1DD8,1DD9,1DDA,1DDB,1DDC,1DDD,1DDE,1DDF,1DE0,1DE1,1DE2,1DE3,1DE4,1DE5,1DE6,1DFE,20D0,20D1,20D4,20D5,20D6,20D7,20DB,20DC,20E1,20E7,20E9,20F0,2CEF,2CF0,2CF1,2DE0,2DE1,2DE2,2DE3,2DE4,2DE5,2DE6,2DE7,2DE8,2DE9,2DEA,2DEB,2DEC,2DED,2DEE,2DEF,2DF0,2DF1,2DF2,2DF3,2DF4,2DF5,2DF6,2DF7,2DF8,2DF9,2DFA,2DFB,2DFC,2DFD,2DFE,2DFF,A66F,A67C,A67D,A6F0,A6F1,A8E0,A8E1,A8E2,A8E3,A8E4,A8E5,A8E6,A8E7,A8E8,A8E9,A8EA,A8EB,A8EC,A8ED,A8EE,A8EF,A8F0,A8F1,AAB0,AAB2,AAB3,AAB7,AAB8,AABE,AABF,AAC1,FE20,FE21,FE22,FE23,FE24,FE25,FE26,10A0F,10A38,1D185,1D186,1D187,1D188,1D189,1D1AA,1D1AB,1D1AC,1D1AD,1D242,1D243,1D244", ",")

-- Lazy-load diacritic characters
---@type table<number, string>
local positions = {}
setmetatable(positions, {
	__index = function(_, k)
		positions[k] = vim.fn.nr2char(tonumber(diacritics[k], 16))
		return positions[k]
	end,
})

-- Counter for generating unique placement IDs
local placement_id_counter = 100

-- IDs of cleared images, by image. That is its `base`, because an image that is loaded again after it
-- was freed is a new one for snacks. Each ID has its own highlight group, and Neovim has room for
-- about 20,000 groups and never frees one, so IDs are used again. Only for the same image: rows of
-- a cleared image can still be on screen, and must not show another one. But if the kernel replaces
-- the image of a cell, the next images of that cell get its ID, which is then listed by cell_key(),
-- unless the output window of another cell still shows it. While a cell is drawn again, the IDs of
-- the images that it keeps are listed by both.
---@type table<string, number[]>
local free_placement_ids = {}

-- Output windows by buffer: the cell_key() of their cell, and the IDs that they show until they are closed
---@type table<number, { cell: string, ids: table<number, boolean> }>
local output_windows = {}

-- The size each ID was last placed at
---@type table<number, { width: number, height: number }>
local placed_sizes = {}

---A copy of a notebook has cells with the same ids
---@param state NotebookState
---@param cell_id string
---@return string
local function cell_key(state, cell_id)
	return state.facade_buf .. "/" .. cell_id
end

---Check if the output window of another cell shows an image by this ID
---@param placement_id number
---@param cell string cell_key()
---@return boolean
local function is_shown_for_other_cell(placement_id, cell)
	for buf, window in pairs(output_windows) do
		if not vim.api.nvim_buf_is_valid(buf) then
			output_windows[buf] = nil
		elseif window.cell ~= cell and window.ids[placement_id] then
			return true
		end
	end
	return false
end

---@param key string
---@param placement_id number
local function free_placement_id(key, placement_id)
	free_placement_ids[key] = free_placement_ids[key] or {}
	table.insert(free_placement_ids[key], placement_id)
end

---Generate a unique placement ID
---@param base string LoadedImage.base
---@param cell string cell_key()
---@return number
local function next_placement_id(base, cell)
	for _, key in ipairs({ cell .. "/" .. base, cell, base }) do
		local free = free_placement_ids[key]
		if free then
			local placement_id = table.remove(free)
			free_placement_ids[key] = #free > 0 and free or nil
			return placement_id
		end
	end
	placement_id_counter = placement_id_counter + 1
	return placement_id_counter
end

---Set the highlight group that tells the terminal which image to draw
---@param img_id number The snacks Image ID
---@param placement_id number The placement ID
---@return string hl_group The highlight group name to use
local function set_highlight(img_id, placement_id)
	-- Create highlight group with image/placement IDs encoded in colors
	local hl_group = "IpynbImage" .. placement_id
	vim.api.nvim_set_hl(0, hl_group, {
		fg = img_id,
		sp = placement_id,
		bg = "none",
		nocombine = true,
	})
	return hl_group
end

-- A color scheme starts with `:highlight clear`, which removes the ids
vim.api.nvim_create_autocmd("ColorScheme", {
	group = vim.api.nvim_create_augroup("IpynbImages", { clear = true }),
	callback = function()
		for _, state in pairs(require("ipynb.state").notebooks) do
			for _, entries in pairs(state.images) do
				for _, entry in ipairs(entries) do
					set_highlight(entry.img.id, entry.placement_id)
				end
			end
		end
	end,
})

---Generate placeholder grid lines for an image
---@param img_id number The snacks Image ID
---@param placement_id number The placement ID
---@param width number Width in terminal cells
---@param height number Height in terminal cells
---@return string[] lines Array of placeholder strings (one per row)
---@return string hl_group The highlight group name to use
local function generate_placeholder_grid(img_id, placement_id, width, height)
	local hl_group = set_highlight(img_id, placement_id)

	local lines = {}
	local max_pos = #diacritics
	height = math.min(height, max_pos)
	width = math.min(width, max_pos)

	for r = 1, height do
		local line = {}
		for c = 1, width do
			-- Each cell: placeholder char + row diacritic + column diacritic
			line[#line + 1] = PLACEHOLDER
			line[#line + 1] = positions[r]
			line[#line + 1] = positions[c]
		end
		lines[#lines + 1] = table.concat(line)
	end

	return lines, hl_group
end

--------------------------------------------------------------------------------
-- End vendored code
--------------------------------------------------------------------------------

-- Supported image MIME types (mapped to file extensions)
local MIME_EXTENSIONS = {
	["image/png"] = "png",
	["image/jpeg"] = "jpg",
	["image/gif"] = "gif",
	["image/webp"] = "webp",
	["image/bmp"] = "bmp",
	["image/tiff"] = "tiff",
	["image/heic"] = "heic",
	["image/avif"] = "avif",
	["image/svg+xml"] = "svg",
	["application/pdf"] = "pdf",
}

-- MIME types that are stored as text (not base64) in Jupyter outputs
local TEXT_MIME_TYPES = {
	["image/svg+xml"] = true,
}

-- Cache for snacks.nvim availability check
local snacks_available = nil

-- Drawings to do when the terminal has said what it supports (nil = no call is waiting for that)
---@type function[]|nil
local postponed = nil

-- Whether snacks was told to ask the terminal what it supports
local asked = false

---Convert pixel dimensions to terminal cells
---@param width_px number|nil Width in pixels
---@param height_px number|nil Height in pixels
---@return number|nil width Width in terminal cells
---@return number|nil height Height in terminal cells
local function pixels_to_cells(width_px, height_px)
	if not width_px and not height_px then
		return nil, nil
	end

	-- Get actual terminal cell dimensions from snacks
	local cell_width, cell_height = 8, 16
	local ok, Snacks = pcall(require, "snacks")
	if ok and Snacks.image and Snacks.image.terminal then
		local term_size = Snacks.image.terminal.size()
		if term_size then
			cell_width = term_size.cell_width or cell_width
			cell_height = term_size.cell_height or cell_height
		end
	end

	local width_cells, height_cells
	if width_px then
		width_cells = math.ceil(width_px / cell_width)
	end
	if height_px then
		height_cells = math.ceil(height_px / cell_height)
	end

	return width_cells, height_cells
end

--------------------------------------------------------------------------------
-- File I/O helpers
--------------------------------------------------------------------------------

---Get the cache directory for images
---@return string
local session_dirs = {}
local function get_cache_dir()
	local config = require("ipynb.config").get()
	local dir = config.images and config.images.cache_dir or (vim.fn.stdpath("cache") .. "/ipynb.nvim")
	if not session_dirs[dir] then
		vim.fn.mkdir(dir, "p")
		local session = assert(vim.uv.fs_mkdtemp(dir .. "/session-XXXXXX"))
		session_dirs[dir] = session
		vim.api.nvim_create_autocmd("VimLeavePre", {
			once = true,
			callback = function() vim.fn.delete(session, "rf") end,
		})
	end
	return session_dirs[dir]
end

---Decode base64 data
---@param data string Base64 encoded data
---@return string|nil decoded Binary data or nil on failure
local function base64_decode(data)
	if vim.base64 and vim.base64.decode then
		local ok, decoded = pcall(vim.base64.decode, data)
		if ok then
			return decoded
		end
	end
	return nil
end

---Write binary data to file using libuv
---@param path string File path
---@param data string Binary data
---@return boolean success
local function write_binary_file(path, data)
	local uv = vim.uv or vim.loop
	local fd = uv.fs_open(path, "w", 438) -- 0666 permissions
	if not fd then
		return false
	end

	local ok_write = uv.fs_write(fd, data, 0)
	uv.fs_close(fd)
	return ok_write == #data
end

-- Snacks remembers failed conversions by path, and which images the terminal has. Remember the most
-- recent generation so future renders reuse a successful retry, and an image that was freed is sent again.
local generations = {}

---@class LoadedImage
---@field data table Data of the output it was loaded from
---@field img snacks.Image|nil nil if it could not be loaded
---@field path string|nil
---@field base string|nil Key in generations
---@field generation number|nil

local function load_image(Snacks, base, ext, content)
	local generation = generations[base] or 0
	for attempt = 1, 2 do
		local suffix = generation == 0 and "" or ("-" .. generation)
		local path = base .. suffix .. "." .. ext
		if not vim.uv.fs_stat(path) and not write_binary_file(path, content) then
			vim.uv.fs_unlink(path)
			return
		end
		local img = Snacks.image.image.new(path)
		if img then
			local ready = vim.wait(500, function()
				return img:failed() or (img:ready() and img.info and img.info.size
					and img.info.size.width and img.info.size.height)
			end, 10)
			if ready and not img:failed() then
				return { img = img, path = path, base = base, generation = generation }
			end
		end
		generation = generation + 1
		generations[base] = generation
	end
end

--------------------------------------------------------------------------------
-- Public API
--------------------------------------------------------------------------------

---Wait until the terminal has said what it supports, also if snacks asked it before for something else
local function wait_for_terminal(Snacks)
	if asked or not Snacks.image.terminal.detect then
		return
	end
	asked = true
	local answered = false
	-- With a callback, because snacks v2.24 to v2.29 can't wait without one
	Snacks.image.terminal.detect(function()
		answered = true
	end)
	vim.wait(1500, function()
		return answered
	end, 10)
end

---Check if snacks.nvim image module is available
---@return boolean
---@return string|nil reason Why not
function M.is_available()
	local config = require("ipynb.config").get()
	if config.images and config.images.enabled == false then
		return false, "images.enabled is false"
	end

	if snacks_available == true then
		return true
	end

	local ok, Snacks = pcall(require, "snacks")
	if not ok then
		return false, "install snacks.nvim to view"
	end

	if not Snacks.image or not Snacks.image.placement then
		return false, "update snacks.nvim to view"
	end

	if Snacks.image.supports_terminal then
		-- Asking the terminal runs the event loop. Until it has answered, snacks says that nothing is supported.
		if postponed then
			return false, "waiting for the terminal"
		end
		postponed = {}
		-- An error must not leave `postponed` set, because then no figure would be drawn any more
		local waited, err = pcall(wait_for_terminal, Snacks)
		local known, supported = pcall(Snacks.image.supports_terminal)
		local draws = postponed
		postponed = nil
		vim.schedule(function()
			-- One after another, because loading an image runs the event loop
			for _, draw in ipairs(draws) do
				local drawn, draw_err = pcall(draw)
				if not drawn then
					vim.notify(tostring(draw_err), vim.log.levels.ERROR)
				end
			end
		end)
		if not waited or not known then
			vim.notify_once("snacks.nvim could not ask the terminal about images: "
				.. tostring(known and err or supported), vim.log.levels.WARN)
		end
		if not known then
			return false, "snacks.nvim could not ask the terminal"
		elseif not supported then
			return false, "this terminal can't show images"
		end
	end

	snacks_available = true
	return true
end

---Get the text to show in place of an image
---@return string|nil text nil if images can be shown
function M.get_replacement()
	local available, reason = M.is_available()
	return not available and "[Image output - " .. reason .. "]" or nil
end

---Put off drawing a cell if it has images and another call is waiting for the terminal's answer
---@param cell Cell
---@param draw function Called when the terminal has answered
---@return boolean postponed
function M.postpone(cell, draw)
	if not postponed or not vim.iter(cell.outputs or {}):any(M.get_image_data) then
		return false
	end
	table.insert(postponed, draw)
	return true
end

---Check if terminal supports Unicode placeholders (required for virt_lines images)
---@return boolean
function M.supports_placeholders()
	if not M.is_available() then
		return false
	end
	local Snacks = require("snacks")
	local env = Snacks.image.terminal.env()
	return env.placeholders == true
end

---Check if output has any image data
---@param output table Output object
---@return boolean has_image
---@return string|nil mime_type
---@return string|nil image_data (base64 or raw text depending on mime type)
---@return boolean is_text Whether the data is raw text (not base64 encoded)
function M.get_image_data(output)
	if output.output_type ~= "execute_result" and output.output_type ~= "display_data" then
		return false, nil, nil, false
	end

	local data = output.data
	if not data then
		return false, nil, nil, false
	end

	for mime, _ in pairs(MIME_EXTENSIONS) do
		if data[mime] then
			local image_data = data[mime]
			if type(image_data) == "table" then
				image_data = table.concat(image_data, "")
			end
			local is_text = TEXT_MIME_TYPES[mime] or false
			return true, mime, image_data, is_text
		end
	end

	return false, nil, nil, false
end

-- Padding constants for image sizing
local WIDTH_PADDING = 2 -- horizontal margin to avoid overflow
local HEIGHT_PADDING = 1 -- vertical margin to guarantee cursor landing with image fully visible

-- Windows with less room than this are too small to show a figure
local MIN_COLUMNS, MIN_ROWS = 10, 5

---Get the largest size an image may have. All windows of a notebook show the same rows, so it has
---to fit the smallest one. Windows that were squeezed, e.g. by <C-w>_ in another one, don't count.
---@param state NotebookState
---@return number columns
---@return number rows
local function get_max_size(state)
	local columns, rows, usable
	local on_screen = vim.fn.bufwinid(state.facade_buf) ~= -1
	for _, win in ipairs(on_screen and vim.api.nvim_tabpage_list_wins(0) or vim.api.nvim_list_wins()) do
		-- Not the edit float, whose size is not stable
		if vim.api.nvim_win_get_buf(win) == state.facade_buf then
			local wininfo = vim.fn.getwininfo(win)[1]
			local win_columns = vim.api.nvim_win_get_width(win) - (wininfo and wininfo.textoff or 0) - WIDTH_PADDING
			local height = vim.api.nvim_win_get_height(win)
			-- Half a window is the most that 'scrolloff' can keep below the cursor, which is then in the middle
			local win_rows = height - math.min(vim.wo[win].scrolloff, math.floor(height / 2)) - HEIGHT_PADDING
			local win_usable = win_columns >= MIN_COLUMNS and win_rows >= MIN_ROWS
			if usable and win_usable then
				columns, rows = math.min(columns, win_columns), math.min(rows, win_rows)
			elseif win_usable or not columns then
				columns, rows, usable = win_columns, win_rows, win_usable
			end
		end
	end
	-- Fallback to terminal size if no window shows the notebook
	columns = columns or (vim.o.columns - WIDTH_PADDING)
	rows = rows or (vim.o.lines - HEIGHT_PADDING)

	local img_config = require("ipynb.config").get().images or {}
	return math.min(columns, img_config.max_width or columns), img_config.max_height or rows
end

---Scale an image down to a maximum size, if it is larger
---@param img snacks.Image
---@param text_width number
---@param max_img_height number
---@return number width Width in terminal cells
---@return number height Height in terminal cells
local function fit_image(img, text_width, max_img_height)
	local native_width_cells, native_height_cells = pixels_to_cells(img.info.size.width, img.info.size.height)

	-- Calculate scaled dimensions
	local img_width = native_width_cells or text_width
	local img_height = native_height_cells or max_img_height

	if native_width_cells and native_height_cells and native_width_cells > text_width then
		local scale = text_width / native_width_cells
		img_width = text_width
		img_height = math.floor(native_height_cells * scale + 0.5)
	end

	if img_height > max_img_height then
		local scale = max_img_height / img_height
		img_height = max_img_height
		img_width = math.floor(img_width * scale + 0.5)
	end

	return math.max(1, img_width), math.max(1, img_height)
end

---Place an image in the terminal, or resize it if it was placed before
---@param entry table Item of state.images
---@param width number Width in terminal cells
---@param height number Height in terminal cells
---@return table[] virt_line_entries
---@return string hl_group
local function place_image(entry, width, height)
	entry.width, entry.height = width, height
	placed_sizes[entry.placement_id] = { width = width, height = height }

	-- Send placement command to terminal
	require("snacks").image.terminal.request({
		a = "p",
		U = 1,
		i = entry.img.id,
		p = entry.placement_id,
		C = 1,
		c = width,
		r = height,
	})

	-- Generate placeholder grid lines
	local placeholder_lines, hl_group = generate_placeholder_grid(entry.img.id, entry.placement_id, width, height)

	-- Convert to virt_lines format
	local virt_line_entries = {}
	for _, line in ipairs(placeholder_lines) do
		table.insert(virt_line_entries, { { line, hl_group } })
	end
	return virt_line_entries, hl_group
end

---Check if an output window is open. It shows images by the same IDs as the notebook, at the
---size they had when it was opened.
---@return boolean
local function output_window_open()
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		if vim.bo[vim.api.nvim_win_get_buf(win)].filetype == "notebook_output" then
			return true
		end
	end
	return false
end

---Note that an output window shows the images of a cell
---@param buf number
---@param state NotebookState
---@param cell_id string
function M.add_output_window(buf, state, cell_id)
	local ids = {}
	for _, entry in ipairs(state.images and state.images[cell_id] or {}) do
		ids[entry.placement_id] = true
	end
	output_windows[buf] = { cell = cell_key(state, cell_id), ids = ids }
end

---Load the image of an output
---@param output table Output object containing image data
---@return LoadedImage
local function load_output(output)
	local _, mime, image_data, is_text = M.get_image_data(output)
	local data = output.data -- an update of the display can replace it while the image loads
	local ok, Snacks = pcall(require, "snacks")
	local loaded

	-- Decode/get file content
	local file_content = image_data
	if not is_text then
		file_content = base64_decode(image_data)
	end

	if ok and file_content then
		-- Write to cache file
		local ext = MIME_EXTENSIONS[mime] or "png"
		loaded = load_image(Snacks, get_cache_dir() .. "/" .. vim.fn.sha256(image_data), ext, file_content)
	end
	loaded = loaded or {}
	loaded.data = data
	return loaded
end

---Load the images of outputs that are about to be drawn. This runs the event loop, where the outputs can change.
---@param outputs Output[]
---@return table<Output, LoadedImage>
function M.load_images(outputs)
	local loaded = {}
	for i = 1, #outputs do
		local output = outputs[i]
		if output and M.get_image_data(output) and M.supports_placeholders() then
			loaded[output] = load_output(output)
		end
	end
	return loaded
end

---Check if an image was not freed since it was loaded
---@param image LoadedImage
---@return boolean
function M.is_current(image)
	return not image.img or image.generation == (generations[image.base] or 0)
end

---Generate virt_lines entries for an image output
---@param state NotebookState
---@param cell table Cell object
---@param output table Output object containing image data
---@param image_index number Index of this image (1-based, for cache filename)
---@param image LoadedImage|nil The image, if it is loaded already
---@return table[]|nil virt_line_entries Array of virt_line entries, or nil if failed
---@return number height Height of the image in terminal rows
function M.get_image_virt_lines(state, cell, output, image_index, image)
	if not M.supports_placeholders() or not M.get_image_data(output) then
		return nil, 0
	end

	local cell_id = cell.id
	image = image or load_output(output)
	local img = image.img
	if not cell_id or not img then
		return nil, 0
	end

	local entry = { img = img, placement_id = next_placement_id(image.base, cell_key(state, cell_id)), image = image }
	local width, height = fit_image(img, get_max_size(state))
	local size = placed_sizes[entry.placement_id]
	-- The output window may show the image by this ID. Keep the size until it is closed, as refit_images does.
	if size and output_window_open() then
		width, height = size.width, size.height
	end
	local virt_line_entries = place_image(entry, width, height)

	-- Track for cleanup
	state.images = state.images or {}
	state.images[cell_id] = state.images[cell_id] or {}
	table.insert(state.images[cell_id], entry)

	return virt_line_entries, entry.height
end

---Fit a cell's images to the windows again. They stay loaded and keep their ids.
---@param state NotebookState
---@param cell_id string Unique cell ID
---@return table<string, table[]> resized New virt_line entries of each image whose size changed, by highlight group
function M.refit_images(state, cell_id)
	local resized = {}
	local columns, rows = get_max_size(state)
	for _, entry in ipairs(state.images[cell_id] or {}) do
		-- There was no ColorScheme event if an autocommand changed the color scheme
		set_highlight(entry.img.id, entry.placement_id)
		local width, height = fit_image(entry.img, columns, rows)
		-- Images that are a little too wide are still whole, thanks to the padding. Keep them, because
		-- the text gets narrower right after a notebook was opened, when the sign column appears.
		-- They may not be wider than the output window can get, which is the screen without a border.
		local fits = entry.height <= math.max(1, rows) and math.abs(width - entry.width) <= WIDTH_PADDING
			and math.abs(height - entry.height) <= 1 and entry.width <= vim.o.columns - WIDTH_PADDING
		if not fits and not output_window_open() then
			local virt_line_entries, hl_group = place_image(entry, width, height)
			resized[hl_group] = virt_line_entries
		end
	end
	return resized
end

---Clear images for a cell
---@param state NotebookState
---@param cell_id string Unique cell ID
function M.clear_images(state, cell_id)
	if not state.images or not state.images[cell_id] then
		return
	end

	local ok, Snacks = pcall(require, "snacks")
	if ok and Snacks.image and Snacks.image.terminal then
		-- Backwards, so that a cell that is drawn again gets the same IDs in the same order
		for i = #state.images[cell_id], 1, -1 do
			local entry = state.images[cell_id][i]
			if entry.img and entry.placement_id then
				pcall(Snacks.image.terminal.request, {
					a = "d",
					d = "i",
					i = entry.img.id,
					p = entry.placement_id,
				})
				free_placement_id(entry.image.base, entry.placement_id)
			end
		end
	end

	state.images[cell_id] = nil
end

-- Rows of an image that was replaced are gone from the screen after this time
local FREE_DELAY_MS = 100

---Make room for the next drawing of a cell. Images that it does not show any more were replaced or cleared by the
---kernel, and will not come back. They are freed, because a live plot would fill the memory of the terminal with them,
---but only when the new ones are on screen, so that nothing flickers.
---@param state NotebookState
---@param cell_id string Unique cell ID
---@param loaded table<Output, LoadedImage> The images it shows now
function M.replace_images(state, cell_id, loaded)
	local entries = state.images and state.images[cell_id]
	if not entries then
		return
	end
	state.images[cell_id] = nil

	local shown = {}
	for _, image in pairs(loaded) do
		if image.img then
			shown[image.base] = (shown[image.base] or 0) + 1
		end
	end
	-- Backwards, as in clear_images()
	local cell = cell_key(state, cell_id)
	for i = #entries, 1, -1 do
		local base, placement_id = entries[i].image.base, entries[i].placement_id
		local count = shown[base] or 0
		shown[base] = count - 1
		entries[i].replaced = count <= 0
		if count > 0 then
			free_placement_id(cell .. "/" .. base, placement_id)
		else
			free_placement_id(is_shown_for_other_cell(placement_id, cell) and base or cell, placement_id)
		end
	end

	local request = require("snacks").image.terminal.request
	vim.defer_fn(function()
		local used, placed = {}, {}
		for _, notebook in pairs(require("ipynb.state").notebooks) do
			for _, others in pairs(notebook.images or {}) do
				for _, other in ipairs(others) do
					used[other.img.id] = true
					placed[other.img.id .. "/" .. other.placement_id] = true
				end
			end
		end
		for _, entry in ipairs(entries) do
			local img_id = entry.img.id
			if not used[img_id] and entry.replaced and M.is_current(entry.image) then
				-- A capital I frees the image too
				pcall(request, { a = "d", d = "I", i = img_id })
				generations[entry.image.base] = entry.image.generation + 1
				vim.uv.fs_unlink(entry.image.path)
				-- snacks.nvim would keep this for good, in files and in memory
				for _, step in ipairs(vim.tbl_get(entry.img, "_convert", "steps") or {}) do
					vim.uv.fs_unlink(step.file)
				end
				entry.img._convert = nil
			elseif used[img_id] and not placed[img_id .. "/" .. entry.placement_id] then
				pcall(request, { a = "d", d = "i", i = img_id, p = entry.placement_id })
			end
		end
	end, FREE_DELAY_MS)
end

---Clear all images
---@param state NotebookState
function M.clear_all_images(state)
	if not state.images then
		return
	end

	for cell_id, _ in pairs(state.images) do
		M.clear_images(state, cell_id)
	end

	state.images = {}
end

---Sync image positions (no-op, placeholders move with extmarks automatically)
---@param state NotebookState
function M.sync_positions(state)
	_ = state
end

return M

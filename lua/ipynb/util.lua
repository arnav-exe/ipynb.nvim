-- ipynb/util.lua - Shared utility functions

local M = {}

---Get the plugin's root directory
---@return string
function M.get_plugin_root()
  local source = debug.getinfo(1, 'S').source:sub(2)
  return vim.fn.fnamemodify(source, ':h:h:h')
end

---Get a window of a tab page that is not a floating one: the given one, or else one with a notebook, or else the first
---@param tab integer
---@param win integer|nil
---@return integer
local function normal_window(tab, win)
  local wins = vim.tbl_filter(function(w) return vim.api.nvim_win_get_config(w).relative == '' end,
    vim.api.nvim_tabpage_list_wins(tab))
  if vim.tbl_contains(wins, win) then return win end
  local notebooks = require('ipynb.state').notebooks
  return vim.tbl_filter(function(w) return notebooks[vim.api.nvim_win_get_buf(w)] end, wins)[1] or wins[1]
end

---Close a floating window. Neovim 0.11 goes on using the memory of a closed one, and crashes, if it was both the
---current and the previous window of another tab page. So another window becomes the current one there first.
---@param win integer
---@param parent integer|nil The window to become the current one, if it is still there
function M.close_float(win, parent)
  local tab = vim.api.nvim_win_get_tabpage(win)
  if tab ~= vim.api.nvim_get_current_tabpage() and vim.api.nvim_tabpage_get_win(tab) == win then
    local wins = vim.api.nvim_tabpage_list_wins(tab)
    vim.api.nvim_tabpage_set_win(tab, vim.tbl_contains(wins, parent) and parent or normal_window(tab))
  end
  vim.api.nvim_win_close(win, true)
end

---The same for windows that Neovim closes itself, for example for `:%bd`. If a floating window is both the current and
---the previous window of a tab page that is not shown, make a normal window the previous one. This moves no cursor and
---triggers no events. It cannot replace close_float(): in an autocommand, closing a window triggers no WinClosed.
function M.protect_floats()
  for nr, tab in ipairs(vim.api.nvim_list_tabpages()) do
    local win = vim.api.nvim_tabpage_get_win(tab)
    local config = vim.api.nvim_win_get_config(win)
    if tab ~= vim.api.nvim_get_current_tabpage() and config.relative ~= ''
        and vim.fn.tabpagewinnr(nr) == vim.fn.tabpagewinnr(nr, '#') then
      vim.api.nvim_tabpage_set_win(tab, normal_window(tab, config.win)) -- for a cell, `win` is the notebook's window
      vim.api.nvim_tabpage_set_win(tab, win)
    end
  end
end

return M

-- ipynb/util.lua - Shared utility functions

local M = {}

---Get the plugin's root directory
---@return string
function M.get_plugin_root()
  local source = debug.getinfo(1, 'S').source:sub(2)
  return vim.fn.fnamemodify(source, ':h:h:h')
end

---Close a floating window. Neovim 0.11 goes on using the memory of a closed one, and crashes, if it was both the
---current and the previous window of another tab page. So another window becomes the current one there first.
---@param win integer
---@param parent integer|nil The window to become the current one, if it is still there
function M.close_float(win, parent)
  local tab = vim.api.nvim_win_get_tabpage(win)
  if tab ~= vim.api.nvim_get_current_tabpage() and vim.api.nvim_tabpage_get_win(tab) == win then
    local wins = vim.api.nvim_tabpage_list_wins(tab)
    vim.api.nvim_tabpage_set_win(tab, vim.tbl_contains(wins, parent) and parent or wins[1])
  end
  vim.api.nvim_win_close(win, true)
end

return M

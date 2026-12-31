-- ftplugin/ipynb.lua - Filetype settings for notebook buffers
-- Note: Treesitter highlighting is started by facade.lua using the ipynb grammar

-- Window settings - custom folding for cell content
-- [0] sets them like :setlocal, so that other files in this window do not get them
vim.wo[0][0].foldmethod = "expr"
vim.wo[0][0].foldexpr = 'v:lua.require("ipynb.folding").foldexpr()'
vim.wo[0][0].foldtext = 'v:lua.require("ipynb.folding").foldtext()'
vim.wo[0][0].foldenable = true
vim.wo[0][0].foldlevel = 99 -- Start all unfolded
vim.opt_local.fillchars:append({ fold = " " }) -- Clean fold fill


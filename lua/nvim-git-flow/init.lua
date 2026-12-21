-- nvim-git-flow: git signs, hunk preview/stage/undo, a side-by-side diff tab, line blame and
-- remote links, all diffing against one shared base (see base.lua).

local config = require('nvim-git-flow.config')

local M = {}

M._configured = false

function M.setup(opts)
    local o = config.setup(opts)
    M._configured = true

    require('nvim-git-flow.base').setup(o.base)
    require('nvim-git-flow.signs').setup()
    require('nvim-git-flow.blame').setup()

    local group = vim.api.nvim_create_augroup('NvimGitFlow', { clear = true })
    vim.api.nvim_create_autocmd('BufEnter', {
        group = group,
        callback = function()
            require('nvim-git-flow.base').on_buf_enter()
        end,
    })
    -- each tab keeps its own base (a tab per worktree, see :GitTab)
    vim.api.nvim_create_autocmd('TabLeave', {
        group = group,
        callback = function()
            require('nvim-git-flow.base').save_tab()
        end,
    })
    vim.api.nvim_create_autocmd('TabEnter', {
        group = group,
        callback = function()
            require('nvim-git-flow.base').load_tab()
        end,
    })
    -- the base's ref may have moved (fetch, pull, rebase): look it up again
    vim.api.nvim_create_autocmd({ 'FocusGained', 'ShellCmdPost' }, {
        group = group,
        callback = function()
            require('nvim-git-flow.base').refresh()
        end,
    })
    vim.api.nvim_create_autocmd('User', {
        group = group,
        pattern = 'GitDiffBaseRefresh',
        callback = function()
            require('nvim-git-flow.base').refresh()
        end,
    })
end

return M

-- The diff base: the one ref every git view diffs against (signs, :DiffSplit, and other plugins).
-- Kept in g:git_diff_base so plugins that don't know this one can read it, and announced with
-- `doautocmd User GitDiffBaseChanged` whenever it changes. g:git_diff_base_name is the name it
-- was picked by (the ref typed, or main/master for the fork point), for showing to the user.
--
-- :ChangeGitDiffBase          -> where this branch forked from main (fallback master), so views show
--                                the whole branch like a PR; re-picked per repo on BufEnter
-- :ChangeGitDiffBase <ref>    -> any branch/tag/commit, e.g. HEAD~3, origin/develop
-- :ChangeGitDiffBase HEAD     -> uncommitted changes only (`head` works too)
-- :ChangeGitDiffBase target   -> the branch's pull request target (origin/<base branch>, from gh)

local git = require('nvim-git-flow.git')

local M = {}

local auto = false      -- following the fork point, re-picked per repo
local auto_repo = nil   -- repo the auto pick was made for
local picked = nil      -- the ref last given to set() ('' = fork point), looked up again by refresh()

-- Current base ref (a full commit id, or a ref name such as HEAD).
function M.get()
    local ref = vim.g.git_diff_base
    return (ref and ref ~= '') and ref or 'HEAD'
end

-- Short label for display: first 8 chars of a commit id, a ref name as is.
function M.label(ref)
    ref = ref or M.get()
    return ref:match('^%x+$') and #ref >= 40 and ref:sub(1, 8) or ref
end

local function changed()
    vim.api.nvim_exec_autocmds('User', { pattern = 'GitDiffBaseChanged', modeline = false })
end

local function dir_here()
    return git.buf_path(0) and vim.fs.dirname(git.buf_path(0)) or vim.fn.getcwd()
end

-- The branch's pull request target, asked of GitHub (gh) once per repo and branch: origin/<its base
-- branch>, or nil and why not. Same source as :GitTab, no other plugin.
local targets = {}
local function pr_target(dir)
    local root = git.root(dir)
    local branch = vim.trim(git.run(dir, { 'branch', '--show-current' }) or '')
    if not root or branch == '' then
        return nil, 'not on a branch'
    end
    local key = root .. '\n' .. branch
    if targets[key] == nil then
        if vim.fn.executable('gh') == 0 then
            return nil, 'reading the PR needs the GitHub CLI (gh)'
        end
        local res = vim.system({ 'gh', 'pr', 'view', branch, '--json', 'baseRefName', '--jq', '.baseRefName' },
            { cwd = root, text = true }):wait()
        targets[key] = res.code == 0 and vim.trim(res.stdout) ~= '' and ('origin/' .. vim.trim(res.stdout)) or false
    end
    return targets[key] or nil, 'no pull request for ' .. branch
end

-- Short names :ChangeGitDiffBase takes besides refs: `head` (HEAD) and `target` (the PR's target).
-- Returns the ref, or nil and why.
local function resolve_alias(dir, ref)
    if ref == 'head' then
        return 'HEAD'
    elseif ref == 'target' then
        return pr_target(dir)
    end
    return ref
end

-- Point the base at `ref` ('' = fork point of the current branch from main/master).
-- quiet: no messages. Returns true when the base was set.
function M.set(ref, quiet)
    local dir = dir_here()
    local alias = ref
    local why
    ref, why = resolve_alias(dir, ref)
    if not ref then
        if not quiet then
            vim.notify('ChangeGitDiffBase ' .. alias .. ': ' .. why, vim.log.levels.ERROR)
        end
        return false
    end
    auto = ref == nil or ref == ''
    picked = alias == 'target' and 'target' or (ref or '')
    local base, label, name
    if auto then
        local trunk
        for _, candidate in ipairs({ 'main', 'master', 'origin/main', 'origin/master' }) do
            if git.rev_parse(dir, candidate) then
                trunk = candidate
                break
            end
        end
        if not trunk then
            if not quiet then
                vim.notify('ChangeGitDiffBase: no main/master branch found', vim.log.levels.ERROR)
            end
            return false
        end
        local out, code = git.run(dir, { 'merge-base', 'HEAD', trunk })
        base = code == 0 and vim.trim(out) or nil
        label = 'merge-base with ' .. trunk
        name = trunk
        auto_repo = git.root(dir)
    else
        base = git.rev_parse(dir, ref)
        label = alias == 'target' and ('target ' .. ref) or ref
        name = ref
    end
    if not base or base == '' then
        if not quiet then
            vim.notify('ChangeGitDiffBase: invalid ref: ' .. (ref or ''), vim.log.levels.ERROR)
        end
        return false
    end
    -- keep HEAD symbolic, so a commit moves the base along with it
    vim.g.git_diff_base = ref == 'HEAD' and 'HEAD' or base
    vim.g.git_diff_base_name = name
    changed()
    if not quiet then
        vim.api.nvim_echo({ { 'Git diff base: ' .. label .. ' (' .. base:sub(1, 8) .. ')' } }, false, {})
    end
    return true
end

-- Look the base's ref up again: a fetch, pull or rebase moves origin/main or the fork point,
-- while g:git_diff_base still holds the commit it pointed at when it was set. Announces
-- GitDiffBaseChanged only when the commit moved. Run on `User GitDiffBaseRefresh` (a file tree's
-- reload key fires it), on focus and after a shell command.
function M.refresh()
    if picked == nil or picked == 'HEAD' then
        return
    end
    local before = vim.g.git_diff_base
    local dir = dir_here()
    local base
    if picked == '' then
        for _, candidate in ipairs({ 'main', 'master', 'origin/main', 'origin/master' }) do
            if git.rev_parse(dir, candidate) then
                local out, code = git.run(dir, { 'merge-base', 'HEAD', candidate })
                base = code == 0 and vim.trim(out) or nil
                break
            end
        end
    else
        local ref = resolve_alias(dir, picked)
        base = ref and git.rev_parse(dir, ref)
    end
    if base and base ~= '' and base ~= before then
        vim.g.git_diff_base = base
        changed()
    end
end

-- BufEnter in auto mode: a buffer of another repo gets that repo's fork point.
function M.on_buf_enter()
    if not auto or vim.bo.buftype ~= '' then
        return
    end
    local path = git.buf_path(0)
    if not path then
        return
    end
    local root = git.root(path)
    if not root or root == auto_repo then
        return
    end
    vim.g.git_diff_base = 'HEAD'  -- no main/master here: don't keep another repo's base
    M.set('', true)
end

-- Each tab keeps its own base: on leaving a tab its base is saved in the tab (t:), and on
-- entering one it comes back. A new tab starts with the base of the tab it was opened from.
function M.save_tab()
    vim.t.git_flow_base = { ref = vim.g.git_diff_base or '', name = vim.g.git_diff_base_name or '',
        auto = auto, auto_repo = auto_repo or '', picked = picked }
end

function M.load_tab()
    local saved = vim.t.git_flow_base
    if not saved then
        return
    end
    local ref = saved.ref ~= '' and saved.ref or nil
    if ref == vim.g.git_diff_base and saved.picked == picked then
        return
    end
    vim.g.git_diff_base = ref
    vim.g.git_diff_base_name = saved.name ~= '' and saved.name or nil
    auto, auto_repo, picked = saved.auto, saved.auto_repo ~= '' and saved.auto_repo or nil, saved.picked
    changed()
end

-- Completion for ref arguments: HEAD plus every branch, remote branch and tag.
function M.complete(arglead)
    local out = git.run(dir_here(), { 'for-each-ref', '--format=%(refname:short)', 'refs/heads', 'refs/remotes', 'refs/tags' })
    local refs = vim.list_extend({ 'head', 'target', 'HEAD' }, vim.split(out, '\n', { trimempty = true }))
    return vim.tbl_filter(function(r)
        return vim.startswith(r, arglead)
    end, refs)
end

function M.setup(start_ref)
    if start_ref == nil or start_ref == '' then
        auto = true
    elseif vim.g.git_diff_base == nil or vim.g.git_diff_base == '' then
        picked = start_ref
        vim.g.git_diff_base = start_ref
        vim.g.git_diff_base_name = start_ref
    end
end

return M

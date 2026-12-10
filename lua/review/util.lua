local M = {}

function M.notify(msg, level)
    vim.notify("review: " .. msg, level or vim.log.levels.INFO)
end

--- Run git synchronously. Returns trimmed stdout, or nil + stderr on failure.
function M.git(args, cwd)
    local cmd = { "git" }
    vim.list_extend(cmd, args)
    local res = vim.system(cmd, { cwd = cwd, text = true }):wait()
    if res.code ~= 0 then return nil, vim.trim(res.stderr or "") end
    return vim.trim(res.stdout or "")
end

--- File content at a revision as a list of lines (untrimmed); nil if absent.
function M.git_show(rev, rel, cwd)
    local res = vim.system({ "git", "show", rev .. ":" .. rel }, { cwd = cwd, text = true }):wait()
    if res.code ~= 0 then return nil end
    local lines = vim.split(res.stdout, "\n", { plain = true })
    if lines[#lines] == "" then table.remove(lines) end
    return lines
end

-- Repo context, cached for the session (false = not in a repo).
local ctx_cache

function M.reset_ctx()
    ctx_cache = nil
end

--- { root, branch, notes } for the repo of the cwd, or nil.
function M.ctx()
    if ctx_cache ~= nil then return ctx_cache or nil end
    local root = M.git({ "rev-parse", "--show-toplevel" })
    local common = root and M.git({ "rev-parse", "--path-format=absolute", "--git-common-dir" })
    if not root or not common then
        ctx_cache = false
        return nil
    end
    local branch = M.git({ "branch", "--show-current" })
    if not branch or branch == "" then
        branch = "detached-" .. (M.git({ "rev-parse", "--short", "HEAD" }) or "unknown")
    end
    local dir = require("review.config").get().notes_dir or (common .. "/review")
    ctx_cache = {
        root = vim.uv.fs_realpath(root) or root,
        branch = branch,
        notes = dir .. "/" .. branch:gsub("[^%w%._-]", "_") .. ".md",
    }
    return ctx_cache
end

--- Path of a buffer relative to the repo root, or nil if it isn't a repo file.
function M.relpath(buf)
    local c = M.ctx()
    buf = buf == 0 and vim.api.nvim_get_current_buf() or buf
    local name = vim.api.nvim_buf_get_name(buf)
    if not c or name == "" or vim.bo[buf].buftype ~= "" then return nil end
    local real = vim.uv.fs_realpath(name) or vim.fn.fnamemodify(name, ":p")
    if real:sub(1, #c.root + 1) ~= c.root .. "/" then return nil end
    return real:sub(#c.root + 2)
end

function M.open_qf()
    local open = require("review.config").get().open_qf
    if type(open) == "function" then open() else vim.cmd(open) end
end

--- Where a file's cursor is or was: the cursor of a window showing it, else the
--- position it was last left at ('"' mark). nil when it was never opened.
function M.last_pos(path)
    local real = vim.uv.fs_realpath(path) or path
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
        local name = vim.api.nvim_buf_get_name(b)
        if name ~= "" and (name == path or name == real or (vim.uv.fs_realpath(name) or name) == real) then
            for _, win in ipairs(vim.api.nvim_list_wins()) do
                if vim.api.nvim_win_get_buf(win) == b then
                    local cur = vim.api.nvim_win_get_cursor(win)
                    return { cur[1], cur[2] + 1 }
                end
            end
            local info = vim.fn.getbufinfo(b)[1]
            if not (info and info.lastused > 0) then return nil end -- never opened
            local ok, mark = pcall(vim.api.nvim_buf_get_mark, b, '"')
            if ok and mark[1] > 0 then return { mark[1], mark[2] + 1 } end
            return nil
        end
    end
    return nil
end

--- The branch HEAD is most directly based on: the other branch whose fork with
--- HEAD is nearest in history — the parent of a stacked branch, the branch the
--- current one was forked from otherwise. Ties prefer `prefer` (e.g. the
--- configured default base), then branches whose tip is in HEAD's history, then
--- local branches. nil when there is no other branch.
function M.base_branch(c, prefer)
    local fmt = "--format=%(refname) %(refname:short) %(committerdate:unix)"
    local function refs(extra)
        local args = { "for-each-ref", fmt }
        vim.list_extend(args, extra)
        local out = M.git(args, c.root) or ""
        local res = {}
        for l in vim.gsplit(out, "\n", { plain = true }) do
            local ref, short, date = l:match("^(%S+) (%S+) (%d+)$")
            if ref then table.insert(res, { ref = ref, short = short, date = tonumber(date) }) end
        end
        return res
    end

    local all = refs({ "refs/heads", "refs/remotes" })
    local merged = {}
    for _, b in ipairs(refs({ "--merged=HEAD", "refs/heads", "refs/remotes" })) do merged[b.ref] = true end

    -- Candidates: every branch but HEAD's own (local and pushed) and remote
    -- copies shadowed by a local branch of the same name. A tip that HEAD fully
    -- contains (n == 0) is a child of the current branch, not a base.
    local locals = {}
    for _, b in ipairs(all) do
        local name = b.ref:match("^refs/heads/(.+)$")
        if name then locals[name] = true end
    end

    local function rank(b)
        if prefer and (b.name == prefer or b.short == prefer) then return 0 end
        if merged[b.ref] then return 1 end
        return 2
    end
    local function better(a, b)
        if a.n ~= b.n then return a.n < b.n end
        local ra, rb = rank(a), rank(b)
        if ra ~= rb then return ra < rb end
        local la = a.ref:find("^refs/heads/") and 0 or 1
        local lb = b.ref:find("^refs/heads/") and 0 or 1
        if la ~= lb then return la < lb end
        if a.date ~= b.date then return a.date > b.date end
        return a.short < b.short
    end

    local best
    for _, b in ipairs(all) do
        local name = b.ref:match("^refs/heads/(.+)$") or b.ref:match("^refs/remotes/[^/]+/(.+)$")
        if name and name ~= "HEAD" and name ~= c.branch and not (b.ref:find("^refs/remotes/") and locals[name]) then
            b.name = name
            b.n = tonumber(M.git({ "rev-list", "--count", b.ref .. "..HEAD" }, c.root) or "") or 0
            if b.n > 0 and (not best or better(b, best)) then best = b end
        end
    end
    return best and best.short or nil
end

return M

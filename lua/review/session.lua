-- A review session: the merge-base of HEAD with a base ref (or, with
-- :ReviewDiff, the uncommitted changes against HEAD), applied to gitsigns
-- (when installed) and used by the changed-files list and the diff view.

local util = require("review.util")
local comments = require("review.comments")

local M = {}

M.base = nil -- the review's left side: merge-base sha, or "HEAD" while reviewing uncommitted changes
M.working = nil -- true while reviewing the uncommitted changes against HEAD

--- The ref shown to the user ("develop"), or nil.
function M.base_ref()
    return comments.base_ref
end

--- Name of the review's left side as shown in views and titles.
function M.label()
    if M.working then return "HEAD" end
    return (M.base and comments.base_ref) or "HEAD"
end

--- Revision the view diffs against: the merge-base, HEAD while reviewing
--- uncommitted changes, or HEAD outside a review.
function M.rev()
    return M.base or "HEAD"
end

local function gitsigns()
    local ok, gs = pcall(require, "gitsigns")
    return ok and gs or nil
end

function M.start(ref)
    util.reset_ctx() -- pick up branch switches
    local c = comments.load(true)
    if not c then return util.notify("not in a git repository", vim.log.levels.WARN) end
    if ref == "HEAD" then return M.start_diff() end

    local cfg = require("review.config").get()
    ref = (ref and ref ~= "") and ref
        or util.base_branch(c, cfg.default_base) -- the branch HEAD is based on (stacked branches)
        or comments.base_ref
        or cfg.default_base
    if not ref or ref == "" then
        return util.notify("no base branch detected; run :Review <base>", vim.log.levels.ERROR)
    end
    local mb, err = util.git({ "merge-base", ref, "HEAD" }, c.root)
    if not mb then
        return util.notify(err ~= "" and err or ("no merge-base with " .. ref), vim.log.levels.ERROR)
    end

    comments.base_ref, M.base, M.working = ref, mb, nil
    vim.g.review_base = mb
    local gs = gitsigns()
    if gs then gs.change_base(mb, true) end
    comments.save() -- remembers the base ref in the notes header
    comments.render_all()
    require("review.view").refresh()
    M.files()
end

--- Review the uncommitted changes (staged, unstaged and untracked) against HEAD.
function M.start_diff()
    util.reset_ctx()
    local c = comments.load(true)
    if not c then return util.notify("not in a git repository", vim.log.levels.WARN) end

    M.base, M.working = "HEAD", true
    vim.g.review_base = "HEAD"
    local gs = gitsigns()
    if gs then gs.change_base("HEAD", true) end
    comments.render_all()
    require("review.view").refresh()
    M.files()
end

function M.stop()
    local gs = gitsigns()
    if gs then gs.reset_base(true) end
    M.base, M.working, vim.g.review_base = nil, nil, nil
    require("review.view").refresh()
    local c = util.ctx()
    util.notify("review ended" .. (c and ("; comments kept in " .. c.notes) or ""))
end

local function test_key(p)
    local k = p:gsub("/__tests__/", "/")
        :gsub("%.test%.", ".")
        :gsub("%.spec%.", ".")
        :gsub("_test%.", ".")
        :gsub("_spec%.", ".")
    return k, k ~= p
end

--- Changed files vs the merge-base (or the uncommitted changes vs HEAD in a
--- working review) into the quickfix list, sorted by path with tests right
--- after their source file and reviewed files at the bottom. Selecting a file
--- that was opened before returns to where its cursor was; a file never opened
--- jumps to its first hunk.
function M.files()
    local c = util.ctx()
    if not c or not M.base then
        return util.notify("no active review, run :Review [base] or :ReviewDiff", vim.log.levels.WARN)
    end

    local function diff_args(fmt)
        local a = { "diff", fmt, "--no-renames", "--diff-filter=d", "--no-color" }
        if not M.working then table.insert(a, M.base) end
        table.insert(a, "HEAD")
        return a
    end

    local first_hunk, cur = {}, nil
    local diff = util.git(diff_args("-U0"), c.root) or ""
    for l in vim.gsplit(diff, "\n", { plain = true }) do
        local f = l:match("^%+%+%+ b/(.*)$")
        if f then
            cur = f
        elseif cur and not first_hunk[cur] then
            local n = l:match("^@@ %-%S+ %+(%d+)")
            if n then first_hunk[cur] = math.max(1, tonumber(n)) end
        end
    end

    local stat = {}
    local out = util.git(diff_args("--numstat"), c.root) or ""
    for l in vim.gsplit(out, "\n", { plain = true }) do
        local add, del, f = l:match("^(%S+)\t(%S+)\t(.+)$")
        if f then stat[f] = ("+%s -%s"):format(add, del) end
    end

    -- untracked files are part of the uncommitted changes but not of the diff
    if M.working then
        local out2 = util.git({ "ls-files", "--others", "--exclude-standard" }, c.root) or ""
        for f in vim.gsplit(out2, "\n", { plain = true }) do
            if f ~= "" and not stat[f] then
                local ok, lines = pcall(vim.fn.readfile, c.root .. "/" .. f)
                stat[f] = ("+%d -0"):format(ok and #lines or 0)
                first_hunk[f] = 1
            end
        end
    end

    local items = {}
    for f, s in pairs(stat) do
        local key, is_test = test_key(f)
        local pos = util.last_pos(c.root .. "/" .. f)
        table.insert(items, {
            filename = c.root .. "/" .. f,
            lnum = pos and pos[1] or first_hunk[f] or 1,
            col = pos and pos[2] or 0,
            user_data = {
                key = key, is_test = is_test, path = f, stat = s, saved = pos ~= nil,
            },
        })
    end
    table.sort(items, function(a, b)
        local x, y = a.user_data, b.user_data
        if x.key ~= y.key then return x.key < y.key end
        if x.is_test ~= y.is_test then return not x.is_test end
        return x.path < y.path
    end)

    -- %d is filled with the reviewed count (see review.progress)
    local esc = function(x) return (tostring(x):gsub("%%", "%%%%")) end
    local title = M.working
        and ("Review: %s, uncommitted changes (%%d/%d reviewed)"):format(esc(c.branch), #items)
        or ("Review: %s vs %s (%%d/%d reviewed)"):format(esc(c.branch), esc(M.base_ref()), #items)
    local progress = require("review.progress")
    local done = progress.decorate(items)
    local todo, reviewed = {}, {}
    for _, it in ipairs(items) do
        table.insert(it.user_data.status == "done" and reviewed or todo, it)
    end
    vim.list_extend(todo, reviewed)
    items = todo
    vim.fn.setqflist({}, " ", {
        title = title:format(done),
        items = items,
        context = { review_files = true, title = title },
        quickfixtextfunc = progress.qf_text,
    })
    util.open_qf()
end

return M

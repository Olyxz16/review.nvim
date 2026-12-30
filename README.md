# review.nvim

Review a branch from inside Neovim, with your LSP, pickers and colorscheme:

- **Review base**: `:Review` diffs everything against the merge-base of `HEAD`
  and its base branch, detected as the branch `HEAD` is most directly based on —
  the parent branch of a stacked PR, the fork point branch otherwise — or passed
  explicitly (`:Review develop`). `:ReviewDiff` reviews the uncommitted changes
  (staged, unstaged and untracked) against `HEAD` instead. gitsigns signs and
  hunk actions follow the base, if installed.
- **Changed files** in the quickfix list, sorted by path, tests next to their
  source. Selecting a file you already visited returns to where you left off; a
  file never opened jumps to its first hunk. A file marked reviewed moves to the
  bottom once the cursor leaves its line; an unmarked file moves back among the
  unreviewed files.
- **Review progress**: mark files as reviewed (`[x]`); persisted per branch, and a
  file edited after being marked shows as `[~]` (changed since reviewed).
- **Diff view** in two layouts, each with two modes:
  - *side-by-side*: the base version on the left, your real buffer on the right;
  - *inline*: your real buffer only, deleted lines shown in place as virtual lines;
  - `git` mode uses Neovim's diff (`'diffopt'`); `difft` mode uses
    [difftastic](https://difftastic.wilfred.me.uk/)'s structural alignment and
    highlights only the changed tokens.

  The view follows its window across files (`:cnext` etc.).
- **Persistent comments**: `[comment]` (for the PR) and `[question]` (open
  questions, e.g. for an agent), stored per branch in a markdown file outside the code.

## Requirements

- Neovim ≥ 0.11, git
- Optional: [gitsigns.nvim](https://github.com/lewis6991/gitsigns.nvim), `difft`
  (the `difft` mode is silently unavailable without it; see `:checkhealth review`)

## Setup (lazy.nvim)

```lua
{
    "Olyxz16/review.nvim",
    opts = {
        default_base = "develop",    -- fallback when no base branch is detected
        -- notes_dir = nil,              -- default: <git-common-dir>/review
        -- open_qf = "botright copen",   -- or "Trouble qflist open", or a function
        -- view = { default_mode = "git", modes = { "git", "difft" } },
        -- keymaps = false,              -- or override entries below
    },
}
```

## Commands and default keymaps

| Command | Key | |
|---|---|---|
| `:Review [base]` | | start: merge-base, gitsigns base, changed files; `base` defaults to the branch `HEAD` is based on |
| `:ReviewDiff` | | review the uncommitted changes (staged, unstaged, untracked) against `HEAD` |
| `:ReviewEnd` | | gitsigns back to the index (comments are kept) |
| `:ReviewFiles` | `<leader>rf` | changed files → quickfix |
| `:[range]ReviewMark` | `<leader>ra` | toggle reviewed: quickfix entries under cursor / visual range, or the current file |
| `:ReviewView [git\|difft\|next\|close]` | `<leader>rs` | toggle side-by-side (switches from inline) |
| `:ReviewView inline [mode]` | `<leader>ri` | toggle inline (switches from side-by-side) |
| | `<leader>rd` | difft mode in the open layout (toggle) |
| | `<leader>rm` | next mode in the open layout |
| | `<leader>rc` / `<leader>rq` | comment / question on line or visual range |
| | `<leader>rx` | delete comment under cursor |
| `:ReviewComments [kind]` | `<leader>rl` | comments → quickfix |
| `:ReviewNotes` | `<leader>rn` | open notes file, copy its path |

## Notes file

`<git-common-dir>/review/<branch>.md`, one section per comment:

````markdown
## [question] src/calc.ts:2-3

```ts
  if (x > 0) {
    return x + z;
```

why the guard?
````

Editable by hand; saving it in Neovim reloads the comments. Comments follow
edits during a session and move to the matching line if the file changed.

Reviewed marks live next to it in `<branch>.reviewed.json` (path → blob hash
of the file when marked).

## Highlights

Comment groups link to the diagnostic groups: `ReviewCommentSign`,
`ReviewCommentText`, `ReviewQuestionSign`, `ReviewQuestionText`.

Diff groups are derived from your colorscheme (`Normal`, `DiffAdd`,
`DiffDelete`) and recomputed on `:colorscheme` / `'background'` changes:

| Group | Used for | Derived as |
|---|---|---|
| `ReviewInlineAdd` | added lines (inline) | `DiffAdd` bg only, syntax colors kept |
| `ReviewDeleteLine` | base-only lines (side-by-side, left) | `DiffDelete` bg only |
| `ReviewInlineDelete`, `ReviewInlineDeleteNr` | deleted lines (inline) | `DiffDelete` bg, readable fg |
| `ReviewDifftAdd`, `ReviewInlineAddText` | added tokens | stronger `DiffAdd`, bg only |
| `ReviewDifftDelete`, `ReviewInlineDeleteText` | deleted tokens | stronger `DiffDelete` |
| `ReviewMode`, `ReviewModeActive` | winbar mode names | `Comment` (if readable), `PmenuSel` |

Token colors keep the line's hue with more chroma, and never give `Normal` or
syntax colors less contrast than they have on the theme's own diff lines (capped
at WCAG AA 4.5:1). A theme without a `DiffDelete` bg gets `Normal` bg tinted red.
In git side-by-side mode Neovim's `DiffText` is mapped to the token groups.
Without `'termguicolors'` all of these are plain links. Groups you define yourself
are never overwritten.

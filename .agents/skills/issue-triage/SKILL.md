---
name: issue-triage
description: Survey open GitHub issues and produce a triage report — highest-activity items, what's already in a target milestone, and untriaged issues that look like candidates for that milestone. Use when the user asks to "go through the issues", "what should go in vX.Y", "what's most important in the tracker", or wants a milestone-shaping recommendation.
---

# Issue Triage

Produce a milestone-shaping report for the project's open GitHub issues.

## Inputs to Confirm

- `target_milestone` (example: `v1.10`). If the user does not specify, infer from `gh api repos/:owner/:repo/milestones`:
  - If exactly one open milestone has a release-shape title (`vX.Y` / `vX.Y.Z`), use it.
  - If multiple, ask which one to triage into.
  - If none, run the activity portion only and skip milestone sections.

The skill is intentionally read-only. Do not edit milestones, labels, or close issues unless the user asks separately.

## Workflow

```text
Triage Progress
- [ ] Resolve repo + target milestone
- [ ] Fetch all open issues with activity fields
- [ ] Fetch open issues in target milestone
- [ ] Score by activity (comments + reactions + recency)
- [ ] Build "highest activity" table (top ~10)
- [ ] Group target-milestone contents by theme
- [ ] Identify untriaged candidates for target milestone
- [ ] Flag urgent bugs separately (data loss, crashes, regressions)
- [ ] Report
```

### 1) Fetch data

```bash
gh repo view --json nameWithOwner
gh api repos/:owner/:repo/milestones --jq '.[] | {title, number, state, open_issues, closed_issues}'

# All open issues with the fields needed for activity scoring.
# IMPORTANT: use reactionGroups (not reactions — that field name 404s),
# and remember `comments` returns full comment objects, so use (.comments | length) for the count.
gh issue list --state open --limit 200 \
  --json number,title,labels,comments,reactionGroups,createdAt,updatedAt,milestone,author,url \
  > /tmp/all_open_issues.json

# Issues in the target milestone (separate query so milestone label doesn't have to be re-derived).
gh issue list --milestone "<target_milestone>" --state open --limit 100 \
  --json number,title,labels,comments,reactionGroups,createdAt,updatedAt,author,url \
  > /tmp/milestone_issues.json
```

If the project has more than ~200 open issues, raise `--limit` or paginate.

### 2) Score activity

Compute, per issue:
- `comments_count = (.comments | length)`
- `reactions_total = ([.reactionGroups[]?.users.totalCount // 0] | add // 0)`
- `recency` — days since `updatedAt`

Quick sort by comments:

```bash
jq -r '.[] | "\((.comments|length))c\t\(([.reactionGroups[]?.users.totalCount // 0] | add // 0))r\t#\(.number)\t[\(.milestone.title // "none")]\t(\([.labels[].name] | join(",")))\t\(.updatedAt[:10])\t\(.title)"' \
  /tmp/all_open_issues.json | sort -k1 -nr
```

Treat as **highest activity** anything that ranks in the top of either dimension (comments or reactions), or has new conversation in the last ~30 days. Don't rely on a single metric — a long-dormant 70-comment thread and a brand-new 20-reaction request are both signal, but for different reasons; surface both.

### 3) Group target-milestone contents by theme

Read titles + labels of milestone issues. Group by visible theme rather than listing them flat:
- Feature umbrellas (e.g. "Custom fields", "New detail screen")
- Server/version compatibility
- Bugs
- UX polish

Themes make it obvious what the milestone is *about* and what an additional issue would have to fit into.

### 4) Identify untriaged candidates

For each open issue **not** in the target milestone, judge:

- **Strong candidate** — looks like a release blocker (data-loss bug, regression, broken core flow), OR sits inside a theme that's already in the milestone (same area of code, same umbrella).
- **Possible candidate** — touches a theme already in the milestone but is a larger / fuzzier ask. Worth raising, not auto-pulling.
- **Probably out** — large standalone features (auth rewrites, full platform support, offline modes). These deserve their own milestone; surface them so the user can decide, but flag the scope.

Pay particular attention to bugs labeled with words like `bug`, `regression`, `data loss`, or that mention zero-byte / corruption / silent failure in the body. These should be called out individually regardless of milestone fit.

### 5) Report format

Keep the report skimmable. Suggested structure:

```text
## Highest activity (top ~10)
| # | Activity | Milestone | Title |
... include comments + reactions + last-touched date ...

## In <target_milestone> (N issues)
- **Theme A**: #x, #y, #z
- **Theme B**: #a, #b
- Bugs: #c, #d
- UX polish: #e, #f

## Untriaged candidates for <target_milestone>
Strong: #...
Possible: #...
Probably out (own milestone): #...

## Urgent bug flags (independent of milestone)
- #N — short summary of why this looks blocking
```

End with one short sentence offering to dig into a specific issue.

## Output Rules

- Quote issue numbers with `#NNN` so the terminal links them.
- Don't restate every issue title — group by theme; only spell out titles in the activity table and the bug flags.
- Don't propose milestone moves the skill itself will execute. The user makes the call; this skill just produces the recommendation.
- If the user asks for a deeper look at a specific issue afterward, fetch the full body with `gh issue view <N> --comments`.

## Common Pitfalls

- `gh issue list --json reactions` fails — the field name is `reactionGroups`. Sum `users.totalCount` across the groups.
- The `comments` JSON field returns full comment objects, not a count. Use `(.comments | length)`.
- Default `--limit` is small (30). Always pass `--limit 100` or higher.
- `--jq` inside `gh api` is fine, but `gh issue list` ignores `--jq` — pipe into `jq` instead.

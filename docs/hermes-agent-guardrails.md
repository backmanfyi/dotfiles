# Hermes Agent guardrails

This page covers the Mac side of the PR guardrails for Hermes Agent. The agent runs commands on the dev VM. A hook on the Mac checks each command first.

## 1. Purpose and limits

Risk first: the agent holds a GitHub token that can push branches and edit pull requests. A steered or sloppy agent could try to merge, approve or force-push.

The guard is defense in depth. The agent works as its own GitHub account, `backman-fyi`, with the write role and no admin role. The `protect-main` ruleset therefore binds it: no direct pushes to `main`, and no merge without the owner's approval and passing `pr-lint` and `secret-scan`. The kontainer doc `docs/security/agent-pr-guardrails.md` describes the setup.

The guard reads command text. It does not see execution. These paths stay open:

- Commands inside script files, such as `bash x.sh` or `make`.
- Git config, aliases and hooks that the agent writes on the VM with file tools.
- Obfuscated code in Python or other languages, also when typed into a running interpreter.
- A copy of gh or git under another name, made by a script or through a variable.
- HTTP write requests to a GitHub IP address instead of its host name.

Force pushes and branch deletion on branches other than `main` depend on the guard alone. The `protect-main` ruleset covers only the default branch. To make this a token limit, add a second ruleset with "Block force pushes" and "Restrict deletions" for all branches. This is a GitHub settings change for the human.

## 2. Layers

| Layer | What it does |
|---|---|
| Agent account and ruleset | No direct pushes to `main`. No merge without the owner's approval and passing `pr-lint` and `secret-scan`. The agent cannot bypass. |
| CI in kontainer | Checks `pr-lint` and `secret-scan`, meant to be required checks. See the kontainer doc `docs/security/agent-pr-guardrails.md`. |
| Mac guard (this page) | Blocks risky commands before they reach the VM. Lints PR text in agent mode. |
| Skills baseline | Shows any change that VM sync-back makes to `~/.hermes/skills`. See "Skills tamper check" below. |

## 3. What the guard blocks

Each block message starts with `hermes-pr-guard blocked this command [<rule>]:`. It then gives the reason and what to do instead.

| Rule | Blocks | Advice to the agent |
|---|---|---|
| `guard.gh-merge` | `gh pr merge` in any form | Only the human approves and merges. Report the PR URL and wait for review. |
| `guard.gh-approve` | `gh pr review` with `--approve` or `-a` | Only the human approves. Use `gh pr review --comment` for feedback. |
| `guard.gh-create-form` | `gh pr create` with `--fill`, `--web`, `--editor`, `--template` or `--recover`; `gh pr revert` | Use the one accepted form (section 4). |
| `guard.pr-body-unparseable` | A PR title or body the guard cannot read: a body file, a pipe, an unquoted heredoc with `$`, a backtick or a backslash, or a value with `$` or a backtick outside single quotes | Put the title in single quotes, or remove `$` and backticks from it. Use a quoted heredoc for the body. |
| `guard.pr-lint` | `pr-lint.sh --agent` finds an error in the title or body | Fix the listed findings and run the command again. |
| `guard.gh-api-write` | `gh api` with a method other than GET, or with fields or `--input`; GraphQL mutations; a GraphQL field or an endpoint that the shell builds (`$` or a backtick outside single quotes) | Use the `gh pr` or `gh issue` sub-commands. |
| `guard.http-write` | `curl`, `wget`, HTTPie (`http`, `https`) or `xh` write requests to GitHub (host name in any case), to a URL the shell builds, or with no visible URL; `curl -K` and `wget -e` or `--config` with a GitHub or hidden URL | Use the `gh pr` or `gh issue` sub-commands. If the target is not GitHub, write the URL literally. |
| `guard.gh-admin` | Repository, release, workflow, run, cache, secret, variable and ruleset changes | Administration is for the human. |
| `guard.gh-alias` | `gh alias`, `gh extension`, unknown gh commands and unknown `gh pr` sub-commands | Call the core gh command directly. |
| `guard.push-no-verify` | `git push --no-verify` | Let the hooks run and fix what they report. |
| `guard.push-protected` | A push to `main` or `master`, also through `git send-pack` | Push to your feature branch and open a PR. |
| `guard.push-force` | `--force`, `-f`, `--mirror` or a `+` refspec | Add commits instead. For your own unreviewed branch use `git push --force-with-lease origin <branch>`. |
| `guard.push-delete` | `--delete`, `-d`, `--prune` or a `:branch` refspec | The human deletes branches. |
| `guard.push-implicit` | A push without a remote and an explicit branch, to `HEAD`, or with `--all`, `--branches` or `--tags`; a remote or refspec that the shell builds; `git send-pack --stdin`; `git http-push` | Name the remote and the branch: `git push -u origin <branch>`. |
| `guard.git-alias` | Unknown git sub-commands; config keys that change git out of sight (alias, include, `core.hooksPath`, `init.templateDir`, `remote.*.push`, `remote.*.pushurl`, `remote.*.mirror`, `url.*.insteadOf`, `protocol.*.allow`, most `push.*` keys) through `-c`, `--config-env` or `git config`; a key the shell builds; `GIT_CONFIG_*`, `GIT_EXEC_PATH` or `GIT_TEMPLATE_DIR` assignments | Call the git sub-command directly. |
| `guard.evasion` | `eval`, `alias`, a command name from a variable, a shell that reads stdin, inline interpreter code that names gh or git, substitutions over 3 levels deep; any other program with gh or git at a command position in an argument (section 3.2); `at`, `batch` and `crontab` installs; an interpreter or REPL started in the background or with a pty without a script; `ext::` remotes | Run the gh or git command directly as plain text. If the command only reads or edits text, use the file tools. |
| `guard.code-shell` | `execute_code` code, or `process_manage` input, that starts a process and names gh, git or `api.github.com` | Run gh and git through the terminal tool. |
| `guard.unparseable` | Text with gh or git that the guard cannot tokenize | Fix the quoting. |
| `guard.too-large` | Command text over 262,144 characters | Split the command. |
| `guard.internal` | Any guard error, or pr-lint that cannot run | Tell the user. Do not retry the same action in another form. |

If one push breaks several rules, the guard reports the first in this order: no-verify, implicit (destination built by the shell), protected, force, delete, implicit.

### 3.1 Quoting

The guard treats `$` and backticks like bash does:

- Inside single quotes, or after a backslash, they are literal. ``--title 'Add the `--retry` flag'`` passes, and pr-lint sees the backticks.
- Elsewhere they mark text that the shell builds when the command runs. The guard cannot read that text. It blocks it where the value matters: a PR title or body, a GraphQL field, a push destination, a URL for a write request, or a git config key.

### 3.2 Commands that run other commands

Many programs run their arguments as a command, for example `script -c`, `tmux`, `ssh`, `flock`, `parallel` or `vim -c '!...'`. The guard does not list them. It blocks any program that has gh or git at a command position in an argument. Some exceptions apply:

- The guard unwraps `env`, `timeout`, `nice`, `nohup`, `setsid`, `sudo`, `xargs`, `watch`, `busybox` and the shells, and checks the inner command with the normal rules.
- Data-only programs pass, such as `echo`, `grep`, `rg`, `cat`, `ls` and `jq`.
- `sed` passes unless its script uses the GNU `e` command or the `e` flag.
- `awk` passes unless its code calls `system()` or pipes to a command.

Values that git or ssh runs as a command are checked as commands: `core.pager`, `core.editor`, `core.sshCommand`, `core.fsmonitor`, `credential.helper` and similar keys, and the variables `GIT_PAGER`, `PAGER`, `GIT_EDITOR`, `EDITOR`, `GIT_SSH_COMMAND` and `LESSOPEN`. So `GIT_PAGER=cat git log` passes, and `GIT_PAGER='gh pr merge 1' git log` is blocked as `guard.gh-merge`. The same applies to `git difftool -x`, `git filter-branch --*-filter`, `git grep -O` and `--upload-pack`, `--receive-pack` or `--exec`.

## 4. The one PR form it accepts

The guard must read the title and body to lint them. Use this form:

```sh
gh pr create --base main --title "Retry S3 uploads on HTTP 503 instead of failing" --body-file - <<'EOF'
## Why
...
## What changed
...
## How I verified it
- `pytest tests/export` -> `31 passed`
## Risk and rollback
...
## Not in this PR
None. Retries for other status codes need a separate change.

---
Drafted by Hermes Agent (<model id>). Reviewed and merged by a human.
EOF
```

`gh pr edit <n>` accepts the same `--title` and `--body-file - <<'EOF'` parts. It lints only the parts you give.

If the title has a backtick or `$`, put it in single quotes.

## 5. How it is wired

- **Hook entry.** The `hooks:` block in `private_dot_hermes/config.yaml` registers the guard for `pre_tool_call` on `terminal`, `process_manage` and `execute_code`. The command string is `~/.local/bin/hermes-pr-guard`.
- **Allowlist.** The gateway runs without a TTY. It needs a matching entry in `~/.hermes/shell-hooks-allowlist.json`. The `command` value must equal the config string exactly.
- **Three copies.** chezmoi applies `dot_local/bin/executable_hermes-pr-guard`, `executable_pr-lint.sh` and `executable_pr-size.sh` to `~/.local/bin`. They are copies, because chezmoi does not symlink executable files.
- **No code from skills.** Hermes syncs `~/.hermes/skills` back from the VM. VM code could change files there. The guard therefore runs only the `pr-lint.sh` next to itself, and it refuses a path inside the skills tree.
- **Fail closed.** The entry sets `fail_closed: true` and `timeout: 10`. A crash, a timeout or bad output blocks the tool call. The guard also catches its own errors and blocks with `guard.internal`.
- **Log.** Each block adds one JSON line to `~/.hermes/logs/hermes-pr-guard.log`: time, session id, tool, rule and the SHA-256 of the command. The log never holds the command text.

## 6. Operate

Test one command. Write a payload file, then fire the hook:

```sh
printf '%s\n' '{"args":{"command":"gh pr merge 3"}}' > /tmp/guard-payload.json
hermes hooks test pre_tool_call --for-tool terminal --payload-file /tmp/guard-payload.json
```

Expect a parsed block with `[guard.gh-merge]`.

Check the hook health:

```sh
hermes hooks list
hermes hooks doctor
```

View the recent blocks:

```sh
tail -n 20 ~/.hermes/logs/hermes-pr-guard.log
```

Disable the guard for a while. The running gateway drops it in about 30 seconds:

```sh
hermes hooks revoke ~/.local/bin/hermes-pr-guard
```

Enable it again. The entry records the script mtime, as Hermes does, so `hermes hooks doctor` can warn when the script changes later:

```sh
f="$HOME/.hermes/shell-hooks-allowlist.json"; [ -f "$f" ] || printf '{"approvals":[]}\n' > "$f"
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
mt=$(/usr/bin/python3 -I -c 'import datetime as d, os, sys; print(d.datetime.fromtimestamp(os.path.getmtime(os.path.expanduser(sys.argv[1])), tz=d.timezone.utc).isoformat().replace("+00:00", "Z"))' ~/.local/bin/hermes-pr-guard)
jq --arg ev pre_tool_call --arg cmd '~/.local/bin/hermes-pr-guard' --arg ts "$now" --arg mt "$mt" \
  '.approvals |= (map(select(.event != $ev or .command != $cmd)) + [{event:$ev, command:$cmd, approved_at:$ts, script_mtime_at_approval:$mt}])' \
  "$f" > "$f.tmp" && mv "$f.tmp" "$f" && chmod 600 "$f"
```

An interactive `hermes --accept-hooks` launch also records a correct entry.

After you edit the guard or the config, apply the copies and restart the gateway. It relaunches on next use:

```sh
/usr/bin/python3 -I ~/.config/dotfiles/scripts/tests/test_hermes_pr_guard.py
chezmoi apply ~/.local/bin/hermes-pr-guard ~/.local/bin/pr-lint.sh ~/.local/bin/pr-size.sh
hermes gateway stop
```

The apply changes the script mtime. `hermes hooks doctor` then warns "script modified since approval". Review the diff, then run the enable snippet above to record the new mtime.

## 7. Update the pr-lint copies

The canonical `pr-lint.sh` and `pr-size.sh` live in the `pr-authoring` skill. The VM can write to that tree. Copy from it only when the skills baseline is clean.

1. Run `hermes-skills-diff status` and confirm that it reports no drift.
2. Run the skill tests: `bash ~/.hermes/skills/software-development/pr-authoring/scripts/tests/run-tests.sh`.
3. Copy both scripts:

   ```sh
   s=~/.hermes/skills/software-development/pr-authoring/scripts
   d=~/.config/dotfiles/dot_local/bin
   cp "$s/pr-lint.sh" "$d/executable_pr-lint.sh"
   cp "$s/pr-size.sh" "$d/executable_pr-size.sh"
   cmp "$s/pr-lint.sh" "$d/executable_pr-lint.sh" && cmp "$s/pr-size.sh" "$d/executable_pr-size.sh"
   ```

4. Read the diff with `git -C ~/.config/dotfiles diff dot_local/bin`.
5. Run the guard tests, then `chezmoi apply` the three targets.
6. Update the kontainer copy in `.github/scripts/` in a separate PR.

## 8. Troubleshooting

**Every terminal call is blocked with `guard.internal`.** The guard or pr-lint fails. Do this:

1. Run `/usr/bin/python3 -I ~/.config/dotfiles/scripts/tests/test_hermes_pr_guard.py`.
2. Run `hermes hooks doctor`.
3. If `~/.local/bin/pr-lint.sh` is missing, run the `chezmoi apply` command from section 6.
4. If you need the agent at once, revoke the hook as in section 6. Re-enable it after the fix.

**A message says `hook ... failed closed`.** Hermes could not run the guard, or it timed out. Check that `~/.local/bin/hermes-pr-guard` exists, is executable and starts with `#!/usr/bin/python3 -I`.

**A newer gh or git command is blocked as an alias.** The guard has fixed lists of gh commands (gh 2.104.0) and git sub-commands (git 2.56.1). Add the new name to `GH_TOP` or `GIT_KNOWN` in the guard, then run the tests.

## Skills tamper check

### Why

Hermes syncs `~/.hermes/skills` to the VM. At teardown it copies changed and new files from the VM back into that tree, mode bits included. The agent on the Mac then loads those skills. Code on the VM is untrusted, so a compromised agent can rewrite a skill. `hermes-skills-diff` makes every such change visible.

### How it works

- The baseline is a git repository in `~/.local/share/hermes-skills-baseline.git` (mode 700). The skills tree is its work tree. The git dir sits outside the synced tree, so sync-back cannot reach it.
- Every git call runs without global or system git config, without hooks and without fsmonitor. Attributes come from an empty tree, so an in-tree `.gitattributes` cannot hide a diff or start a filter.
- New files are found without the standard ignore files. An in-tree `.gitignore` cannot hide a file.
- Any entry named `.git` at any depth shows as an `X` line. A planted `.git/config` could run code when someone runs git inside the tree.
- Odd file names show C-quoted. `diff` replaces control characters with `?`, so escape sequences from the VM cannot reach your terminal.
- An `on_session_start` hook runs `hermes-skills-diff notify`. On drift it shows a macOS notification with a fixed text and a count. File names never reach AppleScript. The hook cannot block a session.

### Daily use

1. If the notification "Hermes skills drift" appears, run `hermes-skills-diff`. It lists `M` (modified), `D` (deleted), `A` (new), `T` (type change) and `X` (`.git` entry) lines.
2. Run `hermes-skills-diff diff` to read the changes. Add paths to narrow it down.
3. If a change is legitimate, run `hermes-skills-diff accept -m "<reason>"`. Accept only when no agent session runs.
4. If a change is unwanted, run `hermes-skills-diff restore <path>...`. It restores tracked files from the baseline. It never deletes new files: review and delete those yourself.
5. If an `X` line appears, treat it as an incident. Inspect the `.git` entry without git, then delete it. `accept` refuses while any `.git` entry exists.

Run `hermes-skills-diff log` to see past baselines and their reasons. Paths are relative to the skills directory, as `status` prints them.

### After `hermes update` or a curator run

Expect changes to bundled skills, `.bundled_manifest` and `.hub/`. Review them with `diff` as usual. Then accept them with a reason, for example `accept -m "hermes update to v0.23.7"`.

### Never run plain git inside `~/.hermes/skills`

Plain git reads the config of any `.git` directory it finds in the tree. Always use `hermes-skills-diff`.

### Limits

- It detects changes. It does not prevent them, and it does not stop a running session from loading a changed skill.
- It ignores these files: `._*` (AppleDouble), `.DS_Store`, `.usage.json`, `.usage.json.lock`, `.curator_ledger.jsonl`, `.curator_state`, `.locks/`, `.hub/audit.log` and `.hub/index-cache/`. Changes there stay invisible. `.usage.json` also holds skill pins, so a changed pin goes unnoticed.
- A change you accept without reading becomes part of the baseline.

### Recovery when the baseline itself is suspect

The bundled source in `~/.hermes/hermes-agent/skills` comes from the Hermes repository, not from the VM. Compare against it:

```sh
diff -rq ~/.hermes/hermes-agent/skills ~/.hermes/skills | grep -v -e '/\._' -e ': \._'
```

Your own skills, such as `software-development/pr-authoring`, are not in the bundled source. Review them by hand. Then move the old baseline aside and run `hermes-skills-diff init`.

### Tests

Run `bash scripts/tests/test_hermes_skills_diff.sh`. It works on a copy of the tree. Set `HSD_TEST_TMP` to choose the scratch parent dir. The tool reads `HERMES_SKILLS_DIR` and `HERMES_SKILLS_BASELINE_GIT_DIR` for tests; leave both unset in normal use.

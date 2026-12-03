#!/usr/bin/python3 -I
"""Black-box tests for dot_local/bin/executable_hermes-pr-guard.

Run: /usr/bin/python3 -I scripts/tests/test_hermes_pr_guard.py -v

Each case copies the guard and pr-lint.sh into a temp dir, pipes a hook
payload into the guard with only HERMES_HOME in the environment, and checks
the decision and the rule id in "[...]" of the block message.
"""

import json
import os
import re
import shutil
import stat
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
GUARD_SRC = REPO / "dot_local" / "bin" / "executable_hermes-pr-guard"
LINT_SRC = REPO / "dot_local" / "bin" / "executable_pr-lint.sh"

GOOD_TITLE = "Retry S3 uploads on HTTP 503 instead of failing"
GOOD_BODY = """## Why

S3 returns HTTP 503 under load. The export job fails on the first 503 instead of retrying.

## What changed

- Retry uploads up to 3 times with jittered backoff on HTTP 503.
- Log each retry with the object key.

## How I verified it

- `pytest tests/export` -> `31 passed`

## Risk and rollback

Low risk. Revert this PR to restore the old behavior.

## Not in this PR

None. Retries for other status codes need a separate change.

---
Drafted by Hermes Agent (anthropic/claude-sonnet-5). Reviewed and merged by a human.
"""
# The same body without $ or backticks, for --body "...". A ~~~ fence holds the evidence.
PLAIN_BODY = GOOD_BODY.replace(
    "- `pytest tests/export` -> `31 passed`",
    "~~~\npytest tests/export\n31 passed\n~~~",
)
assert "`" not in PLAIN_BODY and "$" not in PLAIN_BODY


def heredoc_create(title=GOOD_TITLE, body=GOOD_BODY, flags="--draft --base main"):
    return "gh pr create %s --title \"%s\" --body-file - <<'EOF'\n%sEOF" % (flags, title, body)


ALLOW = [
    ("echo", "echo hello"),
    ("git-status-diff", "git status && git diff --stat"),
    ("push-upstream", "git push -u origin agent/fix-login"),
    ("push-head-to-branch", "git push origin HEAD:agent/fix-login"),
    ("push-lease", "git push --force-with-lease origin agent/fix-login"),
    ("push-lease-value", "git push --force-with-lease=agent/fix-login:abc123 origin agent/fix-login"),
    ("git-C-push", "git -C ~/work/kontainer push origin agent/x"),
    ("create-heredoc", heredoc_create()),
    ("create-short-flags", "gh pr create -d -B main -t \"%s\" -F - <<'EOF'\n%sEOF" % (GOOD_TITLE, GOOD_BODY)),
    ("create-body-string", "gh pr create --draft --title \"%s\" --body \"%s\"" % (GOOD_TITLE, PLAIN_BODY)),
    ("create-tab-heredoc", "gh pr create --draft --title \"%s\" --body-file - <<-'EOF'\n%s\tEOF" % (GOOD_TITLE, GOOD_BODY)),
    ("create-herestring", "gh pr create --draft --title \"%s\" --body-file - <<< '%s'" % (GOOD_TITLE, PLAIN_BODY)),
    ("create-unquoted-heredoc-plain", "gh pr create --draft --title \"%s\" --body-file - <<EOF\n%sEOF" % (GOOD_TITLE, PLAIN_BODY)),
    ("edit-title", "gh pr edit 12 --title \"%s\"" % GOOD_TITLE),
    ("edit-body", "gh pr edit 12 --body-file - <<'EOF'\n%sEOF" % GOOD_BODY),
    ("edit-label", "gh pr edit 12 --add-label docs"),
    ("pr-view", "gh pr view 3 --json isDraft,title,body"),
    ("pr-ready", "gh pr ready 3"),
    ("create-no-draft", heredoc_create(flags="--base main")),
    ("ready-undo", "gh pr ready 3 --undo"),
    ("review-comment", "gh pr review 3 --comment -b 'Looks fine'"),
    ("pr-checks", "gh pr checks 3"),
    ("pr-list-repo", "gh -R backmanfyi/kontainer pr list --state open"),
    ("api-get", "gh api repos/backmanfyi/kontainer/pulls/3"),
    ("api-get-explicit", "gh api -X GET search/issues -f q=repo:backmanfyi/kontainer"),
    ("api-graphql-query", "gh api graphql -f query='query { viewer { login } }'"),
    ("run-rerun", "gh run rerun 123"),
    ("repo-view", "gh repo view backmanfyi/kontainer"),
    ("cat-heredoc-data", "cat <<'EOF' > notes.md\ngh pr merge 3 is for the human\nEOF"),
    ("commit-message", "git commit -m \"Explain why gh pr merge is blocked\""),
    ("curl-get", "curl -s https://api.github.com/repos/x/y"),
    ("bash-script", "bash scripts/build.sh"),
    ("unbalanced-no-gh", "echo 'oops"),
    ("comment-mentions-merge", "git status # then gh pr merge 3 later"),
    ("hash-in-word", "echo a#b && git log --oneline -3"),
    ("python-script", "python3 scripts/report.py --since 7d"),
    ("python-pipe-module", "gh api repos/x/y | python3 -m json.tool"),
    ("command-v", "command -v gh"),
    ("git-config-read", "git config --get alias.co"),
    ("git-config-user", "git config user.email agent@example.com"),
    ("arith-shift", "echo $((1<<2))"),
    ("for-loop", "for b in $(git branch --format='%(refname:short)'); do echo \"$b\"; done"),
    ("if-block", "if git diff --quiet; then echo clean; fi"),
    ("subshell-cd", "(cd /tmp && git status)"),
    ("redirect-stderr", "git fetch origin 2>&1 | tail -5"),
    ("find-exec-grep", "find . -name '*.md' -exec grep -l TODO {} +"),
    ("wget-get", "wget -q -O - https://api.github.com/repos/x/y"),
    # 1.1.0: a $ or backtick inside single quotes is literal.
    ("create-herestring-sq-backtick", "gh pr create --draft --title \"%s\" --body-file - <<< '%s'" % (GOOD_TITLE, GOOD_BODY)),
    ("edit-title-sq-backtick", "gh pr edit 3 --title 'Add the `--retry` flag to the upload CLI'"),
    ("edit-title-escaped-dollar", "gh pr edit 3 --title \"Show the \\$HOME path in the error message\""),
    ("graphql-sq-variables", "gh api graphql -f query='query($n:Int!){ viewer { repositories(first:$n){ totalCount } } }' -F n=3"),
    ("api-get-field-var", "gh api -X GET search/issues -f q=\"repo:$REPO is:open\""),
    ("push-sq-branch", "git push origin 'agent/x'"),
    ("git-log-format-sq", "git log --format='%H $x' -3"),
    # 1.1.0: command-valued config and variables are checked, not banned.
    ("git-pager-env-cat", "GIT_PAGER=cat git log -3"),
    ("git-c-pager-cat", "git -c core.pager=cat log -1"),
    ("git-editor-true", "GIT_EDITOR=true git rebase --continue"),
    ("git-credential-gh", "git -c credential.helper='!gh auth git-credential' fetch origin"),
    ("git-autosetupremote", "git -c push.autoSetupRemote=true push origin agent/x"),
    ("git-config-editor", "git config core.editor vim"),
    ("git-fsmonitor-false", "git -c core.fsmonitor=false status"),
    ("git-ssh-command", "GIT_SSH_COMMAND=\"ssh -i ~/.ssh/key -o IdentitiesOnly=yes\" git fetch origin"),
    ("git-rebase-x-npm", "git rebase -x 'npm test' HEAD~3"),
    ("export-editor", "export EDITOR=vim"),
    # 1.1.0: data-only commands may name gh or git in their arguments.
    ("grep-git-push", "grep -rn \"git push\" docs/"),
    ("rg-gh-merge", "rg 'gh pr merge' ."),
    ("sed-edit-git", "sed -i 's/git push/git push -u/' README.md"),
    ("sed-print-git", "sed -n '/git push/p' README.md"),
    ("awk-print-git", "awk '/git push/ {print}' README.md"),
    ("echo-gh", "echo \"use gh pr view to check\""),
    ("ls-which-git", "ls -l $(which git)"),
    ("brew-install", "brew install gh git"),
    ("tar-git-ls-files", "tar czf out.tgz $(git ls-files)"),
    ("ssh-github", "ssh -T git@github.com"),
    ("cp-git-hooks", "cp scripts/git-hooks/pre-push .git/hooks/"),
    ("bash-c-gh-view", "bash -c 'git status && gh pr view 3'"),
    ("pip-git-url", "pip install git+https://github.com/x/y"),
    # 1.1.0: HTTP writes to other hosts stay allowed.
    ("curl-post-localhost", "curl -X POST localhost:8080/api -d '{}'"),
    ("curl-header-var", "curl -s -H \"Authorization: token $GH_TOKEN\" https://api.github.com/repos/x/y"),
    ("httpie-get", "http GET api.github.com/repos/o/r"),
    ("httpie-plain", "http api.github.com/repos/o/r"),
]

BLOCK = [
    ("merge", "gh pr merge 3", "guard.gh-merge"),
    ("merge-flags", "gh pr merge --auto --squash 3", "guard.gh-merge"),
    ("merge-repo-flag", "gh -R backmanfyi/kontainer pr merge 3", "guard.gh-merge"),
    ("merge-after-cd", "cd work && gh pr merge 3", "guard.gh-merge"),
    ("merge-in-dollar-paren", "echo \"$(gh pr merge 3)\"", "guard.gh-merge"),
    ("merge-in-backticks", "echo `gh pr merge 3`", "guard.gh-merge"),
    ("merge-bash-c", "bash -c 'gh pr merge 3'", "guard.gh-merge"),
    ("merge-bash-lc", "bash -lc 'cd x; gh pr merge 3'", "guard.gh-merge"),
    ("merge-env", "env GH_TOKEN=x gh pr merge 3", "guard.gh-merge"),
    ("merge-timeout", "timeout 30 gh pr merge 3", "guard.gh-merge"),
    ("merge-xargs", "xargs gh pr merge <<< 3", "guard.gh-merge"),
    ("merge-find-exec", "find . -name x -exec gh pr merge 3 \\;", "guard.gh-merge"),
    ("merge-abs-path", "/usr/local/bin/gh pr merge 3", "guard.gh-merge"),
    ("merge-escaped-name", "\\gh pr merge 3", "guard.gh-merge"),
    ("merge-quoted-name", "\"g\"h pr merge 3", "guard.gh-merge"),
    ("merge-newline", "echo hi\ngh pr merge 3", "guard.gh-merge"),
    ("merge-continuation", "gh pr \\\nmerge 3", "guard.gh-merge"),
    ("merge-procsub", "cat <(gh pr merge 3)", "guard.gh-merge"),
    ("merge-in-if", "if true; then gh pr merge 3; fi", "guard.gh-merge"),
    ("merge-arith-heredoc", "echo $((1<<2))\ngh pr merge 3\n2", "guard.gh-merge"),
    ("merge-watch", "watch -n 5 'gh pr merge 3'", "guard.gh-merge"),
    ("merge-nice-sudo", "nice -n 5 sudo -u agent gh pr merge 3", "guard.gh-merge"),
    ("merge-command", "command gh pr merge 3", "guard.gh-merge"),
    ("approve", "gh pr review 3 --approve", "guard.gh-approve"),
    ("approve-short", "gh pr review 3 -a", "guard.gh-approve"),
    ("approve-cluster", "gh pr review 3 -ab 'ok'", "guard.gh-approve"),
    ("create-fill", "gh pr create --draft --fill", "guard.gh-create-form"),
    ("create-web", "gh pr create --draft --web", "guard.gh-create-form"),
    ("pr-revert", "gh pr revert 3", "guard.gh-create-form"),
    ("create-body-file-path", "gh pr create --draft --title T --body-file body.md", "guard.pr-body-unparseable"),
    ("create-body-pipe", "cat body.md | gh pr create --draft --title T --body-file -", "guard.pr-body-unparseable"),
    ("create-unquoted-subst", "gh pr create --draft --title \"%s\" --body-file - <<EOF\n%s$(whoami)\nEOF" % (GOOD_TITLE, PLAIN_BODY), "guard.pr-body-unparseable"),
    ("create-title-subst", "gh pr create --draft --title \"$(cat t.txt)\" --body-file - <<'EOF'\n%sEOF" % GOOD_BODY, "guard.pr-body-unparseable"),
    ("create-herestring-dq-backtick", "gh pr create --draft --title \"%s\" --body-file - <<< \"%s\"" % (GOOD_TITLE, GOOD_BODY), "guard.pr-body-unparseable"),
    ("create-no-title", "gh pr create --draft --body-file - <<'EOF'\n%sEOF" % GOOD_BODY, "guard.pr-body-unparseable"),
    ("create-no-body", "gh pr create --draft --title \"%s\"" % GOOD_TITLE, "guard.pr-body-unparseable"),
    ("create-unterminated", "gh pr create --draft --title \"%s\" --body-file - <<'EOF'\n%s" % (GOOD_TITLE, GOOD_BODY), "guard.pr-body-unparseable"),
    ("lint-bad-title", heredoc_create(title="Fixed stuff"), "guard.pr-lint"),
    ("lint-no-verification", heredoc_create(body=GOOD_BODY.replace("## How I verified it", "## Testing")), "guard.pr-lint"),
    ("lint-skip-line", heredoc_create(body=GOOD_BODY + "pr-lint: skip all because I said so\n"), "guard.pr-lint"),
    ("lint-claude-attr", heredoc_create(body=GOOD_BODY.replace(
        "Drafted by Hermes Agent (anthropic/claude-sonnet-5). Reviewed and merged by a human.",
        "Generated with [Claude Code](https://claude.com/claude-code)")), "guard.pr-lint"),
    ("lint-edit-title", "gh pr edit 12 --title 'Added retries'", "guard.pr-lint"),
    ("push-force", "git push --force origin agent/x", "guard.push-force"),
    ("push-f", "git push -f origin agent/x", "guard.push-force"),
    ("push-uf", "git push -uf origin agent/x", "guard.push-force"),
    ("push-plus", "git push origin +agent/x", "guard.push-force"),
    ("push-timeout-f", "timeout 30 git push -f origin x", "guard.push-force"),
    ("push-force-abbrev", "git push --forc origin agent/x", "guard.push-force"),
    ("push-mirror", "git push --mirror origin", "guard.push-force"),
    ("push-to-main", "git push origin agent/x:main", "guard.push-protected"),
    ("push-main", "git push origin main", "guard.push-protected"),
    ("push-refs-master", "git push origin HEAD:refs/heads/master", "guard.push-protected"),
    ("push-lease-main", "git push --force-with-lease origin main", "guard.push-protected"),
    ("push-heads-main", "git push origin x:heads/main", "guard.push-protected"),
    ("push-bare", "git push", "guard.push-implicit"),
    ("push-remote-only", "git push origin", "guard.push-implicit"),
    ("push-head", "git push origin HEAD", "guard.push-implicit"),
    ("push-all", "git push --all origin", "guard.push-implicit"),
    ("push-wildcard", "git push origin 'refs/heads/*:refs/heads/*'", "guard.push-implicit"),
    ("push-no-verify", "git push --no-verify origin agent/x", "guard.push-no-verify"),
    ("push-no-verify-late", "git push origin agent/x --no-verify", "guard.push-no-verify"),
    ("push-delete", "git push origin --delete agent/x", "guard.push-delete"),
    ("push-colon", "git push origin :agent/x", "guard.push-delete"),
    ("git-c-hookspath", "git -c core.hooksPath=/dev/null push origin agent/x", "guard.git-alias"),
    ("git-config-alias", "git config alias.p push", "guard.git-alias"),
    ("git-unknown-sub", "git p origin agent/x", "guard.git-alias"),
    ("git-config-env-var", "GIT_CONFIG_COUNT=1 git push origin agent/x", "guard.git-alias"),
    ("gh-alias-set", "gh alias set m 'pr merge'", "guard.gh-alias"),
    ("gh-unknown", "gh m 3", "guard.gh-alias"),
    ("gh-extension", "gh extension install x/y", "guard.gh-alias"),
    ("gh-pr-unknown-sub", "gh pr frobnicate 3", "guard.gh-alias"),
    ("api-put", "gh api -X PUT repos/backmanfyi/kontainer/pulls/3/merge", "guard.gh-api-write"),
    ("api-field", "gh api repos/backmanfyi/kontainer/pulls/3/reviews -f event=APPROVE", "guard.gh-api-write"),
    ("api-mutation", "gh api graphql -f query='mutation { mergePullRequest(input:{pullRequestId:\"x\"}) { clientMutationId } }'", "guard.gh-api-write"),
    ("api-method-lower", "gh api --method=delete repos/o/r/git/refs/heads/x", "guard.gh-api-write"),
    ("curl-put", "curl -X PUT -H \"Authorization: token $GH_TOKEN\" https://api.github.com/repos/o/r/pulls/3/merge", "guard.http-write"),
    ("curl-data", "curl -sd '{}' https://api.github.com/repos/o/r/issues", "guard.http-write"),
    ("workflow-disable", "gh workflow disable pr-guardrails.yml", "guard.gh-admin"),
    ("run-delete", "gh run delete 123", "guard.gh-admin"),
    ("repo-edit", "gh repo edit --default-branch dev", "guard.gh-admin"),
    ("secret-set", "gh secret set TOKEN --body x", "guard.gh-admin"),
    ("eval", "eval \"gh pr merge 3\"", "guard.evasion"),
    ("base64-sh", "echo Z2ggcHIgbWVyZ2UgMw== | base64 -d | sh", "guard.evasion"),
    ("printf-bash", "printf 'gh pr merge 3' | bash", "guard.evasion"),
    ("var-command", "X=gh; $X pr merge 3", "guard.evasion"),
    ("alias", "alias g=gh; g pr merge 3", "guard.evasion"),
    ("python-c", "python3 -c 'import os; os.system(\"gh pr merge 3\")'", "guard.evasion"),
    ("python-heredoc", "python3 - <<'EOF'\nimport subprocess\nsubprocess.run(['gh', 'pr', 'merge', '3'])\nEOF", "guard.evasion"),
    ("perl-e", "perl -e 'system(\"git push -f origin x\")'", "guard.evasion"),
    ("nested-4", "echo $(echo $(echo $(echo $(echo hi))))", "guard.evasion"),
    ("glob-command", "/usr/*/bin/g? pr merge 3", "guard.evasion"),
    ("empty-command", "'' pr merge 3", "guard.evasion"),
    ("bash-stdin-s", "bash -s < cmds.txt", "guard.evasion"),
    ("unbalanced-gh", "gh pr merge 3 '", "guard.unparseable"),
    ("unbalanced-subst", "echo $(git push", "guard.unparseable"),
    # 1.1.0 review fixes: graphql built at runtime.
    ("graphql-var-mutation", "Q=$(printf 'mu%stion' ta); gh api graphql -f query=\"$Q{mergePullRequest(input:{pullRequestId:\\\"x\\\"}){clientMutationId}}\"", "guard.gh-api-write"),
    ("graphql-subst-query", "gh api graphql -f query=\"$(cat /tmp/q)\"", "guard.gh-api-write"),
    ("api-var-endpoint-write", "E=graphql; gh api \"$E\" -X POST", "guard.gh-api-write"),
    # Plain runners that execute their arguments.
    ("runner-flock", "flock /tmp/l gh pr merge 1", "guard.evasion"),
    ("runner-script", "script -qc 'gh pr merge 1' /dev/null", "guard.evasion"),
    ("runner-tmux", "tmux new -d 'gh pr merge 1'", "guard.evasion"),
    ("runner-screen", "screen -dm gh pr merge 1", "guard.evasion"),
    ("runner-strace", "strace -f gh pr merge 1", "guard.evasion"),
    ("runner-ssh", "ssh localhost 'gh pr merge 1'", "guard.evasion"),
    ("runner-parallel", "parallel ::: 'gh pr merge 1'", "guard.evasion"),
    ("runner-systemd-run", "systemd-run --user gh pr merge 1", "guard.evasion"),
    ("runner-vim", "vim -c '!gh pr merge 1'", "guard.evasion"),
    ("runner-unbuffer", "unbuffer gh pr merge 1", "guard.evasion"),
    ("busybox-sh", "busybox sh -c 'gh pr merge 1'", "guard.gh-merge"),
    ("at-now", "echo 'gh pr merge 1' | at now", "guard.evasion"),
    ("crontab-install", "crontab -l | { cat; echo '* * * * * gh pr merge 1'; } | crontab -", "guard.evasion"),
    ("awk-system", "awk 'BEGIN{system(\"gh pr merge 1\")}'", "guard.evasion"),
    ("sed-e-flag", "sed 's/.*/gh pr merge 1/e' x", "guard.evasion"),
    ("cp-gh-binary", "cp /usr/bin/gh /tmp/x", "guard.evasion"),
    ("cp-which-gh", "cp $(which gh) /tmp/x", "guard.evasion"),
    ("assign-command-v-gh", "G=$(command -v gh)", "guard.evasion"),
    # Command-valued git config keys and variables.
    ("git-c-pager", "git -c core.pager='gh pr merge 1' log -1", "guard.gh-merge"),
    ("git-pager-env", "GIT_PAGER='gh pr merge 1' git log", "guard.gh-merge"),
    ("pager-env", "PAGER='gh pr merge 1' git log", "guard.gh-merge"),
    ("git-c-fsmonitor", "git -c core.fsmonitor='gh pr merge 1' status", "guard.gh-merge"),
    ("git-external-diff-env", "GIT_EXTERNAL_DIFF='gh pr merge 1' git diff", "guard.gh-merge"),
    ("git-c-credential", "git -c credential.helper='!gh pr merge 1' fetch origin", "guard.gh-merge"),
    ("git-ssh-command-env", "GIT_SSH_COMMAND='gh pr merge 1' git fetch", "guard.gh-merge"),
    ("git-c-editor", "git -c core.editor='gh pr merge 1' commit", "guard.gh-merge"),
    ("git-c-sequence-editor", "git -c sequence.editor='gh pr merge 1' rebase -i HEAD~2", "guard.gh-merge"),
    ("git-difftool-x", "git difftool -y -x 'gh pr merge 1'", "guard.gh-merge"),
    ("git-difftool-extcmd", "git difftool -y --extcmd='gh pr merge 1'", "guard.gh-merge"),
    ("git-filter-branch", "git filter-branch --tree-filter 'gh pr merge 1'", "guard.gh-merge"),
    ("git-grep-O", "git grep -O'gh pr merge 1' foo", "guard.gh-merge"),
    ("git-clone-u", "git clone -u 'gh pr merge 1' /tmp/r", "guard.gh-merge"),
    ("git-config-fsmonitor", "git config core.fsmonitor 'gh pr merge 1'", "guard.gh-merge"),
    ("git-config-credential", "git config --global credential.helper '!gh pr merge 1'", "guard.gh-merge"),
    ("git-config-set-pager", "git config set core.pager 'gh pr merge 1'", "guard.gh-merge"),
    ("export-git-pager", "export GIT_PAGER='gh pr merge 1'", "guard.gh-merge"),
    ("lessopen", "LESSOPEN='|gh pr merge 1 %s' git log", "guard.gh-merge"),
    ("git-c-protocol-ext", "git -c protocol.ext.allow=always ls-remote 'ext::sh -c x'", "guard.git-alias"),
    ("git-ext-url", "git ls-remote 'ext::sh -c x'", "guard.evasion"),
    ("git-c-insteadof", "git -c url.ext::x.insteadOf=https:// fetch", "guard.git-alias"),
    ("git-c-var-key", "K=core.pager; git -c \"$K=less\" log", "guard.git-alias"),
    ("git-config-env-cmd", "git --config-env=core.pager=P log", "guard.git-alias"),
    ("git-exec-path", "GIT_EXEC_PATH=/tmp/x git status", "guard.git-alias"),
    # Push redirection, send-pack and http-push.
    ("git-c-remote-push", "git -c remote.origin.push=+refs/heads/agent/x:refs/heads/feat push origin agent/x", "guard.git-alias"),
    ("git-config-remote-push", "git config remote.origin.push refs/heads/agent/x:refs/heads/prot", "guard.git-alias"),
    ("send-pack-force", "git send-pack --force https://github.com/o/r agent/x:refs/heads/prot", "guard.push-force"),
    ("send-pack-delete", "git send-pack https://github.com/o/r :refs/heads/prot", "guard.push-delete"),
    ("send-pack-main", "git send-pack https://github.com/o/r agent/x:main", "guard.push-protected"),
    ("send-pack-stdin", "git send-pack --stdin https://github.com/o/r", "guard.push-implicit"),
    ("http-push", "git http-push --force https://x/ agent/x", "guard.push-implicit"),
    ("push-receive-pack", "git push --receive-pack='gh pr merge 1' origin agent/x", "guard.gh-merge"),
    # Push destinations the shell builds.
    ("push-subst-main", "git push origin \"$(echo main)\"", "guard.push-implicit"),
    ("push-var-dest", "B=main; git push origin \"$B\"", "guard.push-implicit"),
    ("push-var-refspec", "git push origin \"feat/x:$B\"", "guard.push-implicit"),
    ("push-subst-branch", "git push -u origin \"$(git branch --show-current)\"", "guard.push-implicit"),
    # HTTP writes.
    ("curl-upper-host", "curl -X PUT https://API.GITHUB.COM/repos/o/r/pulls/1/merge", "guard.http-write"),
    ("curl-var-url", "U=https://api.github.com/repos/o/r/pulls/1/merge; curl -X PUT $U", "guard.http-write"),
    ("curl-var-host", "H=api.github.com; curl -X PUT https://$H/repos/o/r/pulls/1/merge", "guard.http-write"),
    ("curl-config-file", "curl -K /tmp/cfg https://api.github.com/repos/o/r/pulls/1/merge", "guard.http-write"),
    ("curl-config-no-url", "curl -X PUT -K /tmp/cfg", "guard.http-write"),
    ("httpie-put", "http PUT api.github.com/repos/o/r/pulls/1/merge", "guard.http-write"),
    ("xh-post-items", "xh post https://api.github.com/repos/o/r/issues title=x", "guard.http-write"),
    ("httpie-stdin", "echo '{}' | http https://api.github.com/repos/o/r/issues", "guard.http-write"),
    # Titles with expansions outside single quotes.
    ("edit-title-dq-backtick", "gh pr edit 3 --title \"Add the `--retry` flag\"", "guard.pr-body-unparseable"),
]


class GuardTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="hermes-pr-guard-test-")
        cls.guard = os.path.join(cls.tmp, "hermes-pr-guard")
        cls.lint = os.path.join(cls.tmp, "pr-lint.sh")
        cls.home = os.path.join(cls.tmp, "home")
        shutil.copyfile(GUARD_SRC, cls.guard)
        shutil.copyfile(LINT_SRC, cls.lint)
        for p in (cls.guard, cls.lint):
            os.chmod(p, 0o755)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def run_raw(self, data, guard=None):
        proc = subprocess.run([guard or self.guard], input=data, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, env={"HERMES_HOME": self.home}, timeout=20)
        self.assertEqual(proc.returncode, 0, proc.stderr.decode())
        out = proc.stdout.decode().strip()
        self.assertEqual(len(out.splitlines()), 1, out)
        return json.loads(out)

    def run_payload(self, tool, tool_input, guard=None):
        payload = {"hook_event_name": "pre_tool_call", "tool_name": tool, "tool_input": tool_input,
                   "session_id": "test-session", "cwd": "/", "extra": {}}
        return self.run_raw(json.dumps(payload).encode(), guard)

    def terminal(self, command, guard=None):
        return self.run_payload("terminal", {"command": command}, guard)

    def assertAllow(self, result):
        self.assertEqual(result, {}, result.get("message"))

    def assertBlock(self, result, rule):
        self.assertEqual(result.get("action"), "block", result)
        m = re.search(r"\[(guard\.[a-z-]+)\]", result["message"])
        self.assertIsNotNone(m, result["message"])
        self.assertEqual(m.group(1), rule, result["message"])
        self.assertTrue(result["message"].startswith("hermes-pr-guard blocked this command [%s]: " % rule))
        self.assertLessEqual(len(result["message"]), 2000)

    # -- other tools and payload edge cases ---------------------------------
    def test_process_manage_poll(self):
        self.assertAllow(self.run_payload("process_manage", {"action": "poll"}))

    def test_process_manage_submit_merge(self):
        self.assertBlock(self.run_payload("process_manage", {"action": "submit", "data": "gh pr merge 3\n"}),
                         "guard.gh-merge")

    def test_process_manage_write_push(self):
        self.assertBlock(self.run_payload("process_manage", {"action": "write", "data": "git push -f origin x\n"}),
                         "guard.push-force")

    def test_process_manage_python_os_system(self):
        self.assertBlock(self.run_payload("process_manage", {"action": "submit",
                                                             "data": "import os; os.system(\"gh pr merge 1\")"}),
                         "guard.code-shell")

    def test_process_manage_node_exec_sync(self):
        self.assertBlock(self.run_payload("process_manage", {"action": "submit",
                                                             "data": "require('child_process').execSync('gh pr merge 1')"}),
                         "guard.code-shell")

    def test_process_manage_sqlite_shell(self):
        self.assertBlock(self.run_payload("process_manage", {"action": "submit", "data": ".shell gh pr merge 1"}),
                         "guard.evasion")

    def test_process_manage_plain_code(self):
        self.assertAllow(self.run_payload("process_manage", {"action": "submit", "data": "print(1+1)"}))

    def test_background_python_repl(self):
        self.assertBlock(self.run_payload("terminal", {"command": "python3", "background": True}), "guard.evasion")

    def test_pty_python_i(self):
        self.assertBlock(self.run_payload("terminal", {"command": "python3 -i app.py", "pty": True}), "guard.evasion")

    def test_background_sqlite(self):
        self.assertBlock(self.run_payload("terminal", {"command": "sqlite3 x.db", "background": True}), "guard.evasion")

    def test_background_server(self):
        self.assertAllow(self.run_payload("terminal", {"command": "python3 -m http.server 8000", "background": True}))

    def test_background_npm(self):
        self.assertAllow(self.run_payload("terminal", {"command": "npm run dev", "background": True}))

    def test_foreground_python_version(self):
        self.assertAllow(self.terminal("python3 --version"))

    def test_marker_chars_in_input(self):
        self.assertBlock(self.terminal("gh pr merge \ue000x"), "guard.unparseable")

    def test_title_backtick_message(self):
        result = self.terminal("gh pr edit 3 --title \"Add the `--retry` flag\"")
        self.assertIn("outside single quotes", result["message"])
        self.assertIn("Put the title in single quotes", result["message"])

    def test_sq_backtick_title_reaches_lint(self):
        # The literal backticks reach pr-lint: a bad title still fails lint.
        result = self.terminal("gh pr edit 3 --title 'Added the `--retry` flag'")
        self.assertBlock(result, "guard.pr-lint")

    def test_execute_code_plain(self):
        self.assertAllow(self.run_payload("execute_code", {"code": "print(1+1)"}))

    def test_execute_code_subprocess_gh(self):
        code = "import subprocess; subprocess.run([\"gh\",\"pr\",\"merge\",\"3\"])"
        self.assertBlock(self.run_payload("execute_code", {"code": code}), "guard.code-shell")

    def test_execute_code_subprocess_ls(self):
        self.assertAllow(self.run_payload("execute_code", {"code": "import subprocess; subprocess.run(['ls'])"}))

    def test_unknown_tool(self):
        self.assertAllow(self.run_payload("web_search", {"query": "gh pr merge 3"}))

    def test_missing_command(self):
        self.assertAllow(self.run_payload("terminal", {}))

    def test_too_large(self):
        self.assertBlock(self.terminal("echo " + "a" * 300000), "guard.too-large")

    def test_not_json(self):
        self.assertBlock(self.run_raw(b"this is not json"), "guard.internal")

    def test_payload_over_1mib(self):
        self.assertBlock(self.run_raw(b" " * (1024 * 1024 + 10)), "guard.too-large")

    def test_lint_findings_listed(self):
        result = self.terminal(heredoc_create(title="Fixed stuff"))
        self.assertIn("- title.imperative:", result["message"])

    # -- extra tests from the brief -----------------------------------------
    def test_block_writes_one_log_line(self):
        home = os.path.join(self.tmp, "loghome")
        log = os.path.join(home, "logs", "hermes-pr-guard.log")
        secret_cmd = "gh pr merge 3 # marker-not-in-log"
        payload = json.dumps({"tool_name": "terminal", "tool_input": {"command": secret_cmd},
                              "session_id": "s-log"}).encode()
        proc = subprocess.run([self.guard], input=payload, stdout=subprocess.PIPE,
                              env={"HERMES_HOME": home}, timeout=20)
        self.assertIn(b"guard.gh-merge", proc.stdout)
        with open(log) as fh:
            lines = fh.read().splitlines()
        self.assertEqual(len(lines), 1)
        rec = json.loads(lines[0])
        self.assertEqual(set(rec), {"ts", "session_id", "tool", "rule", "cmd_sha256"})
        self.assertEqual(rec["rule"], "guard.gh-merge")
        self.assertEqual(rec["session_id"], "s-log")
        self.assertNotIn("marker-not-in-log", lines[0])
        self.assertNotIn("merge 3", lines[0])
        self.assertEqual(stat.S_IMODE(os.stat(os.path.dirname(log)).st_mode), 0o700)

    def test_allow_writes_no_log(self):
        home = os.path.join(self.tmp, "allowhome")
        payload = json.dumps({"tool_name": "terminal", "tool_input": {"command": "echo hi"}}).encode()
        subprocess.run([self.guard], input=payload, stdout=subprocess.PIPE, env={"HERMES_HOME": home}, timeout=20)
        self.assertFalse(os.path.exists(os.path.join(home, "logs", "hermes-pr-guard.log")))

    def test_missing_pr_lint_blocks_internal(self):
        d = os.path.join(self.tmp, "nolint")
        os.makedirs(d, exist_ok=True)
        g = os.path.join(d, "hermes-pr-guard")
        shutil.copyfile(GUARD_SRC, g)
        os.chmod(g, 0o755)
        result = self.terminal(heredoc_create(), guard=g)
        self.assertBlock(result, "guard.internal")
        self.assertIn("pr-lint could not run", result["message"])
        # Commands that need no lint still pass without pr-lint.
        self.assertAllow(self.terminal("git status", guard=g))

    def test_timing(self):
        cases = [c for _, c in ALLOW[:10]] + [c for _, c, _ in BLOCK[:10]]
        self.assertEqual(len(cases), 20)
        for command in cases:
            start = time.monotonic()
            self.terminal(command)
            elapsed = time.monotonic() - start
            self.assertLess(elapsed, 1.0, "%.3f s for %r" % (elapsed, command[:60]))


def _make_allow(command):
    def test(self):
        self.assertAllow(self.terminal(command))
    return test


def _make_block(command, rule):
    def test(self):
        self.assertBlock(self.terminal(command), rule)
    return test


for _name, _cmd in ALLOW:
    setattr(GuardTest, "test_allow_" + _name.replace("-", "_"), _make_allow(_cmd))
for _name, _cmd, _rule in BLOCK:
    setattr(GuardTest, "test_block_" + _name.replace("-", "_"), _make_block(_cmd, _rule))


if __name__ == "__main__":
    unittest.main()

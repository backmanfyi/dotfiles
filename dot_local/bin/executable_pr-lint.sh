#!/usr/bin/env bash
# pr-lint.sh: check a pull request title and body against the pr-authoring
# skill: an imperative standalone title, the five body sections, real
# verification evidence, an attribution line, no template leftovers, no
# secret patterns. With --base it also runs pr-size.sh.
#
# Canonical source: ~/.hermes/skills/software-development/pr-authoring/scripts/pr-lint.sh (pr-authoring skill)
# Version: 1.1.0
# Vendored copies must stay byte-identical (check with cmp): kontainer .github/scripts/pr-lint.sh, dotfiles dot_local/bin/executable_pr-lint.sh. Edit only the canonical copy.
#
# Run with --help for usage. Exit codes: 0 pass, 1 fail, 2 usage or internal error.
# Portable: bash 3.2 and 5, POSIX awk (BSD awk, mawk, gawk), BSD and GNU tools.
# No network, no temp files. The only write is an append to
# GITHUB_STEP_SUMMARY in github format.
set -u
export LC_ALL=C
PATH="/usr/bin:/bin${PATH:+:$PATH}"
export PATH
unset GREP_OPTIONS GREP_COLOR GREP_COLORS

PR_LINT_VERSION=1.1.0

# Rule table: id|severity|skippable|description. Order is the output order.
# Descriptions must not contain "|".
RULES='title.missing|error|yes|title empty after trimming
title.length|error|yes|over 72 UTF-8 characters
title.wip|error|yes|wip, draft or do-not-merge markers (do not merge: at the start, in brackets, after a separator at the end, or in capitals)
title.vague|error|yes|summary is on the vague list, or "phase, part, step or stage N"
title.imperative|error|yes|first summary word is third-person, -ed or -ing (exception lists)
title.short|warn|yes|summary has fewer than 3 words
title.period|warn|yes|title ends with "."
body.missing|error|yes|body empty
body.section-missing|error|yes|one finding per missing required heading
body.section-empty|error|yes|a required section has no content line
body.section-order|warn|yes|required sections out of order
body.placeholder|error|yes|template leftovers (placeholders outside code, <command> or <result> as a whole inline code span, empty bullets, the reading-order example)
body.html-comment|error|yes|"<!--" outside code
body.todo|warn|yes|TODO, TBD, FIXME or XXX outside code
body.verification|error|yes|"How I verified it" has no inline code, no fenced block and no "Not verified: <reason>"
body.attribution|error|yes|generic mode only: no "Drafted by <name>" or "Generated with [Claude Code]" line
body.secret|error|yes|title or body matches a secret pattern
body.length|warn|yes|more than 600 words outside fenced code
body.skip-invalid|error|no|generic mode only: skip line with an unknown or non-skippable id, or a short reason
size.split|error|yes|pr-size.sh says SPLIT (exit 2)
size.consider|warn|yes|pr-size.sh says CONSIDER
size.empty|warn|yes|pr-size.sh says EMPTY
size.binary|warn|yes|pr-size.sh counted binary files, which have no line count
size.error|error|no|pr-size.sh exit 1, no verdict, or the script is missing
agent.attribution|error|no|agent mode only: no "Drafted by Hermes Agent (<model id>)" line
agent.skip-forbidden|error|no|agent mode only: any skip line'

# Secret patterns (POSIX ERE for grep -E). The sk- pattern needs a left
# boundary so kebab-case words such as "disk-usage-alerts-..." do not match.
SECRET_RE=(
  -e 'gh[pousr]_[A-Za-z0-9]{36,}'
  -e 'github_pat_[A-Za-z0-9_]{60,}'
  -e '(AKIA|ASIA)[0-9A-Z]{16}'
  -e '-----BEGIN ([A-Z]+ )?PRIVATE KEY-----'
  -e 'xox[abposr]-[A-Za-z0-9-]{10,}'
  -e '(^|[^A-Za-z0-9_-])sk-[A-Za-z0-9_-]{20,}'
  -e 'AIza[0-9A-Za-z_-]{35}'
  -e 'glpat-[A-Za-z0-9_-]{20,}'
)

usage() {
  printf '%s' 'Usage:
  pr-lint.sh [--title TEXT] [--body-file PATH|-] [--base REF] [--agent]
             [--only title|body] [--format text|json|github]
  pr-lint.sh --list-rules | --version | -h | --help

Checks a pull request title and body against the pr-authoring skill.

Options (each value option also accepts --opt=value):
  --title TEXT        PR title. Default: env PR_TITLE, if set.
  --body-file PATH    PR body file; "-" reads stdin. Default: env PR_BODY, if set.
  --base REF          Also run pr-size.sh REF in the current git work tree.
                      pr-size.sh path: env PR_SIZE_SCRIPT, else next to this script.
  --agent             Agent mode: requires "Drafted by Hermes Agent (<model id>)"
                      and rejects every "pr-lint: skip" line.
  --only title|body   Lint only that part (plus size with --base).
  --format FORMAT     text (default), json or github (workflow commands, and
                      a job summary when GITHUB_STEP_SUMMARY is set).
  --list-rules        Print id, severity, skippable and description per rule.
  --version           Print the version.

Human override (generic mode only): a whole body line
  pr-lint: skip <rule-id|all> <reason of 10+ characters>

Exit codes: 0 pass, 1 at least one unskipped error, 2 usage or internal error.
'
}

die() {
  printf 'pr-lint: %s\n' "$1" >&2
  exit 2
}

# Name an offending argument only when it looks like an option name.
bad_arg() {
  local re='^--?[A-Za-z][A-Za-z-]*$'
  if [[ $1 =~ $re ]]; then die "unknown option: $1 (see --help)"; fi
  die "unexpected argument (see --help)"
}

# ---------------------------------------------------------------- awk: analysis
# Input: the body on stdin (empty with --only title). Output records, one per line:
#   F<TAB>rule<TAB>line<TAB>message     a finding (line empty when it has none)
#   S<TAB>line<TAB>rule|all<TAB>reason  a valid skip line (generic mode only)
#   Z<TAB>verdict<TAB>lines<TAB>files   the size result (with --base only)
# The program contains no single quote; it builds one with sprintf when needed.
# shellcheck disable=SC2016 # awk program, expanded by awk
AWK_ANALYZE='
function ltrim(s) { sub(/^[ \t]+/, "", s); return s }
function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
function charlen(s,    i, n, c) {
  n = 0
  for (i = 1; i <= length(s); i++) if (!(substr(s, i, 1) in CONT)) n++
  return n
}
# Remove control characters and cap to n UTF-8 characters.
function clean(s, n,    out, i, len, c, cnt) {
  gsub(CTLRE, "", s)
  len = length(s)
  if (len <= n) return s
  out = ""; cnt = 0
  for (i = 1; i <= len; i++) {
    c = substr(s, i, 1)
    if (!(c in CONT)) { cnt++; if (cnt > n) return out "..." }
    out = out c
  }
  return out
}
function cap1(s) { return toupper(substr(s, 1, 1)) substr(s, 2) }
function bl(n) { return " (body line " n ")" }
function emit(rule, ln, msg) { gsub(CTLRE, "", msg); print "F\t" rule "\t" ln "\t" msg }

# Split one line outside fenced code into VIS (HTML comments removed),
# NOCODE (comments and inline code removed) and SPAN[1..NSPAN] (inline code).
# CMT is 1 when "<!--" opens outside inline code. INCOMMENT carries over lines.
# The scan is quadratic in the number of spans on a line, so lines over 4096
# bytes take a linear, conservative path: no inline-code exclusion, and
# comment text stays in VIS. That can over-report, never under-report.
function scan(s,    rest, b, c, e, n, run, endp, parts) {
  VIS = ""; NOCODE = ""; NSPAN = 0; CMT = 0; rest = s
  if (length(s) > 4096) {
    if (INCOMMENT) {
      e = index(s, "-->")
      if (e == 0) return
      s = substr(s, e + 3); INCOMMENT = 0
    }
    VIS = s; NOCODE = s
    if (index(s, "<!--")) {
      CMT = 1; n = split(s, parts, "<!--")
      if (index(parts[n], "-->") == 0) INCOMMENT = 1
    }
    return
  }
  while (rest != "") {
    if (INCOMMENT) {
      e = index(rest, "-->")
      if (e == 0) break
      rest = substr(rest, e + 3); INCOMMENT = 0; continue
    }
    b = index(rest, "`"); c = index(rest, "<!--")
    if (b == 0 && c == 0) { VIS = VIS rest; NOCODE = NOCODE rest; break }
    if (c > 0 && (b == 0 || c < b)) {
      VIS = VIS substr(rest, 1, c - 1); NOCODE = NOCODE substr(rest, 1, c - 1)
      CMT = 1; INCOMMENT = 1; rest = substr(rest, c + 4); continue
    }
    VIS = VIS substr(rest, 1, b - 1); NOCODE = NOCODE substr(rest, 1, b - 1)
    rest = substr(rest, b)
    match(rest, /^`+/); n = RLENGTH; run = substr(rest, 1, n); rest = substr(rest, n + 1)
    endp = index(rest, run)
    if (endp == 0) { VIS = VIS run; NOCODE = NOCODE run; continue }
    SPAN[++NSPAN] = substr(rest, 1, endp - 1)
    VIS = VIS run SPAN[NSPAN] run; NOCODE = NOCODE " "
    rest = substr(rest, endp + n)
  }
}

function title_checks(    t, lt, s, w, b, nw, a, m) {
  t = ENVIRON["PL_TITLE"]; gsub(CTLRE, " ", t); t = trim(t)
  if (t == "") { emit("title.missing", "", "title is empty"); return }
  if (ENVIRON["PL_TITLE_CHARS"] + 0 > 72)
    emit("title.length", "", "title has " (ENVIRON["PL_TITLE_CHARS"] + 0) " characters; keep it at 72 or fewer")
  lt = tolower(t)
  # "Do not merge stale branches" is a real title, so "do not merge" is a
  # marker only at the start before a separator, in brackets, after a
  # separator at the end, or written in capitals.
  if (lt ~ /^(wip|dnm)([^a-z0-9]|$)/ || lt ~ /^(draft:|\[draft\])/ || index(lt, "[wip]") || index(lt, "(wip)") || index(lt, "[dnm]") || index(lt, "(dnm)") || lt ~ /^[[(]?do[ -]not[ -]merge[ \t]*([]):!.|-]|$)/ || lt ~ /[[(][ \t]*do[ -]not[ -]merge[ \t]*[])]/ || lt ~ /[:|,-][ \t]*do[ -]not[ -]merge[ \t!.]*$/ || t ~ /DO[ -]NOT[ -]MERGE/)
    emit("title.wip", "", "title carries a work-in-progress marker; remove it and open the PR as a draft instead")
  s = t
  while (match(s, /^\[[^]]*\][ \t]*/)) s = substr(s, RLENGTH + 1)
  if (match(s, /^[A-Za-z]+(\([^)]*\))?!?:[ \t]+/)) s = substr(s, RLENGTH + 1)
  else if (match(s, /^[A-Za-z0-9_.\/-]+:[ \t]+/)) s = substr(s, RLENGTH + 1)
  s = tolower(s); gsub(/[ \t]+/, " ", s); s = trim(s)
  while (s ~ /[.!?:]$/) s = trim(substr(s, 1, length(s) - 1))
  if (s == "") {
    emit("title.vague", "", "title has no summary after its tags or prefix; say what changes and where")
  } else {
    if ((s in VAGUE) || s ~ /^(phase|part|step|stage) [0-9]+$/)
      emit("title.vague", "", "title summary \"" clean(s, 40) "\" is vague; say what changes and where")
    w = s; sub(/ .*$/, "", w)
    sub(LQRE, "", w); sub(RQRE, "", w)
    if (w in THIRD) {
      b = w
      if (b ~ /ies$/) b = substr(b, 1, length(b) - 3) "y"
      else if (b ~ /(ss|x|ch|sh|z)es$/) b = substr(b, 1, length(b) - 2)
      else b = substr(b, 1, length(b) - 1)
      emit("title.imperative", "", "start the title with an imperative verb: write \"" cap1(b) " ...\", not \"" cap1(w) " ...\"")
    } else if ((length(w) >= 4 && w ~ /ed$/ && !(w in EDX)) || (length(w) >= 5 && w ~ /ing$/ && !(w in INGX))) {
      emit("title.imperative", "", "start the title with an imperative verb: use the base form instead of \"" cap1(clean(w, 40)) "\", as in \"Add ...\" instead of \"Added ...\"")
    }
    nw = split(s, a, " ")
    if (nw < 3) emit("title.short", "", "title summary has " nw " word" (nw == 1 ? "" : "s") "; name the change and where it applies")
  }
  if (ENVIRON["PL_TITLE_PERIOD"] == "1") emit("title.period", "", "title ends with a period; remove it")
}

function handle_skip(tv, ln,    rest, id, reason, msg) {
  if (MODE == "agent") {
    emit("agent.skip-forbidden", ln, "skip lines are for humans only; remove the line and fix the finding" bl(ln))
    return
  }
  rest = tv; sub(/^pr-lint:[ \t]+skip/, "", rest); rest = ltrim(rest)
  id = rest; sub(/[ \t].*$/, "", id)
  reason = trim(substr(rest, length(id) + 1))
  if (id == "") msg = "it names no rule id"
  else if (id != "all" && !(id in SEV)) msg = "unknown rule id \"" clean(id, 40) "\""
  else if (id != "all" && SKP[id] != "yes") msg = "rule " id " cannot be skipped"
  else if (charlen(reason) < 10) msg = "the reason must be at least 10 characters"
  else { print "S\t" ln "\t" id "\t" clean(reason, 200); return }
  emit("body.skip-invalid", ln, "invalid skip line: " msg bl(ln))
}

BEGIN {
  for (i = 1; i < 32; i++) CTLS = CTLS sprintf("%c", i)
  CTLS = CTLS sprintf("%c", 127); CTLRE = "[" CTLS "]"
  for (i = 128; i < 192; i++) CONT[sprintf("%c", i)] = 1
  Q = sprintf("%c", 39)
  LQRE = "^[\"(`" Q "]+"; RQRE = "[.,;:!?)\"`" Q "]+$"
  MODE = ENVIRON["PL_MODE"]
  nr = split(ENVIRON["PL_RULES"], rl, "\n")
  for (i = 1; i <= nr; i++) { split(rl[i], f, "|"); SEV[f[1]] = f[2]; SKP[f[1]] = f[3] }
  NREQ = split("Why|What changed|How I verified it|Risk and rollback|Not in this PR", RQN, "|")
  for (i = 1; i <= NREQ; i++) REQIDX[tolower(RQN[i])] = i
  VIDX = 3
  NPH = split("<command>|<result>|<model id>|<what, and why>|<issue>|<n>|<base>|<title>", PHL, "|")
  for (i = 1; i <= NPH; i++) PHSET[PHL[i]] = 1
  # Only these sit inside inline code in the template. A span such as
  # `<title>` or `<base>` names an HTML element and is not a leftover.
  PHCODE["<command>"] = 1; PHCODE["<result>"] = 1
  n = split("fix|fixes|fix bug|fix bugs|fix issue|fix issues|fix stuff|bug fix|bugfix|bug fixes|update|updates|update code|update files|update docs|change|changes|misc|misc changes|minor changes|minor fixes|small fixes|various fixes|various improvements|improvements|cleanup|clean up|refactor|refactoring|tweaks|wip|stuff|more changes|address review comments|address comments|review comments|review fixes|pr feedback|changes from hermes|hermes changes|initial commit", a, "|")
  for (i = 1; i <= n; i++) VAGUE[a[i]] = 1
  n = split("adds fixes updates removes changes moves renames implements introduces refactors bumps improves makes creates deletes uses allows enables disables supports handles ensures prevents replaces converts cleans sets gets upgrades migrates documents extracts reverts drops merges splits", a, " ")
  for (i = 1; i <= n; i++) THIRD[a[i]] = 1
  n = split("embed need seed feed speed shed bleed breed exceed proceed succeed heed reseed", a, " ")
  for (i = 1; i <= n; i++) EDX[a[i]] = 1
  n = split("bring string sing swing wing sting cling fling sling wring spring thing", a, " ")
  for (i = 1; i <= n; i++) INGX[a[i]] = 1
  DO_BODY = (ENVIRON["PL_DO_BODY"] == "1")
  if (ENVIRON["PL_DO_TITLE"] == "1") title_checks()
}

DO_BODY {
  line = $0
  if (line ~ /[^ \t]/) NONBLANK = 1
  if (INFENCE) {
    lt = ltrim(line)
    if (substr(lt, 1, 1) == FCH) {
      if (FCH == "`") match(lt, /^`+/); else match(lt, /^~+/)
      if (RLENGTH >= FLEN && trim(substr(lt, RLENGTH + 1)) == "") { INFENCE = 0; next }
    }
    if (line ~ /[^ \t]/) { if (CUR) HASC[CUR] = 1; if (CUR == VIDX) VFENCE = 1 }
    next
  }
  if (!INCOMMENT) {
    lt = ltrim(line)
    if (lt ~ /^```/ || lt ~ /^~~~/) {
      FCH = substr(lt, 1, 1)
      if (FCH == "`") match(lt, /^`+/); else match(lt, /^~+/)
      FLEN = RLENGTH; INFENCE = 1; next
    }
  }
  WORDS += NF
  scan(line)
  tv = trim(VIS)
  if (CMT) emit("body.html-comment", NR, "HTML comment (<!--) in the body; remove the template comments" bl(NR))

  heading = 0
  if (tv ~ /^##?([ \t]|$)/) {
    heading = 1
    if (tv ~ /^##/) {
      h = tv; sub(/^##[ \t]*/, "", h); sub(/[ \t]#+[ \t]*$/, "", h)
      h = tolower(trim(h)); gsub(/[ \t]+/, " ", h)
      CUR = (h in REQIDX) ? REQIDX[h] : 0
      if (CUR && !(CUR in HLINE)) HLINE[CUR] = NR
    } else CUR = 0
  }

  isskip = 0
  if (tv ~ /^pr-lint:[ \t]+skip([ \t]|$)/) { isskip = 1; handle_skip(tv, NR) }

  ebul = (tv ~ /^[-*+]$/)
  found = ""; split("", seen)
  lnc = tolower(NOCODE)
  for (i = 1; i <= NPH; i++) if (index(lnc, PHL[i])) { found = found (found == "" ? "" : ", ") PHL[i]; seen[PHL[i]] = 1 }
  for (k = 1; k <= NSPAN; k++) {
    sp = tolower(trim(SPAN[k]))
    if ((sp in PHCODE) && !(sp in seen)) { found = found (found == "" ? "" : ", ") sp; seen[sp] = 1 }
  }
  if (ebul) found = found (found == "" ? "" : ", ") "empty bullet"
  if (index(VIS, "start with `x`, then `y`")) found = found (found == "" ? "" : ", ") "reading-order example"
  if (found != "") emit("body.placeholder", NR, "template leftover: " found bl(NR))

  if (match(NOCODE, /(^|[^A-Za-z0-9_])(TODO|TBD|FIXME|XXX)([^A-Za-z0-9_]|$)/)) {
    m = substr(NOCODE, RSTART, RLENGTH); gsub(/[^A-Z]/, "", m)
    emit("body.todo", NR, m " outside code; resolve it or move it to Not in this PR" bl(NR))
  }

  if (CUR == VIDX && !heading) {
    for (k = 1; k <= NSPAN; k++) {
      sp = trim(SPAN[k])
      if (charlen(sp) >= 2 && !(tolower(sp) in PHSET)) VINLINE = 1
    }
    if (match(tolower(tv), /^([-*+][ \t]+)?not verified[ \t]*[:,-]/)) {
      r = substr(tv, RLENGTH + 1)
      for (i = 1; i <= NPH; i++)
        while ((p = index(tolower(r), PHL[i])) > 0) r = substr(r, 1, p - 1) substr(r, p + length(PHL[i]))
      if (charlen(trim(r)) >= 5) VNOT = 1
    }
  }

  isattr = (tv ~ /^Drafted by / || index(tv, "Generated with [Claude Code]") > 0)
  hok = 0
  if (tv ~ /^Drafted by Hermes Agent \([^()<>]+\)/) {
    id = tv; sub(/^Drafted by Hermes Agent \(/, "", id); sub(/\).*$/, "", id)
    if (trim(id) != "") hok = 1
  }
  if (hok) { AGENTOK = 1; ATTROK = 1 }
  else if (tv ~ /^Drafted by Hermes Agent/) { if (!BADH) BADH = NR }
  else if (tv ~ /^Drafted by [^ \t<]/) ATTROK = 1
  if (index(tv, "Generated with [Claude Code]")) ATTROK = 1

  tb = tv; gsub(/[ \t]/, "", tb)
  thematic = (tb ~ /^(---+|\*\*\*+|___+)$/)
  if (CUR && !heading && tv != "" && !isskip && !ebul && !isattr && !thematic) HASC[CUR] = 1
}

END {
  if (DO_BODY) {
    if (!NONBLANK) {
      emit("body.missing", "", "body is empty; fill in the five sections of the pr-body template")
    } else {
      for (i = 1; i <= NREQ; i++)
        if (!(i in HLINE)) emit("body.section-missing", "", "missing required section \"## " RQN[i] "\"")
      for (i = 1; i <= NREQ; i++)
        if ((i in HLINE) && !(i in HASC))
          emit("body.section-empty", HLINE[i], "section \"## " RQN[i] "\" has no content; if it does not apply, write None. and why" bl(HLINE[i]))
      last = 0; bad = 0
      for (i = 1; i <= NREQ; i++) if (i in HLINE) { if (HLINE[i] < last) bad = 1; last = HLINE[i] }
      if (bad) emit("body.section-order", "", "required sections are out of order; use Why, What changed, How I verified it, Risk and rollback, Not in this PR")
      if ((VIDX in HLINE) && !VINLINE && !VFENCE && !VNOT)
        emit("body.verification", HLINE[VIDX], "\"## How I verified it\" has no evidence: add commands in inline code or a fenced block, or a line \"Not verified: <reason>\"" bl(HLINE[VIDX]))
      if (MODE == "generic") {
        if (BADH) emit("body.attribution", BADH, "a \"Drafted by Hermes Agent\" line must name the model: \"Drafted by Hermes Agent (<model id>).\"" bl(BADH))
        else if (!ATTROK) emit("body.attribution", "", "no attribution line; end the body with \"Drafted by <name>.\" or the Claude Code \"Generated with [Claude Code]\" line")
      }
      if (WORDS > 600) emit("body.length", "", "body has " WORDS " words outside fenced code; aim for 600 or fewer")
      if (MODE == "agent" && !AGENTOK)
        emit("agent.attribution", "", "end the body with \"Drafted by Hermes Agent (<model id>). Reviewed and merged by a human.\" and name your model id")
    }
  }
  if (ENVIRON["PL_SECRET_TITLE"] == "1")
    emit("body.secret", 0, "the title matches a secret pattern; remove it and rotate the credential (title)")
  n = split(ENVIRON["PL_SECRET_LINES"], a, " ")
  for (i = 1; i <= n; i++)
    emit("body.secret", a[i], "the body matches a secret pattern; remove it and rotate the credential" bl(a[i]))
  v = ENVIRON["PL_SIZE_VERDICT"]
  if (v != "") {
    sl = ENVIRON["PL_SIZE_LINES"]; sf = ENVIRON["PL_SIZE_FILES"]
    if (v == "SPLIT") emit("size.split", "", "pr-size.sh says SPLIT at " (sl == "" ? "an unknown number of" : sl) " counted lines; split the PR, or a human may add a skip line")
    else if (v == "CONSIDER") emit("size.consider", "", "pr-size.sh says CONSIDER at " sl " counted lines; look for a split, or justify the size in the body")
    else if (v == "EMPTY") emit("size.empty", "", "pr-size.sh says EMPTY: no committed changes against the base")
    else if (v == "ERROR") emit("size.error", "", "pr-size.sh failed: " clean(ENVIRON["PL_SIZE_ERR"], 200))
    sb = ENVIRON["PL_SIZE_BINARY"]
    if (v != "ERROR" && sb + 0 > 0) emit("size.binary", "", "pr-size.sh found " (sb + 0) " binary file(s) with no line count; name them in the body")
    print "Z\t" v "\t" sl "\t" sf
  }
}
'

# ---------------------------------------------------------------- awk: report
# Input: the analysis records. Applies skips and prints text, json, github or
# (PL_OUT=summary) the Markdown job summary. Exits 10 on pass, 11 on fail.
# shellcheck disable=SC2016 # awk program, expanded by awk
AWK_REPORT='
function repl(s, a, b,    out, p) {
  out = ""
  while ((p = index(s, a)) > 0) { out = out substr(s, 1, p - 1) b; s = substr(s, p + length(a)) }
  return out s
}
function jstr(s,    out, i, c) {
  s = repl(s, "\\", "\\\\"); s = repl(s, "\"", "\\\"")
  if (s ~ CTLRE) {
    out = ""
    for (i = 1; i <= length(s); i++) { c = substr(s, i, 1); out = out ((c in JCTL) ? JCTL[c] : c) }
    s = out
  }
  return "\"" s "\""
}
function ghd(s) { s = repl(s, "%", "%25"); s = repl(s, CR, "%0D"); return repl(s, LF, "%0A") }
function ghp(s) { s = ghd(s); s = repl(s, ":", "%3A"); return repl(s, ",", "%2C") }
function md(s) { s = repl(s, "|", "\\|"); return repl(s, "<", "&lt;") }
function findskip(r,    j) {
  for (j = 1; j <= NS; j++) if (SI[j] == r) return j
  for (j = 1; j <= NS; j++) if (SI[j] == "all") return j
  return 0
}
BEGIN {
  FS = "\t"
  for (i = 1; i < 32; i++) { c = sprintf("%c", i); CTLS = CTLS c; JCTL[c] = sprintf("\\u%04x", i) }
  c = sprintf("%c", 127); CTLS = CTLS c; JCTL[c] = "\\u007f"
  CTLRE = "[" CTLS "]"; LF = sprintf("%c", 10); CR = sprintf("%c", 13)
  JCTL[LF] = "\\n"; JCTL[sprintf("%c", 9)] = "\\t"; JCTL[CR] = "\\r"
  FORMAT = ENVIRON["PL_FORMAT"]; MODE = ENVIRON["PL_MODE"]; OUT = ENVIRON["PL_OUT"]
  VERSION = ENVIRON["PL_VERSION"]
  NRULES = split(ENVIRON["PL_RULES"], rl, "\n")
  for (i = 1; i <= NRULES; i++) { split(rl[i], f, "|"); RID[i] = f[1]; SEV[f[1]] = f[2]; SKP[f[1]] = f[3] }
}
$1 == "F" { if (!($2 in SEV)) { BAD = 1; next } n = ++CNT[$2]; FL[$2, n] = $3; FM[$2, n] = $4; next }
$1 == "S" { NS++; SL[NS] = $2; SI[NS] = $3; SR[NS] = $4; next }
$1 == "Z" { HAVEZ = 1; ZV = $2; ZL = $3; ZF = $4; next }
END {
  if (BAD) exit 3
  E = 0; W = 0; S = 0; N = 0
  for (k = 1; k <= NRULES; k++) {
    r = RID[k]
    for (n = 1; n <= CNT[r]; n++) {
      N++; R[N] = r; L[N] = FL[r, n]; M[N] = FM[r, n]; K[N] = 0; KR[N] = ""
      if (SKP[r] == "yes") { j = findskip(r); if (j) { K[N] = 1; KR[N] = SR[j] } }
      if (K[N]) S++
      else if (SEV[r] == "error") E++
      else W++
    }
  }
  RES = (E > 0) ? "FAIL" : "PASS"
  SIZETXT = ZV " (" (ZL == "" ? "n/a" : ZL) " lines, " (ZF == "" ? "n/a" : ZF) " files)"
  if (OUT == "summary") {
    print "## pr-lint: " RES
    print ""
    print "| Severity | Rule | Message |"
    print "|---|---|---|"
    if (N == 0) print "| none | | No findings. |"
    for (i = 1; i <= N; i++)
      print "| " (K[i] ? "skipped " : "") SEV[R[i]] " | `" R[i] "` | " md(M[i]) " |"
    print ""
    print "### Human overrides in this PR"
    print ""
    if (NS == 0) print "None."
    for (j = 1; j <= NS; j++) print "- Body line " SL[j] ": skip `" SI[j] "`: " md(SR[j])
    print ""
    print "Size: " (HAVEZ ? SIZETXT : "not checked (no --base).")
    print ""
    exit (E > 0 ? 11 : 10)
  }
  if (FORMAT == "json") {
    o = "{\"tool\":\"pr-lint\",\"version\":" jstr(VERSION) ",\"mode\":" jstr(MODE) ",\"result\":" jstr(tolower(RES))
    o = o ",\"counts\":{\"error\":" E ",\"warn\":" W ",\"skipped\":" S "},\"findings\":["
    for (i = 1; i <= N; i++) {
      o = o (i > 1 ? "," : "") "{\"rule\":" jstr(R[i]) ",\"severity\":" jstr(SEV[R[i]]) ",\"message\":" jstr(M[i])
      o = o ",\"line\":" (L[i] == "" ? "null" : L[i] + 0) ",\"skipped\":" (K[i] ? "true" : "false")
      o = o ",\"skip_reason\":" (K[i] ? jstr(KR[i]) : "null") "}"
    }
    o = o "],\"size\":"
    if (HAVEZ) o = o "{\"verdict\":" jstr(ZV) ",\"lines\":" (ZL == "" ? "null" : ZL + 0) ",\"files\":" (ZF == "" ? "null" : ZF + 0) "}"
    else o = o "null"
    print o "}"
    exit (E > 0 ? 11 : 10)
  }
  print "pr-lint " VERSION " (" MODE " mode)"
  for (i = 1; i <= N; i++) {
    if (K[i]) print "SKIP " R[i] ": " M[i] " [skipped: " KR[i] "]"
    else if (SEV[R[i]] == "error") print "ERROR " R[i] ": " M[i]
    else print "WARN " R[i] ": " M[i]
  }
  if (HAVEZ) print "size: " SIZETXT
  if (FORMAT == "github") {
    for (i = 1; i <= N; i++) {
      if (K[i]) print "::warning title=" ghp("pr-lint override") "::" ghd(R[i] " skipped by a pr-lint: skip line: " KR[i])
      else if (SEV[R[i]] == "error") print "::error title=" ghp("pr-lint " R[i]) "::" ghd(M[i])
      else print "::warning title=" ghp("pr-lint " R[i]) "::" ghd(M[i])
    }
  }
  print "result: " RES " (" E " errors, " W " warnings, " S " skipped)"
  exit (E > 0 ? 11 : 10)
}
'

# ---------------------------------------------------------------- arguments
title=""; have_title=0
body_file=""; have_body_file=0
base=""; mode=generic; only=""; format=text

need_value() {
  # $1 option name, $2 number of remaining args
  [ "$2" -ge 2 ] || die "option $1 needs a value (see --help)"
}
# Options whose value must not be empty.
nonempty() {
  [ -n "$2" ] || die "option $1 needs a value (see --help)"
}

while [ $# -gt 0 ]; do
  case $1 in
    -h|--help) usage; exit 0 ;;
    --version) printf 'pr-lint %s\n' "$PR_LINT_VERSION"; exit 0 ;;
    --list-rules) printf '%s\n' "$RULES" | tr '|' '\t'; exit 0 ;;
    --agent) mode=agent ;;
    --title) need_value "$1" $#; title=$2; have_title=1; shift ;;
    --title=*) title=${1#--title=}; have_title=1 ;;
    --body-file) need_value "$1" $#; nonempty "$1" "$2"; body_file=$2; have_body_file=1; shift ;;
    --body-file=*) body_file=${1#--body-file=}; nonempty --body-file "$body_file"; have_body_file=1 ;;
    --base) need_value "$1" $#; nonempty "$1" "$2"; base=$2; shift ;;
    --base=*) base=${1#--base=}; nonempty --base "$base" ;;
    --only) need_value "$1" $#; nonempty "$1" "$2"; only=$2; shift ;;
    --only=*) only=${1#--only=}; nonempty --only "$only" ;;
    --format) need_value "$1" $#; nonempty "$1" "$2"; format=$2; shift ;;
    --format=*) format=${1#--format=}; nonempty --format "$format" ;;
    *) bad_arg "$1" ;;
  esac
  shift
done

case $only in ''|title|body) ;; *) die "--only must be title or body" ;; esac
case $format in text|json|github) ;; *) die "--format must be text, json or github" ;; esac
case $base in -*) die "--base must be a git ref, not an option" ;; esac
do_title=1; do_body=1
[ "$only" = body ] && do_title=0
[ "$only" = title ] && do_body=0

# ---------------------------------------------------------------- inputs
CR=$'\r'
if [ "$do_title" = 1 ]; then
  if [ "$have_title" = 0 ]; then
    if [ -n "${PR_TITLE+x}" ]; then title=$PR_TITLE; else die "no title (use --title or PR_TITLE)"; fi
  fi
  title=${title//$CR/}
  title=${title#"${title%%[![:space:]]*}"}
  title=${title%"${title##*[![:space:]]}"}
fi

body=""
if [ "$do_body" = 1 ]; then
  if [ "$have_body_file" = 1 ]; then
    if [ "$body_file" = - ]; then
      body=$(tr -d '\015\000') || die "cannot read the body from stdin"
    else
      [ -d "$body_file" ] && die "cannot read the body file: it is a directory"
      [ -r "$body_file" ] || die "cannot read the body file"
      body=$(tr -d '\015\000' < "$body_file") || die "cannot read the body file"
    fi
  elif [ -n "${PR_BODY+x}" ]; then
    body=$(printf '%s' "$PR_BODY" | tr -d '\015\000')
  else
    die "no body (use --body-file or PR_BODY)"
  fi
fi

# ---------------------------------------------------------------- secrets
# grep prints "N:text"; only the line number leaves the pipeline.
secret_lines() {
  printf '%s\n' "$1" | grep -a -n -E "${SECRET_RE[@]}" | cut -d: -f1
  return "${PIPESTATUS[1]}"
}
secret_title=""; secret_body=""
if [ "$do_title" = 1 ] && [ -n "$title" ]; then
  out=$(secret_lines "$title"); rc=$?
  [ "$rc" -le 1 ] || die "internal error: grep failed"
  [ -n "$out" ] && secret_title=1
fi
if [ "$do_body" = 1 ] && [ -n "$body" ]; then
  out=$(secret_lines "$body"); rc=$?
  [ "$rc" -le 1 ] || die "internal error: grep failed"
  secret_body=$(printf '%s\n' "$out" | tr '\n' ' ')
fi

# ---------------------------------------------------------------- size
size_verdict=""; size_lines=""; size_files=""; size_binary=""; size_err=""
if [ -n "$base" ]; then
  self=${BASH_SOURCE[0]:-$0}
  case $self in */*) self_dir=${self%/*} ;; *) self_dir=. ;; esac
  size_script=${PR_SIZE_SCRIPT:-$self_dir/pr-size.sh}
  if [ -d "$size_script" ] || [ ! -r "$size_script" ]; then
    size_verdict=ERROR; size_err="pr-size script not found or not readable"
  else
    size_out=$("$BASH" "$size_script" "$base" 2>&1 </dev/null); size_rc=$?
    verdict=""; first_err=""; rest=$size_out
    while [ -n "$rest" ]; do
      line=${rest%%$'\n'*}
      if [ "$line" = "$rest" ]; then rest=""; else rest=${rest#*$'\n'}; fi
      case $line in
        "counted lines:"*) v=${line#counted lines:}; v=${v#"${v%%[![:space:]]*}"}; size_lines=${v%%[!0-9]*} ;;
        "counted files:"*) v=${line#counted files:}; v=${v#"${v%%[![:space:]]*}"}; size_files=${v%%[!0-9]*}
          case $v in *"("*" binary)"*) v=${v#*\(}; size_binary=${v%%[!0-9]*} ;; esac ;;
        "verdict:"*) v=${line#verdict:}; v=${v#"${v%%[![:space:]]*}"}; v=${v%%[[:space:]]*}; verdict=${v%:} ;;
        "base:"*|"commits:"*|"not counted:"*|"binary:"*) ;;
        *) [ -z "$first_err" ] && first_err=$line ;;
      esac
    done
    if [ "$size_rc" -eq 2 ] || [ "$verdict" = SPLIT ]; then
      size_verdict=SPLIT
    elif [ "$size_rc" -ne 0 ]; then
      size_verdict=ERROR; size_err=${first_err:-"pr-size.sh exited with status $size_rc"}
    else
      case $verdict in
        OK|CONSIDER|EMPTY) size_verdict=$verdict ;;
        *) size_verdict=ERROR; size_err=${first_err:-"pr-size.sh printed no verdict"} ;;
      esac
    fi
  fi
fi

# ---------------------------------------------------------------- analysis
title_chars=0; title_period=0
if [ "$do_title" = 1 ]; then
  title_chars=$(printf %s "$title" | LC_ALL=C tr -d '\200-\277' | wc -c)
  title_chars=$((title_chars + 0))
  case $title in *.) title_period=1 ;; esac
fi

run_analysis() {
  if [ "$do_body" = 1 ]; then printf '%s\n' "$body"; fi |
    PL_MODE=$mode PL_RULES=$RULES PL_DO_TITLE=$do_title PL_DO_BODY=$do_body \
    PL_TITLE=${title:0:1000} PL_TITLE_CHARS=$title_chars PL_TITLE_PERIOD=$title_period \
    PL_SECRET_TITLE=$secret_title PL_SECRET_LINES=$secret_body \
    PL_SIZE_VERDICT=$size_verdict PL_SIZE_LINES=$size_lines PL_SIZE_FILES=$size_files \
    PL_SIZE_BINARY=$size_binary PL_SIZE_ERR=$size_err awk "$AWK_ANALYZE"
}
records=$(run_analysis) || die "internal error: awk analysis failed"

report() {
  # $1: PL_OUT value ("" or summary)
  printf '%s\n' "$records" |
    PL_FORMAT=$format PL_MODE=$mode PL_RULES=$RULES PL_VERSION=$PR_LINT_VERSION \
    PL_OUT=$1 awk "$AWK_REPORT"
}

report ""
rc=$?
case $rc in
  10) status=0 ;;
  11) status=1 ;;
  *) die "internal error: awk report failed (status $rc)" ;;
esac

if [ "$format" = github ] && [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  report summary >> "$GITHUB_STEP_SUMMARY"
  rc=$?
  case $rc in 10|11) ;; *) die "cannot write the job summary to GITHUB_STEP_SUMMARY" ;; esac
fi
exit "$status"

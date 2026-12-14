#!/bin/bash
# cs.sh — find and resume Claude Code sessions for a working directory.
#
# Claude keys its transcripts by working directory, so a directory that hosts many
# long-running conversations (the claw workspace has 39) gives you a resume picker
# with no labels on it. This lists them with the line that started each one, which
# is what actually tells you which is which.
#
# Usage:
#   cs                       # sessions for the current directory, newest first
#   cs <dir>                 # sessions for another directory
#   cs -n 40                 # show more (default 20)
#   cs -g email              # only those whose opening line matches
#   cs r <n|session-id>      # resume that one (index from the listing, or an id)
#   cs r <n> --opus          # resume with a model override
#   cs snapshot              # record every live Claude tmux session (do this now)
#                            # also writes tmux-inventory.tsv (all sessions+windows)
#                            # and servers.tsv (everything listening, and which slot owns it)
#   cs restore               # after a reboot: rebuild those sessions
#   cs iterm                 # restore + resume agents + one iTerm2 tab per session
#   cs tab <session>         # one tab for one session, named after it (wt new uses this)
#
# Transcripts live under ~/.claude/projects and outlive the directory itself, so a
# session whose worktree or terminal is gone is still here and still resumable.

set -uo pipefail

die() { echo "Error: $*" >&2; exit 1; }

proj_dir() {
  local d
  d=$(cd "${1:-$PWD}" 2>/dev/null && pwd -P) || d="${1:-$PWD}"
  # Claude encodes the path with BOTH separators and dots replaced by dashes:
  # /Users/dd/.openclaw/workspace -> -Users-dd--openclaw-workspace
  echo "$HOME/.claude/projects/$(echo "$d" | sed 's|[/.]|-|g')"
}

list_sessions() {
  local proj=$1 limit=$2 filter=$3 matches=""
  [[ -d "$proj" ]] || die "no sessions recorded for that directory ($proj)"
  # Search the whole conversation, not just its opening line - what you remember
  # about a session is rarely the first thing you said to it. grep does this in
  # seconds over hundreds of MB where re-parsing the JSON in python would not.
  if [[ -n "$filter" ]]; then
    matches=$(grep -ril -- "$filter" "$proj"/*.jsonl 2>/dev/null \
              | xargs -n1 basename 2>/dev/null | sed 's/\.jsonl$//' | paste -sd, -)
  fi
  python3 - "$proj" "$limit" "$filter" "$matches" <<'PY'
import glob, json, os, sys, time
proj, limit, filt = sys.argv[1], int(sys.argv[2]), sys.argv[3].lower()
deep = set(filter(None, (sys.argv[4] if len(sys.argv) > 4 else "").split(",")))
rows = []
for f in glob.glob(os.path.join(proj, "*.jsonl")):
    first = None
    try:
        with open(f, errors="ignore") as fh:
            for line in fh:
                try: rec = json.loads(line)
                except Exception: continue
                if rec.get("type") != "user": continue
                c = rec.get("message", {}).get("content")
                if isinstance(c, list):
                    c = " ".join(b.get("text", "") for b in c if isinstance(b, dict))
                # Skip system-injected openers; the first thing DD typed is the label.
                if isinstance(c, str) and c.strip() and not c.lstrip().startswith("<"):
                    first = " ".join(c.split())[:78]
                    break
    except OSError:
        continue
    rows.append((os.path.getmtime(f), os.path.basename(f)[:-6], os.path.getsize(f), first or "(no user text)"))
rows.sort(reverse=True)
if filt:
    # A hit in the opening line or anywhere in the transcript.
    rows = [r for r in rows if filt in r[3].lower() or r[1] in deep]
if not rows:
    print("  no matching sessions"); raise SystemExit(0)
print(f"  {len(rows)} session(s) in {proj}\n")
for i, (mt, sid, size, first) in enumerate(rows[:limit], 1):
    print(f"  {i:3}  {time.strftime('%m-%d %H:%M', time.localtime(mt))}  {size/1e6:6.1f}MB  {first}")
    print(f"       {sid}")
if len(rows) > limit:
    print(f"\n  … {len(rows) - limit} more; -n {len(rows)} to see all")
# The index->id map, so `cs r <n>` does not have to re-derive the ordering.
with open(os.path.join(proj, ".cs-index"), "w") as fh:
    fh.write("\n".join(r[1] for r in rows))
PY
}

# ---- profiles -----------------------------------------------------------------
# A VS Code terminal tab takes its name from its profile, and a profile survives a
# reboot where a hand-renamed tab does not. So the dropdown should be generated
# from what is actually running, not maintained by hand.
#
# Standing work (ops-) and live worktree slots earn a profile. prj- sessions do
# not: they are reachable from tmux-pick and would otherwise crowd the list.
write_profiles() {
  [[ -f "$MAP" ]] || return 0
  # Two sources, because they answer different questions. The Claude map says
  # which sessions have a live agent - genuinely a point-in-time reading, and it
  # can miss one whose UI happened to be scrolled off when the pane was captured.
  # Whether a session deserves a door in the terminal dropdown is not a
  # point-in-time question, so that comes from tmux itself.
  tmux list-sessions -F '#{session_name}	#{session_path}' 2>/dev/null > "$STATUS/.tmux-sessions" || : > "$STATUS/.tmux-sessions"
  python3 - "$MAP" "$HOME/.openclaw/workspace/claw.code-workspace" \
                   "$STATUS/.tmux-sessions" <<'PYEOF'
import json, os, sys
mapfile, claw_ws, livefile = sys.argv[1:4]
claw_dir = os.path.expanduser("~/.openclaw/workspace")

rows = []
for i, line in enumerate(open(mapfile)):
    if i == 0 or not line.strip():
        continue
    parts = line.split()
    if len(parts) < 2:
        continue
    rows.append((parts[0], parts[1]))

KEEP_EXTRA = {"_orchestrator"}  # doesn't start with ops-/wt-/prj-, so it needs listing explicitly
def earns(sess):
    # ops- (standing subjects), wt- (slots) and prj- (project sessions) are all
    # long-lived and subject-named. prj- was left out originally to keep the list
    # short; the list regenerates from `cs snapshot`, so there is nothing to
    # maintain by hand and no reason to treat it differently.
    return (sess.startswith("ops-") or sess.startswith("wt-")
            or sess.startswith("prj-") or sess in KEEP_EXTRA)

def profile(sess):
    return {"path": "/bin/zsh",
            "args": ["-c", f"tmux new-session -A -s {sess} || exec zsh"]}

# Every live session, whether or not an agent is in it. A slot with no agent
# running is exactly the one you want to click into to start something.
if os.path.exists(livefile):
    for line in open(livefile):
        parts = line.rstrip("\n").split("\t")
        if len(parts) >= 2 and parts[0]:
            rows.append((parts[0], parts[1]))

claw = {}
for sess, cwd in rows:
    base = sess.split(":")[0]
    if not earns(base):
        continue
    if cwd == claw_dir:
        claw[base] = profile(base)

def rewrite(path, keep, label):
    ws = json.load(open(path))
    profs = ws["settings"].setdefault("terminal.integrated.profiles.osx", {})
    # Drop previously generated per-session entries, keep everything hand-written.
    for k in [k for k, v in profs.items()
              if isinstance(v, dict) and any("new-session -A -s" in a for a in v.get("args", []))
              and k not in ("tmux-fresh", "_tmux-fresh")]:
        del profs[k]
    profs.update(keep)
    # tmux-pick used to live here: bare `tmux attach`, which despite the name
    # cannot choose - it lands on whichever session was attached last, and that
    # one already has an entry of its own. Sessions with no profile (the clones,
    # and anything filed in the other workspace) are reached by name from a plain
    # shell, which is what you would type anyway.
    profs.pop("tmux-pick", None)
    profs.pop("zsh-plain", None)
    profs["_zsh-plain"] = {"path": "/bin/zsh"}
    for hide in ("bash", "zsh", "tmux", "JavaScript Debug Terminal"):
        profs[hide] = None
    ws["settings"]["terminal.integrated.profiles.osx"] = dict(
        sorted(profs.items(), key=lambda kv: (kv[1] is None, kv[0])))
    open(path, "w").write(json.dumps(ws, indent=2, ensure_ascii=False) + "\n")
    json.load(open(path))
    print(f"  {label}: {len(keep)} session profiles")

rewrite(claw_ws, claw, "claw")
PYEOF
}

# ---- snapshot / restore -------------------------------------------------------
# tmux does not survive a reboot here (no resurrect/continuum), so a restart takes
# every session with it. The transcripts survive, and each running Claude shows the
# name it was launched with - which is what `--resume` takes. Recording the pair
# (tmux session, working directory, Claude session name) is therefore enough to
# rebuild the lot.
#
# The map lives outside any repo on purpose: these names describe personal
# subjects, and dotfiles is a public repository.
# One folder, so everything about the machine's live state is in one place, and
# each file is column-aligned rather than raw TSV - these are read by eye far more
# often than they are parsed.
STATUS="$HOME/.claude/status"
MAP="$STATUS/sessions.txt"
TMUX_PROJECT="$HOME/code/dvddgn/dotfiles/bin/tmux-project.sh"

cmd_snapshot() {
  local n=0 seen=""
  mkdir -p "$STATUS"

  # A DEAD tmux server is not a snapshot, it is the absence of one - never let it
  # overwrite the files, because that is precisely the moment they are the only
  # record of what was running. This LaunchAgent has RunAtLoad, so after a reboot
  # it fires within minutes against an empty server; on 2026-09-07 that turned a
  # 57-session map into a 0-session map six minutes after the Mac came back, and
  # sessions.txt is gitignored, so there was no copy to fall back on. Recovered
  # by hand from ~/.claude/projects transcripts plus the Notion "All Sessions
  # Reference" note - an hour of work this one line prevents.
  #
  # The test is "no tmux sessions at all", not "no live Claude": DD genuinely
  # closing every agent must still snapshot (otherwise the map goes stale and
  # never recovers), whereas a server with zero sessions has nothing to record
  # by definition, so this cannot produce a false positive.
  if [[ $(tmux list-sessions 2>/dev/null | wc -l) -eq 0 ]]; then
    echo "tmux server is empty (rebooted?) - snapshot SKIPPED, existing files left intact"
    write_servers
    return 0
  fi

  : > "$MAP.tmp"
  # Walk WINDOWS, not sessions: reading a session gives only its ACTIVE pane, so a
  # session with three agent windows recorded one, and `ws` - whose active window
  # is a shell - was missed entirely despite running three agents.
  #
  # Target by window INDEX, never by name. Claude names its window after its own
  # version (2.1.220), and tmux reads the dot as a pane separator, so
  # `-t session:2.1.220` silently resolves to nothing.
  while IFS=$'\t' read -r sess idx wname cwd; do
    local title label t
    [[ -z "$sess" || ! -d "$cwd" ]] && continue
    t="${sess}:${idx}"

    # Detect Claude by what is on screen, not by the process name: a session
    # launched through ccp leaves `bash` as the pane's foreground process, so
    # filtering on the command name misses exactly the sessions that matter.
    # A LIVE Claude redraws its status block at the bottom of the pane. After it
    # exits, that block stays in the scrollback above a shell prompt - so grepping
    # the whole pane reports agents that quit minutes ago. Look at the last few
    # lines only, which is where a running UI always is.
    tmux capture-pane -t "$t" -p 2>/dev/null | LC_ALL=C tr -cd '\11\12\15\40-\176' \
      | grep -v '^[[:space:]]*$' | tail -6 > "$STATUS/.pane" 2>/dev/null
    grep -qE 'bypass permissions|accept edits|plan mode' "$STATUS/.pane" || continue
    # Claude prints "Resume this session with:" as it exits, below the status
    # block it leaves behind. Its presence at the bottom means the agent is gone,
    # however much of its UI is still on screen.
    grep -q 'Resume this session with' "$STATUS/.pane" && continue

    # Claude shows TWO things and only one is resumable: the SESSION NAME (set by
    # `claude -n` or /rename), and below the working directory an auto-generated
    # CONVERSATION SUMMARY that drifts as the subject moves. --resume takes the
    # name, so read the line above the cwd rather than the one below it.
    title=$(tmux capture-pane -t "$t" -p 2>/dev/null | LC_ALL=C tr -cd '\11\12\15\40-\176' \
            | awk '{L[n++]=$0} END{ for(i=n-1;i>=0;i--) if (L[i] ~ /^  [~.\/]/) {
                     # the name is a tab above the input box: exactly one leading
                     # space, where input-box text starts at column 0
                     for(j=i-1;j>=0 && j>i-6;j--) if (L[j] ~ /^ [^ ]/) { print L[j]; exit }
                     exit } }' \
            | sed 's/^[[:space:]]*//;s/[[:space:]]\{2,\}.*$//;s/[[:space:]]*$//')
    if [[ -z "$title" ]]; then
      title=$(tmux capture-pane -t "$t" -p 2>/dev/null | grep -v '^$' \
              | grep -B1 -E '·[[:space:]]+(Opus|Sonnet|Haiku|Fable)' | head -1 \
              | sed 's/^[[:space:]]*//;s/[[:space:]]\{2,\}.*$//;s/[[:space:]]*$//')
    fi

    # The first agent window in a session is the session; later ones are qualified
    # by window name, which is what `cs restore` needs to recreate them.
    if [[ " $seen " == *" $sess "* ]]; then label="${sess}:${wname}"; else label="$sess"; seen="$seen $sess"; fi

    printf '%s\t%s\t%s\n' "$label" "$cwd" "$title" >> "$MAP.tmp"
    n=$((n + 1))
  done < <(tmux list-panes -a -F "#{session_name}$(printf '\t')#{window_index}$(printf '\t')#{window_name}$(printf '\t')#{pane_current_path}" 2>/dev/null)

  local exceptions_n
  exceptions_n=$(write_exceptions "$MAP.tmp")

  mkdir -p "$STATUS"
  { printf 'SESSION\tDIRECTORY\tCLAUDE SESSION NAME\n'
    sort -t$'\t' -k2,2 -k1,1 "$MAP.tmp"; } | column -t -s$'\t' > "$MAP"
  rm -f "$MAP.tmp" "$STATUS/.pane"
  write_inventory
  write_contexts
  write_servers
  write_profiles
  [[ -f "$STATUS/README.md" ]] || cp "$HOME/code/dvddgn/dotfiles/status-README.md" "$STATUS/README.md" 2>/dev/null
  echo "Recorded $n live Claude session(s) -> $STATUS/"
  printf '  %s\n' "sessions.txt    ($n)" \
                  "windows.txt     ($(($(wc -l < "$INVENTORY") - 1)) windows)" \
                  "contexts.txt    ($(($(wc -l < "$CONTEXTS") - 1)) sessions)" \
                  "servers.txt     ($(($(wc -l < "$SERVERS") - 1)) listening)" \
                  "exceptions.txt  ($exceptions_n)"
}

# ---- exceptions -----------------------------------------------------------------
# A place for cs snapshot to flag its own findings instead of DD (or an agent)
# re-deriving them by hand every time, the way this file's checks were all
# discovered live on 2026-08-30: an unnamed session scraping Claude's own
# transient status text instead of a real name, an ops-/prj- session whose
# Claude name drifted from its tmux session name, stray sess-HHMMSS-style
# sessions VS Code silently creates per terminal, and stale non-worktree
# directories `git worktree move` can leave behind when the old path still had
# an open file handle. Empty file, zero lines of output, when there is nothing
# to report - this is a report, not a nag.
EXCEPTIONS="$STATUS/exceptions.txt"
write_exceptions() {
  local maptmp=$1 tmp n=0
  tmp=$(mktemp)

  # Unnamed: the scraped title isn't a real `claude -n`/`/rename` name - either
  # Claude's own transient status text (e.g. "Sautéed for 2m 10s"), an unsent
  # draft sitting in the input box at snapshot time, or a plain auto-generated
  # summary sentence. Real names are consistently kebab-case in this setup;
  # anything else could not be auto-resumed by `cs restore`/`wt restore`.
  #
  # Mismatched: an ops-*/prj-* session (a standing subject, one Claude name for
  # its whole life) whose Claude session name has drifted from its tmux session
  # name - only checked on the PRIMARY window (no ":" in $sess), since a second
  # agent window is expected to be named for its own task, not the session.
  while IFS=$'\t' read -r sess cwd title; do
    [[ -z "$sess" ]] && continue
    local base="${sess%%:*}"
    if [[ ! "$title" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
      printf 'UNNAMED\t%s\tscraped: %s\n' "$sess" "$title" >> "$tmp"
      n=$((n + 1))
    elif [[ "$sess" != *:* && ( "$base" == ops-* || "$base" == prj-* ) && "$title" != "$base" ]]; then
      printf 'NAME-MISMATCH\t%s\ttmux=%s claude=%s\n' "$sess" "$base" "$title" >> "$tmp"
      n=$((n + 1))
    fi
  done < "$maptmp"

  # Stray: word plus a 6-digit HHMMSS timestamp - VS Code, a nameless `cct`, or
  # (since 2026-08-31) the tmux-aih-m1/tmux-ws/tmux-claw/tmux-hre quick-session
  # iTerm2 Profiles all produce exactly this shape on purpose, since they're
  # meant to be disposable. Detection stays on regardless of which produced it -
  # DD asked deliberately: it's how 7 of these piled up unnoticed and got found
  # in the first place (2026-08-31). The fix here is just the label being
  # accurate about both possible origins, not excluding either from being seen.
  local sess
  while read -r sess; do
    [[ "$sess" =~ ^[a-z][a-z0-9]*-[0-9]{6}$ ]] || continue
    printf 'STRAY-SESSION\t%s\tsess-HHMMSS shape - an unnamed VS Code/cct artifact, or a disposable tmux-aih-m1/tmux-ws/tmux-claw/tmux-hre session nobody killed yet\n' "$sess" >> "$tmp"
    n=$((n + 1))
  done < <(tmux list-sessions -F '#{session_name}' 2>/dev/null)

  # Stale: looks like a worktree by path but has no .git - a git worktree move
  # leftover (see wt.sh's own .git guard, added after this shape stood up four
  # bogus tmux sessions on 2026-08-30) or some other manual leftover.
  #
  # Dirty: a real worktree with uncommitted/untracked changes sitting in it. Purely
  # informational - normal mid-task state, not a problem on its own - but the thing
  # that makes a worktree teardown (`wt done`/`wt rm`) actually safe to run is
  # knowing this BEFORE you run it. Found the hard way on 2026-08-31: wt-im-soa's
  # entire Phase 1 pilot deliverable (~180 files) sat as untracked-only for days
  # with nothing surfacing it, and would have been silently destroyed by a careless
  # teardown. No network calls, no judgment about WHY it's dirty - see `wt audit`
  # for the "should this be torn down" question, which needs both.
  local d dirty_n
  for d in "$HOME"/code/dvddgn/aih-wt-*/; do
    d="${d%/}"
    if [[ ! -e "$d/.git" ]]; then
      printf 'STALE-DIR\t%s\tno .git - not a real worktree\n' "$d" >> "$tmp"
      n=$((n + 1))
      continue
    fi
    dirty_n=$(git -C "$d" status --short 2>/dev/null | wc -l | tr -d ' ')
    [[ "$dirty_n" -gt 0 ]] || continue
    printf 'DIRTY-WORKTREE\t%s\t%s uncommitted/untracked file(s) - check before any teardown\n' "$d" "$dirty_n" >> "$tmp"
    n=$((n + 1))
  done

  { printf 'TYPE\tWHAT\tDETAIL\n'; sort "$tmp"; } | column -t -s$'\t' > "$EXCEPTIONS"
  rm -f "$tmp"
  echo "$n"
}

# Everything open, not just the Claude sessions: one row per tmux WINDOW, so a
# session with several agent windows shows all of them.
INVENTORY="$STATUS/windows.txt"
write_inventory() {
  mkdir -p "$STATUS"
  {
    printf 'SESSION\tWINDOW\tNAME\tPURPOSE\tCOMMAND\tDIRECTORY\n'
    # tmux does not interpret \t in a format string - the tab has to be a real one.
    tmux list-windows -a -F "#{session_name}$(printf '\t')#{window_index}$(printf '\t')#{window_name}$(printf '\t')#{@window_purpose}$(printf '\t')#{pane_current_command}$(printf '\t')#{pane_current_path}" 2>/dev/null \
      | sort -t$'\t' -k6,6 -k1,1 -k2,2n
  } | column -t -s$'\t' > "$INVENTORY"
}

# One row per tmux session showing exactly what appears on the middle status row.
CONTEXTS="$STATUS/contexts.txt"
write_contexts() {
  mkdir -p "$STATUS"
  {
    printf 'SESSION\tTYPE\tCONTEXT\tSOURCE\tURL\n'
    tmux list-sessions -F "#{session_name}$(printf '\t')#{@context_label}$(printf '\t')#{@context_name}$(printf '\t')#{@context_source}$(printf '\t')#{@context_url}" 2>/dev/null \
      | sort -t$'\t' -k2,2 -k1,1
  } | column -t -s$'\t' > "$CONTEXTS"
}

# What is actually listening, and which slot owns it. The <worktree>.port files map
# a port back to the slot that reserved it, which is the bit lsof cannot tell you.
SERVERS="$STATUS/servers.txt"
write_servers() {
  # Slots reserve their port in a <worktree>.port file; the clones and the shared
  # services have fixed ones (services.sh owns that table). Together these turn a
  # bare port number into "who is this".
  local portmap="3000=aih;3006=m1;"
  portmap+="3011=hre;3036=vite;5432=postgres;6379=redis;" 
  local f
  for f in "$HOME"/code/dvddgn/aih-wt-*.port; do
    [[ -f "$f" ]] || continue
    portmap+="$(cat "$f")=wt-$(basename "$f" .port | sed 's/^aih-wt-//');"
  done
  {
    printf 'PORT\tPID\tPROCESS\tOWNER\tURL\tDIRECTORY\n'
    lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | awk 'NR>1 {
        split($9, a, ":"); port = a[length(a)]
        key = port "|" $2
        if (seen[key]++) next
        gsub(/\\x20.*/, "", $1)
        printf "%s\t%s\t%s\n", port, $2, $1
      }' | sort -n -u | while IFS=$'\t' read -r port pid proc; do
        owner=$(echo "$portmap" | tr ';' '\n' | awk -F= -v p="$port" '$1==p {print $2}')
        # The process's own working directory - what identifies the rows the port
        # table cannot name. One lsof per pid, which is cheap at this scale.
        dir=$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | head -1)
        dir=${dir/#$HOME/\~}
        # A URL only means something for something serving HTTP.
        local url="http://localhost:$port"
        case "$proc" in postgres|redis-ser|mysqld|mongod) url="-" ;; esac
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
          "$port" "$pid" "$proc" "${owner:--}" "$url" "${dir:--}"
      done
  } | column -t -s$'\t' > "$SERVERS"
}

cmd_restore_tmux() {
  [[ -f "$MAP" ]] || die "no snapshot at $MAP - run 'cs snapshot' while the sessions are up"
  local rebuilt=0 skipped=0
  while read -r sess cwd title; do
    [[ -z "$sess" || "$sess" == "SESSION" ]] && continue
    # A row is either a session, or session:window for a second-or-later agent
    # window in that session. Both have to come back.
    local base="${sess%%:*}" win=""
    [[ "$sess" == *:* ]] && win="${sess#*:}"

    if [[ -z "$win" ]]; then
      tmux has-session -t "$base" 2>/dev/null && { skipped=$((skipped + 1)); continue; }
    else
      tmux list-windows -t "$base" -F '#{window_name}' 2>/dev/null | grep -qx "$win" \
        && { skipped=$((skipped + 1)); continue; }
    fi

    [[ -d "$cwd" ]] || { echo "  $sess: directory gone ($cwd)"; continue; }
    if [[ -z "$win" ]]; then
      tmux new-session -d -s "$base" -c "$cwd"
    else
      tmux has-session -t "$base" 2>/dev/null || tmux new-session -d -s "$base" -c "$cwd"
      tmux new-window -d -t "$base" -n "$win" -c "$cwd"
    fi
    rebuilt=$((rebuilt + 1))
    # A kebab-case title is a name passed to `claude -n`, so --resume takes it.
    # Anything with spaces is a generated summary; fall back to finding it by text.
    if [[ "$title" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
      echo "  $sess: rebuilt — resume: tmux send-keys -t $sess 'cc --resume $title' C-m"
    else
      echo "  $sess: rebuilt — unnamed; find it with: cd $cwd && cs -g '${title%% *}'"
    fi
  done < "$MAP"
  [[ -x "$TMUX_PROJECT" ]] && "$TMUX_PROJECT" apply --all >/dev/null 2>&1 || true
  echo
  echo "$rebuilt rebuilt, $skipped already up. Agents are not resumed - the lines above do that."
}

# ---- iterm ----------------------------------------------------------------------
# One tab per live tmux session, in a single iTerm2 window, named after the tmux
# session itself - no translation table, because there is no such thing as a label
# more stable or less ambiguous than the session's own name. A lookup keyed by
# working directory (an earlier version of this read the two .code-workspace
# files' folder names) breaks the moment two sessions share a directory - which
# every ops-*/prj-* session does, all living in ~/.openclaw/workspace - so they
# all collapsed onto one label. The fix is a naming convention, not a smarter
# join: name the tmux session well (`wt-<slug>`, `ops-<subject>`, `prj-<subject>`,
# or a bare name for a core dev/env session) and the tab name takes care of
# itself. The Claude session name is a separate piece of metadata with a
# different job - see cmd_restore_tmux - and is never shown on the tab.
#
# iTerm2's tmux control mode (-CC) only tabs together the WINDOWS inside one
# session; two different sessions always need separate windows, no setting changes
# that. A plain `tmux attach` per tab sidesteps it entirely and matches how the VS
# Code terminal profiles already work - one profile, one session, one tab.
#
# Depends on two settings on iTerm2's "Default" profile: "Applications in terminal
# may change the title" OFF, Title Components including Session Name (found by
# trial to be value 3 in this iTerm2 version). Without them the tab reverts to
# showing the foreground process name - usually just "tmux" - a few seconds after
# the name below is set. These live in a plist, not just the Preferences UI, so
# ensure_iterm_profile() checks and repairs them on every run instead of relying
# on a one-time manual click that a future iTerm2 update could silently reset.
ensure_iterm_profile() {
  local plist="$HOME/Library/Preferences/com.googlecode.iterm2.plist"
  local idx allow comps
  read -r idx allow comps < <(python3 -c "
import plistlib
with open('$plist', 'rb') as f:
    data = plistlib.load(f)
for i, p in enumerate(data.get('New Bookmarks', [])):
    if p.get('Name') == 'Default':
        print(i, p.get('Allow Title Setting'), p.get('Title Components'))
        break
")
  [[ -z "$idx" ]] && { echo "  (Default iTerm2 profile not found - skipping profile check)"; return; }
  if [[ "$allow" == "False" && "$comps" == "3" ]]; then
    return
  fi
  echo "  Default iTerm2 profile's title settings drifted - repairing (Allow Title Setting=false, Title Components=3)"
  # `Set` FAILS when the key is absent, which is the normal state on a machine
  # where these have never been set by hand - so fall back to `Add`, which
  # needs an explicit type. Without this the repair silently no-ops forever on
  # a fresh machine while still reporting success.
  /usr/libexec/PlistBuddy -c "Set :New\ Bookmarks:$idx:Allow\ Title\ Setting false" "$plist" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :New\ Bookmarks:$idx:Allow\ Title\ Setting bool false" "$plist" 2>/dev/null
  /usr/libexec/PlistBuddy -c "Set :New\ Bookmarks:$idx:Title\ Components 3" "$plist" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :New\ Bookmarks:$idx:Title\ Components integer 3" "$plist" 2>/dev/null
  # Read back rather than assume - the whole point is that the write can fail quietly.
  local now_allow now_comps
  now_allow=$(/usr/libexec/PlistBuddy -c "Print :New\ Bookmarks:$idx:Allow\ Title\ Setting" "$plist" 2>/dev/null)
  now_comps=$(/usr/libexec/PlistBuddy -c "Print :New\ Bookmarks:$idx:Title\ Components" "$plist" 2>/dev/null)
  if [[ "$now_allow" == "false" && "$now_comps" == "3" ]]; then
    echo "  Fixed - if tab names still don't stick, quit and relaunch iTerm2 once (it caches prefs at launch)."
  else
    echo "  Repair FAILED (Allow Title Setting=$now_allow, Title Components=$now_comps) - set them by hand in Settings > Profiles > Default > General."
  fi
}

# ---- core dev/env sessions ------------------------------------------------------
# Safe to call any time - creates a session ONLY if it's missing, unlike `up`
# (startup.sh), which unconditionally kills and recreates whatever it's given
# and must therefore stay a manual, deliberate, post-reboot-only step.
#
# Reads ~/code/dvddgn/dotfiles/core-sessions.txt: one line per session, in the
# form `name | directory | extra windows`. Every session gets a `shell` window
# first and `cc1,cc2,cc3,cx1` last automatically; list only what's specific to
# it in between. A window can auto-run a command: `name:command` instead of
# just `name` (see the file itself for the worked example). Add a row for any
# new standing session DD wants - this function and `up` both read the same
# file, so one entry covers both instead of hand-coding the layout twice.
CORE_SESSIONS="$HOME/code/dvddgn/dotfiles/core-sessions.txt"
# Per-machine session list, if this machine defines one (not tracked).
[[ -f "$HOME/code/dvddgn/dotfiles/core-sessions.local.txt" ]] && \
  CORE_SESSIONS="$HOME/code/dvddgn/dotfiles/core-sessions.local.txt"
ensure_core_sessions() {
  [[ -f "$CORE_SESSIONS" ]] || return 0
  local name dir extra
  while IFS='|' read -r name dir extra; do
    name="${name// /}"
    [[ -z "$name" || "$name" == \#* ]] && continue
    dir="${dir#"${dir%%[![:space:]]*}"}"; dir="${dir%"${dir##*[![:space:]]}"}"
    extra="${extra#"${extra%%[![:space:]]*}"}"; extra="${extra%"${extra##*[![:space:]]}"}"

    tmux has-session -t "$name" 2>/dev/null && continue

    case "$dir" in
      "~"*) dir="${dir/#\~/$HOME}" ;;
      /*) : ;;
      *) dir="$HOME/code/dvddgn/$dir" ;;
    esac
    [[ -d "$dir" ]] || { echo "  $name: directory not found ($dir) - skipped"; continue; }

    tmux new-session -d -s "$name" -n shell -c "$dir"
    local -a items=()
    IFS=',' read -ra items <<< "$extra"
    local item wname wcmd
    for item in "${items[@]}"; do
      [[ -z "$item" ]] && continue
      wname="${item%%:*}"
      [[ "$item" == *:* ]] && wcmd="${item#*:}" || wcmd=""
      tmux new-window -t "$name" -n "$wname" -c "$dir"
      [[ -n "$wcmd" ]] && tmux send-keys -t "$name:$wname" "$wcmd" C-m
    done
    for wname in cc1 cc2 cc3 cx1; do
      tmux new-window -t "$name" -n "$wname" -c "$dir"
    done
    tmux select-window -t "$name:1"
    [[ -x "$TMUX_PROJECT" ]] && "$TMUX_PROJECT" apply "$name" >/dev/null 2>&1 || true
    echo "  $name: rebuilt (missing entirely - full layout from core-sessions.txt)"
  done < "$CORE_SESSIONS"
}

cmd_iterm_restore() {
  # Refuse over SSH. Added 2026-09-10, when DD started working from the road.
  # This builds ~18 iTerm tabs on THIS machine. Run from a laptop over SSH, they open
  # on the home Mac's screen - invisible, and each one attaches a second client to a
  # tmux session, which then fights the remote client over window size (the exact
  # problem `pt`/`-f ignore-size` exists to solve). `rcs iterm` is the remote
  # equivalent: same layout, built on the LAPTOP, each tab an SSH connection back here.
  #
  # A tmux pane created before the SSH login does not inherit SSH_CONNECTION, so this
  # misses some remote invocations. That is a false negative - it never wrongly blocks
  # a local run - and catching the common case is worth more than catching none.
  if [[ -n "${SSH_CONNECTION:-}${SSH_TTY:-}" && -z "${CS_ITERM_LOCAL_ANYWAY:-}" ]]; then
    echo "Error: 'cs iterm' builds iTerm windows on THIS machine, and you are over SSH." >&2
    echo "       They would open on the home Mac's screen where you cannot see them, and" >&2
    echo "       each tab would attach a second tmux client that shrinks your remote view." >&2
    echo "       Use 'rcs iterm' on the laptop instead - same layout, built locally there." >&2
    echo "       To override (you really are at the machine): CS_ITERM_LOCAL_ANYWAY=1 cs iterm" >&2
    exit 1
  fi

  ensure_iterm_profile

  # Worktree sessions need their full 7-window layout (claude/claude2/claude3/
  # rails/sidekiq/vite/shell) rebuilt, which only wt.sh knows how to do - this
  # script's own restore below only ever creates a single bare window. wt.sh's
  # restore is safe to call unconditionally: it checks `tmux has-session` per
  # worktree before touching anything, same as this function's own restore does.
  # NEVER substitute `up` (startup.sh) here or call it from any automated path -
  # it unconditionally kills and recreates whatever session name you give it,
  # live work and all, with no existence check. It only belongs right after DD
  # has confirmed an actual reboot, run by hand, never by an agent on his behalf.
  if [[ -x "$HOME/code/dvddgn/wt.sh" ]]; then
    "$HOME/code/dvddgn/wt.sh" restore
  fi

  # aih/m1/ws/hre/etc. sit in neither of the other two restores: they are not
  # worktrees (wt.sh restore doesn't know them) and cs.sh's own restore below
  # only ever rebuilds a BARE single window from sessions.txt, which is a
  # point-in-time reading of what had a live Claude conversation - it has no
  # idea these sessions are supposed to have rails/sidekiq/vite windows too.
  # This is what actually closes that gap, and it is what `up` itself should
  # have been doing instead of hand-coding the same window list twice.
  ensure_core_sessions

  # Recreate anything else a reboot took with it. Deliberately NOT auto-resumed,
  # same reasoning wt.sh's own restore states for worktrees: resuming a session
  # can be real work, not just a free re-hydration - an idle resume costs
  # nothing, but the first turn after a cold resume is priced at full input-
  # token rate (the prompt cache is long expired by the time anyone reboots),
  # and a handful of these are autonomous/scheduled agents that may act
  # immediately on resume rather than sit idle. Print the commands, same as
  # `cs restore` alone does, and let DD choose which to actually run and when.
  cmd_restore_tmux

  # Sessions have just been rebuilt with new ids, so the generated terminal-profile
  # list in both workspace files is describing the tmux server that died. Do this
  # after BOTH restores above, so it sees every session, not the half that existed
  # when this started. wt.sh does the same after creating or removing one slot.
  cmd_snapshot

  osascript -e 'tell application "iTerm2" to activate' >/dev/null 2>&1

  # Two windows, not one: Personal (claw plus every ops-*/prj-* session, all of
  # which live inside ~/.openclaw/workspace) and Work (everything else). DD's
  # own split (2026-08-30) - a glance at the Dock/Window menu tells personal
  # apart from AIH/client work, rather than scanning one 30-plus-tab list for
  # where one ends and the other begins. iTerm2 windows have no settable,
  # persistent custom name (tried; only tab names stick), so the window titles
  # just show whichever tab is focused - the grouping is what matters, not a
  # label on the window chrome.
  local work_win personal_win
  work_win=$(osascript -e 'tell application "iTerm2" to id of (create window with default profile)')
  personal_win=$(osascript -e 'tell application "iTerm2" to id of (create window with default profile)')

  local -a sessions=() win_ids=() tab_ids=()
  local -i work_n=1 personal_n=1   # each window starts with one throwaway blank tab
  local sess win_id n
  # Tab order is creation order - iTerm2 has no "sort tabs" scripting command, so
  # this `sort` is the only lever. Sorted names cluster by shared prefix for free
  # (ops-*, prj-*, wt-* each land together); a session named for a sub-group
  # (`wt-im-76`) sorts inside its category the same way, no code change needed.
  while IFS= read -r sess; do
    # Stray sess-HHMMSS-style sessions from a VS Code restart, not a real work
    # slot - see the tmux skill's cleanup section. Never worth a tab.
    [[ "$sess" =~ ^m1-[0-9]{6}$ ]] && continue
    # m1 (the manual clone) is an optional tab, not
    # standing clutter - DD isn't using them day to day (2026-08-31). The
    # sessions themselves still exist (ensure_core_sessions keeps them
    # available for the loop / a quick reattach); they just don't earn an
    # always-open tab any more. Open one on demand with `cs tab <name>`
    # (e.g. `cs tab m1`) exactly when you actually need it.
    [[ "$sess" == m1 ]] && continue
    if [[ "$sess" == "claw" || "$sess" == ops-* || "$sess" == prj-* ]]; then
      win_id=$personal_win; personal_n=$((personal_n + 1)); n=$personal_n
    else
      win_id=$work_win; work_n=$((work_n + 1)); n=$work_n
    fi
    sessions+=("$sess"); win_ids+=("$win_id"); tab_ids+=("$n")
    osascript -e "
    tell application \"iTerm2\"
      tell window id $win_id
        set newTab to (create tab with default profile)
        tell current session of newTab
          write text \"tmux attach -t $sess\"
        end tell
      end tell
    end tell
    " >/dev/null 2>&1
    sleep 0.4
  done < <(tmux list-sessions -F '#{session_name}' 2>/dev/null | sort)

  # A name set right after creation gets clobbered once the shell inside finishes
  # starting up and reports its own title - give it a few seconds to settle before
  # naming, or the label silently reverts to "tmux".
  sleep 4
  local i
  for i in "${!sessions[@]}"; do
    osascript -e "
    tell application \"iTerm2\"
      tell window id ${win_ids[$i]}
        tell current session of tab ${tab_ids[$i]} to set name to \"${sessions[$i]}\"
      end tell
    end tell
    " >/dev/null 2>&1
  done

  # Each window's leftover blank tab 1 (from `create window`) closes last, once
  # real content exists elsewhere in the window - tab names travel with the
  # session object, not its index, so closing tab 1 just renumbers everything
  # else down by one without touching what was just named.
  osascript -e "tell application \"iTerm2\" to tell window id $work_win to if (count of tabs) > 1 then close tab 1" >/dev/null 2>&1
  osascript -e "tell application \"iTerm2\" to tell window id $personal_win to if (count of tabs) > 1 then close tab 1" >/dev/null 2>&1

  echo "${#sessions[@]} tabs opened across 2 iTerm2 windows (Work / Personal), named after their tmux session."
}

# ---- one tab, on demand ---------------------------------------------------------
# `cs tab <session>` attaches ONE new iTerm2 tab to an existing tmux session and
# names it after that session. cmd_iterm_restore above does this in bulk for every
# live session after a reboot; this is the same thing for a session created since
# then - which is every `wt new`, whose slot did not exist when the tab bar was
# last built.
#
# Named by looking up the tmux CLIENT TTY, not by tab index. The bulk path can
# count tabs because it created all of them itself; here a tab can be opened or
# closed by anything in the seconds between creating and naming, so an index
# worked out up front is a guess. The tty is exact. Take the tty set BEFORE
# attaching and diff it afterwards, so a session that already has a client
# attached somewhere else still resolves to the tab just created.
#
# iTerm2 has no scripting command to move a tab, so a tab created after the bulk
# open always lands at the END of the tab bar rather than in sorted position.
# That is said in the output rather than left for the caller to discover.
#
# Exit codes are advisory, for a caller that wants to word its own summary
# honestly: 0 the tab exists and is named, 3 it exists but could not be named,
# 4 iTerm2 could not be reached at all. Every one of them prints what to do by
# hand first. `wt new` reads the code but never treats it as a failure - a slot
# must not report failure because a window manager did not cooperate.
cmd_iterm_tab() {
  local sess="${1:?usage: cs tab <tmux-session>}"
  tmux has-session -t "$sess" 2>/dev/null || { echo "  no tmux session named '$sess' - nothing to attach a tab to"; return 4; }
  ensure_iterm_profile
  python3 - "$sess" <<'ITERMTAB'
import subprocess, sys, time

sess = sys.argv[1]

def osa(script):
    r = subprocess.run(["osascript", "-e", script], capture_output=True, text=True)
    return r.stdout.strip(), r.stderr.strip()

def client_ttys():
    return set(subprocess.run(["tmux", "list-clients", "-t", sess, "-F", "#{client_tty}"],
                              capture_output=True, text=True).stdout.split())

before = client_ttys()

osa('tell application "iTerm2" to activate')
count, _ = osa('tell application "iTerm2" to count windows')
if not count:
    # No GUI, iTerm2 absent, or automation permission refused.
    print("  iTerm2 not reachable - open a tab yourself: tmux attach -t %s" % sess)
    sys.exit(4)
if count == "0":
    osa('tell application "iTerm2" to create window with default profile')

# Grabbed once: "current window" would silently retarget if focus moved between
# creating the tab and naming it.
win_id, _ = osa('tell application "iTerm2" to id of current window')
if not win_id:
    print("  could not get an iTerm2 window - open a tab yourself: tmux attach -t %s" % sess)
    sys.exit(4)

osa('''
tell application "iTerm2"
  tell window id %s
    set newTab to (create tab with default profile)
    tell current session of newTab to write text "tmux attach -t %s"
  end tell
end tell''' % (win_id, sess))

# POLL, do not sleep a fixed amount. The tab has to get through the whole of
# .zshrc before `tmux attach` runs, and how long that takes depends on what else
# the machine is doing - a fixed 5s was enough when tested against a warm shell
# and NOT enough when `wt new` opened a VS Code window at the same moment, which
# is the exact case this is written for. It attached at about 6s and the tab went
# unnamed. Polling costs nothing in the fast case and survives a slow one.
fresh = set()
deadline = time.time() + 25
while time.time() < deadline:
    fresh = client_ttys() - before
    if fresh:
        break
    time.sleep(0.5)

if not fresh:
    print("  tab opened, but nothing attached to %s within 25s - name it by hand" % sess)
    sys.exit(3)
tty = sorted(fresh)[0]

# Attached, but the shell is still finishing: a name set now is overwritten when
# it reports its own title. This is the single most common way tab naming breaks.
time.sleep(2)

out, _ = osa('''
tell application "iTerm2"
  tell window id %s
    repeat with i from 1 to (count of tabs)
      if (tty of (current session of tab i)) is "%s" then
        tell current session of tab i to set name to "%s"
        return (i as string) & "/" & ((count of tabs) as string)
      end if
    end repeat
  end tell
  return "0/0"
end tell''' % (win_id, tty, sess))

if not out or out.startswith("0/"):
    print("  attached to %s, but could not find its tab to name it" % sess)
    sys.exit(3)

i, total = out.split("/")
print("  iTerm2 tab %s of %s, named '%s'" % (i, total, sess))
if i == total:
    print("  it is the LAST tab - drag it into place if you want it sorted; iTerm2 has no 'move tab' command")
ITERMTAB
}

# ---- resume -------------------------------------------------------------------
[[ "${1:-}" == "snapshot" ]] && { cmd_snapshot; exit 0; }
[[ "${1:-}" == "restore"  ]] && { cmd_restore_tmux; exit 0; }
[[ "${1:-}" == "iterm"    ]] && { cmd_iterm_restore; exit 0; }
[[ "${1:-}" == "tab"      ]] && { shift; cmd_iterm_tab "$@"; exit 0; }

if [[ "${1:-}" == "r" || "${1:-}" == "resume" ]]; then
  shift
  TARGET="${1:?usage: cs r <index-or-session-id> [--model X|--opus|--sonnet]}"; shift
  PROJ=$(proj_dir "$PWD")
  # A bare number means "the Nth row of the last listing"; anything else is an id.
  if [[ "$TARGET" =~ ^[0-9]+$ ]]; then
    [[ -f "$PROJ/.cs-index" ]] || die "run 'cs' first so an index exists"
    TARGET=$(sed -n "${TARGET}p" "$PROJ/.cs-index")
    [[ -n "$TARGET" ]] || die "no session at that index"
  fi
  MODEL=""
  ARGS=()
  for a in "$@"; do
    case "$a" in
      --opus) MODEL=opus ;;
      --sonnet) MODEL=sonnet ;;
      --model) MODEL=__next__ ;;
      *) [[ "$MODEL" == "__next__" ]] && MODEL="$a" || ARGS+=("$a") ;;
    esac
  done
  echo "Resuming $TARGET${MODEL:+ on $MODEL}"
  exec claude --resume "$TARGET" --dangerously-skip-permissions ${MODEL:+--model "$MODEL"} "${ARGS[@]}"
fi

# ---- list ---------------------------------------------------------------------
DIR="$PWD"; LIMIT=20; FILTER=""
while (($#)); do
  case "$1" in
    -n) LIMIT="${2:?-n needs a number}"; shift 2 ;;
    -g) FILTER="${2:?-g needs a pattern}"; shift 2 ;;
    -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "unknown flag $1" ;;
    *) DIR="$1"; shift ;;
  esac
done
list_sessions "$(proj_dir "$DIR")" "$LIMIT" "$FILTER"
echo
echo "  cs r <n>   to resume one"

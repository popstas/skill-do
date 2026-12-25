#!/usr/bin/env bash
# do statusline_block — a ccstatusline Custom Command.
#   Renders docs/TODO.md checkbox progress as a compact block:
#     plain:  ☑ 3/8
#     split:  ☑ 7/23 week │ 48 week+
# Zero deps (cwd parsed with a bash regex, jq only for escaped paths). Reads Claude Code's status JSON on stdin
# (ccstatusline forwards it), the same way claude-statusline-todo's statusline.cjs does.
# A faithful bash port of that script's tasks block (tasksSegment/splitSections/splitRender).
#
# Config via env (all optional):
#   STATUSLINE_TODO           TODO file, relative to cwd unless absolute (default docs/TODO.md)
#   STATUSLINE_TODO_SPLIT     on by default; 0|off|false → never split, always plain done/total
#   STATUSLINE_TODO_TOPLEVEL  on by default; 0|off|false → count indented sub-tasks too
#   STATUSLINE_TODO_CACHE     on by default; 0|off|false → re-read the TODO on every call
#                             (cache: ${XDG_CACHE_HOME:-~/.cache}/do-statusline/, keyed by mtime+size)

# --- config (env, all optional) ---
TODO_REL="${STATUSLINE_TODO:-docs/TODO.md}"

is_off() { # 0|off|false (case-insensitive) → true (these opt-out of an on-by-default flag)
  case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in
    0 | off | false) return 0 ;;
    *) return 1 ;;
  esac
}

# --- no color: render plain text (all ANSI vars empty) ---
R=''
DIM=''
GREEN=''
CYAN=''
EMOJI='☑'

# --- stdin: Claude Code status JSON (forwarded by ccstatusline) → cwd ---
# Read stdin only when it's piped; a bare terminal run has no JSON, so don't block on cat —
# fall through to $PWD instead.
# Builtin read, not $(cat): one process spawn less on every statusline tick.
input=""
[ -t 0 ] || IFS= read -r -d '' input
cwd=""
# Bash regex first: no process spawn. It only matches a value without escapes
# (no `\` or `"` inside); anything else falls through to jq.
cwd_re='"current_dir"[[:space:]]*:[[:space:]]*"([^"\\]*)"'
if [[ $input =~ $cwd_re ]]; then
  cwd="${BASH_REMATCH[1]}"
else
  cwd_re='"cwd"[[:space:]]*:[[:space:]]*"([^"\\]*)"'
  [[ $input =~ $cwd_re ]] && cwd="${BASH_REMATCH[1]}"
fi
if [ -z "$cwd" ] && command -v jq >/dev/null 2>&1; then
  cwd="$(printf '%s' "$input" | jq -r '.workspace.current_dir // .cwd // empty' 2>/dev/null)"
fi
[ -z "$cwd" ] && cwd="$PWD"

# --- resolve TODO path ---
case "$TODO_REL" in
  /*) todo_path="$TODO_REL" ;;
  *) todo_path="$cwd/$TODO_REL" ;;
esac
[ -f "$todo_path" ] || exit 0 # no file → no segment

# --- cache: the statusline ticks every few seconds in every session, the TODO rarely changes ---
# Key = mtime (ns) + size + inode of the TODO file + the flags that change the render.
# GNU stat first, BSD/macOS stat as fallback; no stat → no cache.
# STATUSLINE_TODO_CACHE=0|off|false disables it.
cache_file=""
cache_key=""
if ! is_off "${STATUSLINE_TODO_CACHE:-}"; then
  stamp="$(stat -c '%y %s %i' "$todo_path" 2>/dev/null || stat -f '%Fm %z %i' "$todo_path" 2>/dev/null)"
  if [ -n "$stamp" ]; then
    cache_file="${XDG_CACHE_HOME:-$HOME/.cache}/do-statusline/${todo_path//[\/\\: ]/_}"
    # v2: bump when the render changes, or unchanged TODOs keep the old output.
    cache_key="v2|$stamp|${STATUSLINE_TODO_SPLIT:-}|${STATUSLINE_TODO_TOPLEVEL:-}"
    if [ -f "$cache_file" ]; then
      ckey="" cout=""
      { IFS= read -r ckey; IFS= read -r cout; } <"$cache_file"
      if [ "$ckey" = "$cache_key" ]; then
        printf '%s' "$cout"
        exit 0
      fi
    fi
  fi
fi

# Writes the rendered block to the cache (atomically) and prints it.
emit() {
  if [ -n "$cache_file" ]; then
    { mkdir -p "${cache_file%/*}" &&
      printf '%s\n%s\n' "$cache_key" "$1" >"$cache_file.$$" &&
      mv -f "$cache_file.$$" "$cache_file"; } 2>/dev/null ||
      rm -f "$cache_file.$$" 2>/dev/null
  fi
  printf '%s' "$1"
}

# --- checkbox / header regexes (mirror statusline.cjs) ---
# STATUSLINE_TODO_TOPLEVEL (on by default) → col-0 only (drop the leading-indent prefix).
if is_off "$STATUSLINE_TODO_TOPLEVEL"; then INDENT="[[:blank:]]*"; else INDENT=""; fi
done_re="^${INDENT}[-*][[:space:]]+\[[xX]\]"
todo_re="^${INDENT}[-*][[:space:]]+\[ \]"
h1_re="^#[[:space:]]+(.+)$" # top-level header only (a single leading `#`)

# --- split by `# ` header into label/done/todo, dropping empty sections ---
sec_label=()
sec_done=()
sec_todo=()
split_sections() {
  sec_label=()
  sec_done=()
  sec_todo=()
  local cur=-1 line label isdone
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ $line =~ $h1_re ]]; then
      label="${BASH_REMATCH[1]}"
      label="${label%"${label##*[![:space:]]}"}" # trim trailing whitespace
      label="${label%:}"                         # trim a trailing colon
      label="$(printf '%s' "$label" | tr '[:upper:]' '[:lower:]')"
      sec_label+=("$label")
      sec_done+=(0)
      sec_todo+=(0)
      cur=$((${#sec_label[@]} - 1))
      continue
    fi
    isdone=0
    [[ $line =~ $done_re ]] && isdone=1
    if [ $isdone -eq 0 ] && ! [[ $line =~ $todo_re ]]; then continue; fi
    if [ $cur -lt 0 ]; then # checkboxes before any header → unlabeled lead section
      sec_label+=("")
      sec_done+=(0)
      sec_todo+=(0)
      cur=0
    fi
    if [ $isdone -eq 1 ]; then
      sec_done[cur]=$((${sec_done[cur]} + 1))
    else
      sec_todo[cur]=$((${sec_todo[cur]} + 1))
    fi
  done <"$todo_path"

  local -a l=() d=() t=() # filter sections with no checkboxes
  local i
  for i in "${!sec_label[@]}"; do
    if [ $((${sec_done[i]} + ${sec_todo[i]})) -gt 0 ]; then
      l+=("${sec_label[i]}")
      d+=("${sec_done[i]}")
      t+=("${sec_todo[i]}")
    fi
  done
  sec_label=("${l[@]}")
  sec_done=("${d[@]}")
  sec_todo=("${t[@]}")
}

# lead `done/total label`; each later section adds its open count (cyan).
split_render() {
  local sep=" ${DIM}│${R} "
  local ld=${sec_done[0]} lt=${sec_todo[0]} llabel="${sec_label[0]}"
  local total=$((ld + lt))
  local out="${EMOJI} ${GREEN}${ld}/${total}${R}"
  [ -n "$llabel" ] && out+=" ${DIM}${llabel}${R}"
  local i
  for i in "${!sec_label[@]}"; do
    [ "$i" -eq 0 ] && continue
    [ "${sec_todo[i]}" -eq 0 ] && continue # nothing open → no group
    out+="${sep}${CYAN}${sec_todo[i]}"
    [ -n "${sec_label[i]}" ] && out+=" ${sec_label[i]}"
    out+="${R}"
  done
  printf '%s' "$out"
}

# --- render: split (on by default) when 2+ sections exist, else plain done/total ---
if ! is_off "$STATUSLINE_TODO_SPLIT"; then
  split_sections
  if [ ${#sec_label[@]} -ge 2 ]; then
    emit "$(split_render)"
    exit 0
  fi
fi

done_ct="$(grep -cE "$done_re" "$todo_path" || true)"
todo_ct="$(grep -cE "$todo_re" "$todo_path" || true)"
total=$((done_ct + todo_ct))
if [ "$total" -eq 0 ]; then # no checkboxes → no segment (cached as empty too)
  emit ""
  exit 0
fi
emit "${EMOJI} ${GREEN}${done_ct}/${total}${R}"

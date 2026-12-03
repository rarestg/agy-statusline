#!/bin/bash
# Antigravity CLI (agy) status line. Bash 3.2+, jq; no daemon or transcript reads.
# Warm refreshes start only jq (zero date/ps/git/cd forks, even on Bash 3.2).
export LC_ALL=C
export TZ=UTC
umask 077

cache_root=${AGY_STATUSLINE_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/agy-statusline}
ttl=${AGY_STATUSLINE_GIT_TTL:-10}
deadline=${AGY_STATUSLINE_GIT_TIMEOUT:-2}
if [[ $ttl =~ ^[0-9]{1,2}$ ]]; then ttl=$((10#$ttl)); else ttl=10; fi
if [[ $deadline =~ ^[0-9]{1,2}$ ]]; then deadline=$((10#$deadline)); else deadline=2; fi
(( ttl >= 1 && ttl <= 60 )) || ttl=10
(( deadline >= 1 && deadline <= 10 )) || deadline=2

# Only invoked on cold Git lock acquisition / stale lock recovery, never on warm refreshes.
proc_start() {
    local line words
    proc_start_result=
    if [[ -r /proc/$1/stat ]]; then
        { IFS= read -r line < "/proc/$1/stat"; } 2>/dev/null || :
        read -r -a words <<< "${line##*) }"
        [[ ${words[19]-} =~ ^[0-9]+$ ]] && proc_start_result=${words[19]}
    else
        read -r -a words <<< "$(ps -p "$1" -o lstart= 2>/dev/null)"
        proc_start_result=${words[*]-}
    fi
}

# Bound stdin with Bash's builtin read (avoids spawning cat).
input=
IFS= read -r -d '' -n 1048577 input || :
(( ${#input} <= 1048576 )) || exit 0
[[ -n $input ]] || exit 0

command -v jq >/dev/null 2>&1 || exit 0

# Single jq invocation extracts and sanitizes every field into 25 NUL-delimited values.
read -r -d '' filter <<'JQ' || :
def clean: tostring | gsub("[\u0000-\u001f\u007f-\u009f]"; "");
def num: if type == "number" then . elif type == "string" then (tonumber? // null) else null end;
def text: if type == "string" then clean else "" end;
def obj: if type == "object" then . else {} end;
def arr: if type == "array" then . else [] end;
def nonneg_int: num | if . != null and . >= 0 and . < 1000000000000000 then floor else 0 end;
def tokens: num | if . != null and . >= 0 and . < 1000000000000000 then floor else null end;
def fmt_dur($sec):
  if ($sec == null) or ($sec <= 0) then ""
  elif $sec >= 86400 then
    (($sec / 86400) | floor) as $d |
    ((($sec % 86400) / 3600) | floor) as $h |
    if $h > 0 then "\($d)d\($h)h" else "\($d)d" end
  elif $sec >= 3600 then
    (($sec / 3600) | floor) as $h |
    ((($sec % 3600) / 60) | floor) as $m |
    if $m > 0 then "\($h)h\($m)m" else "\($h)h" end
  elif $sec >= 60 then
    "\(($sec / 60) | floor)m"
  else
    "<1m"
  end;
def fmt_pct_label($p):
  if $p > 0 and $p < 10 then
    (($p * 10) | round) as $s |
    if ($s % 10) == 0 then "\(($s / 10) | floor)"
    else "\(($s / 10) | floor).\($s % 10)"
    end
  else
    ($p | round | tostring)
  end;

if type != "object" then error("expected object") else . end |
. as $d |
($d.workspace | obj) as $workspace |
($d.model | obj) as $model_obj |
($d.context_window | obj) as $ctx |
($d.cost | obj) as $cost |
($d.vim | obj) as $vim |
($d.agent | obj) as $agent |
($d.sandbox | obj) as $sandbox |
(($d.conversation_id // $d.session_id // "") | text) as $sid |
(($d.conversation_title // "") | text | gsub("[[:space:]]+"; " ") | sub("^ +"; "") | sub(" +$"; "")) as $title |
(($workspace.current_dir // $d.cwd // "") | text) as $cwd |
(if ($cwd | startswith("/")) then "file://" + ($cwd | split("/") | map(@uri) | join("/")) else "" end) as $cwd_url |

($model_obj.effort | text) as $effort |
(
  (
    if ($d.model | type) == "object" then ($model_obj.display_name // $model_obj.id // "")
    elif ($d.model | type) == "string" then $d.model
    else ""
    end
  ) | text | sub(" \\(.*context\\)$"; "") |
  if ($effort != "") and ($effort | test("^[A-Za-z0-9_-]+$")) then
    sub(" \\(" + $effort + "\\)$"; ""; "i")
  else .
  end
) as $model |

(($d.agent_state // "idle") | text | ascii_downcase) as $agent_state |
(if $d.tool_confirmation_pending == true then "1" else "" end) as $confirm |
(($d.cycle_mode // "") | text | ascii_downcase) as $cycle_mode |
($vim.mode | text) as $vim_mode |
($agent.name | text) as $agent_name |

($cost.total_usd | num) as $cost_num |
(if $cost_num != null and $cost_num > 0 and $cost_num < 1000000000 then $cost_num else "" end) as $cost_out |
(if $cost.estimated == true then "1" else "" end) as $cost_est |

($ctx.context_window_size | tokens) as $limit |
($ctx.current_usage | obj) as $usage |
([$usage.input_tokens, $usage.cache_read_input_tokens, $usage.cache_creation_input_tokens] | map(tokens) | map(select(. != null))) as $parts |
(if ($parts | length) > 0 then ($parts | add | tokens) else null end) as $used |
(($ctx.used_percentage | num) // (if ($limit // 0) > 0 and $used != null then ($used / $limit * 100) else null end)) as $pct_raw |
(if $pct_raw == null then null else ($pct_raw | [0, .] | max | [100, .] | min) end) as $pct_clamped |
(if $pct_clamped == null then "" else ($pct_clamped | round) end) as $pct_int |
(if $pct_clamped == null then "" else fmt_pct_label($pct_clamped) end) as $pct_lbl |
(if $d.exceeds_200k_tokens == true then "1" else "" end) as $over200k |

# Pick the tightest active (non-disabled) quota bucket.
(
  (($d.quota | obj) | to_entries | map(select((.value | type) == "object" and (.value.disabled != true)))) as $qlist |
  ($qlist | map(select((.value.remaining_fraction | num) != null)) | sort_by(.value.remaining_fraction | num)) as $fracs |
  if ($fracs | length) > 0 then
    ($fracs[0]) as $q |
    (($q.value.remaining_fraction | num) * 100 | round | [0, .] | max | [100, .] | min) as $qp |
    (if ($fracs | length) > 1 then ($q.key | text | split("-") | last) else "" end) as $ql |
    (fmt_dur($q.value.reset_in_seconds | num)) as $qr |
    [$qp, $ql, $qr]
  else
    ($qlist | map(select((.value.remaining_amount | num) != null))) as $amts |
    if ($amts | length) > 0 then
      ["", ("amt:" + (($amts[0].value.remaining_amount | num | floor) | tostring)), fmt_dur($amts[0].value.reset_in_seconds | num)]
    else
      ["", "", ""]
    end
  end
) as $quota |

($d.subagents | arr) as $subs |
($subs | map(select((. | type) == "object" and .status == "running")) | length) as $sub_run |
($subs | length) as $sub_tot |
($d.task_count | nonneg_int) as $tasks |
($d.artifact_count | nonneg_int) as $arts |
($d.pending_input_count | nonneg_int) as $queued |
("\($sub_run):\($sub_tot):\($tasks):\($arts):\($queued)") as $activity |

(
  if ($d.sandbox | type) == "object" and ($sandbox.enabled | type) == "boolean" then
    if $sandbox.enabled then "on" else "off" end
  else ""
  end
) as $sbx |

(($d.terminal_width | num) | if . != null and . >= 20 and . < 10000 then floor else "" end) as $tw |

[
  $sid, $title, $cwd, $cwd_url, $model, $effort,
  $agent_state, $confirm, $cycle_mode, $vim_mode, $agent_name,
  $cost_out, $cost_est, $pct_int, $pct_lbl, ($used // ""), ($limit // ""), $over200k,
  $quota[0], $quota[1], $quota[2], $activity, $sbx, $tw, (now | floor)
] | .[] | tostring + "\u0000"
JQ

fields=()
while IFS= read -r -d '' field; do
    fields[${#fields[@]}]=$field
done < <(jq -j "$filter" <<< "$input" 2>/dev/null)
(( ${#fields[@]} == 25 )) || exit 0

sid=${fields[0]} title=${fields[1]} cwd=${fields[2]} cwd_url=${fields[3]}
model=${fields[4]} effort=${fields[5]} agent_state=${fields[6]} confirm=${fields[7]}
cycle_mode=${fields[8]} vim_mode=${fields[9]} agent_name=${fields[10]}
cost=${fields[11]} cost_est=${fields[12]}
percent=${fields[13]} percent_label=${fields[14]}
used_tokens=${fields[15]} context_limit=${fields[16]} exceeds_200k=${fields[17]}
quota_pct=${fields[18]} quota_label=${fields[19]} quota_reset=${fields[20]}
activity=${fields[21]} sandbox_state=${fields[22]} term_width=${fields[23]}
now=${fields[24]}

IFS=: read -r sub_run sub_tot task_count art_count queued_count <<< "$activity"

# Ensure cache_root is absolute before using cd -P in-process (avoids subshell forks).
if [[ $cache_root != /* ]]; then
    cache_root=$PWD/$cache_root
fi
# Without a writable cache, render anyway without Git change counts.
cache_ok=0
{ [[ -d $cache_root/worktrees ]] || mkdir -p "$cache_root/worktrees" 2>/dev/null; } && [[ -w $cache_root/worktrees ]] && cache_ok=1

# Pure-Bash Git worktree & branch discovery (zero forks on warm refreshes).
root=
gitdir=
if [[ -d $cwd ]] && builtin cd -P -- "$cwd" 2>/dev/null; then
    search=$PWD
    for (( depth=0; depth<64; depth++ )); do
        if [[ -d $search/.git ]]; then
            root=$search; gitdir=$search/.git; break
        fi
        if [[ -f $search/.git ]]; then
            IFS= read -r marker < "$search/.git" 2>/dev/null || marker=
            if [[ $marker == 'gitdir: '* ]]; then
                gitdir=${marker#gitdir: }
                [[ $gitdir == /* ]] || gitdir=$search/$gitdir
                if builtin cd -P -- "$gitdir" 2>/dev/null; then
                    gitdir=$PWD
                    root=$search
                else
                    gitdir=
                fi
            fi
            break
        fi
        [[ $search == / || -z $search ]] && break
        search=${search%/*}; [[ -n $search ]] || search=/
    done
fi

lock= lock_token= work= git_pid= timer_pid=
cleanup() {
    [[ -n $timer_pid ]] && kill "$timer_pid" 2>/dev/null
    [[ -n $git_pid ]] && kill -KILL -- "-$git_pid" 2>/dev/null
    [[ -n $git_pid ]] && wait "$git_pid" 2>/dev/null
    [[ -n $timer_pid ]] && wait "$timer_pid" 2>/dev/null
    git_pid= timer_pid=
    if [[ -n $lock_token && -f $lock/owner ]]; then
        current_token=
        { IFS= read -r current_token < "$lock/owner"; } 2>/dev/null
        if [[ $current_token == "$lock_token" ]]; then
            rm -f "$lock/owner"
            rmdir "$lock" 2>/dev/null
        fi
    fi
    lock_token=
    [[ -n $work ]] && rm -rf "$work"
    work=
}
trap cleanup EXIT
trap 'exit 0' HUP INT TERM

bounded_git() {
    local result
    rm -f "$work/timer"
    mkfifo "$work/timer" 2>/dev/null || return 1
    exec 9<> "$work/timer"
    # Git and its watchdog run in separate process groups so cancellation reaps
    # Git's descendants and a kill of this script cannot strand Git past deadline.
    pending=0
    trap 'pending=1' HUP INT TERM
    set -m
    git --no-optional-locks -c core.fsmonitor=false -c core.preloadIndex=false -c index.threads=1 -C "$root" diff --no-ext-diff --no-textconv --shortstat "$@" > "$work/output" 2>/dev/null &
    git_pid=$!
    ( IFS= read -r -t "$deadline" signal <&9 || kill -KILL -- "-$git_pid" 2>/dev/null ) >/dev/null 2>&1 &
    timer_pid=$!
    set +m
    trap 'exit 0' HUP INT TERM
    (( pending )) && exit 0
    wait "$git_pid" 2>/dev/null; result=$?
    printf 'done\n' >&9
    wait "$timer_pid" 2>/dev/null
    exec 9>&-
    git_pid= timer_pid=
    return "$result"
}

branch= additions= deletions=
if [[ -n $root && -f $gitdir/HEAD && -r $gitdir/HEAD ]]; then
    IFS= read -r head < "$gitdir/HEAD" 2>/dev/null || head=
    if [[ $head == 'ref: refs/heads/'* ]]; then
        branch=${head#ref: refs/heads/}
    elif [[ -n $head ]]; then
        branch=@${head:0:8}
    fi
    # Reject C0 and UTF-8 encoded C1 control characters in ref names.
    c1=$'\xc2'[$'\x80'-$'\x9f']
    [[ $branch =~ [[:cntrl:]] || $branch == *$c1* ]] && branch=

    common=$gitdir
    if [[ -f $gitdir/commondir && -r $gitdir/commondir ]]; then
        IFS= read -r common < "$gitdir/commondir" 2>/dev/null || common=$gitdir
        [[ $common == /* ]] || common=$gitdir/$common
    fi
    ref_path=
    [[ $head == 'ref: '* ]] && ref_path=$common/${head#ref: }

    if (( cache_ok )) && command -v git >/dev/null 2>&1; then
        [[ $now =~ ^[0-9]+$ ]] || now=${EPOCHSECONDS:-$(date +%s)}

        git_cache=$cache_root/worktrees$gitdir
        counts=$git_cache/counts
        lock=$git_cache/refresh.lock

        read_counts() {
            count_version= count_head= count_time= count_add= count_del=
            if [[ -f $counts ]]; then
                { { IFS= read -r count_version; IFS= read -r count_head; IFS= read -r count_time;
                    IFS= read -r count_add; IFS= read -r count_del; } < "$counts"; } 2>/dev/null
            fi
            counts_valid=0
            if [[ $count_version == 1 && $count_head == "$head" && $count_time =~ ^[0-9]{1,12}$ && $count_add =~ ^[0-9]{1,12}$ && $count_del =~ ^[0-9]{1,12}$ && ! $gitdir/HEAD -nt $counts && ! $gitdir/index -nt $counts && ! $common/packed-refs -nt $counts && ( -z $ref_path || ! $ref_path -nt $counts ) ]]; then
                count_time=$((10#$count_time)); count_add=$((10#$count_add)); count_del=$((10#$count_del))
                counts_valid=1
            fi
        }
        read_counts
        fresh=0
        (( counts_valid && now >= count_time && now - count_time < ttl )) && fresh=1

        if (( ! fresh )); then
            retry=0
            { IFS= read -r retry < "$git_cache/retry"; } 2>/dev/null
            [[ $retry =~ ^[0-9]{1,12}$ ]] || retry=0
            if (( retry <= now || retry - now > 5 )); then
                [[ -d $git_cache ]] || mkdir -p "$git_cache" 2>/dev/null
                if [[ -d $lock ]]; then
                    owner= owner_pid= owner_start= owner_created=
                    if [[ -f $lock/owner ]]; then
                        { { IFS= read -r owner; IFS= read -r owner_pid; IFS= read -r owner_start; IFS= read -r owner_created; } < "$lock/owner"; } 2>/dev/null
                        dead_owner=0
                        if [[ $owner_pid =~ ^[0-9]+$ ]]; then
                            if ! kill -0 "$owner_pid" 2>/dev/null; then
                                dead_owner=1
                            elif [[ ! $owner_created =~ ^[0-9]{1,12}$ ]] || (( now - owner_created > deadline * 2 + 5 || owner_created > now )); then
                                proc_start "$owner_pid"
                                [[ $proc_start_result == "$owner_start" ]] || dead_owner=1
                            fi
                        else
                            if [[ $OSTYPE == darwin* ]]; then lock_mtime=$(stat -f %m "$lock/owner" 2>/dev/null); else lock_mtime=$(stat -c %Y "$lock/owner" 2>/dev/null); fi
                            [[ $lock_mtime =~ ^[0-9]+$ ]] && (( now - lock_mtime > deadline * 2 + 5 )) && dead_owner=1
                        fi
                        if (( dead_owner )); then
                            stale=$lock.stale.$$.$RANDOM
                            current_owner=
                            { IFS= read -r current_owner < "$lock/owner"; } 2>/dev/null
                            if [[ $current_owner == "$owner" ]] && mv "$lock" "$stale" 2>/dev/null; then rm -rf "$stale"; fi
                        fi
                    else
                        if [[ $OSTYPE == darwin* ]]; then lock_mtime=$(stat -f %m "$lock" 2>/dev/null); else lock_mtime=$(stat -c %Y "$lock" 2>/dev/null); fi
                        if [[ $lock_mtime =~ ^[0-9]+$ ]] && (( now - lock_mtime > deadline * 2 + 5 )); then
                            stale=$lock.stale.$$.$RANDOM
                            if mv "$lock" "$stale" 2>/dev/null; then rm -rf "$stale"; fi
                        fi
                    fi
                fi

                if mkdir "$lock" 2>/dev/null; then
                    lock_token=$$.$now.$RANDOM
                    proc_start "$$"
                    { printf '%s\n%s\n%s\n%s\n' "$lock_token" "$$" "$proc_start_result" "$now" > "$lock/owner"; } 2>/dev/null
                    for stale_work in "$git_cache"/work.*; do
                        [[ -d $stale_work ]] || continue
                        stale_pid=${stale_work##*/work.}; stale_pid=${stale_pid%%.*}
                        [[ $stale_pid =~ ^[0-9]+$ ]] && ! kill -0 "$stale_pid" 2>/dev/null && rm -rf "$stale_work"
                    done
                    work=$git_cache/work.$$.$RANDOM
                    mkdir "$work" 2>/dev/null || work=
                    read_counts
                    if [[ -n $work ]] && ! (( counts_valid && now >= count_time && now - count_time < ttl )); then
                        : > "$work/start"
                        added=0 removed=0 ok=1
                        for diff_kind in unstaged staged; do
                            if [[ $diff_kind == staged ]]; then bounded_git --cached; else bounded_git; fi
                            if (( $? != 0 )); then ok=0; break; fi
                            stat_line=
                            { IFS= read -r stat_line < "$work/output"; } 2>/dev/null || :
                            [[ $stat_line =~ ([0-9]+)\ insertion ]] && added=$(( added + BASH_REMATCH[1] ))
                            [[ $stat_line =~ ([0-9]+)\ deletion ]] && removed=$(( removed + BASH_REMATCH[1] ))
                        done
                        IFS= read -r head_after < "$gitdir/HEAD" 2>/dev/null || head_after=
                        current_token=
                        { IFS= read -r current_token < "$lock/owner"; } 2>/dev/null
                        if (( ok )) && [[ $current_token == "$lock_token" && $head == "$head_after" && ! $gitdir/HEAD -nt $work/start && ! $gitdir/index -nt $work/start && ! $common/packed-refs -nt $work/start && ( -z $ref_path || ! $ref_path -nt $work/start ) ]]; then
                            tmp=$counts.$$.$RANDOM.tmp
                            { printf '1\n%s\n%s\n%s\n%s\n' "$head" "$now" "$added" "$removed" > "$tmp"; } 2>/dev/null && mv -f "$tmp" "$counts" 2>/dev/null
                            rm -f "$git_cache/retry"
                        else
                            tmp=$git_cache/retry.$$.$RANDOM.tmp
                            { printf '%s\n' "$((now + 5))" > "$tmp"; } 2>/dev/null && mv -f "$tmp" "$git_cache/retry" 2>/dev/null
                        fi
                    fi
                    cleanup
                fi
                read_counts
            fi
        fi
        if (( counts_valid )); then additions=$count_add; deletions=$count_del; fi
    fi
fi

# =========================================================================
# Rendering (pure Bash; zero subprocesses)
# =========================================================================
if [[ ${NO_COLOR+x} || ${AGY_STATUSLINE_COLOR:-1} == 0 ]]; then
    accent= dim= green= red= reset= model_color= effort_color= branch_color= context_color= id_color=
else
    accent=$'\033[38;5;166m' dim=$'\033[38;5;244m' green=$'\033[38;5;28m' red=$'\033[38;5;160m' reset=$'\033[0m'
    model_color=$'\033[38;5;99m' effort_color=$'\033[38;5;30m' branch_color=$'\033[38;5;169m' context_color=$'\033[38;5;32m'
    id_color=$'\033[38;5;67m'
fi

width=${term_width:-${COLUMNS:-120}}
[[ $width =~ ^[0-9]{1,4}$ ]] || width=120
(( width < 20 )) && width=20

sep="$dim · $reset"

# Truncate an ASCII string cleanly without splitting UTF-8 code points or leaving a trailing space.
trunc_ascii() {
    local s=$1 max=$2
    trunc_out= trunc_len=0
    (( max <= 0 )) && return
    if [[ $s =~ ^[[:print:]]*$ ]]; then
        if (( ${#s} <= max )); then
            trunc_out=$s; trunc_len=${#s}
        elif (( max == 1 )); then
            trunc_out='…'; trunc_len=1
        else
            local cut=${s:0:max-1}
            while [[ $cut == *' ' ]]; do cut=${cut% }; done
            trunc_out="${cut}…"
            trunc_len=$(( ${#cut} + 1 ))
        fi
    else
        if (( ${#s} <= max )); then
            trunc_out=$s; trunc_len=${#s}
        else
            trunc_out='…'; trunc_len=1
        fi
    fi
}

# -------------------------------------------------------------------------
# LINE 1: State · [Modes] · Model · [Effort] · [Activity] · [sbx:off] · [Title]
# -------------------------------------------------------------------------
if [[ $confirm == 1 ]]; then
    state_text="${accent}▲ CONFIRM${reset}"; state_len=9
else
    case "$agent_state" in
        idle)           state_text="${green}● READY${reset}"; state_len=7 ;;
        working)        state_text="${effort_color}◉ WORKING${reset}"; state_len=9 ;;
        tool_use)       state_text="${context_color}▸ TOOL${reset}"; state_len=6 ;;
        reviewing)      state_text="${accent}◈ REVIEW${reset}"; state_len=8 ;;
        authenticating) state_text="${accent}◌ AUTH${reset}"; state_len=6 ;;
        initializing)   state_text="${dim}◌ INIT${reset}"; state_len=6 ;;
        error)          state_text="${red}✖ ERROR${reset}"; state_len=7 ;;
        *)              state_text="${dim}● ${agent_state:-ready}${reset}"; state_len=$(( 2 + ${#agent_state} )) ;;
    esac
fi

vim_text= vim_len=0
case "$vim_mode" in
    NORMAL)        vim_text="${context_color}NOR${reset}"; vim_len=3 ;;
    INSERT)        vim_text="${green}INS${reset}"; vim_len=3 ;;
    VISUAL)        vim_text="${branch_color}VIS${reset}"; vim_len=3 ;;
    "VISUAL LINE") vim_text="${branch_color}V-L${reset}"; vim_len=3 ;;
    ?*)            vim_text="${dim}${vim_mode}${reset}"; vim_len=${#vim_mode} ;;
esac

cycle_text= cycle_len=0
case "$cycle_mode" in
    plan)         cycle_text="${context_color}PLAN${reset}"; cycle_len=4 ;;
    auto)         cycle_text="${branch_color}AUTO${reset}"; cycle_len=4 ;;
    accept-edits) cycle_text="${accent}ACCEPT${reset}"; cycle_len=6 ;;
    ?*)           cycle_text="${accent}${cycle_mode}${reset}"; cycle_len=${#cycle_mode} ;;
esac

agent_text= agent_len=0
if [[ -n $agent_name ]]; then
    trunc_ascii "@$agent_name" 18
    agent_text="${branch_color}${trunc_out}${reset}"
    agent_len=$trunc_len
fi

first=$state_text
first_len=$state_len

append_l1() {
    local styled=$1 cells=$2
    (( cells > 0 )) || return
    if (( first_len + 3 + cells <= width )); then
        first="$first$sep$styled"
        (( first_len += 3 + cells ))
    fi
}

(( vim_len > 0 )) && append_l1 "$vim_text" "$vim_len"
(( cycle_len > 0 )) && append_l1 "$cycle_text" "$cycle_len"
(( agent_len > 0 )) && append_l1 "$agent_text" "$agent_len"

if [[ -n $model ]]; then
    model_avail=$(( width - first_len - 3 ))
    if (( model_avail >= 6 )); then
        trunc_ascii "$model" "$model_avail"
        first="$first$sep$model_color$trunc_out$reset"
        (( first_len += 3 + trunc_len ))
    fi
else
    append_l1 "${dim}no model${reset}" 8
fi

[[ -n $effort ]] && append_l1 "$effort_color$effort$reset" ${#effort}

if (( sub_run > 0 )); then
    if (( sub_run == sub_tot )); then
        append_l1 "${effort_color}sub ${sub_run}▶${reset}" $(( 5 + ${#sub_run} ))
    else
        append_l1 "${effort_color}sub ${sub_run}▶/${sub_tot}${reset}" $(( 6 + ${#sub_run} + ${#sub_tot} ))
    fi
elif (( sub_tot > 0 )); then
    append_l1 "${dim}sub ${sub_tot}✓${reset}" $(( 5 + ${#sub_tot} ))
fi
(( queued_count > 0 )) && append_l1 "${accent}queued ${queued_count}${reset}" $(( 7 + ${#queued_count} ))
(( task_count > 0 )) && append_l1 "${effort_color}tasks ${task_count}${reset}" $(( 6 + ${#task_count} ))
(( art_count > 0 )) && append_l1 "${dim}art ${art_count}${reset}" $(( 4 + ${#art_count} ))
[[ $sandbox_state == off ]] && append_l1 "${accent}sbx:off${reset}" 7

if [[ -n $title ]]; then
    title_avail=$(( width - first_len - 3 ))
    if (( title_avail >= 12 )); then
        (( title_avail > 48 )) && title_avail=48
        trunc_ascii "$title" "$title_avail"
        if [[ $trunc_out != '…' ]]; then
            first="$first$sep$id_color$trunc_out$reset"
            (( first_len += 3 + trunc_len ))
        fi
    fi
fi

# -------------------------------------------------------------------------
# LINE 2: ⎇ branch · +add −del · quota · $cost · [████░░░░░░] 84k/1.0M (14%)
# -------------------------------------------------------------------------
cost_text= cost_len=0
if [[ -n $cost ]]; then
    cost_prefix='$'
    [[ $cost_est == 1 ]] && cost_prefix='~$'
    printf -v cost_val '%.2f' "$cost"
    if [[ $cost_val == '0.00' ]]; then
        printf -v cost_val '%.3f' "$cost"
    fi
    cost_plain="${cost_prefix}${cost_val}"
    cost_text="${green}${cost_plain}${reset}"
    cost_len=${#cost_plain}
fi

format_tokens() {
    if (( $1 >= 1000000 )); then printf -v formatted '%.1fM' "$(( $1 ))e-6"
    elif (( $1 >= 1000 )); then printf -v formatted '%.0fk' "$(( $1 ))e-3"
    else formatted=$1; fi
}

context_label=
if [[ -n $percent_label ]]; then
    context_label="${percent_label}%"
    if [[ -n $used_tokens && -n $context_limit ]] && (( context_limit > 0 )); then
        format_tokens "$used_tokens"; used_text=$formatted
        format_tokens "$context_limit"; context_label="$used_text/$formatted (${percent_label}%)"
    fi
fi

ctx_c=$context_color
if [[ -n $percent ]]; then
    if (( percent >= 90 )); then ctx_c=$red
    elif (( percent >= 75 )); then ctx_c=$accent
    fi
fi

over200k_text= over200k_len=0
if [[ $exceeds_200k == 1 ]]; then
    over200k_text=" ${accent}>200k${reset}"
    over200k_len=6
fi

make_context() {
    context_text= context_len=0
    [[ -n $percent ]] || return
    context_text="${ctx_c}${context_label}${reset}${over200k_text}"
    context_len=$(( ${#context_label} + over200k_len ))
    if (( $1 > 0 )); then
        local filled=$(( (percent * $1 + 50) / 100 )) full= empty= i
        (( filled > $1 )) && filled=$1
        (( filled < 0 )) && filled=0
        for (( i=0; i<$1; i++ )); do
            if (( i < filled )); then full+=█; else empty+=░; fi
        done
        context_text="${ctx_c}[${full}${dim}${empty}${ctx_c}] ${context_label}${reset}${over200k_text}"
        context_len=$(( $1 + ${#context_label} + 3 + over200k_len ))
    fi
}

make_quota() {
    quota_text= quota_len=0
    local mode=$1
    [[ $mode == none ]] && return
    if [[ -n $quota_pct ]]; then
        local qc=$green
        if (( quota_pct < 20 )); then qc=$red
        elif (( quota_pct < 50 )); then qc=$accent
        fi
        local qprefix= qsuffix= qpct_s="${quota_pct}%"
        if [[ $mode == full ]]; then
            qprefix="quota ${quota_label:+$quota_label }"
            [[ -n $quota_reset ]] && qsuffix=" ($quota_reset)"
        else
            qprefix="Q:${quota_label:+$quota_label }"
        fi
        quota_text="${dim}${qprefix}${qc}${qpct_s}${dim}${qsuffix}${reset}"
        quota_len=$(( ${#qprefix} + ${#qpct_s} + ${#qsuffix} ))
    elif [[ $quota_label == amt:* ]]; then
        local amt=${quota_label#amt:}
        local qp="Q:$amt"
        quota_text="${dim}${qp}${reset}"
        quota_len=${#qp}
    fi
}

measure_base() {
    base_len=$(( cost_len + quota_len + context_len ))
    base_count=0
    (( cost_len > 0 )) && (( base_count += 1 ))
    (( quota_len > 0 )) && (( base_count += 1 ))
    (( context_len > 0 )) && (( base_count += 1 ))
    (( base_count > 1 )) && (( base_len += 3 * (base_count - 1) ))
}

make_context 10; make_quota full; measure_base
reserve=0
[[ -n $branch ]] && reserve=20
if (( base_len + reserve > width )); then make_context 4; measure_base; fi
if (( base_len + reserve > width )); then make_quota compact; measure_base; fi
if (( base_len > width )); then make_context 0; measure_base; fi
if (( base_len > width )); then
    if [[ -z $quota_pct ]] || (( quota_pct >= 20 )); then make_quota none; measure_base; fi
fi
if (( base_len > width )); then
    over200k_text= over200k_len=0
    context_label=${percent_label:+${percent_label}%}
    make_context 0; measure_base
fi
if (( base_len > width )); then make_quota none; measure_base; fi
if (( base_len > width )); then cost_text= cost_len=0; measure_base; fi

branch_text= delta_text=
branch_budget=$(( width - base_len ))
(( base_count > 0 )) && (( branch_budget -= 3 ))
if [[ -n $branch ]] && (( branch_budget >= 5 )); then
    branch_limit=$(( branch_budget - 2 ))
    (( branch_limit > 60 )) && branch_limit=60
    trunc_ascii "$branch" "$branch_limit"
    branch_text="${branch_color}⎇ ${trunc_out}${reset}"
    (( base_len += trunc_len + 2 ))
    (( base_count > 0 )) && (( base_len += 3 ))
    (( base_count += 1 ))
fi

if [[ -n $additions ]] && (( additions || deletions )); then
    delta_len=$(( ${#additions} + ${#deletions} + 3 ))
    if (( base_len + delta_len + 3 <= width )); then
        delta_text="${green}+${additions}${reset} ${red}−${deletions}${reset}"
    fi
fi

second=
for segment in "$branch_text" "$delta_text" "$quota_text" "$cost_text" "$context_text"; do
    [[ -n $segment ]] || continue
    second="${second:+$second$sep}$segment"
done

# -------------------------------------------------------------------------
# LINE 3: Clickable ~/path · [conversation_id] · [sbx:on]
# -------------------------------------------------------------------------
third=
third_len=0
if [[ -n $cwd ]]; then
    dir_plain=$cwd
    if [[ $cwd == "$HOME" ]]; then dir_plain='~'
    elif [[ $cwd == "$HOME/"* ]]; then dir_plain="~/${cwd#"$HOME/"}"; fi
    dir_text=$dir_plain
    if [[ ${AGY_STATUSLINE_LINKS:-1} == 1 && -n $cwd_url && -n $accent ]]; then
        dir_text=$'\033]8;;'"$cwd_url"$'\033\\'"$dir_plain"$'\033]8;;\033\\'
    fi
    third="${dim}${dir_text}${reset}"
    third_len=${#dir_plain}
fi

append_l3() {
    local styled=$1 cells=$2
    (( cells > 0 )) || return
    local extra=$cells
    (( third_len > 0 )) && (( extra += 3 ))
    if (( third_len + extra <= width )); then
        third="${third:+$third$sep}$styled"
        (( third_len += extra ))
    fi
}

[[ -n $sid ]] && append_l3 "${id_color}${sid}${reset}" ${#sid}
[[ $sandbox_state == on ]] && append_l3 "${dim}sbx:on${reset}" 6

printf '%s\n' "$first"
[[ -n $second ]] && printf '%s\n' "$second"
[[ -n $third ]] && printf '%s\n' "$third"
exit 0

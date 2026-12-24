#!/usr/bin/env bash
# fm-worker-account-lib.sh - the single owner of the opt-in per-home worker
# and per-secondmate account pins: which runners can be pinned, how a pin file
# is parsed and resolved, the launch-time sign-in check under it, and the
# environment credentials a pinned Claude or Codex launch sheds. Also the
# owner of the store an unpinned Codex launch inherits and of the Codex model
# check, which runs with or without a pin.
#
# docs/configuration.md "Worker account pin" owns the operator-facing contract.
# Sourced by bin/fm-spawn.sh and bin/fm-control.sh.
#
# Pinnable runners, each a credential store inside a root its vendor lets a
# process select:
#   claude          CLAUDE_CONFIG_DIR     config/claude-account
#   codex           CODEX_HOME            config/codex-account
#   pi, pi-signed   PI_CODING_AGENT_DIR   config/pi-account
#
# Except for routed Fable workers, an absent pin keeps ambient behavior.
# A present file must resolve, or the launch
# refuses; nothing falls back to an ambient or vendor-default login once a
# home has declared one. `ordinary` selects the vendor default: for Claude
# that is CLAUDE_CONFIG_DIR unset, because Claude reads $CLAUDE_CONFIG_DIR/
# .claude.json and keys its macOS Keychain entry to any CLAUDE_CONFIG_DIR that
# is set, even $HOME/.claude; for Codex it is CODEX_HOME unset, which Codex
# reads as ~/.codex; for Pi it is $HOME/.pi/agent. Any other value is
# one absolute path to an existing readable, searchable directory. Firstmate
# never copies credentials or changes a global login.
#
# A Pi root can hold several provider identities, so config/pi-account names
# the root on line 1 and the providers that home may spend on line 2,
# separated by spaces. A pinned Pi launch must name its provider explicitly as
# --model <provider>/<id>, and that provider must be declared; Firstmate never
# guesses a provider for an unqualified model. The canonical launch also
# passes --provider <that provider>, because without it Pi may resolve a
# provider-prefixed model under another authenticated provider. A raw Pi
# launch command is launched verbatim and cannot receive that flag, so a home
# with config/pi-account refuses raw Pi launches. A raw Claude or Codex launch
# command runs after the pinned root and shed credentials are applied, so its
# own leading root (CLAUDE_CONFIG_DIR or CODEX_HOME) or shed-credential
# assignment would override the pin; a pinned home refuses such a command.
#
# The sign-in check asks the runner itself, with only HOME, PATH, TMPDIR,
# USER, LOGNAME, and the selected root in its environment, so a credential
# variable left in the caller cannot answer for a root that has no login:
#   Claude: `claude auth status`, which exits 0 only when signed in.
#   Codex:  `codex login status`, which exits 0 only when signed in.
#   Pi:     `pi auth check --provider <p> --json --no-refresh`; status "ready"
#           passes. `pi auth check` loads no extensions, so it answers
#           not_ready/provider_not_found for an extension-registered provider,
#           and a Pi without the command (before 0.84.1) prints no JSON. Both
#           fall through to `pi --list-models <p>`, which lists only the models
#           a root can authenticate; a row whose provider column is exactly
#           <p> passes. --no-refresh keeps the check from rewriting a root's
#           tokens while other workers use them.
# A canonical Codex launch that names a model is also checked against the model
# catalog of the store it launches on, pinned or not. `codex debug models`
# prints the signed-in account's own catalog, but exits 0 with the catalog
# bundled in the binary when it has none (signed out, offline, rejected token),
# and overlays an account response that offers no visible model on the bundled
# list. Both start with every bundled id in bundled order, so output starting
# that way establishes nothing and, like an unreadable catalog, launches with a
# notice. So does an unpinned launch that can inherit a Codex variable from a
# worker environment Firstmate cannot read. Only an account catalog that omits the exact id refuses.
#
# A pinned Claude launch also unsets the environment credentials Claude ranks
# above the root's stored login, so an ambient API key or token cannot outrank
# the pin, and a pinned Codex launch does the same for the environment
# credentials Codex ranks above a root's stored login. Pi ranks a root's
# stored credentials above environment variables, and the check refuses a
# provider the root has not stored, so a pinned Pi launch unsets nothing.
#
# A home that spends several Claude subscriptions declares them instead in
# config/claude-accounts: one entry per line, each `ordinary` or an absolute
# path exactly as config/claude-account would hold it, with no blank lines,
# duplicates, or control characters, and an optional final newline. The list is
# opt-in in the same way: absent, nothing here changes. Present, it replaces the
# home-wide pin, which must then be absent, and every Claude ship or scout
# launch names one declared entry with --account; Firstmate chooses it at
# intake (bin/fm-claude-account-quota.sh measures each entry) and never
# defaults to the first entry, another entry, or the ambient account. The named
# entry passes the same root, raw-command, and sign-in refusals as a pin and is
# recorded as account=, which a ship or scout relaunch reuses unless an
# explicit --account moves it. A local secondmate's agent never draws from the
# list: it needs its own per-secondmate pin.

# shellcheck source=bin/fm-timeout-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-timeout-lib.sh"

FM_WORKER_ACCOUNT_CHECK_SECONDS=${FM_WORKER_ACCOUNT_CHECK_SECONDS:-30}

# Credentials Claude Code ranks above the /login stored in its config root
# (code.claude.com/docs/en/authentication, "Authentication precedence"; the
# Claude Platform on AWS and Bedrock Mantle switches from
# code.claude.com/docs/en/env-vars).
FM_WORKER_ACCOUNT_CLAUDE_SHED="CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY CLAUDE_CODE_USE_ANTHROPIC_AWS CLAUDE_CODE_USE_MANTLE ANTHROPIC_AUTH_TOKEN ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_PROFILE ANTHROPIC_FEDERATION_RULE_ID"

# Credentials that authenticate a Codex process from its environment instead
# of the login stored in CODEX_HOME (learn.chatgpt.com/docs/config-file/
# environment-variables and /docs/auth, "workload identity"). OPENAI_API_KEY
# is not one: Codex reads it only as a custom provider's env_key.
FM_WORKER_ACCOUNT_CODEX_SHED="CODEX_ACCESS_TOKEN CODEX_API_KEY OPENAI_IDENTITY_TOKEN_FILE OPENAI_FEDERATION_RULE_ID"

# fm_worker_account_file <harness>
# Prints the pin file name for a pinnable runner; returns 1 for any other.
fm_worker_account_file() {
  case "$1" in
  claude) printf '%s\n' claude-account ;;
  codex) printf '%s\n' codex-account ;;
  pi | pi-signed) printf '%s\n' pi-account ;;
  *) return 1 ;;
  esac
}

# fm_worker_account_read <harness> <file>
# Prints "declared<TAB>providers" for a valid pin, where declared is
# `ordinary` or the absolute path and providers is empty for Claude and Codex.
# The final newline is optional; any other control byte, including a CR, is
# malformed.
# Parses bytes before the shell can drop NULs or trailing newlines; paths are
# literal, never shell expressions. Returns 0 on success, 3 when the file does
# not exist, 4 when it cannot be inspected (one error already printed), 5 when
# it is not a readable regular file, and 6 when it is malformed.
fm_worker_account_read() {
  perl -MErrno=ENOENT -e '
    my ($harness, $f) = @ARGV;
    unless (lstat $f) {
      exit 3 if $! == ENOENT;
      print STDERR "error: cannot inspect configuration source at $f: $!\n";
      exit 4;
    }
    (-f $f && -r _) or exit 5;
    open(my $fh, "<", $f) or exit 5;
    my $body = do { local $/; <$fh> } // "";
    if ($harness eq "claude" || $harness eq "codex") {
      $body =~ /\A(ordinary|\/[^\x00-\x1f\x7f]*)\n?\z/ or exit 6;
      print $1, "\t";
    } else {
      $body =~ /\A(ordinary|\/[^\x00-\x1f\x7f]*)\n([A-Za-z0-9][A-Za-z0-9._-]*(?: +[A-Za-z0-9][A-Za-z0-9._-]*)*)\n?\z/ or exit 6;
      print $1, "\t", $2;
    }
  ' -- "$1" "$2"
}

# fm_worker_account_config <harness> <config-dir> [<secondmate-id>]
# Prints the directory containing the applicable pin. Only a missing per-mate
# file falls back to the home pin; unreadable or malformed files still select
# the override so the ordinary parser refuses them. Non-pinnable runners and
# ordinary workers keep the supplied directory unchanged.
fm_worker_account_config() {
  local harness=$1 config=$2 mate=${3:-} file candidate rc
  if [ -z "$mate" ] || ! file=$(fm_worker_account_file "$harness"); then
    printf '%s\n' "$config"
    return 0
  fi
  candidate="$config/secondmate-accounts/$mate"
  fm_worker_account_read "$harness" "$candidate/$file" >/dev/null
  rc=$?
  case "$rc" in
  3) printf '%s\n' "$config" ;;
  4) return 1 ;;
  *) printf '%s\n' "$candidate" ;;
  esac
}

# fm_worker_account_resolve <harness> <config-dir> <setting>
# Prints "declared<TAB>root<TAB>providers" for a valid pin, where root is the
# directory the launch selects (empty for ordinary Claude or Codex, meaning
# CLAUDE_CONFIG_DIR or CODEX_HOME unset). Prints nothing and returns 0 when the
# runner is not pinnable or the home has no pin. On refusal prints one error
# naming the file and returns 1.
fm_worker_account_resolve() {
  local harness=$1 config=$2 setting=$3 file cfg token rc declared root fallback
  file=$(fm_worker_account_file "$harness") || return 0
  cfg="$config/$file"
  token=$(fm_worker_account_read "$harness" "$cfg")
  rc=$?
  case "$rc" in
  0) ;;
  3) return 0 ;;
  4) return 1 ;;
  5)
    echo "error: $setting must be a readable regular file: $cfg" >&2
    return 1
    ;;
  *)
    if [ "$file" = pi-account ]; then
      echo "error: $setting must hold 'ordinary' or one absolute path on line 1 and the providers this home may spend on line 2, separated by spaces, with no other lines or control characters: $cfg" >&2
    else
      echo "error: $setting must hold 'ordinary' or one absolute path on a single line with no control characters: $cfg" >&2
    fi
    return 1
    ;;
  esac
  declared=${token%%$'\t'*}
  root=$declared
  # shellcheck disable=SC2088  # The fallbacks are literal text for the refusal.
  case "$harness" in
  claude) fallback='~/.claude with CLAUDE_CONFIG_DIR unset' ;;
  codex) fallback='~/.codex with CODEX_HOME unset' ;;
  *) fallback='~/.pi/agent' ;;
  esac
  if [ "$declared" = ordinary ]; then
    case "$harness" in
    claude | codex) root= ;;
    *) root="${HOME:?HOME is required to resolve an ordinary Pi account}/.pi/agent" ;;
    esac
  fi
  if [ -n "$root" ] && { [ ! -d "$root" ] || [ ! -r "$root" ] || [ ! -x "$root" ]; }; then
    echo "error: $setting must name a readable, searchable existing directory (ordinary means $fallback): $cfg -> $root" >&2
    return 1
  fi
  printf '%s\t%s\t%s\n' "$declared" "$root" "${token#*$'\t'}"
}

# fm_worker_account_list <harness> <config-dir>
# Prints the entries config/claude-accounts declares, one per line, for a
# Claude launch. Prints nothing and returns 0 for another runner or when the
# list is absent. On a malformed or unreadable list prints one error naming the
# file and returns 1.
fm_worker_account_list() {
  local harness=$1 cfg="$2/claude-accounts" out rc
  [ "$harness" = claude ] || return 0
  out=$(perl -MErrno=ENOENT -e '
    my ($f) = @ARGV;
    unless (lstat $f) {
      exit 3 if $! == ENOENT;
      print STDERR "error: cannot inspect configuration source at $f: $!\n";
      exit 4;
    }
    (-f $f && -r _) or exit 5;
    open(my $fh, "<", $f) or exit 5;
    my $body = do { local $/; <$fh> } // "";
    $body =~ /\A(?:(?:ordinary|\/[^\x00-\x1f\x7f]*)\n)*(?:ordinary|\/[^\x00-\x1f\x7f]*)\n?\z/ or exit 6;
    my %seen;
    for my $entry (split /\n/, $body) {
      exit 7 if $seen{$entry}++;
      print $entry, "\n";
    }
  ' -- "$cfg")
  rc=$?
  case "$rc" in
  0) printf '%s\n' "$out" ;;
  3) return 0 ;;
  4) return 1 ;;
  5)
    echo "error: config/claude-accounts must be a readable regular file: $cfg" >&2
    return 1
    ;;
  7)
    echo "error: config/claude-accounts declares the same account twice: $cfg" >&2
    return 1
    ;;
  *)
    echo "error: config/claude-accounts must hold one account per line, each 'ordinary' or an absolute path, with no blank lines or control characters: $cfg" >&2
    return 1
    ;;
  esac
}

# fm_worker_account_relaunch_request <harness> <config-dir> <prior-harness> <recorded-account> <explicit-account> [<secondmate-id>]
# Prints the declared account a relaunch asks fm_worker_account_select for:
# the explicit one when given, otherwise the task's recorded account when the
# home declares config/claude-accounts and a Claude ship or scout stays on
# Claude. Prints nothing otherwise, so a relaunch without a list re-reads the
# pin exactly as before. Returns 1 when the explicit account holds a control
# character or the list cannot be read.
fm_worker_account_relaunch_request() {
  local harness=$1 config=$2 prior=$3 recorded=$4 explicit=$5 mate=${6:-} listed
  fm_worker_account_request_valid "$explicit" || return 1
  if [ -n "$explicit" ] || [ -n "$mate" ]; then
    printf '%s\n' "$explicit"
    return 0
  fi
  listed=$(fm_worker_account_list "$harness" "$config") || return 1
  [ -n "$listed" ] && [ "$prior" = claude ] || return 0
  printf '%s\n' "$recorded"
}

# fm_worker_account_pi_provider <model>
# Prints the provider an explicit Pi --model <provider>/<id> names. Returns 1,
# silently, for anything else, so no caller can fall back to a guess.
fm_worker_account_pi_provider() {
  local model=$1
  case "$model" in
  */*)
    [ -n "${model%%/*}" ] && [ -n "${model#*/}" ] || return 1
    printf '%s\n' "${model%%/*}"
    ;;
  *) return 1 ;;
  esac
}

# fm_worker_account_check <harness> <declared> <root> <executable> [<provider>] [<setting>]
# Returns 0 only when the runner's own check says the selected root is signed
# in for this launch; otherwise prints one error and returns 1.
fm_worker_account_check() {
  local harness=$1 declared=$2 root=$3 executable=$4 provider=${5:-} setting=${6:-} out verdict name
  [ -n "$setting" ] || setting="config/$(fm_worker_account_file "$harness")"
  local -a clean=(env -i "HOME=${HOME:-}" "PATH=${PATH:-}")
  for name in TMPDIR USER LOGNAME; do
    [ -z "${!name:-}" ] || clean+=("$name=${!name}")
  done
  case "$harness" in
  claude)
    [ -z "$root" ] || clean+=("CLAUDE_CONFIG_DIR=$root")
    if fm_run_timed "$FM_WORKER_ACCOUNT_CHECK_SECONDS" "${clean[@]}" \
      "$executable" auth status >/dev/null 2>&1 </dev/null; then
      return 0
    fi
    if [ -n "$root" ]; then
      echo "error: $setting pins Claude workers to $root, which is not signed in (claude auth status); sign in with CLAUDE_CONFIG_DIR=$root claude, then /login, or change the pin" >&2
    else
      echo "error: $setting pins Claude workers to the ordinary account, which is not signed in (claude auth status); sign in with env -u CLAUDE_CONFIG_DIR claude, then /login, or change the pin" >&2
    fi
    return 1
    ;;
  codex)
    [ -z "$root" ] || clean+=("CODEX_HOME=$root")
    if fm_run_timed "$FM_WORKER_ACCOUNT_CHECK_SECONDS" "${clean[@]}" \
      "$executable" login status >/dev/null 2>&1 </dev/null; then
      return 0
    fi
    if [ -n "$root" ]; then
      echo "error: $setting pins Codex workers to $root, which is not signed in (codex login status); sign in with CODEX_HOME=$root codex login, or change the pin" >&2
    else
      echo "error: $setting pins Codex workers to the ordinary account, which is not signed in (codex login status); sign in with env -u CODEX_HOME codex login, or change the pin" >&2
    fi
    return 1
    ;;
  pi | pi-signed)
    clean+=("PI_CODING_AGENT_DIR=$root")
    out=$(fm_run_timed "$FM_WORKER_ACCOUNT_CHECK_SECONDS" "${clean[@]}" \
      "$executable" auth check --provider "$provider" --json --no-refresh 2>/dev/null </dev/null)
    verdict=$(printf '%s\n' "$out" | jq -r '
      if type != "object" or (has("status") | not) then "list"
      elif .status == "ready" then "ready"
      elif .status == "not_ready" and .reason == "provider_not_found" then "list"
      else "\(.status) \(.reason // "")"
      end' 2>/dev/null)
    case "${verdict:-list}" in
    ready) return 0 ;;
    list)
      if out=$(fm_run_timed "$FM_WORKER_ACCOUNT_CHECK_SECONDS" "${clean[@]}" \
        "$executable" --list-models "$provider" 2>/dev/null </dev/null) &&
        printf '%s\n' "$out" | awk -v p="$provider" 'NR > 1 && $1 == p { found = 1; exit } END { exit !found }'; then
        return 0
      fi
      verdict="no model listed for provider $provider"
      ;;
    esac
    echo "error: $setting pins Pi workers to $declared, which is not signed in for provider '$provider' ($verdict); sign in with PI_CODING_AGENT_DIR=$root $harness, then /login, or change the pin" >&2
    return 1
    ;;
  esac
  return 0
}

# fm_worker_account_codex_pane_env <backend> <config-dir>
# Prints, as NAME=value lines, the CODEX_HOME and Codex credential variables a
# new unpinned worker launch inherits. On tmux that is the destination session's
# environment (the current session inside tmux, else `firstmate`) over tmux's
# global one, never this process's own; a variable tmux marks removed is
# omitted. With no tmux server running, or on any other backend, it is this
# process's environment. A present <config-dir>/launch-env-allowlist drops every
# name it does not list, as the launch does, and on Orca
# <config-dir>/launch-env-tmux-session then names the one tmux session whose
# local environment answers. Returns 1 when some name can reach the worker but
# its value here is only this process's own, on a backend whose worker need not
# inherit it, so the worker's account is not established. An allowlist that
# drops every name establishes ~/.codex on any backend. The caller must have
# sourced bin/fm-backend.sh.
fm_worker_account_codex_pane_env() {
  local backend=$1 allowlist=$2/launch-env-allowlist selector=$2/launch-env-tmux-session
  local names='' from_tmux='' global='' session='' scoped='' name
  for name in CODEX_HOME $FM_WORKER_ACCOUNT_CODEX_SHED; do
    if [ -e "$allowlist" ] || [ -L "$allowlist" ]; then
      grep -qxF -- "$name" "$allowlist" 2>/dev/null || continue
    fi
    names="$names $name"
  done
  if [ "$backend" = orca ] && [ -f "$allowlist" ] && [ -f "$selector" ]; then
    from_tmux=1
    session="=$(cat "$selector")"
  elif [ "$backend" = tmux ] && fm_backend_source tmux >/dev/null 2>&1 &&
    global=$(tmux show-environment -g 2>/dev/null); then
    from_tmux=1
    if [ -n "${TMUX:-}" ]; then
      session=$(fm_backend_tmux_own_session 2>/dev/null)
    else
      session=firstmate
    fi
  fi
  if [ -n "$from_tmux" ]; then
    [ -z "$session" ] || scoped=$(tmux show-environment -t "$session" 2>/dev/null) || scoped=
    printf '%s\n%s\n' "$scoped" "$global" | awk -v names="$names" '
      BEGIN { count = split(names, wanted, " "); for (i = 1; i <= count; i++) want[wanted[i]] = 1 }
      {
        name = $0
        removed = sub(/^-/, "", name)
        sub(/=.*/, "", name)
        if (!(name in want) || (name in seen)) next
        seen[name] = 1
        if (!removed) print
      }'
    return 0
  fi
  for name in $names; do
    [ -z "${!name:-}" ] || printf '%s=%s\n' "$name" "${!name}"
  done
  [ "$backend" = tmux ] || [ -z "$names" ]
}

# fm_worker_account_codex_model_check <model> <root> <executable> <backend> [<unestablished>]
# Returns 1 with one error when the catalog of the Codex account in <root>
# (empty for ~/.codex) omits <model>; returns 0 when it lists it, when no model
# is named, and, with a notice, when that account's own catalog cannot be
# established. <unestablished> says why an unpinned worker's account is not
# known to be the one in <root>, so no catalog is read.
fm_worker_account_codex_model_check() {
  local model=$1 root=$2 executable=$3 backend=$4 why=${5:-}
  local store=${2:-${HOME:-}/.codex} see='env -u CODEX_HOME codex debug models' own bundled verdict='' rc=0 name
  local -a launch=(env)
  [ -n "$model" ] && [ "$model" != default ] || return 0
  for name in $FM_WORKER_ACCOUNT_CODEX_SHED; do
    launch+=(-u "$name")
  done
  if [ -n "$root" ]; then
    launch+=("CODEX_HOME=$root")
    see="CODEX_HOME=$root codex debug models"
  else
    launch+=(-u CODEX_HOME)
  fi
  if [ "$backend" = t3code ]; then
    why="T3's provider instance owns the account"
  elif [ -z "$why" ]; then
    own=$(fm_run_timed "$FM_WORKER_ACCOUNT_CHECK_SECONDS" "${launch[@]}" "$executable" debug models 2>/dev/null </dev/null) || rc=$?
    if [ "$rc" -eq 124 ]; then
      why="'$see' did not answer within ${FM_WORKER_ACCOUNT_CHECK_SECONDS}s"
    elif [ "$rc" -ne 0 ]; then
      why="'$see' failed with exit $rc"
    elif ! bundled=$(fm_run_timed "$FM_WORKER_ACCOUNT_CHECK_SECONDS" "${launch[@]}" "$executable" debug models --bundled 2>/dev/null </dev/null); then
      why="Codex did not print its bundled catalog to compare with"
    else
      verdict=$(printf '%s\n%s\n' "$own" "$bundled" | jq -rs --arg model "$model" '
        if length != 2 then error("expected two catalogs") else . end
        | [.[0].models[].slug] as $own | [.[1].models[].slug] as $bundled
        | if ($own | length) == 0 or ($bundled | length) == 0 then error("empty catalog")
          elif $own[:($bundled | length)] == $bundled then "bundled"
          elif any($own[]; . == $model) then "listed"
          else "unlisted " + ([.[0].models[] | select(.visibility == "list") | .slug] | join(", "))
          end' 2>/dev/null) || verdict=
      case "$verdict" in
      listed) return 0 ;;
      'unlisted '*)
        echo "error: Codex model '$model' is not in the model catalog of the Codex account in $store, so Codex would refuse it and the worker would never start; that account offers: ${verdict#unlisted }. Choose one of them or omit --model; see the full catalog with $see" >&2
        return 1
        ;;
      bundled) why="'$see' printed only the catalog bundled with Codex, not the account's own" ;;
      *) why="'$see' printed no readable catalog" ;;
      esac
    fi
  fi
  echo "notice: cannot establish which models the worker's Codex account offers ($why); launching with --model '$model' unvalidated" >&2
}

# fm_worker_account_request_valid <account>
# Refuses an --account value holding a control character. Declared entries
# never hold one, and a newline would otherwise split the value before the
# whole-entry membership check or the account= record sees it.
fm_worker_account_request_valid() {
  case "$1" in
  *[[:cntrl:]]*)
    echo "error: --account must name one config/claude-accounts entry exactly, with no control characters" >&2
    return 1
    ;;
  esac
}

# Print the Claude config root for one live Fable route, or ordinary for main.
fm_worker_fable_account() {
  local model=$1 response label directory registry="${CREW_HOME:-$HOME/.crew}/accounts"
  response=$(fm_run_timed 60 crew account route claude --model "$model" --json </dev/null) || {
    echo "error: cannot read crew account route for $model" >&2
    return 1
  }
  label=$(jq -ers --arg model "$model" '
    if length != 1 or .[0].schema != "crew-route.v1" or
       (.[0].routes | type != "array" or length != 1)
    then error("malformed crew-route.v1 response") else .[0].routes[0] end
    | if .crossing == true then error("crossing to another provider")
      elif .on_credits == true then error("route uses purchased credits")
      elif .account == null or .account == "" then error("no account available")
      elif .confirmed == false then error("unconfirmed account")
      elif .provider != "claude" or .harness != "claude" or .lane != "fable" or
           .model != $model or .confirmed != true or .crossing != false or
           .on_credits != false or .first_free_at != null or
           (.account | type != "string" or test("[^A-Za-z0-9_-]"))
      then error("malformed Claude Fable route") else .account end
  ' <<< "$response") || {
    echo "error: refusing invalid or unavailable crew account route for $model" >&2
    return 1
  }
  if [ "$label" = main ]; then
    echo ordinary
    return 0
  fi
  if [ ! -f "$registry" ] || ! directory=$(awk -v label="$label" '
    $1 == "claude" && $2 == label {
      if (++matches > 1 || NF != 3 || $3 !~ /^\// || $3 ~ /[[:cntrl:]]/) exit 1
      print $3
    }
    END { if (!matches) exit 1 }
  ' "$registry"); then
    echo "error: crew route for $model names Claude account '$label' without a unique config directory in $registry" >&2
    return 1
  fi
  printf '%s\n' "$directory"
}

# fm_worker_account_select <harness> <config-dir> <model> <executable> [<raw-command>] [<secondmate-id>] [<account>] [<backend>]
# The whole launch-time decision. Prints nothing for an unpinned runner, so
# the caller keeps today's launch unchanged. A Codex launch that is not a raw
# command also passes the model check, whose store depends on <backend>. For a pinned or routed one, or a Claude
# ship or scout launching on a declared config/claude-accounts entry named by
# <account>, prints "declared<TAB>root<TAB>provider", where provider is the
# Pi launch model's own (empty for Claude), after the model guard and the
# sign-in check pass. On refusal prints one error and returns 1.
# bin/fm-spawn.sh runs it before any endpoint exists, and bin/fm-control.sh
# before a relaunch stops the live agent.
fm_worker_account_select() {
  local harness=$1 config=$2 model=$3 executable=$4 raw=${5:-} mate=${6:-} account=${7:-} backend=${8:-}
  local selection declared root providers word provider='' selected_config setting listed count inherited environment
  fm_worker_account_request_valid "$account" || return 1
  if [ -n "$account" ] && [ "$harness" != claude ]; then
    echo "error: --account names one of config/claude-accounts and applies to Claude workers only, not $harness" >&2
    return 1
  fi
  if [ -n "$account" ] && [ -n "$mate" ]; then
    echo "error: --account applies to ships and scouts; secondmate $mate launches on its own config/secondmate-accounts/$mate/claude-account pin" >&2
    return 1
  fi
  listed=$(fm_worker_account_list "$harness" "$config") || return 1
  if [ -z "$listed" ] && [ -n "$account" ]; then
    echo "error: --account '$account' needs config/claude-accounts, which this home does not declare" >&2
    return 1
  fi
  if [ -n "$listed" ] && { [ -e "$config/claude-account" ] || [ -L "$config/claude-account" ]; }; then
    echo "error: config/claude-accounts and config/claude-account are both present; keep the account list or the single pin, not both" >&2
    return 1
  fi
  selected_config=$(fm_worker_account_config "$harness" "$config" "$mate") || return 1
  setting="config/$(fm_worker_account_file "$harness")"
  [ "$selected_config" = "$config" ] || setting="$selected_config/$(fm_worker_account_file "$harness")"
  if [ -n "$listed" ] && [ -n "$mate" ] && [ "$selected_config" = "$config" ]; then
    echo "error: config/claude-accounts chooses accounts for ships and scouts only; secondmate $mate needs its own pin in config/secondmate-accounts/$mate/claude-account" >&2
    return 1
  elif [ -n "$listed" ] && [ -z "$mate" ]; then
    setting=config/claude-accounts
    if [ -z "$account" ]; then
      count=$(printf '%s\n' "$listed" | wc -l | tr -d ' ')
      echo "error: config/claude-accounts declares $count Claude accounts, so a Claude ship or scout launch must name one with --account; bin/fm-claude-account-quota.sh measures each, and Firstmate never picks a default" >&2
      return 1
    fi
    declared=
    while IFS= read -r word; do
      [ "$word" != "$account" ] || { declared=$account; break; }
    done <<< "$listed"
    [ -n "$declared" ] || {
      echo "error: account '$account' is not declared in config/claude-accounts; name a declared entry with --account" >&2
      return 1
    }
    declared=$account
    root=$account
    [ "$declared" != ordinary ] || root=
    if [ -n "$root" ] && { [ ! -d "$root" ] || [ ! -r "$root" ] || [ ! -x "$root" ]; }; then
      # shellcheck disable=SC2088  # Literal text for the refusal.
      echo "error: $setting must name readable, searchable existing directories (ordinary means ~/.claude with CLAUDE_CONFIG_DIR unset): $root" >&2
      return 1
    fi
    providers=
  elif [ "$harness" = claude ] && [ -z "$mate" ] && [ -z "$raw" ] && [[ "$model" =~ ^(claude-)?fable($|-|\[) ]]; then
    setting="crew account route for $model"
    declared=$(fm_worker_fable_account "$model") || return 1
    root=$declared
    [ "$root" != ordinary ] || root=
    if [ -n "$root" ] && { [ ! -d "$root" ] || [ ! -r "$root" ] || [ ! -x "$root" ]; }; then
      echo "error: $setting names an inaccessible Claude config directory: $root" >&2
      return 1
    fi
    providers=
  else
    selection=$(fm_worker_account_resolve "$harness" "$selected_config" "$setting") || return 1
    if [ -z "$selection" ]; then
      if [ "$selected_config" != "$config" ]; then
        echo "error: secondmate account pin disappeared during selection: $setting" >&2
        return 1
      fi
      [ "$harness" = codex ] && [ -z "$raw" ] || return 0
      root=''
      word=''
      if environment=$(fm_worker_account_codex_pane_env "$backend" "$config"); then
        while IFS= read -r inherited; do
          case "$inherited" in
          CODEX_HOME=*) root=${inherited#CODEX_HOME=} ;;
          ?*=?*) word=${inherited%%=*} ;;
          esac
        done <<< "$environment"
        [ -z "$word" ] || word="the worker's environment sets $word, which outranks the login in ${root:-${HOME:-}/.codex}"
      else
        word="Firstmate cannot read the environment an unpinned worker inherits on backend=$backend; config/codex-account would name its account"
      fi
      fm_worker_account_codex_model_check "$model" "$root" "$executable" "$backend" "$word"
      return
    fi
    declared=${selection%%$'\t'*}
    root=${selection#*$'\t'}
    providers=${root#*$'\t'}
    root=${root%%$'\t'*}
  fi
  if [ "$harness" = claude ] || [ "$harness" = codex ]; then
    local guarded="CLAUDE_CONFIG_DIR $FM_WORKER_ACCOUNT_CLAUDE_SHED" runner=Claude
    [ "$harness" = claude ] || { guarded="CODEX_HOME $FM_WORKER_ACCOUNT_CODEX_SHED"; runner=Codex; }
    for word in $raw; do
      case "$word" in
      [A-Za-z_]*=*)
        case " $guarded " in
        *" ${word%%=*} "*)
          echo "error: $setting pins $runner workers, but the raw launch command sets ${word%%=*}, which would override the pinned account; remove ${word%%=*} from the raw command, or change or remove $setting" >&2
          return 1
          ;;
        esac
        ;;
      *) break ;;
      esac
    done
  else
    if [ -n "$raw" ]; then
      echo "error: $setting pins Pi workers, and a raw Pi launch command runs verbatim, so it cannot carry the pinned --provider; launch with --harness $harness and --model <provider>/<id> instead" >&2
      return 1
    fi
    provider=$(fm_worker_account_pi_provider "$model") || {
      echo "error: $setting pins Pi workers to providers ($providers), so a Pi launch needs --model <provider>/<id> naming one of them; '${model:-none}' names no provider, and Firstmate does not guess one" >&2
      return 1
    }
    case " $providers " in
    *" $provider "*) ;;
    *)
      echo "error: $setting pins Pi workers to providers ($providers), but --model '$model' names provider '$provider'" >&2
      return 1
      ;;
    esac
  fi
  fm_worker_account_check "$harness" "$declared" "$root" "$executable" "$provider" "$setting" || return 1
  if [ "$harness" = codex ] && [ -z "$raw" ]; then
    fm_worker_account_codex_model_check "$model" "$root" "$executable" "$backend" || return 1
  fi
  printf '%s\t%s\t%s\n' "$declared" "$root" "$provider"
}

# fm_worker_account_shed <claude|codex>
# Prints the `env` launch prefix that unsets the environment credentials the
# runner ranks above a pinned root's stored login. The caller appends the root
# assignment, or -u CLAUDE_CONFIG_DIR / -u CODEX_HOME for the ordinary account.
fm_worker_account_shed() {
  local var prefix=env list=$FM_WORKER_ACCOUNT_CLAUDE_SHED
  [ "$1" != codex ] || list=$FM_WORKER_ACCOUNT_CODEX_SHED
  for var in $list; do
    prefix="$prefix -u $var"
  done
  printf '%s\n' "$prefix"
}

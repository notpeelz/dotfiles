#!/usr/bin/env bash
# Create a sandbox and run pi in it, or resume an existing sandbox.
#
# Usage:
#   pi                          new sandbox with a generated name
#   pi <name>                   new sandbox named <name>
#   pi --resume <name>          run pi in an existing sandbox
#   pi [opts] [name] [pi args]  anything after the first flag goes to pi
#   pi -- ARGS...               run pi with ARGS in a new sandbox
#
# Script options (must come before pi arguments):
#   --resume <name>    Reopen an existing sandbox instead of creating one.
#   --image <image>    Workload image (default: localhost/pi:latest).
#   --policy <path>    Sandbox policy (default: ./policy.yaml).
#   --provider <name>  Provider to attach; repeatable. Replaces the defaults
#                      (litellm, searxng-mcp) on first use.
#   --cpu <value>      CPU limit passed to sandbox create.
#   --memory <value>   Memory limit passed to sandbox create.
#   --gpu [count]      Request GPUs.
#   --env <KEY=VALUE>  Non-secret sandbox env var; repeatable.
#   --no-mount         Do not mount the current directory.
#   --no-sandbox       Run the host pi instead of a sandbox.
#   -h, --help         Show this help.
#
# The current directory is mounted read-write at /workspace/repo by default;
# pi runs there. Filesystems that rootless Podman cannot bind-mount (FUSE,
# sshfs, NFS, CIFS, 9p) abort. Pass --no-mount to use the image's /workspace,
# or --mount to force the bind attempt.
#
# pi's footer and terminal title show the host directory pi was started in, not
# /workspace/repo, by passing PI_DISPLAY_CWD into the sandbox. `pi --name <name>`
# replaces that label; the flag is still forwarded to pi, so it also names the
# session.
#
# Environment:
#   PI_IMAGE      default workload image
#   PI_PROVIDERS  space-separated default providers
set -euo pipefail

ctx=$(cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd)
image=${PI_IMAGE:-localhost/pi:latest}
policy=$ctx/policy.yaml
mount_src=$(pwd -P)
mount=auto
fstype=
read -r -a providers <<<"${PI_PROVIDERS:-litellm searxng-mcp}"
providers_set=0

resume=
name=
declare -a pi_args=()
declare -a create_args=()

usage() {
  awk 'NR > 1 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"
}

die() {
  echo "pi: $*" >&2
  exit 1
}

# Render a host path the way pi renders its cwd: under ~ when it is in the
# host home. The sandbox home is /home/sandbox, so pi cannot do this itself.
shorten_home() {
  local path=$1 home
  [[ -n ${HOME-} ]] || {
    printf '%s\n' "$path"
    return
  }
  home=$(cd -- "$HOME" 2>/dev/null && pwd -P) || home=$HOME
  case $path in
    "$home") printf '~\n' ;;
    "$home"/*) printf '~/%s\n' "${path#"$home"/}" ;;
    *) printf '%s\n' "$path" ;;
  esac
}

# Split argv into the leading run of script options (parsed by GNU getopt)
# and the tail: the optional sandbox name plus pi arguments, or an explicit
# command after --.
args=("$@")
n=${#args[@]}
i=0
forward=0
no_sandbox=0
declare -a opt_argv=()
while ((i < n)); do
  a=${args[i]}
  case $a in
    --no-sandbox)
      no_sandbox=1
      i=$((i + 1))
      if [[ ${args[i]-} == -- ]]; then
        forward=1
        i=$((i + 1))
      fi
      break
      ;;
    -h | --help | --no-mount | --mount)
      opt_argv+=("$a")
      i=$((i + 1))
      ;;
    --resume | --image | --policy | --provider | --cpu | --memory | --env)
      opt_argv+=("$a")
      if ((i + 1 < n)); then
        opt_argv+=("${args[i + 1]}")
        i=$((i + 2))
      else
        i=$((i + 1))
      fi
      ;;
    --gpu)
      if [[ ${args[i + 1]-} =~ ^[0-9]+$ ]]; then
        opt_argv+=("--gpu=${args[i + 1]}")
        i=$((i + 2))
      else
        opt_argv+=("--gpu=default")
        i=$((i + 1))
      fi
      ;;
    --resume=* | --image=* | --policy=* | --provider=* | --cpu=* | --memory=* | --gpu=* | --env=*)
      opt_argv+=("$a")
      i=$((i + 1))
      ;;
    --)
      forward=1
      i=$((i + 1))
      break
      ;;
    *)
      # First positional or unrecognized flag: the rest belongs to pi.
      break
      ;;
  esac
done
tail=()
if ((i < n)); then
  tail=("${args[@]:i}")
fi

parsed=$(POSIXLY_CORRECT=1 getopt \
  --options h \
  --longoptions help,resume:,image:,policy:,provider:,cpu:,memory:,gpu:,env:,no-mount,mount \
  -- "${opt_argv[@]}") || exit 1
eval set -- "$parsed"

while (($#)); do
  case $1 in
    -h | --help)
      usage
      exit 0
      ;;
    --resume)
      resume=$2
      shift 2
      ;;
    --image)
      image=$2
      shift 2
      ;;
    --policy)
      policy=$2
      shift 2
      ;;
    --provider)
      ((providers_set)) || providers=()
      providers_set=1
      providers+=("$2")
      shift 2
      ;;
    --cpu | --memory)
      create_args+=("$1" "$2")
      shift 2
      ;;
    --gpu)
      if [[ $2 == default ]]; then
        create_args+=(--gpu)
      else
        create_args+=(--gpu "$2")
      fi
      shift 2
      ;;
    --env)
      create_args+=(--env "$2")
      shift 2
      ;;
    --no-mount)
      mount=no
      shift
      ;;
    --mount)
      mount=yes
      shift
      ;;
    --)
      shift
      break
      ;;
    *)
      die "unexpected argument: $1"
      ;;
  esac
done

if ((no_sandbox)); then
  if ((!forward)) && ((${#tail[@]})); then
    die "--no-sandbox takes no arguments; use -- to pass them"
  fi
  [[ -x /usr/bin/pi ]] || die "no host pi at /usr/bin/pi"
  exec /usr/bin/pi "${tail[@]}"
elif ((forward)); then
  pi_args=("${tail[@]}")
elif ((${#tail[@]})); then
  if [[ ${tail[0]} != -* ]]; then
    name=${tail[0]}
    pi_args=("${tail[@]:1}")
  else
    pi_args=("${tail[@]}")
  fi
fi

# `pi --name <name>` overrides the displayed directory. Scan the forwarded pi
# arguments so the flag keeps its normal meaning for pi itself.
display_name=
for ((idx = 0; idx < ${#pi_args[@]}; idx++)); do
  case ${pi_args[idx]} in
    --name)
      display_name=${pi_args[idx + 1]-}
      break
      ;;
    --name=*)
      display_name=${pi_args[idx]#--name=}
      break
      ;;
    -n)
      display_name=${pi_args[idx + 1]-}
      break
      ;;
    -n?*)
      display_name=${pi_args[idx]#-n}
      break
      ;;
  esac
done

phase() {
  openshell sandbox get "$1" -o json 2>/dev/null |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["phase"])' 2>/dev/null || true
}

create_sandbox() {
  local json
  local args=(
    --from "$image"
    --policy "$policy"
    --detach
    -o json
  )
  [[ -n $name ]] && args+=(--name "$name")
  args+=(--annotation "pi.workdir=$workdir")
  if [[ $mount == yes ]]; then
    local driver_json
    args+=(--annotation "pi.host-cwd=$mount_src")
    driver_json=$(python3 -c 'import json, sys; print(json.dumps({"podman": {"mounts": [{"type": "bind", "source": sys.argv[1], "target": "/workspace/repo", "read_only": False}]}}))' "$mount_src")
    args+=(--driver-config-json "$driver_json")
  fi
  for p in "${providers[@]}"; do
    args+=(--provider "$p")
  done
  args+=("${create_args[@]}")
  args+=(-- sh -c 'sleep infinity')
  json=$(openshell sandbox create "${args[@]}") || return 1
  local created
  if ! created=$(python3 -c 'import json, sys; print(json.load(sys.stdin)["name"])' <<<"$json" 2>/dev/null); then
    echo "pi: sandbox create returned no sandbox record" >&2
    return 1
  fi
  printf '%s\n' "$created"
}

wait_ready() {
  local sandbox=$1 deadline=${2:-300} start=$SECONDS p
  while :; do
    p=$(phase "$sandbox")
    case "$p" in
      Ready) return 0 ;;
      Error | Failed | Stopped)
        die "sandbox $sandbox is $p"
        ;;
    esac
    if ((SECONDS - start > deadline)); then
      die "timed out waiting for sandbox $sandbox (phase: ${p:-unknown})"
    fi
    sleep 1
  done
}

if [[ $mount_src == / ]]; then
  echo "pi: cannot mount /; use --no-mount" >&2
  exit 1
fi

if [[ $mount == auto ]]; then
  fstype=$(findmnt -T "$mount_src" -n -o FSTYPE 2>/dev/null || true)
  case $fstype in
    fuse* | nfs* | cifs | 9p)
      die "cannot bind-mount $fstype; use --no-mount"
      ;;
    *)
      mount=yes
      ;;
  esac
fi

case $mount in
  yes) workdir=/workspace/repo ;;
  *) workdir=/workspace ;;
  esac

if [[ -n $resume ]]; then
  sandbox=$resume
  p=$(phase "$sandbox")
  case "$p" in
    "") die "sandbox '$sandbox' not found; create it with: pi $sandbox" ;;
    Ready) ;;
    Stopped) openshell sandbox start "$sandbox" && wait_ready "$sandbox" ;;
    *)
      die "sandbox '$sandbox' is $p; delete it with 'openshell sandbox delete $sandbox'"
      ;;
  esac
  info=$(openshell sandbox get "$sandbox" -o json 2>/dev/null |
    python3 -c 'import json, sys; a = json.load(sys.stdin).get("annotations", {}); print(a.get("pi.workdir", "") + "\t" + a.get("pi.host-cwd", ""))' 2>/dev/null || true)
  workdir=${info%%$'\t'*}
  host_cwd=${info#*$'\t'}
  if [[ -z $workdir ]]; then
    if openshell sandbox exec "$sandbox" -- test -d /workspace/repo >/dev/null 2>&1; then
      workdir=/workspace/repo
    else
      workdir=/workspace
    fi
  fi
  if [[ -z $host_cwd ]]; then
    # Sandboxes created before pi.host-cwd existed: fall back to this directory
    # only when the sandbox actually mounts one.
    if [[ $workdir == /workspace/repo ]]; then
      host_cwd=$mount_src
    else
      host_cwd=$workdir
    fi
  fi
else
  if [[ -n $name ]]; then
    p=$(phase "$name")
    [[ -z $p ]] || die "sandbox '$name' already exists; use: pi --resume $name"
  fi
  if ! sandbox=$(create_sandbox); then
    die "sandbox creation failed"
  fi
  wait_ready "$sandbox"
  case $mount in
    yes)
      echo "mounted $mount_src at /workspace/repo" >&2
      ;;
  esac
  echo "sandbox $sandbox created; resume with: pi --resume $sandbox" >&2
  case $mount in
    yes) host_cwd=$mount_src ;;
    *) host_cwd=$workdir ;;
  esac
fi

if [[ -n $display_name ]]; then
  display_cwd=$display_name
else
  display_cwd=$(shorten_home "$host_cwd")
fi

# Keep the host TERM: pi's capability detection and supports-color/chalk's color
# level both key off it, so the sandbox must not run with TERM=dumb (no color)
# or a remapped TERM (wrong background assumptions).
#
# The workload image has no xterm-kitty terminfo entry, so ncurses programs run
# inside the sandbox (vim, less, tmux, htop) abort with "unknown terminal type".
# Push kitty's compiled entry into the sandbox user terminfo dir once per launch.
if [[ ${TERM-} == xterm-kitty ]]; then
  for kitty_terminfo in "${KITTY_INSTALLATION_DIR-}/terminfo/x/xterm-kitty" \
      /usr/share/terminfo/x/xterm-kitty /lib/terminfo/x/xterm-kitty; do
    if [[ -f $kitty_terminfo ]]; then
      openshell sandbox exec "$sandbox" -- sh -c \
        "mkdir -p \$HOME/.terminfo/x && printf %s '$(base64 -w0 "$kitty_terminfo")' | base64 -d > \$HOME/.terminfo/x/xterm-kitty" \
        >/dev/null 2>&1 || true
      break
    fi
  done
fi

terminal_env=("TERM=${TERM-}")
for var in COLORTERM TERM_PROGRAM TERM_PROGRAM_VERSION \
    KITTY_WINDOW_ID KITTY_PID KITTY_LISTEN_ON GHOSTTY_RESOURCES_DIR \
    WEZTERM_PANE WEZTERM_EXECUTABLE WARP_SESSION_ID ITERM_SESSION_ID \
    WT_SESSION ALACRITTY_WINDOW_ID ORCA_IMAGE_PROTOCOL \
    PI_IMAGE_PROTOCOL PI_TRUE_COLOR PI_HYPERLINKS; do
  if [[ -n ${!var-} ]]; then
    terminal_env+=("$var=${!var}")
  fi
done
cmd=(env "${terminal_env[@]}" "PI_DISPLAY_CWD=$display_cwd" pi "${pi_args[@]}")

exec openshell sandbox exec --workdir "$workdir" "$sandbox" -- "${cmd[@]}"

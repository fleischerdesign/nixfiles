# user/philipp/capped-run.nix
# Home Manager helper for bounded, background-safe heavy builds and tests.
{ pkgs, ... }:
let
  cappedRun = pkgs.writeShellApplication {
    name = "capped-run";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.systemd
    ];
    text = ''
      usage() {
        cat <<'EOF'
      Usage: capped-run [--mem SIZE] [--jobs N] [--log PATH] [--swap] [--quiet] -- COMMAND [ARGS...]

      Run COMMAND in a memory-capped transient systemd user unit and wait for it.

      Options:
        --mem SIZE   MemoryMax for the unit (default: 10G)
        --jobs N     Set CARGO_BUILD_JOBS and RUST_TEST_THREADS (default: 2)
        --log PATH   Combined output log
                     (default: ''${TMPDIR:-/tmp}/opencode/capped-run-<unique>.log)
        --swap       Allow swap for the unit (default: MemorySwapMax=0)
        --quiet      Do not print the tail of the log
        -h, --help   Show this help
      EOF
      }

      die() {
        echo "capped-run: $*" >&2
        exit 2
      }

      mem="10G"
      jobs="2"
      log=""
      allow_swap=0
      show_tail=1

      while [ "$#" -gt 0 ]; do
        case "$1" in
          --mem)
            [ "$#" -ge 2 ] || die "--mem requires a value"
            mem="$2"
            shift 2
            ;;
          --mem=*)
            mem="''${1#*=}"
            shift
            ;;
          --jobs)
            [ "$#" -ge 2 ] || die "--jobs requires a value"
            jobs="$2"
            shift 2
            ;;
          --jobs=*)
            jobs="''${1#*=}"
            shift
            ;;
          --log)
            [ "$#" -ge 2 ] || die "--log requires a path"
            log="$2"
            shift 2
            ;;
          --log=*)
            log="''${1#*=}"
            shift
            ;;
          --swap)
            allow_swap=1
            shift
            ;;
          --quiet)
            show_tail=0
            shift
            ;;
          -h | --help)
            usage
            exit 0
            ;;
          --)
            shift
            break
            ;;
          -*)
            die "unknown option: $1"
            ;;
          *)
            break
            ;;
        esac
      done

      [ "$#" -gt 0 ] || die "no command given (see --help)"
      [ -n "$mem" ] || die "--mem must not be empty"
      [[ "$jobs" =~ ^[1-9][0-9]*$ ]] || die "--jobs must be a positive integer"
      [ -n "''${HOME:-}" ] || die "HOME is not set"

      uid="$(id -u)"
      export XDG_RUNTIME_DIR="''${XDG_RUNTIME_DIR:-/run/user/$uid}"
      export DBUS_SESSION_BUS_ADDRESS="''${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"
      if ! systemctl --user show-environment >/dev/null 2>&1; then
        echo "capped-run: systemd user manager unavailable for uid $uid (XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR, DBUS_SESSION_BUS_ADDRESS=$DBUS_SESSION_BUS_ADDRESS)" >&2
        exit 1
      fi

      unit="capped-run-$(date +%Y%m%d%H%M%S)-$$-$RANDOM"
      if [ -z "$log" ]; then
        log="''${TMPDIR:-/tmp}/opencode/$unit.log"
      else
        case "$log" in
          /*) ;;
          *) log="$PWD/$log" ;;
        esac
      fi

      umask 077
      mkdir -p -- "$(dirname -- "$log")"
      : >"$log"

      caller_path="''${PATH:-/run/current-system/sw/bin}"
      malloc_arena_max="''${MALLOC_ARENA_MAX:-4}"
      env_args=(
        --setenv="HOME=$HOME"
        --setenv="PATH=$caller_path"
        --setenv="CARGO_BUILD_JOBS=$jobs"
        --setenv="RUST_TEST_THREADS=$jobs"
        --setenv="MALLOC_ARENA_MAX=$malloc_arena_max"
      )
      for name in TMPDIR LANG LC_ALL NIX_PATH NIX_CONFIG; do
        if [ -n "''${!name:-}" ]; then
          env_args+=(--setenv="$name=''${!name}")
        fi
      done

      run_args=(
        --user
        --quiet
        --unit="$unit"
        --collect
        --wait
        --working-directory="$PWD"
        --property="MemoryMax=$mem"
        --property="StandardOutput=append:$log"
        --property="StandardError=append:$log"
      )
      if [ "$allow_swap" -eq 0 ]; then
        run_args+=(--property="MemorySwapMax=0")
      fi
      run_args+=("''${env_args[@]}" -- "$@")

      start=$SECONDS
      rc=0
      systemd-run "''${run_args[@]}" || rc=$?
      elapsed=$((SECONDS - start))

      printf 'capped-run: exit %d (%ss, mem=%s, jobs=%s, unit=%s)\nlog: %s\n' \
        "$rc" "$elapsed" "$mem" "$jobs" "$unit" "$log"
      if [ "$show_tail" -eq 1 ] && [ -s "$log" ]; then
        echo "--- last 20 lines ---"
        tail -n 20 -- "$log"
      fi
      exit "$rc"
    '';
  };
in
{
  home.packages = [ cappedRun ];
}

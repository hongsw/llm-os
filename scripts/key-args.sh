# key-args.sh, sourced by run.sh, run-riscv64.sh and run-tyn.sh:
#
#   KEY_ARGS=$(key_args "$@")
#
# Who may use the guest's network API, as kernel command-line words:
#   API_KEY=...  llmos.api_key=...: this key
#   NO_KEY=1     llmos.api_key_auto=0: open to everyone who reaches the port
#   neither      nothing: the machine keeps the key on its data disk, or makes
#                one (docs/first-boot-key.ko.md). These VMs have no screen to
#                show it on, so say where it is.
# Nothing is added when the caller's own words already name llmos.api_key*.
key_args() {
  if [ -n "${API_KEY:-}" ] && [ -n "${NO_KEY:-}" ]; then
    echo "API_KEY and NO_KEY=1 contradict each other: give one" >&2; return 2
  fi
  case " $* " in *" llmos.api_key="*|*" llmos.api_key_auto="*|*" llmos.api_key_file="*) return 0 ;; esac
  if [ -n "${API_KEY:-}" ]; then
    case "$API_KEY" in *[[:space:]]*) echo "API_KEY must not have spaces in it" >&2; return 2 ;; esac
    echo "llmos.api_key=$API_KEY"
  elif [ -n "${NO_KEY:-}" ]; then
    echo "NO_KEY=1: the API has no key; whoever reaches the port can use it" >&2
    echo "llmos.api_key_auto=0"
  else
    echo "No API_KEY= given: /v1/* asks for the key the machine keeps in llmos/api_key on its data disk" \
      "(without a disk it is lost). Give one with API_KEY=..., or open the API with NO_KEY=1." >&2
  fi
}

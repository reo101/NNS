set -eu
# Client-side replacement for `am` inside the NNS launcher namespace.
#
# The launcher maps only the consumer uid, so the Android shell command
# cannot reach the zygote socket from an application uid. Forward the
# request to the root helper instead. Arguments travel as base64 fields
# to keep one field per line.
socket=${OKC_BROADCAST_SOCKET:?OKC_BROADCAST_SOCKET is not set}
socat=${OKC_SOCAT:-socat}
base64=${OKC_BASE64:-base64}
fail() { printf 'okc-am: %s\n' "$*" >&2; exit 1; }

[ "${1:-}" = broadcast ] || fail "unsupported command ${1:-}"
shift

receiver=
arguments=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --user)
      [ "$#" -ge 2 ] || fail 'missing value for --user'
      shift 2
      ;;
    -n)
      [ "$#" -ge 2 ] || fail 'missing value for -n'
      receiver=$2
      shift 2
      ;;
    *)
      arguments+=("$1")
      shift
      ;;
  esac
done

case "$receiver" in
  org.ddosolitary.okcagent/.GpgProxyReceiver) kind=gpg ;;
  org.ddosolitary.okcagent/.SshProxyReceiver) kind=ssh ;;
  *) fail "rejected receiver ${receiver:-none}" ;;
esac

payload=$kind
for argument in "${arguments[@]}"; do
  payload+=" $(printf '%s' "$argument" | "$base64" -w0)"
done

# Android can take longer than socat's default 0.5-second EOF drain.
response=$(printf '%s\n' "$payload" | "$socat" -t 10 - "UNIX-CONNECT:$socket") \
  || fail 'could not reach the broadcast helper'

case "$response" in
  *"Broadcast completed"*) ;;
  *) fail "${response:-no response from the broadcast helper}" ;;
esac

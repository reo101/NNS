set -eu
# Root-side broadcast helper for OpenKeychain clients.
#
# Reads one line of base64 fields from the caller, builds the intent
# itself, and rejects anything outside the accepted receivers and flags.
# The caller cannot choose the receiver component, the user, or an action
# other than the two OpenKeychain proxy receivers.
am=${OKC_AM:-/system/bin/am}
base64=${OKC_BASE64:-base64}
fail() { printf 'okc-broadcast: %s\n' "$*" >&2; exit 1; }
decode() { printf '%s' "$1" | "$base64" -d; }

read -r payload || :
set -- $payload

kind=${1:-}
if [ "$#" -ge 1 ]; then shift; fi

case "$kind" in
  gpg) target=org.ddosolitary.okcagent/.GpgProxyReceiver ;;
  ssh) target=org.ddosolitary.okcagent/.SshProxyReceiver ;;
  *) fail "unsupported receiver ${kind:-none}" ;;
esac

command=(broadcast --user 0 -n "$target")
while [ "$#" -gt 0 ]; do
  flag=$(decode "$1")
  shift
  case "$flag" in
    --ei|--esa|--es)
      [ "$#" -ge 2 ] || fail "missing value for $flag"
      command+=("$flag" "$(decode "$1")" "$(decode "$2")")
      shift 2
      ;;
    -a)
      [ "$#" -ge 1 ] || fail 'missing value for -a'
      command+=("-a" "$(decode "$1")")
      shift
      ;;
    *) fail "rejected argument $flag" ;;
  esac
done

exec "$am" "${command[@]}"

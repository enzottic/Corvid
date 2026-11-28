#!/bin/bash
# Prepares the data directory, then runs the server as the unprivileged `corvid` user.
set -euo pipefail

DATA_DIR="${CORVID_DATA_DIR:-/data}"
TOKEN_FILE="$DATA_DIR/server-token"

mkdir -p "$DATA_DIR"
# Bind mounts arrive owned by whoever created them on the host.
chown -R corvid:corvid "$DATA_DIR" /home/corvid

# Same token file the Mac install uses, so data copied over keeps working with the app as it's set up.
if [[ -z "${CORVID_TOKEN:-}" ]]; then
  if [[ ! -s "$TOKEN_FILE" ]]; then
    (umask 077; head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$TOKEN_FILE")
    chown corvid:corvid "$TOKEN_FILE"
    echo "Generated a new server token in $TOKEN_FILE."
  fi
  CORVID_TOKEN="$(tr -d '[:space:]' < "$TOKEN_FILE")"
  export CORVID_TOKEN
fi

export HOME=/home/corvid
exec setpriv --reuid=corvid --regid=corvid --init-groups /usr/local/bin/corvid-server "$@"

#!/bin/sh
# Snapshot an Instance volume -> export QCOW2 to a bucket
# -> delete the snapshot -> retain the N most recent exports.
set -eu

: "${SCW_ACCESS_KEY:?required}"
: "${SCW_SECRET_KEY:?required}"
: "${VOLUME_ID:?required}"
: "${BUCKET:?required}"
# Read natively by scw. Required since the CLI moved Instance snapshots to API v2 (2.66).
: "${SCW_DEFAULT_PROJECT_ID:?required}"

ZONE="${ZONE:-${SCW_DEFAULT_ZONE:-fr-par-1}}"
REGION="${REGION:-${ZONE%-*}}"
RETENTION="${RETENTION:-3}"
PREFIX="${PREFIX:-snapshots}"
EXPORT_TIMEOUT="${EXPORT_TIMEOUT:-7200}"

log() { printf '%s  %s\n' "$(date -u +%H:%M:%S)" "$*"; }
die() { log "ERROR $*" >&2; exit 1; }

# 0 would delete every export on each run, including the one just created.
case "$RETENTION" in ''|*[!0-9]*|0*) die "RETENTION must be an integer >= 1 (got '$RETENTION')" ;; esac
case "$EXPORT_TIMEOUT" in ''|*[!0-9]*) die "EXPORT_TIMEOUT must be a number of seconds (got '$EXPORT_TIMEOUT')" ;; esac

# rclone: "scw" remote defined solely via environment variables
export RCLONE_CONFIG="/tmp/rclone.conf"; : > "$RCLONE_CONFIG"
export RCLONE_CONFIG_SCW_TYPE="s3"
export RCLONE_CONFIG_SCW_PROVIDER="Scaleway"
export RCLONE_CONFIG_SCW_ACCESS_KEY_ID="$SCW_ACCESS_KEY"
export RCLONE_CONFIG_SCW_SECRET_ACCESS_KEY="$SCW_SECRET_KEY"
export RCLONE_CONFIG_SCW_REGION="$REGION"
export RCLONE_CONFIG_SCW_ENDPOINT="${S3_ENDPOINT:-https://s3.$REGION.scw.cloud}"

# Folder = name of the instance the volume is attached to, otherwise its UUID.
# Lookup errors are fatal: silently switching folders would split retention.
if [ -z "${LABEL:-}" ]; then
  VOLUME_JSON="$(scw instance volume get "$VOLUME_ID" zone="$ZONE" -o json)" || die "unable to read volume $VOLUME_ID"
  SERVER_ID="$(echo "$VOLUME_JSON" | jq -r '.server_id // empty')"
  if [ -n "$SERVER_ID" ]; then
    LABEL="$(scw instance server get "$SERVER_ID" zone="$ZONE" -o json | jq -r '.name // .server.name // empty')" || LABEL=""
    [ -n "$LABEL" ] || die "unable to read the name of instance $SERVER_ID"
  fi
fi
LABEL="$(echo "${LABEL:-$VOLUME_ID}" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9._-' '-' | sed 's/-*$//')"

NAME="autosnap-$(date -u +%Y%m%d-%H%M%S)"
DIR="$PREFIX/$LABEL"
KEY="$DIR/$NAME.qcow2"

log "volume=$VOLUME_ID zone=$ZONE -> s3://$BUCKET/$KEY (retention=$RETENTION)"

# If the script stops (error, timeout) before the snapshot is deleted normally,
# avoid leaving it orphaned (otherwise it keeps being billed).
SNAP=""
cleanup() {
  if [ -n "$SNAP" ]; then
    log "cleanup: deleting snapshot $SNAP following an error"
    scw instance snapshot delete "$SNAP" zone="$ZONE" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

# Wait (max $3 seconds) for snapshot $1 to be 'available'. If $2 is set, also
# wait for that key to be non-empty in the bucket: the export is a multipart
# upload, only published at the end.
wait_stable() {
  end=$(( $(date +%s) + $3 ))
  fails=0
  size=""
  while :; do
    if raw="$(scw instance snapshot get "$1" zone="$ZONE" -o json 2>&1)" &&
       st="$(echo "$raw" | jq -re '.status' 2>/dev/null)"; then
      fails=0
    else
      fails=$((fails + 1))
      log "warning: cannot read snapshot status ($fails/5): $(echo "$raw" | tr '\n' ' ')"
      [ "$fails" -lt 5 ] || die "unable to query snapshot $1 status"
      st="unknown"
    fi
    case "$st" in
      error|invalid_data)
        log "snapshot detail: $(echo "$raw" | tr '\n' ' ')"
        die "snapshot $1 is '$st' (during export, common causes are: bucket with SSE-KMS encryption, size outside 1 GB-1 TB, missing IAM permission on the bucket)"
        ;;
      available)
        [ -n "$2" ] || return 0
        size="$(rclone lsf --format s "scw:$BUCKET/$2" 2>&1)" || die "bucket check failed: $(echo "$size" | tr '\n' ' ')"
        case "$size" in ''|*[!0-9]*|0) ;; *) EXPORT_SIZE="$size"; return 0 ;; esac
        ;;
    esac
    [ "$(date +%s)" -lt "$end" ] || die "timeout after ${3}s (status=$st${size:+, object size=$size})"
    sleep 15
  done
}

SNAP="$(scw instance snapshot create base-volume-id="$VOLUME_ID" name="$NAME" zone="$ZONE" -o json \
  | jq -r '.id // empty')" || SNAP=""
[ -n "$SNAP" ] || die "unable to create the snapshot"
log "snapshot $SNAP created"

wait_stable "$SNAP" "" 1800
scw instance snapshot export-to-object-storage "$SNAP" bucket="$BUCKET" object-key="$KEY" zone="$ZONE" >/dev/null \
  || die "export call failed"
log "export in progress..."

wait_stable "$SNAP" "$KEY" "$EXPORT_TIMEOUT"
log "export complete: s3://$BUCKET/$KEY ($EXPORT_SIZE bytes)"

scw instance snapshot delete "$SNAP" zone="$ZONE" >/dev/null
log "snapshot deleted"
SNAP=""

# Keep the N most recent non-empty exports. 0-byte ones are leftovers from a
# failed/interrupted run: never counted as a backup, always deleted.
LIST="$(rclone lsjson --files-only --include '*.qcow2' "scw:$BUCKET/$DIR")" || die "retention: listing failed"
STALE="$(echo "$LIST" | jq -r --argjson n "$RETENTION" \
  '(map(select(.Size > 0)) | sort_by(.ModTime) | reverse | .[$n:]) + map(select(.Size <= 0)) | .[].Path')" \
  || die "retention: failed to compute stale objects"

while IFS= read -r obj; do
  [ -n "$obj" ] || continue
  log "retention: deleting $DIR/$obj"
  rclone deletefile "scw:$BUCKET/$DIR/$obj" || die "retention: failed to delete $DIR/$obj"
done <<EOF
$STALE
EOF

log "done"

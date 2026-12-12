#!/usr/bin/env bash
# Invoke using a private libpq service that has only the carrier-scope grant.
set -euo pipefail
: "${PGSERVICE:?Select the reviewed private carrier-scope database service}"
: "${MP_REVIEWED_DATABASE:?Set the expected MushroomProcess database identity}"
case "${1:-}" in
  status) [[ $# -eq 1 ]] ;;
  arm) [[ $# -eq 5 ]] ;;
  drain) [[ $# -eq 3 ]] ;;
  *) echo 'Usage: shipping_carrier_scope.sh status | arm BOX ORDER EXPIRES_AT REVIEW_REFERENCE | drain BOX REASON' >&2
     exit 2 ;;
esac
action=$1
box=${2:-}
order=''
expiry=''
reason=''
case "$action" in
  arm) order=$3; expiry=$4; reason=$5 ;;
  drain) reason=$3 ;;
esac

psql -XAt -v ON_ERROR_STOP=1 -v expected="$MP_REVIEWED_DATABASE" -v action="$action" \
  -v box="$box" -v order="$order" -v expiry="$expiry" -v reason="$reason" <<'SQL'
SELECT current_database() = :'expected' AS correct_database \gset
\if :correct_database
SELECT public.mp_shipping_carrier_scope(jsonb_build_object(
    'action', :'action', 'id', nullif(:'box',''), 'order_id', nullif(:'order',''),
    'expires_at', nullif(:'expiry',''), 'reason', nullif(:'reason','')));
\else
\echo Database identity mismatch.
-- Force a nonzero psql exit without invoking the scope endpoint.
SELECT 1/0;
\endif
SQL

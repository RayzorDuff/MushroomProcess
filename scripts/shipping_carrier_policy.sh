#!/usr/bin/env bash
set -euo pipefail

# Administrative CLI for the permanent MushroomProcess USPS production shipping policy (migration 085).
# Uses MP_CARRIER_POLICY_DSN (or MP_CARRIER_SCOPE_DSN) with the restricted scope/policy admin role.
#
# Examples:
#   scripts/shipping_carrier_policy.sh status
#   scripts/shipping_carrier_policy.sh enable-ordinary --site danks.store --max-box-cents 5000 --max-daily-cents 25000 --reason "Release B permanent shipping enablement"
#   scripts/shipping_carrier_policy.sh update-limits --max-box-cents 7500 --max-daily-cents 35000 --reason "Reviewed holiday limits"
#   scripts/shipping_carrier_policy.sh pause --reason "Carrier maintenance"
#   scripts/shipping_carrier_policy.sh resume --reason "Maintenance complete"
#   scripts/shipping_carrier_policy.sh drain --reason "Emergency halt"

DSN="${MP_CARRIER_POLICY_DSN:-${MP_CARRIER_SCOPE_DSN:-}}"
if [[ -z "$DSN" ]]; then
  echo "Set MP_CARRIER_POLICY_DSN or MP_CARRIER_SCOPE_DSN" >&2
  exit 1
fi

CMD="${1:-}"
shift || true

SITE="danks.store"
MAX_BOX=""
MAX_DAILY=""
REASON=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --site) SITE="$2"; shift 2 ;;
    --max-box-cents) MAX_BOX="$2"; shift 2 ;;
    --max-daily-cents) MAX_DAILY="$2"; shift 2 ;;
    --reason) REASON="$2"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

PAYLOAD=$(python3 - "$CMD" "$SITE" "$MAX_BOX" "$MAX_DAILY" "$REASON" <<'PY'
import json, sys
cmd, site, max_box, max_daily, reason = sys.argv[1:6]
action_map = {
    'status': 'status',
    'enable-ordinary': 'enable_ordinary',
    'update-limits': 'update_limits',
    'pause': 'pause',
    'resume': 'resume',
    'drain': 'drain',
}
if cmd not in action_map:
    raise SystemExit(f'Unsupported command: {cmd}')
packet = {'action': action_map[cmd]}
if cmd == 'enable-ordinary':
    packet['site_key'] = site
if max_box:
    packet['max_box_postage_cents'] = int(max_box)
if max_daily:
    packet['max_daily_postage_cents'] = int(max_daily)
if reason:
    packet['reason'] = reason
print(json.dumps(packet))
PY
)

psql -X -v ON_ERROR_STOP=1 "$DSN" -v payload="$PAYLOAD" -Atc "SELECT public.mp_shipping_carrier_policy(:'payload'::jsonb);"

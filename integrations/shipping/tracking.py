"""USPS Tracking v3r2 / v3 normalization, timezone handling, and tracking poll runner.

Distinguishes label creation, pre-advice, scheduled pickup, actual USPS acceptance,
in-transit, out-for-delivery, delivery, delivery exceptions, and return-to-sender.
Never equates label purchase or scheduled pickup with actual carrier custody.
"""
from datetime import date, datetime, timedelta, timezone
import hashlib
import json
import re
from urllib.error import HTTPError
from urllib.parse import quote

USPS_TRACKING_URL_BASE = 'https://tools.usps.com/go/TrackConfirmAction?tLabels='

# USPS PTR event codes (Publication 199 / Tracking v3 & v3r2)
LABEL_CREATED_CODES = {'GX'}
PRE_ADVICE_CODES = {'MA', 'TM', '00'}
ACCEPTANCE_CODES = {'03', 'A1', 'AD', 'PA'}
IN_TRANSIT_CODES = {'07', '08', '10', '14', '15', '20', 'EF', 'NT', 'SF', 'IA', 'ID', 'IP', 'TA', 'TD'}
OUT_FOR_DELIVERY_CODES = {'OF'}
DELIVERED_CODES = {'01', 'DL'}
RETURN_TO_SENDER_CODES = {'09', 'RT', 'RS'}
EXCEPTION_CODES = {'02', '04', '05', '17', '21', '22', '23', '24', '25', '26', '27', '28', '29',
                   '31', '32', '51', '52', '53', '54', '55', '56', 'H0', 'H1'}

CUSTODY_STATUSES = frozenset({'carrier_accepted', 'in_transit', 'out_for_delivery', 'delivered'})


def tracking_url(tracking_number, carrier='USPS'):
    number = (tracking_number or '').strip()
    if not number:
        return None
    name = (carrier or 'USPS').strip().upper()
    if name == 'USPS':
        return USPS_TRACKING_URL_BASE + quote(number, safe='')
    if name == 'UPS':
        return 'https://www.ups.com/track?tracknum=' + quote(number, safe='')
    if name == 'FEDEX':
        return 'https://www.fedex.com/fedextrack/?trknbr=' + quote(number, safe='')
    return None


def _parse_gmt_offset(offset_text):
    if not offset_text or not isinstance(offset_text, str):
        return None, None
    cleaned = offset_text.strip().upper()
    if cleaned in ('Z', 'UTC', 'GMT', '+00:00', '-00:00', '00:00'):
        return timezone.utc, '+00:00'
    match = re.fullmatch(r'([+-]?)(\d{1,2}):?(\d{2})', cleaned)
    if not match:
        return None, None
    sign = -1 if match.group(1) == '-' else 1
    hours = int(match.group(2))
    minutes = int(match.group(3))
    if hours > 14 or minutes >= 60:
        return None, None
    tz = timezone(timedelta(minutes=sign * (hours * 60 + minutes)))
    normalized = f'{"-" if sign < 0 else "+"}{hours:02d}:{minutes:02d}'
    return tz, normalized


def parse_event_time(event):
    """Return (occurred_at_iso, occurred_date_iso, precision, event_timezone).

    Preserves exact timezone offsets and never invents a fake time for date-only scans.
    """
    raw_ts = event.get('eventTimestamp') or event.get('timestamp')
    gmt_ts = event.get('GMTTimestamp') or event.get('gmtTimestamp')
    raw_offset = event.get('GMTOffset') or event.get('gmtOffset') or event.get('eventTimezone')
    raw_date = event.get('eventDate')

    parsed_tz, tz_label = _parse_gmt_offset(raw_offset)

    if isinstance(raw_ts, str) and raw_ts.strip():
        text = raw_ts.strip()
        # Date-only ISO string (YYYY-MM-DD)
        if re.fullmatch(r'\d{4}-\d{2}-\d{2}', text):
            try:
                d = date.fromisoformat(text)
                return None, d.isoformat(), 'date_only', tz_label
            except ValueError:
                return None, None, 'unknown', tz_label
        iso_candidate = text[:-1] + '+00:00' if text.endswith('Z') else text
        try:
            dt = datetime.fromisoformat(iso_candidate)
            if dt.tzinfo is not None:
                offset = dt.utcoffset()
                total_mins = int(offset.total_seconds() // 60) if offset is not None else 0
                sign = '-' if total_mins < 0 else '+'
                abs_mins = abs(total_mins)
                derived_tz = tz_label or f'{sign}{abs_mins // 60:02d}:{abs_mins % 60:02d}'
                return dt.isoformat(), dt.date().isoformat(), 'exact', derived_tz
            if parsed_tz is not None:
                dt = dt.replace(tzinfo=parsed_tz)
                return dt.isoformat(), dt.date().isoformat(), 'exact', tz_label
            if isinstance(gmt_ts, str) and gmt_ts.strip():
                gmt_iso = gmt_ts.strip()
                gmt_dt = datetime.fromisoformat(gmt_iso[:-1] + '+00:00' if gmt_iso.endswith('Z') else gmt_iso)
                if gmt_dt.tzinfo is None:
                    gmt_dt = gmt_dt.replace(tzinfo=timezone.utc)
                return gmt_dt.isoformat(), dt.date().isoformat(), 'exact', 'UTC'
            # Naive local datetime with no timezone offset: preserve local date only rather than fabricating UTC.
            return None, dt.date().isoformat(), 'date_only', None
        except ValueError:
            pass

    if isinstance(gmt_ts, str) and gmt_ts.strip():
        gmt_iso = gmt_ts.strip()
        try:
            gmt_dt = datetime.fromisoformat(gmt_iso[:-1] + '+00:00' if gmt_iso.endswith('Z') else gmt_iso)
            if gmt_dt.tzinfo is None:
                gmt_dt = gmt_dt.replace(tzinfo=timezone.utc)
            local_dt = gmt_dt.astimezone(parsed_tz) if parsed_tz is not None else gmt_dt
            return local_dt.isoformat(), local_dt.date().isoformat(), 'exact', tz_label or 'UTC'
        except ValueError:
            pass

    if isinstance(raw_date, str) and raw_date.strip():
        text = raw_date.strip()
        if re.fullmatch(r'\d{4}-\d{2}-\d{2}', text):
            try:
                d = date.fromisoformat(text)
                return None, d.isoformat(), 'date_only', tz_label
            except ValueError:
                pass

    return None, None, 'unknown', tz_label


def classify_event(event_code, event_type, status_category=''):
    """Classify a single USPS tracking event into our provider-neutral taxonomy."""
    code = (event_code or '').strip().upper()
    desc = (event_type or '').strip().lower()
    cat = (status_category or '').strip().lower()

    # Pre-shipment, label creation, electronic pre-advice, and scheduled pickup NEVER imply custody.
    if 'pickup scheduled' in desc or 'scheduled for pickup' in desc or 'carrier pickup request' in desc:
        return 'pickup_scheduled'
    if code in LABEL_CREATED_CODES or 'shipping label created' in desc or 'label created' in desc:
        return 'label_created'
    if (code in PRE_ADVICE_CODES
            or 'pre-shipment' in desc
            or 'electronic shipping info' in desc
            or 'manifest' in desc
            or 'usps awaiting item' in desc
            or 'awaiting item' in desc
            or ('pre-shipment' in cat and 'picked up' not in desc and 'in possession' not in desc and 'accepted' not in desc)):
        return 'pre_advice'

    # Return to sender / undeliverable
    if (code in RETURN_TO_SENDER_CODES
            or 'return to sender' in desc
            or 'returned to sender' in desc
            or 'undeliverable as addressed' in desc
            or 'insufficient address' in desc
            or 'no such number' in desc
            or 'return to sender' in cat):
        return 'return_to_sender'

    # Verified delivery (exclude delivery attempts / exceptions / not delivered)
    if (
        (code in DELIVERED_CODES or desc.startswith('delivered') or 'delivered,' in desc or cat == 'delivered')
        and not any(neg in desc for neg in ('not delivered', 'undeliverable', 'attempt', 'notice left', 'exception', 'refused', 'return'))
    ):
        return 'delivered'

    # Out for delivery
    if code in OUT_FOR_DELIVERY_CODES or 'out for delivery' in desc or 'out for delivery' in cat:
        return 'out_for_delivery'

    # Delivery exception / alert / notice left / held
    if (code in EXCEPTION_CODES
            or 'notice left' in desc
            or 'delivery attempt' in desc
            or 'refused' in desc
            or 'delivery exception' in desc
            or 'held at post office' in desc
            or 'alert' in cat
            or 'delivery attempt' in cat):
        return 'delivery_exception'

    # Actual USPS physical acceptance / pickup possession
    if (code in ACCEPTANCE_CODES
            or 'usps picked up item' in desc
            or 'usps in possession' in desc
            or 'picked up by usps' in desc
            or 'accepted at usps' in desc
            or 'usps accepted' in desc
            or 'acceptance' in desc
            or cat == 'accepted'):
        return 'carrier_accepted'

    # In-transit movement scans (arrived/departed/processed/in transit/regional facility)
    if (code in IN_TRANSIT_CODES
            or 'in transit' in desc
            or 'arrived at usps' in desc
            or 'departed usps' in desc
            or 'processed through usps' in desc
            or 'arrival at unit' in desc
            or 'sorting complete' in desc
            or 'usps facility' in desc
            or 'in transit' in cat):
        return 'in_transit'

    return 'unknown'


def _format_location(event):
    city = (event.get('eventCity') or '').strip()
    state = (event.get('eventState') or '').strip()
    zip_code = (event.get('eventZIPCode') or event.get('eventZIP') or '').strip()
    country = (event.get('eventCountry') or '').strip()
    city_state = ', '.join(part for part in (city, state) if part)
    loc = ' '.join(part for part in (city_state, zip_code) if part)
    if country and country.upper() not in ('US', 'USA', 'UNITED STATES'):
        loc = ', '.join(part for part in (loc, country) if part)
    return loc or None


def _event_identity(tracking_number, event, occurred_at, occurred_date, location):
    parts = [
        'USPS',
        tracking_number,
        (event.get('eventCode') or '').strip().upper(),
        (event.get('eventType') or '').strip(),
        occurred_at or occurred_date or '',
        location or '',
        (event.get('actionCode') or '').strip().upper(),
    ]
    digest = hashlib.sha256('|'.join(parts).encode('utf-8')).hexdigest()[:32]
    return 'usps:' + digest


def normalize_tracking_response(response, tracking_number, *, source='usps_tracking_v3r2'):
    """Normalize a USPS v3r2 or v3 single-shipment tracking JSON object into durable events."""
    if not isinstance(response, dict):
        raise ValueError('USPS tracking response must be a JSON object')
    returned_number = (response.get('trackingNumber') or '').strip()
    if returned_number and returned_number != tracking_number:
        raise ValueError('USPS tracking response trackingNumber mismatch')

    top_status = (response.get('status') or '').strip()
    top_category = (response.get('statusCategory') or '').strip()
    raw_events = response.get('trackingEvents')
    if raw_events is None:
        raw_events = []
    if not isinstance(raw_events, list):
        raise ValueError('USPS trackingEvents must be an array')

    normalized = []
    for ev in raw_events:
        if not isinstance(ev, dict):
            continue
        event_code = (ev.get('eventCode') or '').strip()
        event_type = (ev.get('eventType') or ev.get('eventDescription') or '').strip()
        ev_cat = (ev.get('statusCategory') or '').strip()
        # Only pass top-level statusCategory as hint when event itself has no explicit code/type classification
        status = classify_event(event_code, event_type, ev_cat)
        if status == 'unknown' and not event_code and not event_type and top_category:
            status = classify_event('', top_status, top_category)
        occurred_at, occurred_date, precision, ev_tz = parse_event_time(ev)
        location = _format_location(ev)
        event_id = _event_identity(tracking_number, ev, occurred_at, occurred_date, location)
        raw_summary = {
            k: ev[k]
            for k in ('eventCode', 'eventType', 'statusCategory', 'actionCode',
                      'acceptanceTypeCategory', 'eventCity', 'eventState', 'eventZIPCode',
                      'eventZIP', 'eventCountry', 'GMTOffset', 'eventTimestamp', 'GMTTimestamp')
            if ev.get(k) not in (None, '')
        }
        normalized.append({
            'carrier_event_id': event_id,
            'event_code': event_code or None,
            'event_type': event_type or None,
            'status_category': ev_cat or top_category or None,
            'normalized_status': status,
            'occurred_at': occurred_at,
            'occurred_date': occurred_date,
            'time_precision': precision,
            'event_timezone': ev_tz,
            'location': location,
            'raw_summary': raw_summary,
        })

    # If USPS returned summary-only metadata without trackingEvents (e.g. label created / pre-shipment),
    # record one summary observation safely without fabricating custody unless summary clearly proves nothing.
    if not normalized and (top_status or top_category):
        summary_status = classify_event('', top_status, top_category)
        # Never establish custody/delivery from a summary-only payload without an actual scan event!
        if summary_status in CUSTODY_STATUSES:
            summary_status = 'unknown'
        summary_id = 'usps:summary:' + hashlib.sha256(
            f'{tracking_number}|{top_category}|{top_status}'.encode('utf-8')
        ).hexdigest()[:24]
        normalized.append({
            'carrier_event_id': summary_id,
            'event_code': None,
            'event_type': top_status or top_category,
            'status_category': top_category or None,
            'normalized_status': summary_status,
            'occurred_at': None,
            'occurred_date': None,
            'time_precision': 'unknown',
            'event_timezone': None,
            'location': None,
            'raw_summary': {'status': top_status, 'statusCategory': top_category, 'summaryOnly': True},
        })

    return {
        'tracking_number': tracking_number,
        'source': source,
        'events': normalized,
    }


def _classify_http_error(exc):
    if exc.code in (401, 403):
        return 'capability_or_auth_unavailable', f'USPS tracking unauthorized or scope unavailable (HTTP {exc.code})'
    if exc.code == 404:
        return 'tracking_not_found', 'USPS tracking record not yet available (HTTP 404)'
    if exc.code == 429:
        return 'rate_limited', 'USPS tracking rate limited (HTTP 429)'
    if 500 <= exc.code < 600:
        return 'upstream_unavailable', f'USPS tracking temporarily unavailable (HTTP {exc.code})'
    return 'http_error', f'USPS tracking request failed (HTTP {exc.code})'


def run_tracking_poll(call, carrier, *, environment, limit=25, site_key=None,
                      order_ids=None, box_ids=None, historical_reconciliation=False,
                      suppress_woo_sync=False, api_version=None):
    """Poll eligible USPS shipments and persist normalized tracking evidence."""
    version = api_version or carrier.config.get('tracking_api_version', 'v3r2')
    if version not in ('v3r2', 'v3'):
        raise ValueError('Unsupported USPS tracking API version: ' + str(version))
    source = 'usps_tracking_' + version

    query = {'action': 'candidates', 'environment': environment, 'limit': limit}
    if site_key:
        query['site_key'] = site_key
    if order_ids:
        query['order_ids'] = list(order_ids)
    if box_ids:
        query['box_ids'] = list(box_ids)
    if historical_reconciliation:
        query['historical_reconciliation'] = True

    reply = call(query) or {}
    candidates = reply.get('candidates') or []
    if not candidates:
        return {'polled': 0, 'updated': 0, 'errors': 0, 'results': []}

    results = []
    updated = 0
    errors = 0

    def _record_error(box, error_kind, message):
        nonlocal errors
        errors += 1
        call({
            'action': 'error',
            'environment': environment,
            'box_id': str(box['id']),
            'tracking_number': box['tracking'],
            'error_kind': error_kind,
            'error': message,
        })
        results.append({'box_id': str(box['id']), 'ok': False, 'error_kind': error_kind})

    def _record_response(box, raw_obj):
        nonlocal updated
        normalized = normalize_tracking_response(raw_obj, box['tracking'], source=source)
        outcome = call({
            'action': 'record',
            'environment': environment,
            'box_id': str(box['id']),
            'tracking_number': box['tracking'],
            'source': normalized['source'],
            'events': normalized['events'],
            'historical_reconciliation': historical_reconciliation,
            'suppress_woo_sync': suppress_woo_sync,
        })
        updated += 1
        results.append({'box_id': str(box['id']), 'ok': True, 'outcome': outcome})

    if version == 'v3r2':
        batch_items = [
            {
                'trackingNumber': box['tracking'],
                **({'mailingDate': box['mailing_date']} if box.get('mailing_date') else {}),
                **({'destinationZIPCode': box['destination_zip']} if box.get('destination_zip') else {}),
            }
            for box in candidates
        ]
        try:
            batch_response = carrier.tracking_batch(batch_items, version='v3r2')
        except HTTPError as exc:
            kind, msg = _classify_http_error(exc)
            for box in candidates:
                _record_error(box, kind, msg)
            return {'polled': len(candidates), 'updated': updated, 'errors': errors, 'results': results}
        except Exception as exc:
            msg = 'USPS tracking batch failed: ' + type(exc).__name__
            for box in candidates:
                _record_error(box, 'transport_or_runtime_error', msg)
            return {'polled': len(candidates), 'updated': updated, 'errors': errors, 'results': results}

        records = batch_response if isinstance(batch_response, list) else (
            batch_response.get('trackingResults') or [batch_response]
        )
        by_tracking = {}
        for item in records:
            if isinstance(item, dict) and item.get('trackingNumber'):
                by_tracking[str(item['trackingNumber']).strip()] = item

        for box in candidates:
            item = by_tracking.get(box['tracking'])
            if item is None:
                _record_error(box, 'missing_in_batch', 'USPS batch response omitted tracking number')
                continue
            if item.get('error') and not item.get('trackingEvents'):
                err_obj = item['error']
                code = err_obj.get('code', '') if isinstance(err_obj, dict) else ''
                _record_error(box, 'carrier_item_error', f'USPS tracking item error {code}'.strip())
                continue
            try:
                _record_response(box, item)
            except Exception as exc:
                _record_error(box, 'normalization_error', 'Tracking normalization failed: ' + type(exc).__name__)
    else:
        for box in candidates:
            try:
                raw_obj = carrier.tracking(box['tracking'], version='v3')
                _record_response(box, raw_obj)
            except HTTPError as exc:
                kind, msg = _classify_http_error(exc)
                _record_error(box, kind, msg)
            except Exception as exc:
                _record_error(box, 'transport_or_runtime_error', 'Tracking poll failed: ' + type(exc).__name__)

    return {'polled': len(candidates), 'updated': updated, 'errors': errors, 'results': results}

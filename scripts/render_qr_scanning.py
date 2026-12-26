"""Render context-aware QR scanning (#204) into the 6 production Appsmith pages.

Target pages:
  - Harvest (integrates with #102 multiple-lot harvest)
  - Lab - Spawn to Bulk
  - Lab - Inoculate
  - Lab - Draw Syringes
  - Lots
  - Products

Reuses the Inventory - Reconcile CODE_SCANNER_WIDGET pattern and the single
shared logic module appsmith/qr_scan_context.js (parser, typed resolution,
allowlisted #91-compatible policy defaults, duplicate suppression, stale-async
and unsaved-work guards). Idempotent and leaves unrelated pages byte-identical.
"""
import argparse
import copy
import json
from pathlib import Path
import re
import subprocess

from render_shipping_appsmith import ROOT, git_sync_id
from render_shipment_operations import bind, clone, named, place

DATASOURCE = 'mushroomprocess-postgres'
PAGE_STATES = ('unpublishedPage', 'publishedPage')
QR_WIDGETS = ('scnQrScan', 'inpQrCode', 'btnQrLookup', 'btnQrClear', 'txtQrContext')
TRIGGERS = (
    'onClick', 'onRowSelected', 'onCheckChange', 'onTextChanged',
    'onOptionChange', 'onSubmit', 'onCodeDetected',
)

RESOLVE_SQL = """WITH params AS (
  SELECT NULLIF(btrim(CAST({{ this.params.code || '' }} AS text)), '') AS lookup_code
),
resolved AS (
  SELECT
    'Lot'::text AS inventory_type,
    ('lot:' || l.nocopk::text) AS entity_key,
    l.nocopk,
    l.lot_id::text AS inventory_id,
    l.lot_id::text AS lot_id,
    NULL::text AS product_id,
    l.item_id,
    COALESCE(i.name, l.item_name_mat, l.lot_id)::text AS item_name,
    COALESCE(NULLIF(btrim(l.item_category_mat), ''), i.category)::text AS item_category_mat,
    l.strain_id,
    COALESCE(s.species_strain, l.strain_species_strain_mat)::text AS species_strain,
    l.location_id,
    l.location_id AS storage_location_id,
    loc.name::text AS location_name,
    loc.name::text AS storage_location,
    l.status::text AS status,
    l.retired_at,
    NULL::text AS tray_state,
    l.remaining_volume_ml,
    l.lc_volume_ml,
    l.total_volume_ml,
    NULL::numeric AS net_weight_g
  FROM public.lots l
  LEFT JOIN public.items i ON i.nocopk = l.item_id
  LEFT JOIN public.strains s ON s.nocopk = l.strain_id
  LEFT JOIN public.locations loc ON loc.nocopk = l.location_id
  CROSS JOIN params p
  WHERE p.lookup_code IS NOT NULL
    AND (
      lower(btrim(COALESCE(l.lot_id, ''))) = lower(p.lookup_code)
      OR lower(btrim(COALESCE(l.airtable_id, ''))) = lower(p.lookup_code)
    )

  UNION ALL

  SELECT
    'Product'::text AS inventory_type,
    ('product:' || pr.nocopk::text) AS entity_key,
    pr.nocopk,
    pr.product_id::text AS inventory_id,
    NULL::text AS lot_id,
    pr.product_id::text AS product_id,
    pr.item_id,
    COALESCE(i.name, pr.name_mat, pr.product_id)::text AS item_name,
    COALESCE(NULLIF(btrim(pr.item_category_mat), ''), i.category)::text AS item_category_mat,
    pr.strain_id,
    s.species_strain::text AS species_strain,
    pr.storage_location_id AS location_id,
    pr.storage_location_id,
    loc.name::text AS location_name,
    loc.name::text AS storage_location,
    NULL::text AS status,
    NULL::timestamp without time zone AS retired_at,
    pr.tray_state::text AS tray_state,
    NULL::numeric AS remaining_volume_ml,
    NULL::numeric AS lc_volume_ml,
    NULL::numeric AS total_volume_ml,
    pr.net_weight_g
  FROM public.products pr
  LEFT JOIN public.items i ON i.nocopk = pr.item_id
  LEFT JOIN public.strains s ON s.nocopk = pr.strain_id
  LEFT JOIN public.locations loc ON loc.nocopk = pr.storage_location_id
  CROSS JOIN params p
  WHERE p.lookup_code IS NOT NULL
    AND (
      lower(btrim(COALESCE(pr.product_id, ''))) = lower(p.lookup_code)
      OR lower(btrim(COALESCE(pr.airtable_id, ''))) = lower(p.lookup_code)
    )
)
SELECT *
FROM resolved
ORDER BY inventory_type, nocopk
LIMIT 2;"""

CANDIDATE_SQL = {
    'Harvest': """WITH ctx AS (
  SELECT CAST({{ this.params.contextJson || '{}' }} AS jsonb) AS j
),
dims AS (
  SELECT COALESCE(
    ARRAY(SELECT jsonb_array_elements_text(COALESCE(j -> 'grouping_dimensions', '["strain_id"]'::jsonb))),
    ARRAY['strain_id']::text[]
  ) AS d
  FROM ctx
)
SELECT
  l.*,
  TRUE = ANY(COALESCE(l.regulated_from_strain_id, ARRAY[FALSE]::boolean[])) AS is_regulated
FROM public.vc_lots l
CROSS JOIN ctx
CROSS JOIN dims
WHERE regexp_replace(lower(COALESCE(l.item_category_mat, '')), '[^a-z0-9]', '', 'g') IN (
    'fruitingblock', 'cordycepssubstrate', 'allinonebag'
  )
  AND l.retired_at IS NULL
  AND regexp_replace(lower(COALESCE(l.status, '')), '[^a-z0-9]', '', 'g') = 'fruiting'
  AND l.strain_id IS NOT NULL
  AND l.strain_id = NULLIF(ctx.j ->> 'strain_id', '')::bigint
  AND (
    NOT ('item_category' = ANY(dims.d))
    OR regexp_replace(lower(COALESCE(l.item_category_mat, '')), '[^a-z0-9]', '', 'g')
       = regexp_replace(lower(COALESCE(ctx.j ->> 'item_category_mat', '')), '[^a-z0-9]', '', 'g')
  )
  AND (
    NOT ('item_id' = ANY(dims.d))
    OR l.item_id IS NOT DISTINCT FROM NULLIF(ctx.j ->> 'item_id', '')::bigint
  )
  AND (
    NOT ('location_id' = ANY(dims.d))
    OR l.location_id IS NOT DISTINCT FROM NULLIF(ctx.j ->> 'location_id', '')::bigint
  )
ORDER BY
  CASE WHEN l.nocopk = NULLIF(ctx.j ->> 'scanned_nocopk', '')::bigint THEN 0 ELSE 1 END,
  COALESCE(l.spawned_at, l.inoculated_at, l.created_at, now()) DESC,
  l.nocopk DESC
LIMIT 1000;""",

    'Lab - Spawn to Bulk': """WITH ctx AS (
  SELECT CAST({{ this.params.contextJson || '{}' }} AS jsonb) AS j
),
dims AS (
  SELECT COALESCE(
    ARRAY(SELECT jsonb_array_elements_text(COALESCE(j -> 'grouping_dimensions', '["strain_id"]'::jsonb))),
    ARRAY['strain_id']::text[]
  ) AS d
  FROM ctx
)
SELECT
  l.nocopk,
  l.lot_id,
  l.item_name_mat,
  l.item_category_mat,
  l.strain_id,
  l.strain_species_strain_mat,
  l.regulated_from_strain_id,
  CASE
    WHEN COALESCE(l.regulated_from_strain_id::text, '') ~* 'true' THEN TRUE
    ELSE FALSE
  END AS is_regulated,
  l.vendor_name_mat,
  l.status,
  l.qty,
  l.unit_size,
  l.created_at,
  l.inoculated_at,
  l.location_id,
  loc.name AS storage_location
FROM public.vc_lots l
LEFT JOIN public.locations loc ON loc.nocopk = l.location_id
CROSS JOIN ctx
CROSS JOIN dims
WHERE regexp_replace(lower(COALESCE(l.item_category_mat, '')), '[^a-z0-9]', '', 'g') = 'grain'
  AND l.retired_at IS NULL
  AND l.strain_id IS NOT NULL
  AND l.strain_id = NULLIF(ctx.j ->> 'strain_id', '')::bigint
  AND regexp_replace(lower(COALESCE(l.status, '')), '[^a-z0-9]', '', 'g') IN (
    'colonizing', 'colonized', 'fullycolonized', 'fridge', 'colonizedfridge'
  )
  AND regexp_replace(lower(COALESCE(l.status, '')), '[^a-z0-9]', '', 'g') NOT IN (
    'retired', 'consumed', 'compost', 'composted', 'expired', 'deleted', 'spoiled', 'contaminated', 'inviable'
  )
  AND (
    NOT ('item_id' = ANY(dims.d))
    OR l.item_id IS NOT DISTINCT FROM NULLIF(ctx.j ->> 'item_id', '')::bigint
  )
  AND (
    NOT ('location_id' = ANY(dims.d))
    OR l.location_id IS NOT DISTINCT FROM NULLIF(ctx.j ->> 'location_id', '')::bigint
  )
  AND (
    NOT ('status' = ANY(dims.d))
    OR regexp_replace(lower(COALESCE(l.status, '')), '[^a-z0-9]', '', 'g')
       = regexp_replace(lower(COALESCE(ctx.j ->> 'status', '')), '[^a-z0-9]', '', 'g')
  )
ORDER BY
  CASE WHEN l.nocopk = NULLIF(ctx.j ->> 'scanned_nocopk', '')::bigint THEN 0 ELSE 1 END,
  COALESCE(l.inoculated_at, l.created_at, now()) DESC,
  l.nocopk DESC
LIMIT 500;""",

    'Lab - Inoculate': """WITH ctx AS (
  SELECT CAST({{ this.params.contextJson || '{}' }} AS jsonb) AS j
),
dims AS (
  SELECT COALESCE(
    ARRAY(SELECT jsonb_array_elements_text(COALESCE(j -> 'grouping_dimensions', '["strain_id","source_category"]'::jsonb))),
    ARRAY['strain_id', 'source_category']::text[]
  ) AS d
  FROM ctx
)
SELECT
  l.nocopk,
  l.lot_id,
  l.item_name_mat,
  l.item_category_mat,
  l.strain_id,
  l.strain_species_strain_mat,
  l.location_id,
  l.vendor_name_mat,
  l.status,
  l.created_at,
  l.sterilized_at,
  l.received_date,
  l.inoculated_at,
  l.remaining_volume_ml,
  l.total_volume_ml,
  l.lc_volume_ml,
  l.plate_count,
  l.ui_error,
  l.ui_error_at
FROM public.vc_lots l
CROSS JOIN ctx
CROSS JOIN dims
WHERE regexp_replace(lower(COALESCE(l.item_category_mat, '')), '[^a-z0-9]', '', 'g') IN (
    'grain', 'lcflask', 'lcsyringe', 'plate', 'agarflask', 'untrackedsource'
  )
  AND l.retired_at IS NULL
  AND regexp_replace(lower(COALESCE(l.status, '')), '[^a-z0-9]', '', 'g') IN (
    'inoculated', 'colonizing', 'fullycolonized', 'fridge', 'coldshock'
  )
  AND regexp_replace(lower(COALESCE(l.status, '')), '[^a-z0-9]', '', 'g') NOT IN (
    'consumed', 'expired', 'retired', 'compost', 'composted', 'deleted', 'contaminated', 'inviable'
  )
  AND (
    regexp_replace(lower(COALESCE(l.item_category_mat, '')), '[^a-z0-9]', '', 'g') NOT IN (
      'lcflask', 'lcsyringe', 'agarflask'
    )
    OR COALESCE(
      NULLIF(l.remaining_volume_ml::text, '')::numeric,
      NULLIF(l.lc_volume_ml::text, '')::numeric,
      NULLIF(l.total_volume_ml::text, '')::numeric,
      0
    ) > 0
  )
  AND l.strain_id IS NOT NULL
  AND l.strain_id = NULLIF(ctx.j ->> 'strain_id', '')::bigint
  AND (
    NOT ('source_category' = ANY(dims.d))
    OR CASE
         WHEN regexp_replace(lower(COALESCE(l.item_category_mat, '')), '[^a-z0-9]', '', 'g') IN ('lcflask', 'lcsyringe')
           THEN 'liquid_culture'
         ELSE regexp_replace(lower(COALESCE(l.item_category_mat, '')), '[^a-z0-9]', '', 'g')
       END = COALESCE(ctx.j ->> 'source_group', '')
  )
  AND (
    NOT ('item_id' = ANY(dims.d))
    OR l.item_id IS NOT DISTINCT FROM NULLIF(ctx.j ->> 'item_id', '')::bigint
  )
  AND (
    NOT ('location_id' = ANY(dims.d))
    OR l.location_id IS NOT DISTINCT FROM NULLIF(ctx.j ->> 'location_id', '')::bigint
  )
  AND (
    NOT ('status' = ANY(dims.d))
    OR regexp_replace(lower(COALESCE(l.status, '')), '[^a-z0-9]', '', 'g')
       = regexp_replace(lower(COALESCE(ctx.j ->> 'status', '')), '[^a-z0-9]', '', 'g')
  )
ORDER BY
  CASE WHEN l.nocopk = NULLIF(ctx.j ->> 'scanned_nocopk', '')::bigint THEN 0 ELSE 1 END,
  COALESCE(l.inoculated_at, l.created_at, now()) DESC,
  l.nocopk DESC
LIMIT 500;""",

    'Lab - Draw Syringes': """WITH ctx AS (
  SELECT CAST({{ this.params.contextJson || '{}' }} AS jsonb) AS j
),
dims AS (
  SELECT COALESCE(
    ARRAY(SELECT jsonb_array_elements_text(COALESCE(j -> 'grouping_dimensions', '["strain_id"]'::jsonb))),
    ARRAY['strain_id']::text[]
  ) AS d
  FROM ctx
)
SELECT
  l.*,
  CASE
    WHEN l.regulated_from_strain_id IS NULL THEN FALSE
    WHEN l.regulated_from_strain_id::text ILIKE '%true%' THEN TRUE
    ELSE FALSE
  END AS is_regulated
FROM public.vc_lots l
CROSS JOIN ctx
CROSS JOIN dims
WHERE lower(COALESCE(l.item_category_mat, '')) = 'lc_flask'
  AND l.retired_at IS NULL
  AND l.strain_id IS NOT NULL
  AND l.strain_id = NULLIF(ctx.j ->> 'strain_id', '')::bigint
  AND COALESCE(l.remaining_volume_ml, 0)::numeric > 0
  AND regexp_replace(lower(COALESCE(l.status, '')), '[^a-z0-9]', '', 'g') IN (
    'planned', 'sterilized', 'pasteurized', 'sealed', 'inoculated', 'spawned',
    'colonizing', 'fullycolonized', 'fridge', 'coldshock', 'fruiting', 'frozen'
  )
  AND (
    NOT ('item_id' = ANY(dims.d))
    OR l.item_id IS NOT DISTINCT FROM NULLIF(ctx.j ->> 'item_id', '')::bigint
  )
  AND (
    NOT ('location_id' = ANY(dims.d))
    OR l.location_id IS NOT DISTINCT FROM NULLIF(ctx.j ->> 'location_id', '')::bigint
  )
  AND (
    NOT ('status' = ANY(dims.d))
    OR regexp_replace(lower(COALESCE(l.status, '')), '[^a-z0-9]', '', 'g')
       = regexp_replace(lower(COALESCE(ctx.j ->> 'status', '')), '[^a-z0-9]', '', 'g')
  )
ORDER BY
  CASE WHEN l.nocopk = NULLIF(ctx.j ->> 'scanned_nocopk', '')::bigint THEN 0 ELSE 1 END,
  COALESCE(l.inoculated_at, l.created_at, now()) DESC,
  l.nocopk DESC
LIMIT 1000;""",

    'Lots': """WITH ctx AS (
  SELECT CAST({{ this.params.contextJson || '{}' }} AS jsonb) AS j
),
dims AS (
  SELECT COALESCE(
    ARRAY(SELECT jsonb_array_elements_text(COALESCE(j -> 'grouping_dimensions', '["strain_id","status","item_category","location_id"]'::jsonb))),
    ARRAY['strain_id', 'status', 'item_category', 'location_id']::text[]
  ) AS d
  FROM ctx
),
lot_rows AS (
  SELECT
    l.*,
    i.default_unit_size_g  AS item_default_unit_size_g,
    i.default_unit_size_oz AS item_default_unit_size_oz,
    i.default_unit_size_lb AS item_default_unit_size_lb,
    CASE
      WHEN l.harvest_weight_g IS NOT NULL AND l.harvest_weight_g::numeric > 0
        THEN l.harvest_weight_g::numeric
      WHEN lower(COALESCE(NULLIF(btrim(l.item_category_mat), ''), NULLIF(btrim(i.category), ''), ''))
           IN ('all_in_one_bag', 'casing', 'fruiting_block', 'grain', 'substrate')
           AND l.unit_size IS NOT NULL
           AND l.unit_size::numeric > 0
        THEN round((l.unit_size::numeric * 453.59237)::numeric, 2)
      WHEN i.default_unit_size_g IS NOT NULL AND i.default_unit_size_g::numeric > 0
        THEN i.default_unit_size_g::numeric
      WHEN i.default_unit_size_oz IS NOT NULL AND i.default_unit_size_oz::numeric > 0
        THEN round((i.default_unit_size_oz::numeric * 28.349523125)::numeric, 2)
      WHEN i.default_unit_size_lb IS NOT NULL AND i.default_unit_size_lb::numeric > 0
        THEN round((i.default_unit_size_lb::numeric * 453.59237)::numeric, 2)
      ELSE NULL
    END AS packageable_weight_g,
    CASE
      WHEN lower(COALESCE(loc.name, '')) ~ '(consumed|retired|compost|expired|contaminated|invalid|inviable)' THEN 'terminal'
      WHEN lower(COALESCE(loc.name, '')) ~ 'freeze[- ]dryer' THEN 'freeze_dryer'
      WHEN lower(COALESCE(loc.name, '')) LIKE '%freezer%' THEN 'freezer'
      WHEN lower(COALESCE(loc.name, '')) ~ '(fridge|refrigerat)' THEN 'fridge'
      WHEN lower(COALESCE(loc.name, '')) LIKE '%fruiting%' THEN 'fruiting'
      WHEN lower(COALESCE(loc.name, '')) LIKE '%dark room%' THEN 'dark_room'
      WHEN lower(COALESCE(loc.name, '')) ~ '(products? storage|fulfillment|shipping|retail|market)' THEN 'product_storage'
      WHEN lower(COALESCE(loc.name, '')) ~ '(new|receiving|intake|staging)' THEN 'new_lot'
      WHEN lower(COALESCE(loc.name, '')) LIKE '%lab%' THEN 'lab'
      WHEN NULLIF(btrim(COALESCE(loc.name, '')), '') IS NULL THEN 'unknown'
      ELSE 'other'
    END AS computed_location_group
  FROM public.vc_lots l
  LEFT JOIN public.items i
    ON (
      CASE
        WHEN COALESCE(l.item_id::text, '') ~ '^[0-9]+$' THEN l.item_id::bigint
        ELSE NULL
      END
    ) = i.nocopk
    OR (COALESCE(l.item_id::text, '') <> '' AND i.item_id = l.item_id::text)
  LEFT JOIN public.locations loc ON loc.nocopk = l.location_id
)
SELECT *
FROM lot_rows lr
CROSS JOIN ctx
CROSS JOIN dims
WHERE lr.strain_id IS NOT DISTINCT FROM NULLIF(ctx.j ->> 'strain_id', '')::bigint
  AND (
    NOT ('status' = ANY(dims.d))
    OR NULLIF(regexp_replace(lower(COALESCE(lr.status, '')), '[^a-z0-9]', '', 'g'), '')
       IS NOT DISTINCT FROM NULLIF(regexp_replace(lower(COALESCE(ctx.j ->> 'status', '')), '[^a-z0-9]', '', 'g'), '')
  )
  AND (
    NOT ('item_category' = ANY(dims.d))
    OR NULLIF(regexp_replace(lower(COALESCE(lr.item_category_mat, '')), '[^a-z0-9]', '', 'g'), '')
       IS NOT DISTINCT FROM NULLIF(regexp_replace(lower(COALESCE(ctx.j ->> 'item_category_mat', '')), '[^a-z0-9]', '', 'g'), '')
  )
  AND (
    NOT ('item_id' = ANY(dims.d))
    OR lr.item_id IS NOT DISTINCT FROM NULLIF(ctx.j ->> 'item_id', '')::bigint
  )
  AND (
    NOT ('location_id' = ANY(dims.d))
    OR lr.location_id IS NOT DISTINCT FROM NULLIF(ctx.j ->> 'location_id', '')::bigint
  )
  AND (
    NOT ('location_group' = ANY(dims.d))
    OR lr.computed_location_group = COALESCE(ctx.j ->> 'location_group', 'unknown')
  )
ORDER BY
  CASE WHEN lr.nocopk = NULLIF(ctx.j ->> 'scanned_nocopk', '')::bigint THEN 0 ELSE 1 END,
  COALESCE(lr.created_at, now()) DESC,
  lr.nocopk DESC
LIMIT 2000;""",

    'Products': """WITH ctx AS (
  SELECT CAST({{ this.params.contextJson || '{}' }} AS jsonb) AS j
),
dims AS (
  SELECT COALESCE(
    ARRAY(SELECT jsonb_array_elements_text(COALESCE(j -> 'grouping_dimensions', '["strain_id","item_category","location_id","tray_state"]'::jsonb))),
    ARRAY['strain_id', 'item_category', 'location_id', 'tray_state']::text[]
  ) AS d
  FROM ctx
)
SELECT
  p.nocopk,
  p.product_id,
  p.item_id,
  i.item_id AS item_id_text,
  COALESCE(i.name, p.name_mat) AS name,
  p.item_category_mat,
  p.net_weight_g,
  p.net_weight_oz,
  p.net_volume_ml,
  p.pack_date,
  p.use_by,
  p.storage_location_id,
  l.name AS storage_location,
  p.strain_id,
  s.species_strain,
  p.tray_state,
  p.harvest_flush_no,
  p.harvest_weight_g,
  p.harvested_at,
  p.origin_lot_ids_json,
  p.notes
FROM public.products p
LEFT JOIN public.items i ON i.nocopk = p.item_id
LEFT JOIN public.locations l ON l.nocopk = p.storage_location_id
LEFT JOIN public.strains s ON s.nocopk = p.strain_id
CROSS JOIN ctx
CROSS JOIN dims
WHERE (
  (
    COALESCE(ctx.j ->> 'scanned_kind', '') = 'product'
    AND p.strain_id IS NOT DISTINCT FROM NULLIF(ctx.j ->> 'strain_id', '')::bigint
    AND (
      NOT ('item_category' = ANY(dims.d))
      OR NULLIF(lower(btrim(COALESCE(p.item_category_mat, ''))), '')
         IS NOT DISTINCT FROM NULLIF(lower(btrim(COALESCE(ctx.j ->> 'item_category_mat', ''))), '')
    )
    AND (
      NOT ('item_id' = ANY(dims.d))
      OR p.item_id IS NOT DISTINCT FROM NULLIF(ctx.j ->> 'item_id', '')::bigint
    )
    AND (
      NOT ('location_id' = ANY(dims.d))
      OR p.storage_location_id IS NOT DISTINCT FROM NULLIF(ctx.j ->> 'location_id', '')::bigint
    )
    AND (
      NOT ('tray_state' = ANY(dims.d))
      OR NULLIF(regexp_replace(lower(COALESCE(p.tray_state::text, '')), '[^a-z0-9]', '', 'g'), '')
         IS NOT DISTINCT FROM NULLIF(regexp_replace(lower(COALESCE(ctx.j ->> 'tray_state', '')), '[^a-z0-9]', '', 'g'), '')
    )
  )
  OR (
    COALESCE(ctx.j ->> 'scanned_kind', '') = 'lot'
    AND EXISTS (
      SELECT 1
      FROM public._m2m_products_lots_origin_lots m
      WHERE m.products_id = p.nocopk
        AND m.lots_id = NULLIF(ctx.j ->> 'scanned_nocopk', '')::bigint
    )
  )
)
ORDER BY
  CASE
    WHEN COALESCE(ctx.j ->> 'scanned_kind', '') = 'product'
     AND p.nocopk = NULLIF(ctx.j ->> 'scanned_nocopk', '')::bigint
      THEN 0
    ELSE 1
  END,
  COALESCE(p.pack_date::timestamp, p.nc_created_at, now()) DESC,
  p.nocopk DESC
LIMIT 500;""",
}

INOCULATE_SOURCE_SEARCH_SQL = """SELECT
  nocopk,
  lot_id,
  item_name_mat,
  item_category_mat,
  strain_id,
  strain_species_strain_mat,
  location_id,
  vendor_name_mat,
  status,
  created_at,
  sterilized_at,
  received_date,
  inoculated_at,
  remaining_volume_ml,
  total_volume_ml,
  lc_volume_ml,
  plate_count,
  ui_error,
  ui_error_at
FROM public.vc_lots
WHERE regexp_replace(lower(COALESCE(item_category_mat, '')), '[^a-z0-9]', '', 'g') IN (
    'grain',
    'lcflask',
    'lcsyringe',
    'plate',
    'agarflask',
    'untrackedsource'
  )
  AND regexp_replace(lower(COALESCE(status, '')), '[^a-z0-9]', '', 'g') IN (
    'inoculated',
    'colonizing',
    'fullycolonized',
    'fridge',
    'coldshock'
  )
  AND regexp_replace(lower(COALESCE(status, '')), '[^a-z0-9]', '', 'g') NOT IN (
    'consumed',
    'expired',
    'retired',
    'compost',
    'composted',
    'deleted'
  )
  AND (
    regexp_replace(lower(COALESCE(item_category_mat, '')), '[^a-z0-9]', '', 'g') NOT IN (
      'lcflask',
      'lcsyringe',
      'agarflask'
    )
    OR COALESCE(
      NULLIF(remaining_volume_ml::text, '')::numeric,
      NULLIF(lc_volume_ml::text, '')::numeric,
      NULLIF(total_volume_ml::text, '')::numeric,
      0
    ) > 0
  )
ORDER BY COALESCE(inoculated_at, created_at, now()) DESC, nocopk DESC
LIMIT 500;"""

PAGE_SPECS = {
    'Harvest': {
        'interface_key': 'harvest',
        'store_prefix': 'harvest',
        'table': 'tblLots',
        'multi_select': True,
        'template_action': 'qLots',
        'shift_from': 9,
        'table_data': None,  # Handled in harvest_lots.js LotsHarvest.filteredLots()
        'unsaved_expr': (
            '(Array.isArray(tblLots.selectedRows) && tblLots.selectedRows.length > 1) || '
            'String(inpHarvestWeightG.text || "").trim() !== "" || '
            'String(inpHarvestNotes.text || "").trim() !== ""'
        ),
        'after_select_js': 'await LotsHarvest.onSelectionChanged([ctx.scanned_nocopk]);',
        'after_clear_js': 'await LotsHarvest.refresh();',
        'scan_label': 'Scan Lot QR',
        'placeholder': 'LOT-...',
    },
    'Lab - Spawn to Bulk': {
        'interface_key': 'spawn_to_bulk',
        'store_prefix': 'spawn',
        'table': 'tblSpawnSourceLots',
        'multi_select': True,
        'template_action': 'qSpawnSourceLotsSearch',
        'shift_from': 9,
        'table_data': (
            '(() => {\n'
            '  if (appsmith.store.spawn_qr_context?.active) return qQrCandidates.data || [];\n'
            '  const rows = qSpawnSourceLotsSearch.data || [];\n'
            '  const selectedStrain = String(inpStrains.selectedOptionValue || "All").trim();\n'
            '  const regulated = !!chkRegulated.isChecked;\n'
            '  const unregulated = !!chkUnRegulated.isChecked;\n'
            '  const showAll = (regulated && unregulated) || (!regulated && !unregulated);\n'
            '  return rows.filter(row => {\n'
            '    const rowStrain = String(row.strain_species_strain_mat || "").trim();\n'
            '    const strainMatches = !selectedStrain || selectedStrain === "All" || rowStrain === selectedStrain;\n'
            '    const isRegulated = row.is_regulated === true\n'
            '      || String(row.is_regulated || "").toLowerCase() === "true"\n'
            '      || /true/i.test(String(row.regulated_from_strain_id || ""));\n'
            '    const regulationMatches = showAll || (regulated && isRegulated) || (unregulated && !isRegulated);\n'
            '    return strainMatches && regulationMatches;\n'
            '  });\n'
            '})()'
        ),
        'unsaved_expr': (
            '(Array.isArray(tblSpawnSourceLots.selectedRows) && tblSpawnSourceLots.selectedRows.length > 1) || '
            'String(inpSpawnToBulkNotes.text || "").trim() !== ""'
        ),
        'after_select_js': '',
        'after_clear_js': 'await resetWidget("tblSpawnSourceLots", false); await qSpawnSourceLotsSearch.run();',
        'scan_label': 'Scan Spawn QR',
        'placeholder': 'LOT-... (grain spawn)',
    },
    'Lab - Inoculate': {
        'interface_key': 'inoculate',
        'store_prefix': 'inoc',
        'table': 'tblInocSourceLots',
        'multi_select': False,
        'template_action': 'qSourceLotsSearch',
        'shift_from': 10,
        'table_data': (
            '[ ...(appsmith.store.inoc_qr_context?.active ? (qQrCandidates.data || []) : (qSourceLotsSearch.data || [])), '
            '...(chkShowEligibleProducts.isChecked ? (qEligibleCultivationProducts.data || []).filter(r => r.can_inoculate_source === true) : []) ]'
        ),
        'unsaved_expr': (
            'String(inpInoculateNotes.text || "").trim() !== ""'
        ),
        'after_select_js': 'await LotsInoculate.onInoculateContextChanged();',
        'after_clear_js': 'await resetWidget("tblInocSourceLots", false); await qSourceLotsSearch.run();',
        'scan_label': 'Scan Source QR',
        'placeholder': 'LOT-... (LC / source)',
    },
    'Lab - Draw Syringes': {
        'interface_key': 'draw_syringes',
        'store_prefix': 'draw',
        'table': 'tblLots',
        'multi_select': False,
        'template_action': 'qLots',
        'shift_from': 10,
        'table_data': 'appsmith.store.draw_qr_context?.active ? (qQrCandidates.data || []) : (qLots.data || [])',
        'unsaved_expr': (
            'String(inpDrawSyringesNotes.text || "").trim() !== ""'
        ),
        'after_select_js': '',
        'after_clear_js': 'await resetWidget("tblLots", false); await qLots.run();',
        'scan_label': 'Scan LC QR',
        'placeholder': 'LOT-... (LC flask)',
    },
    'Lots': {
        'interface_key': 'lots',
        'store_prefix': 'lots',
        'table': 'tblLots',
        'multi_select': True,
        'template_action': 'qLots',
        'shift_from': 10,
        'table_data': (
            '[ ...(appsmith.store.lots_qr_context?.active ? (qQrCandidates.data || []) : (qLots.data || [])), '
            '...(chkShowEligibleProducts.isChecked ? (qEligibleCultivationProducts.data || []) : []) ]'
        ),
        'unsaved_expr': 'Array.isArray(tblLots.selectedRows) && tblLots.selectedRows.length > 1',
        'after_select_js': '',
        'after_clear_js': 'await resetWidget("tblLots", false); await LotsPage.refresh();',
        'scan_label': 'Scan Lot QR',
        'placeholder': 'LOT-...',
    },
    'Products': {
        'interface_key': 'products',
        'store_prefix': 'products',
        'table': 'tblProducts',
        'multi_select': True,
        'template_action': 'qProducts',
        'shift_from': 10,
        'table_data': 'appsmith.store.products_qr_context?.active ? (qQrCandidates.data || []) : (qProducts.data || [])',
        'unsaved_expr': 'Array.isArray(tblProducts.selectedRows) && tblProducts.selectedRows.length > 1',
        'after_select_js': '',
        'after_clear_js': 'await ProductsPage.refresh();',
        'scan_label': 'Scan QR',
        'placeholder': 'PROD-... or LOT-...',
    },
}


def page(app, name):
    return next(p for p in app['pageList'] if p['unpublishedPage']['name'] == name)


def action(app, page_name, name):
    return next((a for a in app['actionList'] if a['id'] == f'{page_name}_{name}'), None)


def configure_query(app, page_name, name, body, template_name):
    current = action(app, page_name, name)
    created = current is None
    if created:
        current = copy.deepcopy(action(app, page_name, template_name))
        identity = f'{page_name}_{name}'
        current.update(id=identity, gitSyncId=git_sync_id('action', identity))
        app['actionList'].append(current)
    keys = re.findall(r'\{\{(.*?)\}\}', body)
    for state in ('unpublishedAction', 'publishedAction'):
        definition = current[state]
        if created or name in ('qQrResolveRecord', 'qQrCandidates'):
            definition.update(runBehaviour='MANUAL', userSetOnLoad=False)
        definition.update(
            name=name,
            fullyQualifiedName=name,
            pageId=page_name,
            confirmBeforeExecute=False,
            dynamicBindingPathList=[{'key': 'body'}] if keys else [],
            jsonPathKeys=keys,
        )
        definition['datasource'].update(id=DATASOURCE, name=DATASOURCE)
        definition['actionConfiguration'].update(
            body=body,
            pluginSpecifiedTemplates=[{'value': True}],
        )
        definition.pop('collectionId', None)
        definition.pop('createdAt', None)


def set_trigger(widget, key, code):
    widget[key] = '{{ ' + code + ' }}'
    entries = widget.setdefault('dynamicTriggerPathList', [])
    if {'key': key} not in entries:
        entries.append({'key': key})
    widget['dynamicBindingPathList'] = [
        e for e in widget.get('dynamicBindingPathList', []) if e['key'] != key
    ]
    props = widget.setdefault('dynamicPropertyPathList', [])
    if {'key': key} not in props:
        props.append({'key': key})


def set_bind(widget, key, expression):
    bind(widget, key, expression)
    if key in ('isVisible', 'isDisabled', 'sourceData', 'tableData', 'text', 'defaultText'):
        props = widget.setdefault('dynamicPropertyPathList', [])
        if {'key': key} not in props:
            props.append({'key': key})


def make_widget(template, page_name, name, parent, row, height, left, right, **props):
    widget = clone(template, page_name, name, **props)
    widget['parentId'] = parent
    widget.pop('children', None)
    for key in ('dynamicBindingPathList', 'dynamicTriggerPathList', 'dynamicPropertyPathList'):
        widget[key] = [
            entry for entry in widget.get(key, [])
            if entry['key'] in ('borderRadius', 'boxShadow', 'accentColor', 'buttonColor', 'fontFamily')
        ]
    for key in TRIGGERS:
        widget.pop(key, None)
    widget.pop('jsonPathKeys', None)
    widget['isVisible'] = True
    widget['isDisabled'] = False
    place(widget, row, height, left, right)
    return widget


def build_qr_js_source(page_name, spec):
    """Build the self-contained QrScanContext JSObject source for one page."""
    shared = (ROOT / 'appsmith/qr_scan_context.js').read_text()
    # Extract the policies map cleanly by evaluating the shared module in node.
    policy_json = subprocess.check_output(
        ['node', '-e', 'const m = require(process.argv[1]); console.log(JSON.stringify(m.QR_CONTEXT_POLICIES[process.argv[2]]));',
         str(ROOT / 'appsmith/qr_scan_context.js'), spec['interface_key']],
        text=True,
    ).strip()
    assert shared  # referenced as single source of truth
    prefix = spec['store_prefix']
    iface = spec['interface_key']
    table = spec['table']
    multi_select = 'true' if spec['multi_select'] else 'false'
    unsaved = spec['unsaved_expr']
    after_select = spec['after_select_js']
    after_clear = spec['after_clear_js']

    return f"""export default {{
  // Generated from appsmith/qr_scan_context.js for {page_name} (#204).
  // Compatible with future #91 Administration -> Settings (key: qr_context.{iface}).
  policy() {{
    return {policy_json};
  }},

  normalizeToken(value) {{
    return String(value || "").trim().toLowerCase().replace(/[^a-z0-9]/g, "");
  }},

  locationGroupFromName(name) {{
    const lower = String(name || "").trim().toLowerCase();
    if (!lower) return "unknown";
    if (["consumed", "retired", "compost", "expired", "contaminated", "invalid", "inviable"].some(t => lower.includes(t))) {{
      return "terminal";
    }}
    if (lower.includes("freeze dryer") || lower.includes("freeze-dryer")) return "freeze_dryer";
    if (lower.includes("freezer")) return "freezer";
    if (lower.includes("fridge") || lower.includes("refrigerat")) return "fridge";
    if (lower.includes("fruiting")) return "fruiting";
    if (lower.includes("dark room")) return "dark_room";
    if (["products storage", "product storage", "fulfillment", "shipping", "retail", "market"].some(t => lower.includes(t))) {{
      return "product_storage";
    }}
    if (["new", "receiving", "intake", "staging"].some(t => lower.includes(t))) return "new_lot";
    if (lower.includes("lab")) return "lab";
    return "other";
  }},

  inoculateSourceGroup(category) {{
    const norm = this.normalizeToken(category);
    if (norm === "lcflask" || norm === "lcsyringe") return "liquid_culture";
    return norm || "unknown";
  }},

  parseInput(raw) {{
    const text = String(raw || "").trim();
    if (!text) {{
      return {{ ok: false, error: "No Product or Lot identifier was entered or scanned." }};
    }}
    let decoded = text;
    try {{
      decoded = decodeURIComponent(text);
    }} catch (_e) {{
      decoded = text;
    }}
    const businessMatches = decoded.match(/\\b(?:PROD|LOT)-[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*\\b/gi) || [];
    const legacyMatches = decoded.match(/\\brec[A-Za-z0-9]{{14,}}\\b/g) || [];
    const uniqueByLower = new Map();
    for (const m of businessMatches) {{
      const upper = m.toUpperCase();
      const key = upper.toLowerCase();
      if (!uniqueByLower.has(key)) {{
        uniqueByLower.set(key, {{
          code: m,
          kindHint: upper.startsWith("PROD-") ? "product" : "lot",
        }});
      }}
    }}
    if (uniqueByLower.size === 0) {{
      for (const m of legacyMatches) {{
        const key = m.toLowerCase();
        if (!uniqueByLower.has(key)) {{
          uniqueByLower.set(key, {{ code: m, kindHint: "legacy" }});
        }}
      }}
    }}
    if (uniqueByLower.size === 0) {{
      return {{ ok: false, error: "Scanned or entered value does not contain a valid LOT-*, PROD-*, or legacy record identifier." }};
    }}
    if (uniqueByLower.size > 1) {{
      return {{ ok: false, error: "Ambiguous QR payload containing multiple distinct inventory identifiers." }};
    }}
    const only = Array.from(uniqueByLower.values())[0];
    return {{ ok: true, code: only.code, kindHint: only.kindHint, raw: text }};
  }},

  resolveDimensions(configuredOverride) {{
    const policy = this.policy();
    const allowed = new Set(policy.allowedDimensions || ["strain_id"]);
    const required = policy.requiredDimensions || ["strain_id"];
    let requested = null;
    if (configuredOverride && typeof configuredOverride === "object" && Array.isArray(configuredOverride.grouping_dimensions)) {{
      requested = configuredOverride.grouping_dimensions;
    }}
    if (!Array.isArray(requested) || requested.length === 0) {{
      return Array.from(policy.defaultDimensions || ["strain_id"]);
    }}
    const cleaned = [];
    for (const dim of requested) {{
      const key = String(dim || "").trim();
      if (!allowed.has(key)) return Array.from(policy.defaultDimensions || ["strain_id"]);
      if (!cleaned.includes(key)) cleaned.push(key);
    }}
    for (const req of required) {{
      if (!cleaned.includes(req)) cleaned.unshift(req);
    }}
    return cleaned;
  }},

  isTerminalLot(record) {{
    if (record?.retired_at) return true;
    const st = this.normalizeToken(record?.status);
    return ["consumed", "expired", "retired", "contaminated", "compost", "composted", "compose", "destroyed", "inviable", "deleted", "spoiled"].some(t => st.includes(t));
  }},

  numericOrNull(val) {{
    if (val === null || val === undefined || String(val).trim() === "") return null;
    const n = Number(val);
    return Number.isFinite(n) ? n : null;
  }},

  evaluateRecord(record) {{
    const policy = this.policy();
    if (!record || record.nocopk == null) {{
      return {{ ok: false, error: "Inventory record could not be resolved." }};
    }}
    const kind = this.normalizeToken(record.inventory_type) === "product" ? "product" : "lot";
    const label = record.lot_id || record.product_id || record.inventory_id || String(record.nocopk);
    if (!(policy.allowedEntityKinds || []).includes(kind)) {{
      const expected = (policy.allowedEntityKinds || []).map(k => (k === "product" ? "Product (PROD-*)" : "Lot (LOT-*)")).join(" or ");
      return {{ ok: false, error: `${{policy.label}} requires a ${{expected}} label; scanned ${{kind === "product" ? "Product" : "Lot"}} ${{label}}.` }};
    }}

    const normCat = this.normalizeToken(record.item_category_mat);
    const normStatus = this.normalizeToken(record.status);
    const strainId = this.numericOrNull(record.strain_id);
    const override = appsmith.store.{prefix}_qr_policy_override || null;
    const dimensions = this.resolveDimensions(override);

    if ("{iface}" === "harvest") {{
      if (!["fruitingblock", "cordycepssubstrate", "allinonebag"].includes(normCat)) {{
        return {{ ok: false, error: `${{label}} has category ${{record.item_category_mat || "(blank)"}}; Harvest requires fruiting_block, cordyceps_substrate, or all_in_one_bag.` }};
      }}
      if (this.isTerminalLot(record)) {{
        return {{ ok: false, error: `${{label}} is terminal/unavailable (${{record.status || "retired"}}) and cannot be harvested.` }};
      }}
      if (normStatus !== "fruiting") {{
        if (normStatus === "colonizing" && strainId) {{
          return {{
            ok: false,
            needsStateCorrection: true,
            recommendedStatus: "Fruiting",
            currentStatus: record.status || "Colonizing",
            error: `${{label}} is still recorded as ${{record.status || "Colonizing"}}; confirm changing its state to Fruiting before harvesting.`,
          }};
        }}
        return {{ ok: false, error: `${{label}} has status ${{record.status || "(blank)"}}; Harvest requires a currently Fruiting lot.` }};
      }}
      if (!strainId) {{
        return {{ ok: false, error: `${{label}} is missing a canonical strain and cannot establish a Harvest cohort.` }};
      }}
    }} else if ("{iface}" === "spawn_to_bulk") {{
      if (normCat !== "grain") {{
        return {{ ok: false, error: `${{label}} has category ${{record.item_category_mat || "(blank)"}}; Spawn to Bulk source scans require colonized grain spawn.` }};
      }}
      if (this.isTerminalLot(record)) {{
        return {{ ok: false, error: `${{label}} is terminal/unavailable (${{record.status || "retired"}}) and cannot be used as grain spawn.` }};
      }}
      if (!["colonizing", "colonized", "fullycolonized", "fridge", "colonizedfridge"].includes(normStatus)) {{
        return {{ ok: false, error: `${{label}} has status ${{record.status || "(blank)"}}; Spawn to Bulk requires colonized/fridge grain spawn.` }};
      }}
      if (!strainId) {{
        return {{ ok: false, error: `${{label}} is missing a canonical strain and cannot be used as colonized spawn.` }};
      }}
    }} else if ("{iface}" === "inoculate") {{
      if (!["grain", "lcflask", "lcsyringe", "plate", "agarflask", "untrackedsource"].includes(normCat)) {{
        return {{ ok: false, error: `${{label}} has category ${{record.item_category_mat || "(blank)"}}; not an eligible inoculation source category.` }};
      }}
      if (this.isTerminalLot(record)) {{
        return {{ ok: false, error: `${{label}} is terminal/unavailable (${{record.status || "retired"}}) and cannot be used as an inoculation source.` }};
      }}
      if (!["inoculated", "colonizing", "fullycolonized", "fridge", "coldshock"].includes(normStatus)) {{
        return {{ ok: false, error: `${{label}} has status ${{record.status || "(blank)"}}; not an eligible active inoculation source status.` }};
      }}
      if (["lcflask", "lcsyringe", "agarflask"].includes(normCat)) {{
        const vol = this.numericOrNull(record.remaining_volume_ml)
          ?? this.numericOrNull(record.lc_volume_ml)
          ?? this.numericOrNull(record.total_volume_ml)
          ?? 0;
        if (vol <= 0) {{
          return {{ ok: false, error: `${{label}} has no remaining liquid volume (${{vol}} mL) and cannot be used to inoculate.` }};
        }}
      }}
      if (!strainId) {{
        return {{ ok: false, error: `${{label}} is missing a canonical strain and cannot establish an Inoculate source cohort.` }};
      }}
    }} else if ("{iface}" === "draw_syringes") {{
      if (normCat !== "lcflask") {{
        return {{ ok: false, error: `${{label}} has category ${{record.item_category_mat || "(blank)"}}; Draw Syringes requires an LC flask (lc_flask).` }};
      }}
      if (this.isTerminalLot(record)) {{
        return {{ ok: false, error: `${{label}} is terminal/unavailable (${{record.status || "retired"}}) and cannot be drawn.` }};
      }}
      const allowedStatuses = ["planned", "sterilized", "pasteurized", "sealed", "inoculated", "spawned", "colonizing", "fullycolonized", "fridge", "coldshock", "fruiting", "frozen"];
      if (!allowedStatuses.includes(normStatus)) {{
        return {{ ok: false, error: `${{label}} has status ${{record.status || "(blank)"}}; not eligible for Draw Syringes.` }};
      }}
      const remVol = this.numericOrNull(record.remaining_volume_ml) ?? 0;
      if (remVol <= 0) {{
        return {{ ok: false, error: `${{label}} has 0 mL remaining volume and cannot be used to draw syringes.` }};
      }}
      if (!strainId) {{
        return {{ ok: false, error: `${{label}} is missing a canonical strain and cannot be used to draw syringes.` }};
      }}
    }}

    const context = {{
      active: true,
      interface_key: "{iface}",
      setting_key: policy.settingKey,
      scanned_kind: kind,
      scanned_nocopk: Number(record.nocopk),
      scanned_code: label,
      scanned_entity_key: `${{kind}}:${{Number(record.nocopk)}}`,
      strain_id: strainId,
      species_strain: record.species_strain || null,
      item_id: this.numericOrNull(record.item_id),
      item_category_mat: record.item_category_mat || null,
      source_group: "{iface}" === "inoculate" ? this.inoculateSourceGroup(record.item_category_mat) : null,
      status: record.status || null,
      location_id: this.numericOrNull(record.location_id ?? record.storage_location_id),
      location_name: record.location_name || record.storage_location || null,
      location_group: this.locationGroupFromName(record.location_name || record.storage_location || ""),
      tray_state: record.tray_state || null,
      grouping_dimensions: dimensions,
    }};
    return {{ ok: true, context }};
  }},

  activeContext() {{
    const ctx = appsmith.store.{prefix}_qr_context;
    return ctx && ctx.active === true ? ctx : null;
  }},

  isActive() {{
    return this.activeContext() !== null;
  }},

  hasUnsavedWork() {{
    return Boolean({unsaved});
  }},

  findRowIndex(rows, scannedKind, scannedNocopk) {{
    const targetId = Number(scannedNocopk);
    if (!Array.isArray(rows) || !Number.isFinite(targetId)) return -1;
    return rows.findIndex(row => {{
      if (!row) return false;
      const rowKind = this.normalizeToken(row.inventory_kind) === "product" || (row.product_id && !row.lot_id)
        ? "product"
        : "lot";
      if (scannedKind === "product") {{
        return rowKind === "product" && Number(row.product_nocopk ?? row.nocopk) === targetId;
      }}
      return rowKind === "lot" && Number(row.nocopk) === targetId;
    }});
  }},

  statusText() {{
    const err = appsmith.store.{prefix}_qr_error;
    if (err) return "QR error: " + err;
    const ctx = this.activeContext();
    if (!ctx) {{
      return "QR ready: scan a label or enter an ID (manual filters active).";
    }}
    const count = (qQrCandidates.data || []).length;
    const strainLabel = ctx.species_strain || (ctx.strain_id ? "Strain #" + ctx.strain_id : "No strain");
    if ("{iface}" === "products" && ctx.scanned_kind === "lot") {{
      return `QR context: Products from Lot ${{ctx.scanned_code}} (${{count}} linked product(s)). Select manually or Clear QR.`;
    }}
    return `QR context: ${{ctx.scanned_code}} (${{strainLabel}}) · ${{count}} compatible candidate(s).`;
  }},

  async onCodeDetected(rawValue) {{
    return this.processScan(rawValue, true);
  }},

  async lookupManual() {{
    return this.processScan(inpQrCode.text, false);
  }},

  async processScan(rawValue, fromScan) {{
    const scanned = fromScan === true;
    const parsed = this.parseInput(rawValue);
    if (!parsed.ok) {{
      await storeValue("{prefix}_qr_error", parsed.error);
      showAlert(parsed.error, "warning");
      return null;
    }}

    const code = parsed.code;
    const scanKey = code.toLowerCase();
    const now = Date.now();

    if (scanned) {{
      const lastKey = String(appsmith.store.{prefix}_qr_last_id || "");
      const lastAt = Number(appsmith.store.{prefix}_qr_last_at || 0);
      const procAt = Number(appsmith.store.{prefix}_qr_processing_at || 0);
      const processing = appsmith.store.{prefix}_qr_processing === true && (now - procAt) < 5000;
      if (processing || (lastKey === scanKey && (now - lastAt) < 2000)) {{
        return null;
      }}
      await storeValue("{prefix}_qr_processing", true);
      await storeValue("{prefix}_qr_processing_at", now);
      await storeValue("{prefix}_qr_last_id", scanKey);
      await storeValue("{prefix}_qr_last_at", now);
    }}

    const currentCtx = this.activeContext();
    const sameActive = currentCtx && String(currentCtx.scanned_code || "").toLowerCase() === scanKey;
    if (!sameActive && this.hasUnsavedWork()) {{
      const pendingKey = String(appsmith.store.{prefix}_qr_pending_replace || "");
      const pendingAt = Number(appsmith.store.{prefix}_qr_pending_replace_at || 0);
      if (pendingKey !== scanKey || (now - pendingAt) > 15000) {{
        await storeValue("{prefix}_qr_pending_replace", scanKey);
        await storeValue("{prefix}_qr_pending_replace_at", now);
        if (scanned) {{
          await storeValue("{prefix}_qr_processing", false);
          await storeValue("{prefix}_qr_processing_at", 0);
        }}
        showAlert(
          `You have additional selections or unsaved entries. Scan or submit ${{code}} again within 15s to replace the current context.`,
          "warning"
        );
        return null;
      }}
    }}
    await storeValue("{prefix}_qr_pending_replace", "");
    await storeValue("{prefix}_qr_pending_replace_at", 0);

    const seq = (Number(appsmith.store.{prefix}_qr_seq) || 0) + 1;
    await storeValue("{prefix}_qr_seq", seq);
    await storeValue("{prefix}_qr_error", "");

    try {{
      await inpQrCode.setValue(code);
      const resolved = await qQrResolveRecord.run({{ code }});
      if (Number(appsmith.store.{prefix}_qr_seq) !== seq) return null;

      if (!Array.isArray(resolved) || resolved.length === 0) {{
        const msg = `Record not found for QR code: ${{code}}`;
        await storeValue("{prefix}_qr_error", msg);
        showAlert(msg, "error");
        return null;
      }}
      if (resolved.length > 1) {{
        const msg = `Ambiguous identifier ${{code}} matched multiple records; resolve the duplicate before continuing.`;
        await storeValue("{prefix}_qr_error", msg);
        showAlert(msg, "error");
        return null;
      }}

      const evaluation = this.evaluateRecord(resolved[0]);
      if (!evaluation.ok) {{
        if ("{iface}" === "harvest" && evaluation.needsStateCorrection === true && typeof LotsHarvest !== "undefined" && typeof LotsHarvest.promptStateCorrectionForQr === "function") {{
          await LotsHarvest.promptStateCorrectionForQr(resolved[0], code);
          return null;
        }}
        await storeValue("{prefix}_qr_error", evaluation.error);
        showAlert(evaluation.error, "warning");
        return null;
      }}

      const ctx = evaluation.context;
      const candidates = await qQrCandidates.run({{ contextJson: JSON.stringify(ctx) }});
      if (Number(appsmith.store.{prefix}_qr_seq) !== seq) return null;

      await storeValue("{prefix}_qr_context", ctx);
      await resetWidget("{table}", false);

      if ("{iface}" === "products" && ctx.scanned_kind === "lot") {{
        if (!Array.isArray(candidates) || candidates.length === 0) {{
          showAlert(`No Products found linked to Lot ${{ctx.scanned_code}}.`, "info");
        }} else {{
          showAlert(`Loaded ${{candidates.length}} Product(s) originating from Lot ${{ctx.scanned_code}}. Select manually.`, "success");
        }}
        return ctx;
      }}

      const idx = this.findRowIndex(candidates || [], ctx.scanned_kind, ctx.scanned_nocopk);
      if (idx < 0) {{
        const msg = `${{ctx.scanned_code}} did not appear in eligible candidates after refresh.`;
        await storeValue("{prefix}_qr_error", msg);
        showAlert(msg, "warning");
        return null;
      }}

      if ({multi_select}) {{
        await {table}.setSelectedRowIndices([idx]);
      }} else if (typeof {table}.setSelectedRowIndex === "function") {{
        await {table}.setSelectedRowIndex(idx);
      }} else {{
        await {table}.setSelectedRowIndices([idx]);
      }}
      {after_select}
      showAlert(`Scanned ${{ctx.scanned_code}} (${{(candidates || []).length}} compatible candidate(s)).`, "success");
      return ctx;
    }} catch (e) {{
      const msg = e?.message || String(e);
      await storeValue("{prefix}_qr_error", msg);
      showAlert(msg, "error");
      return null;
    }} finally {{
      if (scanned) {{
        await storeValue("{prefix}_qr_processing", false);
        await storeValue("{prefix}_qr_processing_at", 0);
      }}
    }}
  }},

  async completeAfterStateCorrection(code, savedForm) {{
    const resolved = await qQrResolveRecord.run({{ code }});
    if (!Array.isArray(resolved) || resolved.length !== 1) {{
      const msg = `Could not refresh ${{code}} after state correction.`;
      await storeValue("{prefix}_qr_error", msg);
      showAlert(msg, "error");
      return null;
    }}
    const evaluation = this.evaluateRecord(resolved[0]);
    if (!evaluation.ok) {{
      await storeValue("{prefix}_qr_error", evaluation.error);
      showAlert(evaluation.error, "warning");
      return null;
    }}
    const ctx = evaluation.context;
    const candidates = await qQrCandidates.run({{ contextJson: JSON.stringify(ctx) }});
    await storeValue("{prefix}_qr_context", ctx);
    await storeValue("{prefix}_qr_error", "");
    await resetWidget("{table}", false);
    const idx = this.findRowIndex(candidates || [], ctx.scanned_kind, ctx.scanned_nocopk);
    if (idx >= 0) {{
      if ({multi_select}) {{
        await {table}.setSelectedRowIndices([idx]);
      }} else if (typeof {table}.setSelectedRowIndex === "function") {{
        await {table}.setSelectedRowIndex(idx);
      }} else {{
        await {table}.setSelectedRowIndices([idx]);
      }}
    }}
    if ("{iface}" === "harvest" && typeof LotsHarvest !== "undefined" && typeof LotsHarvest.onSelectionChanged === "function") {{
      await LotsHarvest.onSelectionChanged([ctx.scanned_nocopk], {{ preserveForm: true, savedForm }});
    }}
    return ctx;
  }},

  async clearSilently() {{
    const seq = (Number(appsmith.store.{prefix}_qr_seq) || 0) + 1;
    await storeValue("{prefix}_qr_seq", seq);
    await storeValue("{prefix}_qr_context", null);
    await storeValue("{prefix}_qr_error", "");
    await storeValue("{prefix}_qr_pending_replace", "");
    await storeValue("{prefix}_qr_pending_replace_at", 0);
    await inpQrCode.setValue("");
  }},

  async clearContext() {{
    await this.clearSilently();
    {after_clear}
    showAlert("QR context cleared; ordinary manual filters restored.", "info");
  }},
}};
"""


def update_collection_source(app, page_name, collection_name, source_text):
    methods = json.loads(subprocess.check_output(['node', '-e', r"""
const input = process.argv[1].replace('export default', '').replace(/;\s*$/, '');
const entries = Object.entries(Function('return (' + input + ')')());
console.log(JSON.stringify(Object.fromEntries(entries.filter(([, v]) => typeof v === 'function').map(([name, v]) =>
  [name, v.toString().replace(/^(async )?[A-Za-z]+\(/, (_, prefix) => (prefix || '') + 'function (')]))));
""", source_text], text=True))
    prefix = f'{page_name}_{collection_name}'
    collections = {entry['id']: entry for entry in app['actionCollectionList']}
    collection = collections.get(prefix)
    if collection is None:
        collection = copy.deepcopy(collections['Shipment Preparation_ShippingOps'])
        collection.update(id=prefix, gitSyncId=git_sync_id('collection', prefix))
        app['actionCollectionList'].append(collection)
    for state in ('unpublishedCollection', 'publishedCollection'):
        collection[state].update(name=collection_name, pageId=page_name, body=source_text)
    actions = {entry['id']: entry for entry in app['actionList']}
    app['actionList'] = [
        a for a in app['actionList']
        if not a['id'].startswith(prefix + '.') or a['id'].split('.')[-1] in methods
    ]
    for name, body in methods.items():
        identity = f'{prefix}.{name}'
        act = actions.get(identity)
        created = act is None
        if created:
            act = copy.deepcopy(actions['Shipment Preparation_ShippingOps.refresh'])
            act.update(id=identity, gitSyncId=git_sync_id('action', identity))
            app['actionList'].append(act)
        args = re.match(r'(?:async )?function\s*\(([^)]*)\)', body).group(1)
        js_args = [{'name': arg.split('=', 1)[0].strip()} for arg in args.split(',') if arg.strip()]
        for state in ('unpublishedAction', 'publishedAction'):
            definition = act[state]
            definition.update(
                name=name,
                fullyQualifiedName=f'{collection_name}.{name}',
                pageId=page_name,
                collectionId=prefix,
            )
            definition['actionConfiguration']['body'] = body
            definition['actionConfiguration']['jsArguments'] = copy.deepcopy(js_args)
            if created:
                definition.update(runBehaviour='MANUAL', userSetOnLoad=False)
                definition.pop('createdAt', None)
            definition['jsonPathKeys'] = [body]


def patch_existing_collection_line(app, collection_id, method_name, old_snippet, new_snippet):
    collection = next(c for c in app['actionCollectionList'] if c['id'] == collection_id)
    for state in ('unpublishedCollection', 'publishedCollection'):
        body = collection[state]['body']
        if new_snippet not in body:
            assert old_snippet in body, f'Missing expected snippet in {collection_id}.{state}'
            collection[state]['body'] = body.replace(old_snippet, new_snippet, 1)
    act = next(a for a in app['actionList'] if a['id'] == f'{collection_id}.{method_name}')
    for state in ('unpublishedAction', 'publishedAction'):
        body = act[state]['actionConfiguration']['body']
        if new_snippet not in body:
            assert old_snippet in body, f'Missing expected snippet in {collection_id}.{method_name}.{state}'
            updated = body.replace(old_snippet, new_snippet, 1)
            act[state]['actionConfiguration']['body'] = updated
            act[state]['jsonPathKeys'] = [updated]


def render_page_qr(app, page_name, spec, templates):
    pg = page(app, page_name)
    for state in PAGE_STATES:
        root = pg[state]['layouts'][0]['dsl']
        root['children'] = [w for w in root['children'] if w['widgetName'] not in QR_WIDGETS]
        children = root['children']

        # Shift existing non-modal widgets starting below row 9 down cleanly so rows 9..16 are open.
        # Idempotent: only shifts when the minimum topRow of below-title widgets is < 17.
        below = [
            w for w in children
            if w.get('type') != 'MODAL_WIDGET'
            and w.get('widgetName') != 'navMainNavigation'
            and w.get('topRow', 0) >= spec['shift_from']
        ]
        if below:
            min_top = min(w['topRow'] for w in below)
            if min_top < 17:
                delta = 17 - min_top
                for w in below:
                    place(w, w['topRow'] + delta, w['bottomRow'] - w['topRow'], w['leftColumn'], w['rightColumn'])
                max_bottom = max(w['bottomRow'] for w in children if w.get('type') != 'MODAL_WIDGET')
                root['bottomRow'] = max(root.get('bottomRow', 0), (max_bottom + 6) * 10)
                root['minHeight'] = max(root.get('minHeight', 0), (max_bottom + 6) * 10)

        scanner = make_widget(
            templates['scanner'][state], page_name, 'scnQrScan', root['widgetId'],
            10, 4, 0, 11, label=spec['scan_label'], scannerLayout='CLICK_TO_SCAN',
        )
        set_trigger(scanner, 'onCodeDetected', 'QrScanContext.onCodeDetected(scnQrScan.value)')

        inp = make_widget(
            templates['input'][state], page_name, 'inpQrCode', root['widgetId'],
            9, 7, 11, 27, label='Scan or Enter ID', defaultText='',
            inputType='TEXT', placeholderText=spec['placeholder'],
        )
        set_trigger(inp, 'onSubmit', 'QrScanContext.lookupManual()')

        btn_find = make_widget(
            templates['button'][state], page_name, 'btnQrLookup', root['widgetId'],
            11, 4, 27, 34, text='Find',
        )
        set_trigger(btn_find, 'onClick', 'QrScanContext.lookupManual()')

        btn_clear = make_widget(
            templates['button'][state], page_name, 'btnQrClear', root['widgetId'],
            11, 4, 34, 42, text='Clear QR',
        )
        set_bind(btn_clear, 'isDisabled', '!QrScanContext.isActive()')
        set_trigger(btn_clear, 'onClick', 'QrScanContext.clearContext()')

        status = make_widget(
            templates['text'][state], page_name, 'txtQrContext', root['widgetId'],
            9, 7, 42, 64,
        )
        status.update(dynamicHeight='FIXED', overflow='SCROLL', fontSize='0.875rem', fontStyle='')
        set_bind(status, 'text', 'QrScanContext.statusText()')

        children.extend([scanner, inp, btn_find, btn_clear, status])

        if spec['table_data'] is not None:
            tbl = named(children, spec['table'])
            set_bind(tbl, 'tableData', spec['table_data'])

        # Clear QR context cleanly when an operator presses manual quick-filter buttons on Lots / Products.
        if page_name == 'Lots':
            for btn_name, method in (
                ('btnInoculableLots', 'showinoculable'),
                ('btnColonizingLots', 'showcolonizing'),
                ('btnLotsInFridge', 'showrefrigerated'),
                ('btnFruitingLots', 'showfruiting'),
                ('btnRetiredLots', 'showretired'),
            ):
                set_trigger(named(children, btn_name), 'onClick', f'QrScanContext.clearSilently().then(() => LotsPage.{method}())')
        elif page_name == 'Products':
            set_trigger(named(children, 'btnShowFreshTrays'), 'onClick', 'QrScanContext.clearSilently().then(() => ProductsPage.showFreshTrays())')
            set_trigger(named(children, 'btnShowFreezerTrays'), 'onClick', 'QrScanContext.clearSilently().then(() => ProductsPage.showFreezerTrays())')
            set_trigger(named(children, 'btnProductsRefresh'), 'onClick', 'QrScanContext.clearSilently().then(() => ProductsPage.refresh())')

    configure_query(app, page_name, 'qQrResolveRecord', RESOLVE_SQL, spec['template_action'])
    configure_query(app, page_name, 'qQrCandidates', CANDIDATE_SQL[page_name], spec['template_action'])
    update_collection_source(app, page_name, 'QrScanContext', build_qr_js_source(page_name, spec))


def render_qr_scanning(original):
    app = copy.deepcopy(original)
    reconcile = page(app, 'Inventory - Reconcile')
    harvest = page(app, 'Harvest')
    templates = {'scanner': {}, 'input': {}, 'button': {}, 'text': {}}
    for state in PAGE_STATES:
        rec_children = reconcile[state]['layouts'][0]['dsl']['children']
        har_children = harvest[state]['layouts'][0]['dsl']['children']
        templates['scanner'][state] = named(rec_children, 'scnReconInventory')
        templates['input'][state] = named(har_children, 'inpHarvestWeightG')
        templates['button'][state] = named(har_children, 'btnRefreshSources')
        templates['text'][state] = named(har_children, 'txtHarvestContent')

    # Extend Lab - Inoculate qSourceLotsSearch to project canonical strain_id and location_id (#204).
    configure_query(app, 'Lab - Inoculate', 'qSourceLotsSearch', INOCULATE_SOURCE_SEARCH_SQL, 'qSourceLotsSearch')
    inoc_src = action(app, 'Lab - Inoculate', 'qSourceLotsSearch')
    for state in ('unpublishedAction', 'publishedAction'):
        inoc_src[state].update(runBehaviour='AUTOMATIC', userSetOnLoad=True)

    # Ensure LotsPage.lotsTableOriginalRow and LotsInoculate.selectedInocSourceLot inspect qQrCandidates when QR context is active.
    patch_existing_collection_line(
        app,
        'Lots_LotsPage',
        'lotsTableOriginalRow',
        'return (qLots.data || []).find(r => String(r.nocopk) === String(id))',
        'return (appsmith.store.lots_qr_context?.active ? (qQrCandidates.data || []) : (qLots.data || [])).find(r => String(r.nocopk) === String(id))',
    )
    patch_existing_collection_line(
        app,
        'Lab - Inoculate_LotsInoculate',
        'selectedInocSourceLot',
        'const visible = (qSourceLotsSearch.data || []).some(r => Number(r?.nocopk) === selectedId);',
        'const sourceRows = appsmith.store.inoc_qr_context?.active ? (qQrCandidates.data || []) : (qSourceLotsSearch.data || []);\n    const visible = sourceRows.some(r => Number(r?.nocopk) === selectedId);',
    )

    for page_name, spec in PAGE_SPECS.items():
        render_page_qr(app, page_name, spec, templates)

    return app


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', type=Path, default=ROOT / 'appsmith/MushroomProcess.json')
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    rendered = render_qr_scanning(json.loads(args.source.read_text()))
    args.output.write_text(json.dumps(rendered, indent=2, ensure_ascii=False) + '\n')

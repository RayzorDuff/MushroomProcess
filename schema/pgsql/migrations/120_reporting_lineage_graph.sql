-- 120_reporting_lineage_graph.sql
-- Issue #88 phases 1-2: a canonical directed lineage-edge interface and a
-- bounded recursive graph traversal for Reporting.
--
-- Read-only and additive. Nothing here writes domain state, and no existing
-- Reporting object changes: Lifecycle Trace, the adjacent lineage table and
-- Cohort analytics keep their current contracts.
--
-- Design boundaries:
--   * Edges come from the explicit relationships that #87/#57 already expose in
--     public.v_reporting_lot_lineage, plus the explicit merged-tray Product
--     relationship recorded by mp_lots_harvest/merge. No relationship is
--     inferred from a shared strain, Item, recipe or date, and historical
--     self-links stay excluded.
--   * MushroomProcess has no separate Harvest entity. A flush is recorded on
--     the resulting Product (harvested_at, harvest_flush_no, harvest_weight_g)
--     and on the block's Harvest events, so the graph carries that evidence on
--     the Product node instead of inventing a Harvest node.
--   * Traversal safeguards (depth, total nodes, children expanded per parent)
--     are administrator policy in the canonical #91 settings registry. A caller
--     may ask for less than the configured ceiling, never more.
--   * Node metrics are the #87 lifecycle measures; the graph never recalculates
--     them.

BEGIN;
SET LOCAL lock_timeout = '10s';
SELECT pg_advisory_xact_lock(520120);

DO $prerequisites$
BEGIN
  IF to_regclass('public.v_reporting_lot_lifecycle') IS NULL
     OR to_regclass('public.v_reporting_lot_lineage') IS NULL
     OR to_regclass('public._m2m_products_products_merge_tray_products') IS NULL
     OR to_regclass('public.products') IS NULL
     OR to_regprocedure('public.mp_setting_register(text,text,text,text,text,jsonb,jsonb,numeric,numeric,jsonb,boolean,boolean,integer,text,text)') IS NULL
     OR to_regprocedure('public.mp_setting_get_integer(text,integer)') IS NULL THEN
    RAISE EXCEPTION '120_reporting_lineage_graph requires migrations 036, 037, 043 and 108';
  END IF;
  IF to_regclass('public.v_reporting_lineage_edges') IS NOT NULL THEN
    RAISE EXCEPTION '120_reporting_lineage_graph is already installed';
  END IF;
END
$prerequisites$;

-- ---------------------------------------------------------------------------
-- 1. Node classification
-- ---------------------------------------------------------------------------
-- The node type is presentation only: it decides the shape and colour of a
-- node. It is derived from the canonical Item category so that a category added
-- later degrades to the generic value instead of breaking the graph.
CREATE FUNCTION public.mp_reporting_lineage_node_type(p_entity_type text, p_item_category text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path = pg_catalog, pg_temp
AS $$
  SELECT CASE
    WHEN lower(btrim(COALESCE(p_entity_type, ''))) = 'product' THEN 'product'
    WHEN lower(btrim(COALESCE(p_entity_type, ''))) <> 'lot' THEN 'unknown'
    ELSE CASE regexp_replace(lower(btrim(COALESCE(p_item_category, ''))), '[^a-z0-9]', '', 'g')
      WHEN 'grain' THEN 'grain'
      WHEN 'substrate' THEN 'substrate'
      WHEN 'fruitingblock' THEN 'fruiting_block'
      WHEN 'lcsyringe' THEN 'lc_syringe'
      WHEN 'lcflask' THEN 'lc_flask'
      WHEN 'agar' THEN 'agar'
      WHEN 'plate' THEN 'agar'
      WHEN 'culture' THEN 'culture'
      WHEN 'freezertray' THEN 'tray'
      WHEN 'extractionbatch' THEN 'extraction_batch'
      ELSE 'lot'
    END
  END;
$$;

COMMENT ON FUNCTION public.mp_reporting_lineage_node_type(text, text) IS
  'Issue #88: presentation node type for a lineage graph node, derived from the canonical Item category. Unknown categories fall back to the generic lot node.';

-- ---------------------------------------------------------------------------
-- 2. Canonical lineage node interface
-- ---------------------------------------------------------------------------
-- One row per entity that can appear in the graph, carrying the #87 lifecycle
-- measures rather than recomputing them.
CREATE VIEW public.v_reporting_lineage_nodes AS
SELECT
  'lot:' || l.lot_nocopk::text AS node_key,
  'lot'::text AS entity_type,
  l.lot_nocopk AS entity_nocopk,
  l.lot_id AS entity_id,
  public.mp_reporting_lineage_node_type('lot', l.item_category) AS node_type,
  l.lot_id AS label,
  l.item_name AS subtitle,
  l.item_name,
  l.item_category,
  l.species_strain AS strain,
  l.status,
  l.location_name,
  l.data_origin,
  l.lifecycle_start_at,
  l.inoculated_at,
  l.fully_colonized_at,
  l.spawned_at,
  l.fruiting_start_at,
  l.first_harvest_at,
  l.last_harvest_at,
  l.contaminated_at,
  l.terminal_at,
  l.terminal_reason,
  (l.contaminated_at IS NOT NULL) AS contaminated,
  l.days_inoculation_to_fully_colonized,
  l.days_spawn_to_fruiting,
  l.days_in_fruiting,
  l.flush_count,
  l.first_flush_g,
  l.total_harvest_g,
  NULL::timestamp without time zone AS harvested_at,
  NULL::numeric AS harvest_flush_no,
  NULL::numeric AS harvest_weight_g,
  NULL::text AS tray_state,
  NULL::date AS pack_date,
  NULL::date AS use_by,
  l.quality_flags
FROM public.v_reporting_lot_lifecycle l

UNION ALL

SELECT
  'product:' || p.nocopk::text,
  'product'::text,
  p.nocopk,
  p.product_id,
  'product'::text,
  p.product_id,
  COALESCE(NULLIF(p.name_mat, ''), i.name),
  COALESCE(NULLIF(p.name_mat, ''), i.name),
  COALESCE(NULLIF(p.item_category_mat, ''), i.category),
  s.species_strain,
  COALESCE(NULLIF(btrim(p.tray_state), ''), loc.name, 'Product'),
  loc.name,
  NULL::text,
  COALESCE(p.harvested_at, p.pack_date::timestamp, p.nc_created_at),
  NULL::timestamp without time zone,
  NULL::timestamp without time zone,
  NULL::timestamp without time zone,
  NULL::timestamp without time zone,
  NULL::timestamp without time zone,
  NULL::timestamp without time zone,
  NULL::timestamp without time zone,
  NULL::timestamp without time zone,
  NULL::text,
  false,
  NULL::numeric,
  NULL::numeric,
  NULL::numeric,
  NULL::bigint,
  NULL::numeric,
  NULL::numeric,
  p.harvested_at,
  p.harvest_flush_no,
  COALESCE(p.harvest_weight_g, p.net_weight_g),
  p.tray_state,
  p.pack_date,
  p.use_by,
  NULL::text[]
FROM public.products p
LEFT JOIN public.items i ON i.nocopk = p.item_id
LEFT JOIN public.strains s ON s.nocopk = p.strain_id
LEFT JOIN public.locations loc ON loc.nocopk = p.storage_location_id;

COMMENT ON VIEW public.v_reporting_lineage_nodes IS
  'Issue #88: one row per Lot or Product that can appear in the production lineage graph, carrying the existing #87 lifecycle measures. Read-only.';

-- ---------------------------------------------------------------------------
-- 3. Canonical directed lineage edge interface
-- ---------------------------------------------------------------------------
-- Every row is one explicit directed relationship, oriented in production
-- order (the earlier entity is the source). Duplicate semantic edges are
-- collapsed; self-links are already excluded upstream.
CREATE VIEW public.v_reporting_lineage_edges AS
WITH directed AS (
  -- Lot -> Lot and Lot -> Product edges are the downstream half of the
  -- existing adjacent lineage interface, which already excludes self-links.
  SELECT
    e.relationship_type,
    e.relationship_label,
    'lot'::text AS source_entity_type,
    e.lot_nocopk AS source_nocopk,
    e.related_entity_type AS target_entity_type,
    e.related_nocopk AS target_nocopk,
    e.input_age_at_use_days
  FROM public.v_reporting_lot_lineage e
  WHERE e.direction = 'downstream'

  UNION ALL

  -- Product -> Lot: an explicitly returned Lot created from a packaged Product
  -- (#57). The adjacent interface exposes this only from the Lot side.
  SELECT
    'returned_lot'::text,
    'Returned to lot'::text,
    'product'::text,
    e.related_nocopk,
    'lot'::text,
    e.lot_nocopk,
    NULL::numeric
  FROM public.v_reporting_lot_lineage e
  WHERE e.direction = 'upstream'
    AND e.relationship_type = 'source_product'

  UNION ALL

  -- Product -> Product: explicit merged tray provenance recorded when trays are
  -- merged. products1_id is the consumed source, products_id the merged result.
  SELECT
    'merged_into_product'::text,
    'Merged into product'::text,
    'product'::text,
    j.products1_id,
    'product'::text,
    j.products_id,
    NULL::numeric
  FROM public._m2m_products_products_merge_tray_products j
  WHERE j.products1_id IS DISTINCT FROM j.products_id
)
SELECT DISTINCT ON (d.source_entity_type, d.source_nocopk, d.target_entity_type, d.target_nocopk, d.relationship_type)
  d.relationship_type,
  d.relationship_label,
  src.node_key AS source_key,
  d.source_entity_type,
  d.source_nocopk,
  src.entity_id AS source_id,
  src.node_type AS source_node_type,
  src.item_name AS source_item_name,
  src.item_category AS source_item_category,
  src.strain AS source_strain,
  tgt.node_key AS target_key,
  d.target_entity_type,
  d.target_nocopk,
  tgt.entity_id AS target_id,
  tgt.node_type AS target_node_type,
  tgt.item_name AS target_item_name,
  tgt.item_category AS target_item_category,
  tgt.strain AS target_strain,
  -- When the relationship happened, from the existing canonical timestamps.
  CASE d.relationship_type
    WHEN 'grain_input' THEN tgt.spawned_at
    WHEN 'substrate_input' THEN tgt.spawned_at
    WHEN 'source_lot' THEN COALESCE(tgt.inoculated_at, tgt.lifecycle_start_at)
    WHEN 'parent_lot' THEN tgt.lifecycle_start_at
    WHEN 'product_origin_lot' THEN tgt.lifecycle_start_at
    WHEN 'origin_product' THEN COALESCE(tgt.harvested_at, tgt.pack_date::timestamp)
    WHEN 'returned_lot' THEN tgt.lifecycle_start_at
    WHEN 'merged_into_product' THEN COALESCE(tgt.harvested_at, tgt.pack_date::timestamp)
    ELSE NULL
  END AS edge_at,
  d.input_age_at_use_days,
  -- Substrate is optional in the default biological view because it turns the
  -- tree into a multi-parent graph.
  (d.relationship_type = 'substrate_input') AS is_substrate_edge,
  (d.target_entity_type = 'product' OR d.source_entity_type = 'product') AS involves_product,
  jsonb_strip_nulls(jsonb_build_object(
    'input_age_at_use_days', d.input_age_at_use_days,
    'target_flush_no', tgt.harvest_flush_no,
    'target_harvest_weight_g', tgt.harvest_weight_g
  )) AS edge_metadata
FROM directed d
JOIN public.v_reporting_lineage_nodes src
  ON src.entity_type = d.source_entity_type AND src.entity_nocopk = d.source_nocopk
JOIN public.v_reporting_lineage_nodes tgt
  ON tgt.entity_type = d.target_entity_type AND tgt.entity_nocopk = d.target_nocopk
WHERE NOT (d.source_entity_type = d.target_entity_type AND d.source_nocopk = d.target_nocopk)
ORDER BY
  d.source_entity_type, d.source_nocopk, d.target_entity_type, d.target_nocopk, d.relationship_type;

COMMENT ON VIEW public.v_reporting_lineage_edges IS
  'Issue #88: canonical directed production lineage edges built only from explicit MushroomProcess relationships (#87/#57 adjacent lineage plus explicit merged-tray Product provenance). Self-links and duplicate semantic edges are excluded; nothing is inferred from shared strain, Item or dates.';

-- ---------------------------------------------------------------------------
-- 4. Traversal safeguards as administrator policy (#91 registry)
-- ---------------------------------------------------------------------------
SELECT public.mp_setting_register(
  p_setting_key         => 'reporting.lineage_graph_max_depth',
  p_setting_group       => 'Reporting',
  p_display_name        => 'Lineage graph maximum depth',
  p_description         => 'Largest lineage depth the production lineage graph will traverse from the selected entity. A request may ask for less, never more.',
  p_value_type          => 'integer',
  p_default_value_json  => '4'::jsonb,
  p_allowed_values      => NULL,
  p_min_value           => 1,
  p_max_value           => 12,
  p_validation_schema   => NULL,
  p_admin_editable      => true,
  p_restart_required    => false,
  p_sort_order          => 10,
  p_implementation_status => 'implemented',
  p_registered_by       => 'migration 120_reporting_lineage_graph'
);

SELECT public.mp_setting_register(
  p_setting_key         => 'reporting.lineage_graph_max_nodes',
  p_setting_group       => 'Reporting',
  p_display_name        => 'Lineage graph maximum nodes',
  p_description         => 'Largest number of nodes one lineage graph response may contain. Further descendants are reported as omitted rather than returned.',
  p_value_type          => 'integer',
  p_default_value_json  => '200'::jsonb,
  p_allowed_values      => NULL,
  p_min_value           => 10,
  p_max_value           => 2000,
  p_validation_schema   => NULL,
  p_admin_editable      => true,
  p_restart_required    => false,
  p_sort_order          => 20,
  p_implementation_status => 'implemented',
  p_registered_by       => 'migration 120_reporting_lineage_graph'
);

SELECT public.mp_setting_register(
  p_setting_key         => 'reporting.lineage_graph_max_children',
  p_setting_group       => 'Reporting',
  p_display_name        => 'Lineage graph children expanded per node',
  p_description         => 'How many children of one node the lineage graph expands automatically. The rest are counted as hidden descendants the operator can expand.',
  p_value_type          => 'integer',
  p_default_value_json  => '25'::jsonb,
  p_allowed_values      => NULL,
  p_min_value           => 1,
  p_max_value           => 200,
  p_validation_schema   => NULL,
  p_admin_editable      => true,
  p_restart_required    => false,
  p_sort_order          => 30,
  p_implementation_status => 'implemented',
  p_registered_by       => 'migration 120_reporting_lineage_graph'
);

-- ---------------------------------------------------------------------------
-- 5. Bounded recursive graph traversal
-- ---------------------------------------------------------------------------
-- Breadth-first from one root, one level at a time, so that per-parent fan-out
-- can be limited deterministically and the hidden remainder counted. Visited
-- nodes are never expanded twice, which also makes historical cycles safe.
CREATE FUNCTION public.mp_reporting_lineage_graph(
  p_root_type text,
  p_root_id text,
  p_direction text DEFAULT 'both',
  p_max_depth integer DEFAULT NULL,
  p_max_nodes integer DEFAULT NULL,
  p_max_children integer DEFAULT NULL,
  p_include_substrate boolean DEFAULT false,
  p_include_products boolean DEFAULT true
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog, public, pg_temp
AS $function$
DECLARE
  v_root_type text := lower(btrim(COALESCE(p_root_type, '')));
  v_root_id text := btrim(COALESCE(p_root_id, ''));
  v_direction text := lower(btrim(COALESCE(NULLIF(btrim(p_direction), ''), 'both')));
  v_policy_depth integer := public.mp_setting_get_integer('reporting.lineage_graph_max_depth', 4);
  v_policy_nodes integer := public.mp_setting_get_integer('reporting.lineage_graph_max_nodes', 200);
  v_policy_children integer := public.mp_setting_get_integer('reporting.lineage_graph_max_children', 25);
  v_max_depth integer;
  v_max_nodes integer;
  v_max_children integer;
  v_include_substrate boolean := COALESCE(p_include_substrate, false);
  v_include_products boolean := COALESCE(p_include_products, true);
  v_root record;
  v_root_key text;
  v_visited text[];
  v_frontier text[];
  v_next text[];
  v_edges jsonb := '[]'::jsonb;
  v_depth integer;
  v_pass text;
  v_passes text[];
  v_truncated boolean := false;
  v_reasons text[] := '{}'::text[];
  v_depth_reached boolean := false;
  v_node_depth jsonb := '{}'::jsonb;
  v_omitted jsonb := '{}'::jsonb;
  v_level jsonb;
  v_child text;
  v_hidden bigint;
BEGIN
  IF v_root_type NOT IN ('lot', 'product') THEN
    RAISE EXCEPTION 'Lineage graph root type must be lot or product, not %',
      COALESCE(NULLIF(v_root_type, ''), '(blank)') USING ERRCODE = '22023';
  END IF;
  IF v_root_id = '' THEN
    RAISE EXCEPTION 'Lineage graph requires a root identifier' USING ERRCODE = '22023';
  END IF;
  IF v_direction NOT IN ('upstream', 'downstream', 'both') THEN
    RAISE EXCEPTION 'Lineage graph direction must be upstream, downstream or both, not %',
      v_direction USING ERRCODE = '22023';
  END IF;
  IF p_max_depth IS NOT NULL AND p_max_depth < 1 THEN
    RAISE EXCEPTION 'Lineage graph depth must be at least 1' USING ERRCODE = '22023';
  END IF;
  IF p_max_nodes IS NOT NULL AND p_max_nodes < 1 THEN
    RAISE EXCEPTION 'Lineage graph node limit must be at least 1' USING ERRCODE = '22023';
  END IF;
  IF p_max_children IS NOT NULL AND p_max_children < 1 THEN
    RAISE EXCEPTION 'Lineage graph children limit must be at least 1' USING ERRCODE = '22023';
  END IF;

  -- Administrator policy is a ceiling, never raised by a caller.
  v_max_depth := least(COALESCE(p_max_depth, v_policy_depth), v_policy_depth);
  v_max_nodes := least(COALESCE(p_max_nodes, v_policy_nodes), v_policy_nodes);
  v_max_children := least(COALESCE(p_max_children, v_policy_children), v_policy_children);

  SELECT n.* INTO v_root
  FROM public.v_reporting_lineage_nodes n
  WHERE n.entity_type = v_root_type
    AND lower(n.entity_id) = lower(v_root_id)
  ORDER BY n.entity_nocopk
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'status', 'not_found',
      'message', format('No %s matches %L.', v_root_type, v_root_id),
      'root', NULL,
      'nodes', '[]'::jsonb,
      'edges', '[]'::jsonb,
      'node_count', 0,
      'edge_count', 0,
      'truncated', false,
      'truncation_reasons', '[]'::jsonb,
      'direction', v_direction,
      'limits', jsonb_build_object('max_depth', v_max_depth, 'max_nodes', v_max_nodes, 'max_children', v_max_children),
      'options', jsonb_build_object('include_substrate', v_include_substrate, 'include_products', v_include_products)
    );
  END IF;

  v_root_key := v_root.node_key;
  v_visited := ARRAY[v_root_key];
  v_node_depth := jsonb_build_object(v_root_key, 0);

  v_passes := CASE v_direction
                WHEN 'both' THEN ARRAY['downstream', 'upstream']
                ELSE ARRAY[v_direction]
              END;

  FOREACH v_pass IN ARRAY v_passes LOOP
    v_frontier := ARRAY[v_root_key];
    v_depth := 0;

    WHILE array_length(v_frontier, 1) IS NOT NULL LOOP
      v_depth := v_depth + 1;
      EXIT WHEN v_depth > v_max_depth;

      -- One breadth-first level: keep the first v_max_children neighbours of
      -- every frontier node in a deterministic order and count the remainder.
      WITH candidate AS (
        SELECT
          CASE WHEN v_pass = 'downstream' THEN e.source_key ELSE e.target_key END AS parent_key,
          CASE WHEN v_pass = 'downstream' THEN e.target_key ELSE e.source_key END AS child_key,
          CASE WHEN v_pass = 'downstream' THEN e.target_id ELSE e.source_id END AS child_id,
          e.source_key,
          e.target_key,
          e.relationship_type,
          e.relationship_label,
          e.edge_at,
          e.input_age_at_use_days,
          e.edge_metadata
        FROM public.v_reporting_lineage_edges e
        WHERE (CASE WHEN v_pass = 'downstream' THEN e.source_key ELSE e.target_key END) = ANY(v_frontier)
          AND (v_include_substrate OR NOT e.is_substrate_edge)
          AND (v_include_products OR NOT e.involves_product)
      ),
      neighbour AS (
        SELECT c.parent_key, c.child_key, min(c.child_id) AS child_id
        FROM candidate c
        GROUP BY c.parent_key, c.child_key
      ),
      ranked AS (
        SELECT
          n.parent_key,
          n.child_key,
          row_number() OVER (PARTITION BY n.parent_key ORDER BY n.child_id, n.child_key) AS child_rank,
          count(*) OVER (PARTITION BY n.parent_key) AS child_total
        FROM neighbour n
      ),
      kept AS (
        SELECT c.*
        FROM candidate c
        JOIN ranked r ON r.parent_key = c.parent_key AND r.child_key = c.child_key
        WHERE r.child_rank <= v_max_children
      )
      SELECT jsonb_build_object(
        'edges', COALESCE((SELECT jsonb_agg(DISTINCT jsonb_build_object(
                   'source', k.source_key,
                   'target', k.target_key,
                   'relationship', k.relationship_type,
                   'label', k.relationship_label,
                   'edge_at', k.edge_at,
                   'input_age_at_use_days', k.input_age_at_use_days,
                   'metadata', k.edge_metadata)) FROM kept k), '[]'::jsonb),
        'children', COALESCE((SELECT jsonb_agg(DISTINCT k.child_key) FROM kept k), '[]'::jsonb),
        'hidden', COALESCE((SELECT jsonb_object_agg(x.parent_key, x.hidden)
                            FROM (SELECT r.parent_key, max(r.child_total) - v_max_children AS hidden
                                  FROM ranked r GROUP BY r.parent_key
                                  HAVING max(r.child_total) > v_max_children) x), '{}'::jsonb)
      ) INTO v_level;

      v_edges := v_edges || (v_level -> 'edges');

      SELECT coalesce(jsonb_object_agg(key, value), '{}'::jsonb) INTO v_omitted
      FROM (
        SELECT key, max(value::bigint) AS value
        FROM (
          SELECT key, value::text AS value FROM jsonb_each_text(v_omitted)
          UNION ALL
          SELECT key, value::text FROM jsonb_each_text(v_level -> 'hidden')
        ) merged
        GROUP BY key
      ) totals;

      -- Queue the children that are new, while the node budget allows.
      v_next := '{}'::text[];
      FOR v_child IN
        SELECT c.child
        FROM (SELECT jsonb_array_elements_text(v_level -> 'children') AS child) c
        WHERE NOT (c.child = ANY(v_visited))
        ORDER BY c.child
      LOOP
        IF array_length(v_visited, 1) >= v_max_nodes THEN
          v_truncated := true;
          IF NOT ('node_limit' = ANY(v_reasons)) THEN
            v_reasons := v_reasons || 'node_limit'::text;
          END IF;
          EXIT;
        END IF;
        v_visited := v_visited || v_child;
        v_node_depth := v_node_depth || jsonb_build_object(v_child, v_depth);
        v_next := v_next || v_child;
      END LOOP;

      IF v_truncated AND 'node_limit' = ANY(v_reasons) THEN
        EXIT;
      END IF;

      v_frontier := CASE WHEN array_length(v_next, 1) IS NULL THEN NULL ELSE v_next END;
      IF v_frontier IS NOT NULL AND v_depth = v_max_depth THEN
        v_depth_reached := true;
      END IF;
    END LOOP;
  END LOOP;

  SELECT coalesce(sum(value::bigint), 0) INTO v_hidden FROM jsonb_each_text(v_omitted);
  IF v_hidden > 0 THEN
    v_truncated := true;
    IF NOT ('fan_out_limit' = ANY(v_reasons)) THEN
      v_reasons := v_reasons || 'fan_out_limit'::text;
    END IF;
  END IF;
  IF v_depth_reached THEN
    v_truncated := true;
    IF NOT ('depth_limit' = ANY(v_reasons)) THEN
      v_reasons := v_reasons || 'depth_limit'::text;
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'status', 'ok',
    'message', NULL,
    'root', jsonb_build_object('key', v_root.node_key, 'entity_type', v_root.entity_type, 'id', v_root.entity_id),
    'direction', v_direction,
    'limits', jsonb_build_object('max_depth', v_max_depth, 'max_nodes', v_max_nodes, 'max_children', v_max_children),
    'policy_limits', jsonb_build_object('max_depth', v_policy_depth, 'max_nodes', v_policy_nodes, 'max_children', v_policy_children),
    'options', jsonb_build_object('include_substrate', v_include_substrate, 'include_products', v_include_products),
    'nodes', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
        'key', n.node_key,
        'entity_type', n.entity_type,
        'id', n.entity_id,
        'node_type', n.node_type,
        'label', n.label,
        'subtitle', n.subtitle,
        'item_name', n.item_name,
        'item_category', n.item_category,
        'strain', n.strain,
        'status', n.status,
        'location', n.location_name,
        'depth', (v_node_depth ->> n.node_key)::integer,
        'is_root', (n.node_key = v_root_key),
        'contaminated', n.contaminated,
        'terminal_reason', n.terminal_reason,
        'days_inoculation_to_fully_colonized', n.days_inoculation_to_fully_colonized,
        'days_spawn_to_fruiting', n.days_spawn_to_fruiting,
        'days_in_fruiting', n.days_in_fruiting,
        'flush_count', n.flush_count,
        'total_harvest_g', n.total_harvest_g,
        'harvested_at', n.harvested_at,
        'harvest_flush_no', n.harvest_flush_no,
        'harvest_weight_g', n.harvest_weight_g,
        'pack_date', n.pack_date,
        'use_by', n.use_by,
        'hidden_children', COALESCE((v_omitted ->> n.node_key)::bigint, 0)
      ) ORDER BY (v_node_depth ->> n.node_key)::integer, n.entity_id)
      FROM public.v_reporting_lineage_nodes n
      WHERE n.node_key = ANY(v_visited)
    ), '[]'::jsonb),
    'edges', v_edges,
    'node_count', COALESCE(array_length(v_visited, 1), 0),
    'edge_count', jsonb_array_length(v_edges),
    'hidden_descendants', v_hidden,
    'truncated', v_truncated,
    'truncation_reasons', to_jsonb(v_reasons)
  );
END;
$function$;

COMMENT ON FUNCTION public.mp_reporting_lineage_graph(text, text, text, integer, integer, integer, boolean, boolean) IS
  'Issue #88: bounded read-only lineage graph from one Lot or Product root. Traverses only explicit edges, stops at the administrator depth/node/fan-out ceilings from the #91 settings registry, never expands a node twice, and reports hidden descendants instead of silently truncating.';

COMMIT;

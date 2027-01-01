-- 123_material_transformations.sql
-- Issues #98, #99, #100 and the data side of #101: generic inventory transformations for
-- lawful gourmet and functional food material. Each physical output keeps its own canonical
-- Lot, every quantity keeps its unit, and residual material is either retained as a Lot or
-- recorded as disposed. This records what was measured. It holds no recipes, settings or
-- operating parameters, and it does not change the freezer-tray packaging path.
--
-- Additive only. public.lots stays the identity and the current balance; the new tables are
-- the append-only explanation of how each balance came to be.

BEGIN;
SET LOCAL lock_timeout = '10s';
SELECT pg_advisory_xact_lock(520123);

DO $prerequisites$
BEGIN
  IF to_regprocedure('public.mp_products_start_extraction_batch(bigint,numeric,text,numeric,text,text,timestamp without time zone,text,numeric)') IS NULL
     OR to_regprocedure('public.mp_events_insert(bigint,bigint,text,timestamp without time zone,text,text,jsonb)') IS NULL
     OR to_regprocedure('public.mp_events_link_lot(bigint,bigint)') IS NULL
     OR to_regprocedure('public.mp_events_link_product(bigint,bigint)') IS NULL
     OR to_regprocedure('public.mp_lot_set_location(bigint,bigint)') IS NULL
     OR to_regprocedure('public.mp_product_set_storage_location(bigint,bigint)') IS NULL
     OR to_regprocedure('public.mp_generate_lot_id()') IS NULL
     OR to_regprocedure('public.mp_reporting_try_jsonb(text)') IS NULL
     OR to_regprocedure('public.mp_lifecycle_is_terminal_status(text)') IS NULL
     OR to_regclass('public._m2m_products_lots_origin_lots') IS NULL THEN
    RAISE EXCEPTION '123 requires extraction batches (050/051), reporting helpers (036) and lifecycle helpers (110)';
  END IF;
  IF to_regclass('public.mp_material_transformations') IS NOT NULL THEN
    RAISE EXCEPTION '123 is already installed';
  END IF;
END
$prerequisites$;

-- material_weight_g / total_volume_ml are what was measured when a Lot was created; the
-- remaining columns are what is left. remaining_volume_ml already exists.
ALTER TABLE public.lots ADD COLUMN remaining_weight_g numeric;
COMMENT ON COLUMN public.lots.remaining_weight_g IS
  'Grams left of a material Lot. NULL on an extraction batch means nothing was taken yet. Written only by material transformations (#98).';

-- ---------------------------------------------------------------------------
-- Vocabulary. Phases and their order are rows, not code: a new phase is an INSERT.
-- ---------------------------------------------------------------------------
CREATE TABLE public.mp_material_classes (
  class_key text PRIMARY KEY CHECK (class_key ~ '^[a-z][a-z0-9_]*$'),
  display_name text NOT NULL,
  source_kind text NOT NULL DEFAULT 'lot' CHECK (source_kind IN ('lot', 'product')),
  unit text NOT NULL CHECK (unit IN ('g', 'ml')),
  material_state text NOT NULL,
  lot_status text NOT NULL DEFAULT 'Extraction' CHECK (lot_status IN ('Extraction', 'Stored')),
  is_residual boolean NOT NULL DEFAULT false,
  is_powder boolean NOT NULL DEFAULT false,
  item_id bigint REFERENCES public.items(nocopk),
  sort_order integer NOT NULL
);
COMMENT ON TABLE public.mp_material_classes IS
  'Material semantics (#98, #100). class_key equals lots.item_category_mat / products.item_category_mat; unit is the only unit that class is measured in.';

INSERT INTO public.items(item_id, name, category, active)
SELECT v.item_id, v.name, v.category, true
FROM (VALUES
  ('MAT-LIQUID-EXTRACT',       'Liquid Extract Fraction',  'liquid_extract'),
  ('MAT-AQUEOUS-EXTRACT',      'Aqueous Extract Fraction', 'aqueous_extract'),
  ('MAT-COMBINED-EXTRACT',     'Combined Extract',         'combined_extract'),
  ('MAT-CONCENTRATED-EXTRACT', 'Concentrated Extract',     'concentrated_extract'),
  ('MAT-MARC',                 'Retained Marc',            'marc'),
  ('MAT-SPENT',                'Spent Material',           'spent_material'),
  ('MAT-MUSHROOM-POWDER',      'Mushroom Powder',          'mushroom_powder'),
  ('MAT-EXTRACT-POWDER',       'Extract Powder',           'extract_powder'),
  ('PKG-MUSHROOM-POWDER',      'Mushroom Powder Package',  'powder_package'),
  ('PKG-MUSHROOM-CAPSULE',     'Mushroom Powder Capsules', 'powder_package'),
  ('PKG-EXTRACT-POWDER',       'Extract Powder Package',   'powder_package'),
  ('PKG-EXTRACT-CAPSULE',      'Extract Powder Capsules',  'powder_package')
) v(item_id, name, category)
WHERE NOT EXISTS (SELECT 1 FROM public.items i WHERE i.item_id = v.item_id);

INSERT INTO public.mp_material_classes
  (class_key, display_name, source_kind, unit, material_state, lot_status, is_residual, is_powder, item_id, sort_order)
SELECT v.k, v.n, v.kind, v.unit, v.state, v.status, v.residual, v.powder,
       (SELECT i.nocopk FROM public.items i WHERE i.item_id = v.code ORDER BY i.nocopk LIMIT 1), v.o
FROM (VALUES
  ('freezer_tray',         'Dried tray',               'product','g', 'dry',             'Stored',    false,false,NULL,                      10),
  ('mushroom_powder',      'Mushroom powder',          'lot',    'g', 'dry_powder',      'Stored',    false,true, 'MAT-MUSHROOM-POWDER',     20),
  ('extraction_batch',     'Extraction batch',         'lot',    'g', 'solvent_bearing', 'Extraction',false,false,'EXTRACTION-BATCH',        30),
  ('liquid_extract',       'Liquid extract fraction',  'lot',    'ml','solvent_bearing', 'Extraction',false,false,'MAT-LIQUID-EXTRACT',      40),
  ('aqueous_extract',      'Aqueous extract fraction', 'lot',    'ml','aqueous',         'Extraction',false,false,'MAT-AQUEOUS-EXTRACT',     50),
  ('combined_extract',     'Combined extract',         'lot',    'ml','liquid',          'Extraction',false,false,'MAT-COMBINED-EXTRACT',    60),
  ('concentrated_extract', 'Concentrated extract',     'lot',    'ml','concentrated',    'Extraction',false,false,'MAT-CONCENTRATED-EXTRACT',70),
  ('marc',                 'Retained marc',            'lot',    'g', 'residual_solid',  'Extraction',true, false,'MAT-MARC',                80),
  ('spent_material',       'Spent material',           'lot',    'g', 'residual_solid',  'Extraction',true, false,'MAT-SPENT',               90),
  ('extract_powder',       'Extract powder',           'lot',    'g', 'dry_powder',      'Stored',    false,true, 'MAT-EXTRACT-POWDER',     100)
) v(k, n, kind, unit, state, status, residual, powder, code, o);

DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.mp_material_classes c LEFT JOIN public.items i ON i.nocopk = c.item_id
             WHERE c.source_kind = 'lot' AND i.category IS DISTINCT FROM c.class_key) THEN
    RAISE EXCEPTION '123: an Item code reserved for material classes already exists with another category';
  END IF;
END $$;

CREATE TABLE public.mp_transformation_types (
  type_key text PRIMARY KEY CHECK (type_key ~ '^[a-z][a-z0-9_]*$'),
  display_name text NOT NULL,
  -- conserved: inputs = outputs + loss, exactly.
  -- reducing:  outputs + loss <= inputs, same unit; the difference is stored as removed.
  -- measured:  inputs and outputs are different phases (or units); nothing is inferred.
  balance_rule text NOT NULL CHECK (balance_rule IN ('conserved', 'reducing', 'measured')),
  output_kind text NOT NULL DEFAULT 'lot' CHECK (output_kind IN ('lot', 'product', 'none')),
  same_class boolean NOT NULL DEFAULT false,
  allows_additions boolean NOT NULL DEFAULT false CHECK (NOT allows_additions OR balance_rule = 'measured'),
  active boolean NOT NULL DEFAULT true,
  sort_order integer NOT NULL
);
CREATE TABLE public.mp_transformation_type_classes (
  type_key text NOT NULL REFERENCES public.mp_transformation_types(type_key),
  direction text NOT NULL CHECK (direction IN ('input', 'output')),
  class_key text NOT NULL REFERENCES public.mp_material_classes(class_key),
  PRIMARY KEY (type_key, direction, class_key)
);
COMMENT ON TABLE public.mp_transformation_types IS
  'Kinds of material transformation (#98). Any number may follow each other in any order the class rules allow.';

INSERT INTO public.mp_transformation_types
  (type_key, display_name, balance_rule, output_kind, same_class, allows_additions, sort_order) VALUES
  ('milling',                          'Mill dried trays to powder',       'reducing', 'lot',    false,false,10),
  ('separation',                       'Separate an extraction batch',     'measured', 'lot',    false,true, 20),
  ('aqueous_extraction',               'Aqueous extraction phase',         'measured', 'lot',    false,true, 30),
  ('ultrasound_assisted_extraction',   'Ultrasound-assisted extraction phase','measured','lot', false,true, 40),
  ('combination',                      'Combine liquid fractions',         'reducing', 'lot',    false,false,50),
  ('concentration',                    'Concentrate a liquid',             'reducing', 'lot',    false,false,60),
  ('drying',                           'Dry a liquid to extract powder',   'measured', 'lot',    false,false,70),
  ('transfer',                         'Split, transfer or consolidate',   'conserved','lot',    true, false,80),
  ('packaging',                        'Package powder',                   'conserved','product',false,false,90),
  ('disposal',                         'Dispose of material',              'conserved','none',   false,false,100);

INSERT INTO public.mp_transformation_type_classes(type_key, direction, class_key)
SELECT t, 'input', unnest(string_to_array(i, ' ')) FROM (VALUES
  ('milling','freezer_tray'), ('separation','extraction_batch'),
  ('aqueous_extraction','marc mushroom_powder'), ('ultrasound_assisted_extraction','marc mushroom_powder'),
  ('combination','liquid_extract aqueous_extract combined_extract concentrated_extract'),
  ('concentration','liquid_extract aqueous_extract combined_extract concentrated_extract'),
  ('drying','liquid_extract aqueous_extract combined_extract concentrated_extract'),
  ('packaging','mushroom_powder extract_powder')) v(t, i)
UNION ALL
SELECT t, 'output', unnest(string_to_array(o, ' ')) FROM (VALUES
  ('milling','mushroom_powder'), ('separation','liquid_extract marc spent_material'),
  ('aqueous_extraction','aqueous_extract marc spent_material'),
  ('ultrasound_assisted_extraction','liquid_extract aqueous_extract marc spent_material'),
  ('combination','combined_extract'), ('concentration','concentrated_extract'), ('drying','extract_powder')) v(t, o)
UNION ALL
SELECT 'transfer', d, class_key FROM public.mp_material_classes, unnest(ARRAY['input','output']) d
  WHERE source_kind = 'lot' AND class_key <> 'extraction_batch'
UNION ALL
SELECT 'disposal', 'input', class_key FROM public.mp_material_classes WHERE source_kind = 'lot';

-- Which Item packages which powder class, and in which form. Keeps powder and capsules out of
-- the freezer-tray packaging list, which selects by the freeze-dried Item categories.
CREATE TABLE public.mp_material_package_items (
  item_id bigint PRIMARY KEY REFERENCES public.items(nocopk),
  class_key text NOT NULL REFERENCES public.mp_material_classes(class_key),
  package_form text NOT NULL CHECK (package_form IN ('powder', 'capsule')),
  active boolean NOT NULL DEFAULT true
);
INSERT INTO public.mp_material_package_items(item_id, class_key, package_form)
SELECT (SELECT i.nocopk FROM public.items i WHERE i.item_id = v.code ORDER BY i.nocopk LIMIT 1), v.k, v.f
FROM (VALUES ('PKG-MUSHROOM-POWDER','mushroom_powder','powder'), ('PKG-MUSHROOM-CAPSULE','mushroom_powder','capsule'),
             ('PKG-EXTRACT-POWDER','extract_powder','powder'), ('PKG-EXTRACT-CAPSULE','extract_powder','capsule')) v(code, k, f);

-- ---------------------------------------------------------------------------
-- Append-only ledger
-- ---------------------------------------------------------------------------
CREATE TABLE public.mp_material_transformations (
  transformation_id bigserial PRIMARY KEY,
  idempotency_key text NOT NULL UNIQUE CHECK (btrim(idempotency_key) <> ''),
  request_fingerprint text NOT NULL,
  type_key text NOT NULL REFERENCES public.mp_transformation_types(type_key),
  reverses_id bigint UNIQUE REFERENCES public.mp_material_transformations(transformation_id),
  input_unit text NOT NULL CHECK (input_unit IN ('g', 'ml')),
  input_total numeric NOT NULL CHECK (input_total > 0),
  loss_quantity numeric NOT NULL DEFAULT 0 CHECK (loss_quantity >= 0),
  loss_reason text,
  removed_quantity numeric CHECK (removed_quantity >= 0),
  strain_id bigint REFERENCES public.strains(nocopk),
  provenance_ambiguous boolean NOT NULL DEFAULT false,
  operator text NOT NULL CHECK (btrim(operator) <> ''),
  station text NOT NULL,
  occurred_at timestamp without time zone NOT NULL,
  notes text,
  event_id bigint NOT NULL REFERENCES public.events(nocopk),
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (loss_quantity = 0 OR NULLIF(btrim(loss_reason), '') IS NOT NULL)
);
CREATE TABLE public.mp_material_transformation_inputs (
  transformation_id bigint NOT NULL REFERENCES public.mp_material_transformations(transformation_id),
  line_no integer NOT NULL,
  lot_id bigint REFERENCES public.lots(nocopk),
  product_id bigint REFERENCES public.products(nocopk),
  class_key text NOT NULL REFERENCES public.mp_material_classes(class_key),
  quantity numeric NOT NULL CHECK (quantity > 0),
  unit text NOT NULL CHECK (unit IN ('g', 'ml')),
  remaining_before numeric NOT NULL,
  remaining_after numeric NOT NULL CHECK (remaining_after >= 0),
  source_before jsonb NOT NULL,
  PRIMARY KEY (transformation_id, line_no),
  CHECK (num_nonnulls(lot_id, product_id) = 1),
  CHECK (remaining_after = remaining_before - quantity)
);
CREATE TABLE public.mp_material_transformation_additions (
  transformation_id bigint NOT NULL REFERENCES public.mp_material_transformations(transformation_id),
  line_no integer NOT NULL,
  description text NOT NULL CHECK (btrim(description) <> ''),
  quantity numeric NOT NULL CHECK (quantity > 0),
  unit text NOT NULL CHECK (unit IN ('g', 'ml')),
  PRIMARY KEY (transformation_id, line_no)
);
CREATE TABLE public.mp_material_transformation_outputs (
  transformation_id bigint NOT NULL REFERENCES public.mp_material_transformations(transformation_id),
  line_no integer NOT NULL,
  disposition text NOT NULL CHECK (disposition IN ('retained', 'disposed')),
  lot_id bigint UNIQUE REFERENCES public.lots(nocopk),
  product_id bigint UNIQUE REFERENCES public.products(nocopk),
  class_key text NOT NULL REFERENCES public.mp_material_classes(class_key),
  quantity numeric NOT NULL CHECK (quantity > 0),
  unit text NOT NULL CHECK (unit IN ('g', 'ml')),
  package_form text CHECK (package_form IN ('powder', 'capsule')),
  unit_count integer CHECK (unit_count > 0),
  PRIMARY KEY (transformation_id, line_no),
  CHECK (num_nonnulls(lot_id, product_id) = CASE disposition WHEN 'retained' THEN 1 ELSE 0 END),
  CHECK ((package_form IS NOT NULL) = (product_id IS NOT NULL)),
  CHECK ((unit_count IS NOT NULL) = (package_form IS NOT DISTINCT FROM 'capsule'))
);
CREATE INDEX ix_mp_material_inputs_lot ON public.mp_material_transformation_inputs(lot_id);
CREATE INDEX ix_mp_material_inputs_product ON public.mp_material_transformation_inputs(product_id);

COMMENT ON TABLE public.mp_material_transformations IS
  'Append-only material transformations (#98). A mistake is corrected by a reversal row, never by an edit.';
COMMENT ON COLUMN public.mp_material_transformations.removed_quantity IS
  'For reducing transformations: input less outputs and recorded loss (for example moisture or solvent removed). NULL when the rule makes no such claim.';
COMMENT ON COLUMN public.mp_material_transformations.provenance_ambiguous IS
  'True when some inputs had no strain. Outputs then carry no strain instead of a guessed one.';

CREATE FUNCTION public.mp_material_append_only() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  RAISE EXCEPTION '% is append-only; reverse the transformation instead', TG_TABLE_NAME;
END $$;
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['mp_material_transformations','mp_material_transformation_inputs',
                           'mp_material_transformation_additions','mp_material_transformation_outputs'] LOOP
    EXECUTE format('CREATE TRIGGER mp_material_append_only BEFORE UPDATE OR DELETE ON public.%I
                    FOR EACH ROW EXECUTE FUNCTION public.mp_material_append_only()', t);
    EXECUTE format('CREATE TRIGGER mp_material_no_truncate BEFORE TRUNCATE ON public.%I
                    FOR EACH STATEMENT EXECUTE FUNCTION public.mp_material_append_only()', t);
  END LOOP;
END $$;

-- The balance of a Lot that takes part in transformations changes only through them.
CREATE FUNCTION public.mp_material_guard_lot() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
  IF coalesce(current_setting('mushroomprocess.material_transformation', true), '') <> 'on'
     AND (EXISTS (SELECT 1 FROM public.mp_material_transformation_outputs o WHERE o.lot_id = OLD.nocopk)
          OR EXISTS (SELECT 1 FROM public.mp_material_transformation_inputs i WHERE i.lot_id = OLD.nocopk)) THEN
    RAISE EXCEPTION 'The quantity and material class of Lot % change only through a material transformation', OLD.lot_id;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER mp_material_guard_lot
  BEFORE UPDATE OF material_weight_g, remaining_weight_g, total_volume_ml, remaining_volume_ml, item_category_mat ON public.lots
  FOR EACH ROW
  WHEN ((NEW.material_weight_g, NEW.remaining_weight_g, NEW.total_volume_ml, NEW.remaining_volume_ml, NEW.item_category_mat)
        IS DISTINCT FROM
        (OLD.material_weight_g, OLD.remaining_weight_g, OLD.total_volume_ml, OLD.remaining_volume_ml, OLD.item_category_mat))
  EXECUTE FUNCTION public.mp_material_guard_lot();

-- ---------------------------------------------------------------------------
-- Lineage and balances
-- ---------------------------------------------------------------------------
CREATE VIEW public.v_material_transformations_active AS
SELECT t.* FROM public.mp_material_transformations t
WHERE t.reverses_id IS NULL
  AND NOT EXISTS (SELECT 1 FROM public.mp_material_transformations r WHERE r.reverses_id = t.transformation_id);

CREATE VIEW public.v_material_lineage_edges AS
SELECT CASE WHEN i.lot_id IS NULL THEN 'product' ELSE 'lot' END AS source_kind,
       coalesce(i.lot_id, i.product_id) AS source_id,
       CASE WHEN o.lot_id IS NULL THEN 'product' ELSE 'lot' END AS target_kind,
       coalesce(o.lot_id, o.product_id) AS target_id,
       t.type_key AS relationship, t.transformation_id
FROM public.v_material_transformations_active t
JOIN public.mp_material_transformation_inputs i USING (transformation_id)
JOIN public.mp_material_transformation_outputs o USING (transformation_id)
WHERE o.disposition = 'retained'
UNION ALL
SELECT 'product', l.source_product_id, 'lot', l.nocopk, 'product_to_lot', NULL
FROM public.lots l WHERE l.source_product_id IS NOT NULL
UNION ALL
SELECT 'product', m.products1_id, 'product', m.products_id, 'packaged_from', NULL
FROM public._m2m_products_products_merge_tray_products m WHERE m.products1_id <> m.products_id
UNION ALL
-- Powder packages also list every ancestor as an origin Lot; their real parent is the ledger edge.
SELECT 'lot', m.lots_id, 'product', m.products_id, 'origin_lot', NULL
FROM public._m2m_products_lots_origin_lots m
WHERE NOT EXISTS (SELECT 1 FROM public.mp_material_transformation_outputs o WHERE o.product_id = m.products_id);
COMMENT ON VIEW public.v_material_lineage_edges IS
  'Direct parent/child links between Lots and Products for material lineage (#98). Cultivation steps before harvest stay in v_reporting_lot_lineage.';

CREATE FUNCTION public.mp_material_trace(p_kind text, p_id bigint, p_direction text DEFAULT 'upstream')
RETURNS TABLE(source_kind text, source_id bigint, source_code text, target_kind text, target_id bigint,
              target_code text, relationship text, transformation_id bigint)
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, public, pg_temp AS $$
#variable_conflict use_column
BEGIN
  IF p_kind IS NULL OR p_kind NOT IN ('lot', 'product') OR p_direction IS NULL OR p_direction NOT IN ('upstream', 'downstream') THEN
    RAISE EXCEPTION 'Trace needs kind lot or product and direction upstream or downstream';
  END IF;
  RETURN QUERY
  WITH RECURSIVE reached(kind, id) AS (
    SELECT p_kind, p_id
    UNION
    SELECT CASE p_direction WHEN 'upstream' THEN e.source_kind ELSE e.target_kind END,
           CASE p_direction WHEN 'upstream' THEN e.source_id ELSE e.target_id END
    FROM reached r JOIN public.v_material_lineage_edges e
      ON (p_direction = 'upstream' AND e.target_kind = r.kind AND e.target_id = r.id)
      OR (p_direction = 'downstream' AND e.source_kind = r.kind AND e.source_id = r.id))
  SELECT e.source_kind, e.source_id, coalesce(sl.lot_id, sp.product_id),
         e.target_kind, e.target_id, coalesce(tl.lot_id, tp.product_id), e.relationship, e.transformation_id
  FROM reached r JOIN public.v_material_lineage_edges e
    ON (p_direction = 'upstream' AND e.target_kind = r.kind AND e.target_id = r.id)
    OR (p_direction = 'downstream' AND e.source_kind = r.kind AND e.source_id = r.id)
  LEFT JOIN public.lots sl ON e.source_kind = 'lot' AND sl.nocopk = e.source_id
  LEFT JOIN public.products sp ON e.source_kind = 'product' AND sp.nocopk = e.source_id
  LEFT JOIN public.lots tl ON e.target_kind = 'lot' AND tl.nocopk = e.target_id
  LEFT JOIN public.products tp ON e.target_kind = 'product' AND tp.nocopk = e.target_id
  ORDER BY e.transformation_id NULLS FIRST, e.source_kind, e.source_id, e.target_kind, e.target_id;
END $$;

-- Resolve a stored list of Lot references (codes, Airtable IDs or keys) to Lots.
CREATE FUNCTION public.mp_material_lot_refs(p_json text) RETURNS SETOF bigint
LANGUAGE sql STABLE SET search_path = pg_catalog, public, pg_temp AS $$
  SELECT DISTINCT l.nocopk
  FROM jsonb_array_elements_text(CASE WHEN jsonb_typeof(public.mp_reporting_try_jsonb(p_json)) = 'array'
                                      THEN public.mp_reporting_try_jsonb(p_json) ELSE '[]'::jsonb END) ref(v)
  JOIN public.lots l ON l.lot_id = ref.v OR l.airtable_id = ref.v OR l.nocopk::text = ref.v;
$$;

CREATE FUNCTION public.mp_material_origin_lots(p_kind text, p_id bigint) RETURNS SETOF bigint
LANGUAGE sql STABLE SET search_path = pg_catalog, public, pg_temp AS $$
  SELECT m.lots_id FROM public._m2m_products_lots_origin_lots m WHERE p_kind = 'product' AND m.products_id = p_id
  UNION
  SELECT r FROM public.products p, public.mp_material_lot_refs(p.origin_lot_ids_json) r
  WHERE p_kind = 'product' AND p.nocopk = p_id
  UNION
  SELECT r FROM public.lots l, public.mp_material_lot_refs(l.parents_json) r WHERE p_kind = 'lot' AND l.nocopk = p_id;
$$;

CREATE VIEW public.v_material_lots AS
SELECT l.nocopk AS lot_nocopk, l.lot_id, c.class_key, c.display_name AS class_name, c.unit, c.is_residual, c.is_powder,
       l.status, l.process_stage, l.material_state, l.strain_id, l.strain_species_strain_mat AS species_strain,
       l.vendor_name_mat AS vendor_name, l.location_id, loc.name AS location_name, l.use_by, l.operator, l.created_at,
       b.initial_quantity, b.remaining_quantity, u.used_quantity,
       public.mp_lifecycle_is_terminal_status(l.status) AS is_terminal,
       -- A Lot whose creation was reversed has nothing left whatever it was created with.
       coalesce(b.remaining_quantity = CASE WHEN o.lot_id IS NOT NULL AND a.transformation_id IS NULL THEN 0
                                            ELSE b.initial_quantity - u.used_quantity END, false) AS balanced,
       l.solvent_type, l.solvent_proof, l.solvent_volume_ml, l.source_product_id
FROM public.lots l
JOIN public.mp_material_classes c ON c.source_kind = 'lot' AND c.class_key = l.item_category_mat
LEFT JOIN public.locations loc ON loc.nocopk = l.location_id
LEFT JOIN public.mp_material_transformation_outputs o ON o.lot_id = l.nocopk
LEFT JOIN public.v_material_transformations_active a ON a.transformation_id = o.transformation_id
CROSS JOIN LATERAL (SELECT CASE c.unit WHEN 'g' THEN l.material_weight_g ELSE l.total_volume_ml END AS initial_quantity,
                           CASE c.unit WHEN 'g' THEN coalesce(l.remaining_weight_g, l.material_weight_g)
                                       ELSE coalesce(l.remaining_volume_ml, l.total_volume_ml) END AS remaining_quantity) b
CROSS JOIN LATERAL (SELECT coalesce(sum(i.quantity), 0) AS used_quantity
                    FROM public.mp_material_transformation_inputs i
                    JOIN public.v_material_transformations_active t USING (transformation_id)
                    WHERE i.lot_id = l.nocopk) u;
COMMENT ON VIEW public.v_material_lots IS
  'Every material Lot with its class, unit, measured and remaining quantity (#98, #100). balanced compares the Lot with the ledger and must always be true.';

-- ---------------------------------------------------------------------------
-- Writes
-- ---------------------------------------------------------------------------
CREATE FUNCTION public.mp_material_quantity(p_value text, p_label text) RETURNS numeric
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE v numeric;
BEGIN
  BEGIN v := btrim(p_value)::numeric;
  EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN v := NULL; END;
  IF v IS NULL OR v = 'NaN' OR v <= 0 OR v > 1000000000 THEN
    RAISE EXCEPTION '% must be a measured quantity greater than zero', p_label;
  END IF;
  IF v <> round(v, 4) THEN RAISE EXCEPTION '% has more than four decimal places', p_label; END IF;
  RETURN trim_scale(v);
END $$;

CREATE FUNCTION public.mp_material_transformation_result(p_id bigint, p_replayed boolean DEFAULT false) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog, public, pg_temp AS $$
  SELECT jsonb_build_object(
    'transformation_id', t.transformation_id, 'type', t.type_key, 'reverses_id', t.reverses_id, 'replayed', p_replayed,
    'event_id', t.event_id, 'operator', t.operator, 'occurred_at', t.occurred_at, 'notes', t.notes,
    'input_total', t.input_total, 'input_unit', t.input_unit, 'loss_quantity', t.loss_quantity, 'loss_reason', t.loss_reason,
    'removed_quantity', t.removed_quantity, 'provenance_ambiguous', t.provenance_ambiguous,
    'reversed_by', (SELECT r.transformation_id FROM public.mp_material_transformations r WHERE r.reverses_id = t.transformation_id),
    'inputs', coalesce((SELECT jsonb_agg(jsonb_build_object('lot_nocopk', i.lot_id, 'product_nocopk', i.product_id,
        'code', coalesce(l.lot_id, p.product_id), 'class', i.class_key, 'quantity', i.quantity, 'unit', i.unit,
        'remaining_after', i.remaining_after) ORDER BY i.line_no)
      FROM public.mp_material_transformation_inputs i LEFT JOIN public.lots l ON l.nocopk = i.lot_id
      LEFT JOIN public.products p ON p.nocopk = i.product_id WHERE i.transformation_id = t.transformation_id), '[]'),
    'additions', coalesce((SELECT jsonb_agg(jsonb_build_object('description', a.description, 'quantity', a.quantity,
        'unit', a.unit) ORDER BY a.line_no)
      FROM public.mp_material_transformation_additions a WHERE a.transformation_id = t.transformation_id), '[]'),
    'outputs', coalesce((SELECT jsonb_agg(jsonb_build_object('lot_nocopk', o.lot_id, 'product_nocopk', o.product_id,
        'code', coalesce(l.lot_id, p.product_id), 'class', o.class_key, 'disposition', o.disposition, 'quantity', o.quantity,
        'unit', o.unit, 'package_form', o.package_form, 'unit_count', o.unit_count) ORDER BY o.line_no)
      FROM public.mp_material_transformation_outputs o LEFT JOIN public.lots l ON l.nocopk = o.lot_id
      LEFT JOIN public.products p ON p.nocopk = o.product_id WHERE o.transformation_id = t.transformation_id), '[]'))
  FROM public.mp_material_transformations t WHERE t.transformation_id = p_id;
$$;

CREATE FUNCTION public.mp_material_transform(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  v_key text := NULLIF(btrim(p->>'idempotency_key'), '');
  v_operator text := public.mp_normalize_operator_identity(p->>'operator');
  v_station text := coalesce(NULLIF(btrim(p->>'station'), ''), 'Extraction');
  v_notes text := NULLIF(btrim(p->>'notes'), '');
  v_at timestamp := coalesce(NULLIF(p->>'occurred_at', '')::timestamptz, now())::timestamp;
  v_fingerprint text := md5('transform:' || (p - 'idempotency_key')::text);
  v_type public.mp_transformation_types%ROWTYPE;
  v_prior public.mp_material_transformations%ROWTYPE;
  v_class public.mp_material_classes%ROWTYPE;
  v_lot public.lots%ROWTYPE;
  v_product public.products%ROWTYPE;
  v_form record;
  v_line jsonb;
  v_inputs jsonb := '[]';
  v_outputs jsonb := '[]';
  v_additions jsonb := '[]';
  v_id bigint;
  v_ref bigint;
  v_n integer;
  v_count integer;
  v_units integer;
  v_qty numeric;
  v_remaining numeric;
  v_expected numeric;
  v_unit text;
  v_in numeric := 0;
  v_out numeric := 0;
  v_loss numeric := 0;
  v_loss_reason text := NULLIF(btrim(p->'loss'->>'reason'), '');
  v_removed numeric;
  v_disposition text;
  v_strain bigint;
  v_strain_name text;
  v_missing_strain boolean;
  v_vendor text;
  v_batch text;
  v_input_strain bigint;
  v_use_by date;
  v_cap date;
  v_location bigint;
  v_consumed bigint;
  v_storage bigint;
  v_origins bigint[] := '{}';
  v_ancestors bigint[] := '{}';
  v_parents text;
  v_event bigint;
  v_new bigint;
  v_strains bigint[] := '{}';
  v_vendors text[] := '{}';
  v_batches text[] := '{}';
  v_lot_inputs bigint[] := '{}';
  v_product_inputs bigint[] := '{}';
  v_package_class text;
  v_in_class text;
BEGIN
  IF v_key IS NULL THEN RAISE EXCEPTION 'An idempotency key is required'; END IF;
  IF v_operator IS NULL THEN RAISE EXCEPTION 'The operator is required'; END IF;
  IF v_at > now()::timestamp + interval '5 minutes' THEN RAISE EXCEPTION 'A transformation cannot be recorded in the future'; END IF;

  -- A repeated request returns the first result; the same key cannot mean something else.
  PERFORM pg_advisory_xact_lock(hashtextextended('mp_material:' || v_key, 0));
  SELECT * INTO v_prior FROM public.mp_material_transformations WHERE idempotency_key = v_key;
  IF FOUND THEN
    IF v_prior.request_fingerprint <> v_fingerprint THEN
      RAISE EXCEPTION 'This idempotency key was already used for a different request';
    END IF;
    RETURN public.mp_material_transformation_result(v_prior.transformation_id, true);
  END IF;

  SELECT * INTO v_type FROM public.mp_transformation_types WHERE type_key = p->>'type' AND active;
  IF NOT FOUND THEN RAISE EXCEPTION 'Unknown or inactive transformation type: %', coalesce(p->>'type', '(none)'); END IF;
  IF jsonb_typeof(p->'inputs') IS DISTINCT FROM 'array' OR jsonb_array_length(p->'inputs') = 0 THEN
    RAISE EXCEPTION 'At least one input is required';
  END IF;

  -- Inputs. Lock every source in one order before reading any balance.
  FOR v_line IN SELECT value FROM jsonb_array_elements(p->'inputs') LOOP
    IF num_nonnulls(NULLIF(v_line->>'lot_nocopk', ''), NULLIF(v_line->>'product_nocopk', '')) <> 1 THEN
      RAISE EXCEPTION 'Each input names exactly one Lot or one Product';
    END IF;
    IF NULLIF(v_line->>'lot_nocopk', '') IS NOT NULL THEN
      v_lot_inputs := v_lot_inputs || (v_line->>'lot_nocopk')::bigint;
    ELSE v_product_inputs := v_product_inputs || (v_line->>'product_nocopk')::bigint; END IF;
  END LOOP;
  IF (SELECT count(DISTINCT x) FROM unnest(v_lot_inputs) x) <> cardinality(v_lot_inputs)
     OR (SELECT count(DISTINCT x) FROM unnest(v_product_inputs) x) <> cardinality(v_product_inputs) THEN
    RAISE EXCEPTION 'An input may be listed only once';
  END IF;
  PERFORM 1 FROM public.lots WHERE nocopk = ANY(v_lot_inputs) ORDER BY nocopk FOR UPDATE;
  PERFORM 1 FROM public.products WHERE nocopk = ANY(v_product_inputs) ORDER BY nocopk FOR UPDATE;

  v_n := 0;
  FOR v_line IN SELECT value FROM jsonb_array_elements(p->'inputs') LOOP
    v_n := v_n + 1;
    IF NULLIF(v_line->>'lot_nocopk', '') IS NOT NULL THEN
      v_ref := (v_line->>'lot_nocopk')::bigint;
      SELECT * INTO v_lot FROM public.lots WHERE nocopk = v_ref;
      IF NOT FOUND THEN RAISE EXCEPTION 'Input Lot not found: %', v_ref; END IF;
      SELECT * INTO v_class FROM public.mp_material_classes WHERE class_key = v_lot.item_category_mat AND source_kind = 'lot';
      IF NOT FOUND THEN RAISE EXCEPTION 'Lot % is not a material Lot', v_lot.lot_id; END IF;
      IF public.mp_lifecycle_is_terminal_status(v_lot.status) OR v_lot.retired_at IS NOT NULL THEN
        RAISE EXCEPTION 'Lot % is no longer active (%)', v_lot.lot_id, v_lot.status;
      END IF;
      v_remaining := CASE v_class.unit WHEN 'g' THEN coalesce(v_lot.remaining_weight_g, v_lot.material_weight_g)
                                       ELSE coalesce(v_lot.remaining_volume_ml, v_lot.total_volume_ml) END;
      IF v_remaining IS NULL THEN RAISE EXCEPTION 'Lot % has no measured quantity', v_lot.lot_id; END IF;
      v_input_strain := v_lot.strain_id;
      v_vendors := v_vendors || NULLIF(btrim(coalesce(v_lot.vendor_name_mat, v_lot.vendor_name)), '');
      v_batches := v_batches || NULLIF(btrim(v_lot.vendor_batch), '');
      -- Starting an extraction does not copy a tray's use-by date to the batch, so read it here.
      v_cap := least(v_cap, v_lot.use_by, (SELECT s.use_by FROM public.products s WHERE s.nocopk = v_lot.source_product_id));
      v_origins := v_origins || ARRAY(SELECT public.mp_material_origin_lots('lot', v_ref));
      v_ancestors := v_ancestors || v_ref || ARRAY(SELECT DISTINCT e.source_id FROM public.mp_material_trace('lot', v_ref) e
                                                   WHERE e.source_kind = 'lot');
      v_line := v_line || jsonb_build_object('code', v_lot.lot_id, 'before', jsonb_build_object(
        'status', v_lot.status, 'location_id', v_lot.location_id));
    ELSE
      v_ref := (v_line->>'product_nocopk')::bigint;
      SELECT * INTO v_product FROM public.products WHERE nocopk = v_ref;
      IF NOT FOUND THEN RAISE EXCEPTION 'Input Product not found: %', v_ref; END IF;
      SELECT * INTO v_class FROM public.mp_material_classes WHERE class_key = v_product.item_category_mat AND source_kind = 'product';
      IF NOT FOUND THEN RAISE EXCEPTION 'Product % is not a material source', v_product.product_id; END IF;
      v_remaining := v_product.net_weight_g;
      IF coalesce(v_remaining, 0) <= 0
         OR lower(coalesce(v_product.tray_state, '')) NOT IN ('freezer_tray', 'freeze_drying') THEN
        RAISE EXCEPTION 'Product % is not an active tray with a recorded weight', v_product.product_id;
      END IF;
      SELECT coalesce(v_product.strain_id, CASE WHEN count(DISTINCT l.strain_id) = 1 AND count(*) = count(l.strain_id)
                                                THEN min(l.strain_id) END),
             CASE WHEN count(DISTINCT x.vendor) = 1 AND count(*) = count(x.vendor) THEN min(x.vendor) END,
             CASE WHEN count(DISTINCT x.batch) = 1 AND count(*) = count(x.batch) THEN min(x.batch) END
        INTO v_input_strain, v_vendor, v_batch
        FROM public.mp_material_origin_lots('product', v_ref) r JOIN public.lots l ON l.nocopk = r
        CROSS JOIN LATERAL (SELECT NULLIF(btrim(coalesce(l.vendor_name_mat, l.vendor_name)), '') vendor,
                                   NULLIF(btrim(l.vendor_batch), '') batch) x;
      v_vendors := v_vendors || v_vendor;
      v_batches := v_batches || v_batch;
      v_cap := least(v_cap, v_product.use_by);
      v_origins := v_origins || ARRAY(SELECT public.mp_material_origin_lots('product', v_ref));
      v_line := v_line || jsonb_build_object('code', v_product.product_id, 'before', jsonb_build_object(
        'tray_state', v_product.tray_state, 'location_id', v_product.storage_location_id,
        'net_weight_g', v_product.net_weight_g, 'net_weight_oz', v_product.net_weight_oz));
    END IF;

    IF NOT EXISTS (SELECT 1 FROM public.mp_transformation_type_classes
                   WHERE type_key = v_type.type_key AND direction = 'input' AND class_key = v_class.class_key) THEN
      RAISE EXCEPTION '% does not accept % as input', v_type.display_name, v_class.display_name;
    END IF;
    IF v_unit IS NOT NULL AND v_unit <> v_class.unit THEN
      RAISE EXCEPTION 'Inputs measured in g and ml cannot be added together';
    END IF;
    v_unit := v_class.unit;
    IF v_type.same_class OR v_type.output_kind = 'product' THEN
      IF v_in_class IS NOT NULL AND v_in_class <> v_class.class_key THEN
        RAISE EXCEPTION 'Inputs must all be the same material class; blending is not supported';
      END IF;
    END IF;
    v_in_class := v_class.class_key;
    IF v_type.type_key <> 'disposal' THEN
      IF v_cap < current_date THEN RAISE EXCEPTION '% is past its use-by date', v_line->>'code'; END IF;
      IF EXISTS (SELECT 1 FROM public.strains s WHERE s.nocopk = v_input_strain AND s.regulated) THEN
        RAISE EXCEPTION '% is regulated material; transformations cover lawful gourmet and functional food material only',
          v_line->>'code';
      END IF;
    END IF;

    v_qty := public.mp_material_quantity(v_line->>'quantity', 'Input quantity');
    IF NULLIF(v_line->>'expected_remaining', '') IS NOT NULL THEN
      v_expected := (v_line->>'expected_remaining')::numeric;
      IF v_expected <> v_remaining THEN
        RAISE EXCEPTION '% changed: % % remain, not %. Refresh and try again',
          v_line->>'code', trim_scale(v_remaining), v_unit, v_expected;
      END IF;
    END IF;
    IF v_qty > v_remaining THEN
      RAISE EXCEPTION '% has % % left; % was requested', v_line->>'code', trim_scale(v_remaining), v_unit, v_qty;
    END IF;
    IF v_class.source_kind = 'product' AND v_qty <> v_remaining THEN
      RAISE EXCEPTION 'A tray is used whole: % holds % g', v_line->>'code', trim_scale(v_remaining);
    END IF;
    v_in := v_in + v_qty;
    v_strains := v_strains || coalesce(v_input_strain, 0);
    v_inputs := v_inputs || jsonb_build_array(v_line || jsonb_build_object('line', v_n, 'class', v_class.class_key,
      'quantity', v_qty, 'remaining', v_remaining));
  END LOOP;

  -- Provenance: one strain or none, never an arbitrary pick.
  IF (SELECT count(DISTINCT x) FROM unnest(v_strains) x WHERE x <> 0) > 1 THEN
    RAISE EXCEPTION 'The inputs have different strains; blending is not supported';
  END IF;
  v_missing_strain := 0 = ANY(v_strains);
  IF NOT v_missing_strain THEN v_strain := v_strains[1]; END IF;
  SELECT species_strain INTO v_strain_name FROM public.strains WHERE nocopk = v_strain;
  v_vendor := NULL; v_batch := NULL;
  IF cardinality(v_vendors) = v_n AND (SELECT count(DISTINCT x) = 1 AND count(x) = v_n FROM unnest(v_vendors) x) THEN
    v_vendor := v_vendors[1];
  END IF;
  IF cardinality(v_batches) = v_n AND (SELECT count(DISTINCT x) = 1 AND count(x) = v_n FROM unnest(v_batches) x) THEN
    v_batch := v_batches[1];
  END IF;
  SELECT coalesce(jsonb_agg(coalesce(NULLIF(btrim(l.lot_id), ''), l.nocopk::text) ORDER BY l.nocopk), '[]')::text
    INTO v_parents FROM public.lots l WHERE l.nocopk = ANY(v_origins);

  SELECT nocopk INTO v_consumed FROM public.locations WHERE lower(btrim(name)) = 'consumed'
    ORDER BY CASE WHEN coalesce(active, false) THEN 0 ELSE 1 END, nocopk LIMIT 1;
  SELECT nocopk INTO v_storage FROM public.locations WHERE lower(btrim(name)) IN ('products storage', 'product storage')
    ORDER BY CASE WHEN coalesce(active, false) THEN 0 ELSE 1 END, nocopk LIMIT 1;
  IF v_consumed IS NULL OR v_storage IS NULL THEN
    RAISE EXCEPTION 'The Consumed and Products Storage locations are required';
  END IF;

  -- Additions are described, not interpreted.
  IF jsonb_typeof(p->'additions') = 'array' AND jsonb_array_length(p->'additions') > 0 THEN
    IF NOT v_type.allows_additions THEN RAISE EXCEPTION '% does not take added material', v_type.display_name; END IF;
    FOR v_line IN SELECT value FROM jsonb_array_elements(p->'additions') LOOP
      IF NULLIF(btrim(v_line->>'description'), '') IS NULL OR coalesce(v_line->>'unit', '') NOT IN ('g', 'ml') THEN
        RAISE EXCEPTION 'Each addition needs a description and a unit of g or ml';
      END IF;
      v_additions := v_additions || jsonb_build_array(jsonb_build_object('description', btrim(v_line->>'description'),
        'unit', v_line->>'unit', 'quantity', public.mp_material_quantity(v_line->>'quantity', 'Added quantity')));
    END LOOP;
  END IF;

  -- Outputs: validate and total everything before anything is written.
  IF v_type.output_kind = 'none' THEN
    IF jsonb_typeof(p->'outputs') = 'array' AND jsonb_array_length(p->'outputs') > 0 THEN
      RAISE EXCEPTION '% has no outputs', v_type.display_name;
    END IF;
    IF v_notes IS NULL THEN RAISE EXCEPTION 'A reason in notes is required to dispose of material'; END IF;
    SELECT jsonb_agg(jsonb_build_object('class', i->>'class', 'disposition', 'disposed', 'quantity', i->'quantity'))
      INTO v_outputs FROM jsonb_array_elements(v_inputs) i;
    v_out := v_in;
  ELSE
    IF jsonb_typeof(p->'outputs') IS DISTINCT FROM 'array' OR jsonb_array_length(p->'outputs') = 0 THEN
      RAISE EXCEPTION 'At least one measured output is required';
    END IF;
    FOR v_line IN SELECT value FROM jsonb_array_elements(p->'outputs') LOOP
      v_disposition := coalesce(NULLIF(v_line->>'disposition', ''), 'retained');
      IF v_disposition NOT IN ('retained', 'disposed') THEN RAISE EXCEPTION 'An output is either retained or disposed'; END IF;
      v_use_by := NULLIF(v_line->>'use_by', '')::date;
      v_location := coalesce(NULLIF(v_line->>'location_id', '')::bigint, v_storage);
      PERFORM 1 FROM public.locations WHERE nocopk = v_location AND coalesce(active, true)
        AND NOT public.mp_lifecycle_is_terminal_location(name);
      IF NOT FOUND THEN RAISE EXCEPTION 'Output location % is not an active storage location', v_location; END IF;

      IF v_type.output_kind = 'product' THEN
        IF v_disposition <> 'retained' THEN RAISE EXCEPTION 'Record material lost while packaging as loss'; END IF;
        SELECT k.class_key, k.package_form, i.name, i.category INTO v_form
          FROM public.mp_material_package_items k JOIN public.items i ON i.nocopk = k.item_id
          WHERE k.item_id = NULLIF(v_line->>'package_item_id', '')::bigint AND k.active AND coalesce(i.active, true);
        IF NOT FOUND THEN RAISE EXCEPTION 'Choose an active powder or capsule package Item'; END IF;
        IF v_form.class_key <> v_in_class THEN
          RAISE EXCEPTION '% cannot be filled from %', v_form.name, v_in_class;
        END IF;
        v_count := coalesce(NULLIF(v_line->>'package_count', '')::integer, 1);
        IF v_count NOT BETWEEN 1 AND 500 THEN RAISE EXCEPTION 'Package count must be between 1 and 500'; END IF;
        v_units := NULLIF(v_line->>'unit_count', '')::integer;
        IF v_form.package_form = 'capsule' AND coalesce(v_units, 0) < 1 THEN
          RAISE EXCEPTION 'A capsule package needs the number of capsules';
        ELSIF v_form.package_form = 'powder' AND v_units IS NOT NULL THEN
          RAISE EXCEPTION 'Only capsule packages have a capsule count';
        END IF;
        IF v_use_by IS NULL THEN RAISE EXCEPTION 'A package needs a use-by date'; END IF;
        IF v_use_by < v_at::date THEN RAISE EXCEPTION 'The use-by date is before the packaging date'; END IF;
        v_package_class := initcap(coalesce(NULLIF(btrim(v_line->>'package_class'), ''), 'Retail'));
        IF v_package_class NOT IN ('Retail', 'Sample') THEN RAISE EXCEPTION 'Package class must be Retail or Sample'; END IF;
        v_qty := public.mp_material_quantity(v_line->>'net_weight_g', 'Net weight per package');
        v_out := v_out + v_qty * v_count;
        v_line := jsonb_build_object('class', v_in_class, 'disposition', 'retained', 'quantity', v_qty, 'count', v_count,
          'units', v_units, 'form', v_form.package_form, 'item_id', v_line->'package_item_id', 'name', v_form.name,
          'category', v_form.category, 'package_class', v_package_class);
      ELSE
        SELECT c.* INTO v_class FROM public.mp_material_classes c JOIN public.mp_transformation_type_classes r USING (class_key)
          WHERE c.class_key = v_line->>'class' AND r.type_key = v_type.type_key AND r.direction = 'output';
        IF NOT FOUND THEN
          RAISE EXCEPTION '% does not produce %', v_type.display_name, coalesce(v_line->>'class', '(no class)');
        END IF;
        IF v_type.same_class AND v_class.class_key <> v_in_class THEN
          RAISE EXCEPTION '% keeps the material class %', v_type.display_name, v_in_class;
        END IF;
        IF v_line ? 'unit' AND v_line->>'unit' IS DISTINCT FROM v_class.unit THEN
          RAISE EXCEPTION '% is measured in %', v_class.display_name, v_class.unit;
        END IF;
        v_qty := public.mp_material_quantity(v_line->>'quantity', v_class.display_name);
        IF v_class.unit = v_unit THEN v_out := v_out + v_qty; END IF;
        v_line := jsonb_build_object('class', v_class.class_key, 'disposition', v_disposition, 'quantity', v_qty,
          'notes', NULLIF(btrim(v_line->>'notes'), ''));
      END IF;
      -- An output may expire earlier than its inputs, never later.
      IF v_use_by > v_cap THEN
        RAISE EXCEPTION 'The use-by date % is later than the input material allows (%)', v_use_by, v_cap;
      END IF;
      v_outputs := v_outputs || jsonb_build_array(v_line || jsonb_build_object('location_id', v_location,
        'use_by', coalesce(v_use_by, v_cap)));
    END LOOP;
  END IF;

  -- Conservation.
  IF NULLIF(p->'loss'->>'quantity', '') IS NOT NULL AND (p->'loss'->>'quantity')::numeric <> 0 THEN
    IF v_type.output_kind = 'none' THEN RAISE EXCEPTION 'Disposal records the whole quantity; it has no separate loss'; END IF;
    v_loss := public.mp_material_quantity(p->'loss'->>'quantity', 'Loss');
    IF v_loss_reason IS NULL THEN RAISE EXCEPTION 'A loss needs a reason'; END IF;
    IF v_loss > v_in THEN RAISE EXCEPTION 'The loss is greater than the input'; END IF;
  ELSE v_loss_reason := NULL; END IF;
  IF v_type.balance_rule = 'conserved' AND v_in <> v_out + v_loss THEN
    RAISE EXCEPTION 'Quantities do not balance: input % %, outputs %, loss %', v_in, v_unit, v_out, v_loss;
  ELSIF v_type.balance_rule = 'reducing' THEN
    v_removed := v_in - v_out - v_loss;
    IF v_removed < 0 THEN
      RAISE EXCEPTION 'Quantities do not balance: outputs % and loss % exceed the input % %', v_out, v_loss, v_in, v_unit;
    END IF;
  END IF;

  -- Write. Output Lots first, so the event can name them.
  PERFORM set_config('mushroomprocess.material_transformation', 'on', true);
  v_id := nextval('public.mp_material_transformations_transformation_id_seq');
  v_event := public.mp_events_insert(
    v_lot_inputs[1], v_product_inputs[1], 'MaterialTransformation', v_at, v_operator, v_station,
    jsonb_build_object('action', v_type.display_name, 'transformation_id', v_id, 'transformation_type', v_type.type_key,
      'input_codes', (SELECT jsonb_agg(i->>'code') FROM jsonb_array_elements(v_inputs) i),
      'input_total', v_in, 'input_unit', v_unit, 'loss_quantity', v_loss, 'loss_reason', v_loss_reason,
      'removed_quantity', v_removed, 'note', v_notes));
  INSERT INTO public.mp_material_transformations(transformation_id, idempotency_key, request_fingerprint, type_key, input_unit,
    input_total, loss_quantity, loss_reason, removed_quantity, strain_id, provenance_ambiguous, operator, station, occurred_at,
    notes, event_id)
  VALUES (v_id, v_key, v_fingerprint, v_type.type_key, v_unit, v_in, v_loss, v_loss_reason, v_removed, v_strain,
    v_missing_strain, v_operator, v_station, v_at, v_notes, v_event);

  INSERT INTO public.mp_material_transformation_additions(transformation_id, line_no, description, quantity, unit)
  SELECT v_id, n, a->>'description', (a->>'quantity')::numeric, a->>'unit'
  FROM jsonb_array_elements(v_additions) WITH ORDINALITY x(a, n);

  FOR v_line IN SELECT value FROM jsonb_array_elements(v_inputs) LOOP
    v_qty := (v_line->>'quantity')::numeric;
    v_remaining := (v_line->>'remaining')::numeric - v_qty;
    INSERT INTO public.mp_material_transformation_inputs(transformation_id, line_no, lot_id, product_id, class_key, quantity,
      unit, remaining_before, remaining_after, source_before)
    VALUES (v_id, (v_line->>'line')::integer, NULLIF(v_line->>'lot_nocopk', '')::bigint,
      NULLIF(v_line->>'product_nocopk', '')::bigint, v_line->>'class', v_qty, v_unit,
      (v_line->>'remaining')::numeric, v_remaining, v_line->'before');
    IF NULLIF(v_line->>'lot_nocopk', '') IS NOT NULL THEN
      v_ref := (v_line->>'lot_nocopk')::bigint;
      UPDATE public.lots SET
        remaining_weight_g = CASE v_unit WHEN 'g' THEN v_remaining ELSE remaining_weight_g END,
        remaining_volume_ml = CASE v_unit WHEN 'ml' THEN v_remaining ELSE remaining_volume_ml END,
        status = CASE WHEN v_remaining > 0 THEN status WHEN v_type.output_kind = 'none' THEN 'Retired' ELSE 'Consumed' END,
        retired_at = CASE WHEN v_remaining = 0 AND v_type.output_kind = 'none' THEN v_at ELSE retired_at END
      WHERE nocopk = v_ref;
      IF v_remaining = 0 THEN PERFORM public.mp_lot_set_location(v_ref, v_consumed); END IF;
      PERFORM public.mp_events_link_lot(v_event, v_ref);
    ELSE
      v_ref := (v_line->>'product_nocopk')::bigint;
      UPDATE public.products SET net_weight_g = 0, net_weight_oz = 0, tray_state = 'empty_tray' WHERE nocopk = v_ref;
      PERFORM public.mp_product_set_storage_location(v_ref, v_consumed);
      PERFORM public.mp_events_link_product(v_event, v_ref);
    END IF;
  END LOOP;

  v_n := 0;
  FOR v_line IN SELECT value FROM jsonb_array_elements(v_outputs) LOOP
    v_qty := (v_line->>'quantity')::numeric;
    IF v_line->>'disposition' = 'disposed' THEN
      v_n := v_n + 1;
      INSERT INTO public.mp_material_transformation_outputs(transformation_id, line_no, disposition, class_key, quantity, unit)
      SELECT v_id, v_n, 'disposed', c.class_key, v_qty, c.unit FROM public.mp_material_classes c WHERE c.class_key = v_line->>'class';
    ELSIF v_type.output_kind = 'product' THEN
      FOR v_count IN 1..(v_line->>'count')::integer LOOP
        v_n := v_n + 1;
        INSERT INTO public.products(item_id, name_mat, item_category_mat, net_weight_g, net_weight_oz, pack_date, use_by,
          package_class, package_item_id, package_size, package_count, storage_location_id, origin_lot_ids_json, strain_id, notes, operator)
        SELECT (v_line->>'item_id')::bigint, v_line->>'name', v_line->>'category', v_qty, v_qty / 28.349523125, v_at::date,
          (v_line->>'use_by')::date, v_line->>'package_class', (v_line->>'item_id')::bigint,
          CASE v_line->>'form' WHEN 'capsule' THEN (v_line->>'units') || ' capsules' ELSE v_qty::text || ' g' END, 1,
          (v_line->>'location_id')::bigint,
          (SELECT coalesce(jsonb_agg(l.lot_id ORDER BY l.nocopk), '[]')::text FROM public.lots l
            WHERE l.nocopk = ANY(v_origins || v_ancestors)), v_strain, v_notes, v_operator
        RETURNING nocopk INTO v_new;
        -- Every upstream material Lot and harvest origin stays visible on the package itself.
        INSERT INTO public._m2m_products_lots_origin_lots(products_id, lots_id)
        SELECT v_new, x FROM (SELECT DISTINCT unnest(v_origins || v_ancestors) x) a ON CONFLICT DO NOTHING;
        PERFORM public.mp_product_set_storage_location(v_new, (v_line->>'location_id')::bigint);
        INSERT INTO public.mp_material_transformation_outputs(transformation_id, line_no, disposition, product_id, class_key,
          quantity, unit, package_form, unit_count)
        VALUES (v_id, v_n, 'retained', v_new, v_line->>'class', v_qty, 'g', v_line->>'form', (v_line->>'units')::integer);
        PERFORM public.mp_events_link_product(v_event, v_new);
      END LOOP;
    ELSE
      v_n := v_n + 1;
      SELECT * INTO v_class FROM public.mp_material_classes WHERE class_key = v_line->>'class';
      INSERT INTO public.lots(lot_id, item_id, item_name_mat, item_category_mat, strain_id, strain_species_strain_mat,
        vendor_name_mat, vendor_name, vendor_batch, qty, status, location_id, operator, created_at, use_by, process_stage,
        material_state, material_weight_g, remaining_weight_g, total_volume_ml, remaining_volume_ml, source_lot_id,
        parents_json, notes)
      SELECT public.mp_generate_lot_id(), i.nocopk, i.name, v_class.class_key, v_strain, v_strain_name, v_vendor, v_vendor,
        v_batch, 1, v_class.lot_status, (v_line->>'location_id')::bigint, v_operator, v_at, (v_line->>'use_by')::date,
        v_type.type_key, v_class.material_state,
        CASE v_class.unit WHEN 'g' THEN v_qty END, CASE v_class.unit WHEN 'g' THEN v_qty END,
        CASE v_class.unit WHEN 'ml' THEN v_qty END, CASE v_class.unit WHEN 'ml' THEN v_qty END,
        -- source_lot_id is a single direct parent; a merge has several and keeps them in the ledger.
        CASE WHEN cardinality(v_lot_inputs) = 1 THEN v_lot_inputs[1] END, v_parents, v_line->>'notes'
      FROM public.items i WHERE i.nocopk = v_class.item_id
      RETURNING nocopk INTO v_new;
      PERFORM public.mp_lot_set_location(v_new, (v_line->>'location_id')::bigint);
      INSERT INTO public.mp_material_transformation_outputs(transformation_id, line_no, disposition, lot_id, class_key, quantity, unit)
      VALUES (v_id, v_n, 'retained', v_new, v_class.class_key, v_qty, v_class.unit);
      PERFORM public.mp_events_link_lot(v_event, v_new);
    END IF;
  END LOOP;
  PERFORM set_config('mushroomprocess.material_transformation', '', true);
  RETURN public.mp_material_transformation_result(v_id);
END $$;
COMMENT ON FUNCTION public.mp_material_transform(jsonb) IS
  'Records one measured material transformation atomically and idempotently (#98-#101): locks and draws down the inputs, creates Lots or powder Products, records loss and disposal, and writes one event.';

CREATE FUNCTION public.mp_material_reverse(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  v_key text := NULLIF(btrim(p->>'idempotency_key'), '');
  v_operator text := public.mp_normalize_operator_identity(p->>'operator');
  v_reason text := NULLIF(btrim(p->>'reason'), '');
  v_fingerprint text := md5('reverse:' || (p - 'idempotency_key')::text);
  v_target bigint := NULLIF(p->>'transformation_id', '')::bigint;
  v_now timestamp := now()::timestamp;
  v_prior public.mp_material_transformations%ROWTYPE;
  v_done public.mp_material_transformations%ROWTYPE;
  v_line record;
  v_remaining numeric;
  v_id bigint;
  v_event bigint;
  v_consumed bigint;
BEGIN
  IF v_key IS NULL OR v_operator IS NULL OR v_reason IS NULL OR v_target IS NULL THEN
    RAISE EXCEPTION 'A reversal needs a transformation, an operator, a reason and an idempotency key';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('mp_material:' || v_key, 0));
  SELECT * INTO v_prior FROM public.mp_material_transformations WHERE idempotency_key = v_key;
  IF FOUND THEN
    IF v_prior.request_fingerprint <> v_fingerprint THEN
      RAISE EXCEPTION 'This idempotency key was already used for a different request';
    END IF;
    RETURN public.mp_material_transformation_result(v_prior.transformation_id, true);
  END IF;
  SELECT * INTO v_done FROM public.mp_material_transformations WHERE transformation_id = v_target FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Transformation not found: %', v_target; END IF;
  IF v_done.reverses_id IS NOT NULL THEN RAISE EXCEPTION 'A reversal cannot be reversed; record the transformation again'; END IF;
  IF EXISTS (SELECT 1 FROM public.mp_material_transformations WHERE reverses_id = v_target) THEN
    RAISE EXCEPTION 'Transformation % is already reversed', v_target;
  END IF;
  IF EXISTS (SELECT 1 FROM public.mp_material_transformation_outputs WHERE transformation_id = v_target AND product_id IS NOT NULL) THEN
    RAISE EXCEPTION 'Packaged Products are corrected through Products and reconciliation, not by reversal';
  END IF;

  PERFORM 1 FROM public.lots WHERE nocopk IN (
    SELECT lot_id FROM public.mp_material_transformation_inputs WHERE transformation_id = v_target
    UNION SELECT lot_id FROM public.mp_material_transformation_outputs WHERE transformation_id = v_target) ORDER BY nocopk FOR UPDATE;
  PERFORM 1 FROM public.products WHERE nocopk IN (
    SELECT product_id FROM public.mp_material_transformation_inputs WHERE transformation_id = v_target) ORDER BY nocopk FOR UPDATE;
  SELECT nocopk INTO v_consumed FROM public.locations WHERE lower(btrim(name)) = 'consumed'
    ORDER BY CASE WHEN coalesce(active, false) THEN 0 ELSE 1 END, nocopk LIMIT 1;

  FOR v_line IN SELECT m.lot_id code, m.status, m.initial_quantity, m.remaining_quantity, m.is_terminal
                FROM public.mp_material_transformation_outputs o JOIN public.v_material_lots m ON m.lot_nocopk = o.lot_id
                WHERE o.transformation_id = v_target LOOP
    IF v_line.is_terminal OR v_line.remaining_quantity <> v_line.initial_quantity THEN
      RAISE EXCEPTION 'Lot % was already used or retired (%); reverse the later steps first', v_line.code, v_line.status;
    END IF;
  END LOOP;

  PERFORM set_config('mushroomprocess.material_transformation', 'on', true);
  v_id := nextval('public.mp_material_transformations_transformation_id_seq');
  v_event := public.mp_events_insert(
    (SELECT lot_id FROM public.mp_material_transformation_inputs WHERE transformation_id = v_target AND line_no = 1),
    (SELECT product_id FROM public.mp_material_transformation_inputs WHERE transformation_id = v_target AND line_no = 1),
    'MaterialTransformationReversed', v_now, v_operator, v_done.station,
    jsonb_build_object('transformation_id', v_id, 'reverses_id', v_target, 'transformation_type', v_done.type_key, 'reason', v_reason));

  FOR v_line IN SELECT i.*, l.lot_id code, l.status, l.remaining_weight_g, l.remaining_volume_ml, pr.product_id product_code,
                       pr.tray_state, pr.net_weight_g, pr.storage_location_id
                FROM public.mp_material_transformation_inputs i LEFT JOIN public.lots l ON l.nocopk = i.lot_id
                LEFT JOIN public.products pr ON pr.nocopk = i.product_id WHERE i.transformation_id = v_target ORDER BY i.line_no LOOP
    IF v_line.lot_id IS NOT NULL THEN
      v_remaining := CASE v_line.unit WHEN 'g' THEN v_line.remaining_weight_g ELSE v_line.remaining_volume_ml END;
      IF public.mp_lifecycle_is_terminal_status(v_line.status) AND v_remaining > 0 THEN
        RAISE EXCEPTION 'Lot % was retired after this transformation', v_line.code;
      END IF;
      UPDATE public.lots SET
        remaining_weight_g = CASE v_line.unit WHEN 'g' THEN v_remaining + v_line.quantity ELSE remaining_weight_g END,
        remaining_volume_ml = CASE v_line.unit WHEN 'ml' THEN v_remaining + v_line.quantity ELSE remaining_volume_ml END,
        status = CASE WHEN v_remaining = 0 THEN v_line.source_before->>'status' ELSE status END,
        retired_at = CASE WHEN v_remaining = 0 THEN NULL ELSE retired_at END
      WHERE nocopk = v_line.lot_id;
      IF v_remaining = 0 THEN
        PERFORM public.mp_lot_set_location(v_line.lot_id, (v_line.source_before->>'location_id')::bigint);
      END IF;
      PERFORM public.mp_events_link_lot(v_event, v_line.lot_id);
    ELSE
      IF v_line.tray_state <> 'empty_tray' OR v_line.net_weight_g <> 0 OR v_line.storage_location_id IS DISTINCT FROM v_consumed THEN
        RAISE EXCEPTION 'Product % changed after this transformation', v_line.product_code;
      END IF;
      UPDATE public.products SET net_weight_g = (v_line.source_before->>'net_weight_g')::numeric,
        net_weight_oz = (v_line.source_before->>'net_weight_oz')::numeric, tray_state = v_line.source_before->>'tray_state'
      WHERE nocopk = v_line.product_id;
      PERFORM public.mp_product_set_storage_location(v_line.product_id, (v_line.source_before->>'location_id')::bigint);
      PERFORM public.mp_events_link_product(v_event, v_line.product_id);
    END IF;
  END LOOP;
  -- The Lots this step created stay as history, with nothing left in them.
  FOR v_line IN SELECT o.lot_id, o.unit FROM public.mp_material_transformation_outputs o
                WHERE o.transformation_id = v_target AND o.lot_id IS NOT NULL LOOP
    UPDATE public.lots SET remaining_weight_g = CASE v_line.unit WHEN 'g' THEN 0 ELSE remaining_weight_g END,
      remaining_volume_ml = CASE v_line.unit WHEN 'ml' THEN 0 ELSE remaining_volume_ml END,
      status = 'Retired', retired_at = v_now WHERE nocopk = v_line.lot_id;
    PERFORM public.mp_lot_set_location(v_line.lot_id, v_consumed);
    PERFORM public.mp_events_link_lot(v_event, v_line.lot_id);
  END LOOP;

  INSERT INTO public.mp_material_transformations(transformation_id, idempotency_key, request_fingerprint, type_key, reverses_id,
    input_unit, input_total, strain_id, provenance_ambiguous, operator, station, occurred_at, notes, event_id)
  VALUES (v_id, v_key, v_fingerprint, v_done.type_key, v_target, v_done.input_unit, v_done.input_total, v_done.strain_id,
    v_done.provenance_ambiguous, v_operator, v_done.station, v_now, v_reason, v_event);
  PERFORM set_config('mushroomprocess.material_transformation', '', true);
  RETURN public.mp_material_transformation_result(v_id);
END $$;
COMMENT ON FUNCTION public.mp_material_reverse(jsonb) IS
  'Undoes one transformation whose outputs are untouched, with a reason. History is kept; the created Lots are retired empty.';

-- Freeze dryer input other than trays (#99). Trays keep mp_products_move_to_freeze_dryer.
CREATE FUNCTION public.mp_material_move_to_freeze_dryer(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
  v_operator text := public.mp_normalize_operator_identity(p->>'operator');
  v_location bigint := NULLIF(p->>'location_id', '')::bigint;
  v_name text;
  v_lot public.lots%ROWTYPE;
  v_from text;
  v_event bigint;
BEGIN
  IF v_operator IS NULL THEN RAISE EXCEPTION 'The operator is required'; END IF;
  SELECT name INTO v_name FROM public.locations WHERE nocopk = v_location AND coalesce(active, true) AND lower(name) LIKE '%freeze dryer%';
  IF NOT FOUND THEN RAISE EXCEPTION 'Selected location is not an active Freeze Dryer location'; END IF;
  SELECT * INTO v_lot FROM public.lots WHERE nocopk = NULLIF(p->>'lot_nocopk', '')::bigint FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Lot not found'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.mp_transformation_type_classes
                 WHERE type_key = 'drying' AND direction = 'input' AND class_key = v_lot.item_category_mat) THEN
    RAISE EXCEPTION 'Lot % is not a liquid extract that can be dried', v_lot.lot_id;
  END IF;
  IF public.mp_lifecycle_is_terminal_status(v_lot.status) THEN RAISE EXCEPTION 'Lot % is no longer active (%)', v_lot.lot_id, v_lot.status; END IF;
  IF EXISTS (SELECT 1 FROM public.strains s WHERE s.nocopk = v_lot.strain_id AND s.regulated) THEN
    RAISE EXCEPTION 'Lot % is regulated material; transformations cover lawful gourmet and functional food material only', v_lot.lot_id;
  END IF;
  IF v_lot.location_id = v_location AND v_lot.process_stage = 'freeze_drying' THEN
    RETURN jsonb_build_object('lot_nocopk', v_lot.nocopk, 'lot_id', v_lot.lot_id, 'location', v_name, 'replayed', true);
  END IF;
  SELECT name INTO v_from FROM public.locations WHERE nocopk = v_lot.location_id;
  UPDATE public.lots SET process_stage = 'freeze_drying' WHERE nocopk = v_lot.nocopk;
  PERFORM public.mp_lot_set_location(v_lot.nocopk, v_location);
  v_event := public.mp_events_insert(v_lot.nocopk, NULL, 'MovedToFreezeDryer', now()::timestamp, v_operator,
    coalesce(NULLIF(btrim(p->>'station'), ''), 'Extraction'),
    jsonb_build_object('previous_process_stage', v_lot.process_stage, 'previous_storage_location', v_from,
      'new_storage_location_id', v_location, 'new_storage_location', v_name, 'note', NULLIF(btrim(p->>'notes'), '')));
  PERFORM public.mp_events_link_lot(v_event, v_lot.nocopk);
  RETURN jsonb_build_object('lot_nocopk', v_lot.nocopk, 'lot_id', v_lot.lot_id, 'location', v_name, 'replayed', false, 'event_id', v_event);
END $$;

-- Read model for an Extraction page (#101), opened by the Lot code that is already on the label.
CREATE FUNCTION public.mp_material_lot_detail(p_lot_id text) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog, public, pg_temp AS $$
  SELECT jsonb_build_object(
    'lot', to_jsonb(m),
    'next_types', CASE WHEN m.is_terminal THEN '[]'::jsonb ELSE
      (SELECT coalesce(jsonb_agg(jsonb_build_object('type', t.type_key, 'name', t.display_name, 'balance_rule', t.balance_rule,
          'allows_additions', t.allows_additions, 'output_kind', t.output_kind,
          'outputs', (SELECT coalesce(jsonb_agg(jsonb_build_object('class', c.class_key, 'name', c.display_name, 'unit', c.unit)
                        ORDER BY c.sort_order), '[]')
                      FROM public.mp_transformation_type_classes r JOIN public.mp_material_classes c USING (class_key)
                      WHERE r.type_key = t.type_key AND r.direction = 'output'
                        AND (NOT t.same_class OR c.class_key = m.class_key))) ORDER BY t.sort_order), '[]')
       FROM public.mp_transformation_types t JOIN public.mp_transformation_type_classes i USING (type_key)
       WHERE t.active AND i.direction = 'input' AND i.class_key = m.class_key) END,
    'transformations', (SELECT coalesce(jsonb_agg(public.mp_material_transformation_result(x.id) ORDER BY x.id), '[]') FROM (
        SELECT transformation_id id FROM public.mp_material_transformation_inputs WHERE lot_id = m.lot_nocopk
        UNION SELECT transformation_id FROM public.mp_material_transformation_outputs WHERE lot_id = m.lot_nocopk) x),
    'upstream', (SELECT coalesce(jsonb_agg(to_jsonb(u)), '[]') FROM public.mp_material_trace('lot', m.lot_nocopk, 'upstream') u),
    'downstream', (SELECT coalesce(jsonb_agg(to_jsonb(d)), '[]') FROM public.mp_material_trace('lot', m.lot_nocopk, 'downstream') d))
  FROM public.v_material_lots m WHERE m.lot_id = btrim(p_lot_id);
$$;

COMMIT;

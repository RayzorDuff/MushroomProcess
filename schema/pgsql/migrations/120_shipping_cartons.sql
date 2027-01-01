-- Stocked cartons, packed sizes of products and an optional carton suggestion (#196).
-- Advisory only: no quote, postage, print, inventory or order state depends on a carton.
BEGIN;
SET LOCAL lock_timeout = '10s';
DO $$ BEGIN
 IF to_regprocedure('public.mp_shipping_unit_display(public.mp_commerce_inventory_assignments)') IS NULL
    OR to_regprocedure('public.mp_shipping_correct_manual(jsonb)') IS NULL THEN
  RAISE EXCEPTION 'Install migrations through 102 before 120';
 END IF;
END $$;

-- Inches and ounces, like the package form. The stock count may fall below zero when a packer uses
-- a carton that was never counted; the page then asks for a count.
CREATE TABLE IF NOT EXISTS public.mp_shipping_cartons (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 stock_code text NOT NULL CHECK (stock_code ~ '^[A-Z0-9][A-Z0-9._-]{0,39}$'),
 description text NOT NULL DEFAULT '' CHECK (length(description) <= 120),
 inner_length numeric(6,2) NOT NULL CHECK (inner_length > 0),
 inner_width numeric(6,2) NOT NULL CHECK (inner_width > 0),
 inner_height numeric(6,2) NOT NULL CHECK (inner_height > 0),
 outer_length numeric(6,2) NOT NULL CHECK (outer_length >= inner_length),
 outer_width numeric(6,2) NOT NULL CHECK (outer_width >= inner_width),
 outer_height numeric(6,2) NOT NULL CHECK (outer_height >= inner_height),
 empty_weight_oz numeric(7,2) NOT NULL CHECK (empty_weight_oz > 0),
 on_hand integer NOT NULL DEFAULT 0,
 active boolean NOT NULL DEFAULT true,
 version integer NOT NULL DEFAULT 1,
 updated_by text NOT NULL, updated_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE (stock_code)
);
-- The size of one packed unit, by item and package size. Padding is added on every side.
CREATE TABLE IF NOT EXISTS public.mp_shipping_packed_sizes (
 item_id bigint NOT NULL REFERENCES public.items(nocopk),
 package_size text NOT NULL DEFAULT '',
 length numeric(6,2) NOT NULL CHECK (length > 0),
 width numeric(6,2) NOT NULL CHECK (width > 0),
 height numeric(6,2) NOT NULL CHECK (height > 0),
 padding numeric(4,2) NOT NULL DEFAULT 0 CHECK (padding >= 0),
 keep_upright boolean NOT NULL DEFAULT false,
 updated_by text NOT NULL, updated_at timestamptz NOT NULL DEFAULT now(),
 PRIMARY KEY (item_id, package_size)
);
-- The carton the packer confirmed, with the suggestion shown at that moment.
CREATE TABLE IF NOT EXISTS public.mp_shipping_box_cartons (
 box_id uuid PRIMARY KEY REFERENCES public.mp_shipping_boxes(id),
 carton_id uuid NOT NULL REFERENCES public.mp_shipping_cartons(id),
 suggested_carton_id uuid REFERENCES public.mp_shipping_cartons(id),
 confirmed_by text NOT NULL, confirmed_at timestamptz NOT NULL DEFAULT now()
);
-- Every stock movement and measurement change. reference makes a repeated request harmless.
CREATE TABLE IF NOT EXISTS public.mp_shipping_carton_events (
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 action text NOT NULL CHECK (action IN ('save','receive','count','use','return','packed_size')),
 carton_id uuid REFERENCES public.mp_shipping_cartons(id),
 box_id uuid REFERENCES public.mp_shipping_boxes(id),
 quantity integer NOT NULL DEFAULT 0, on_hand integer,
 reference text UNIQUE,
 operator text NOT NULL, detail jsonb NOT NULL DEFAULT '{}', created_at timestamptz NOT NULL DEFAULT now()
);
REVOKE ALL ON public.mp_shipping_cartons, public.mp_shipping_packed_sizes, public.mp_shipping_box_cartons,
 public.mp_shipping_carton_events FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.mp_shipping_carton_events_immutable() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
 RAISE EXCEPTION 'Carton history cannot be changed';
END $$;
DROP TRIGGER IF EXISTS mp_shipping_carton_events_immutable ON public.mp_shipping_carton_events;
CREATE TRIGGER mp_shipping_carton_events_immutable BEFORE UPDATE OR DELETE ON public.mp_shipping_carton_events
 FOR EACH ROW EXECUTE FUNCTION public.mp_shipping_carton_events_immutable();

-- A positive measurement with up to two decimals, or a sentence the packer can act on.
CREATE OR REPLACE FUNCTION public.mp_shipping_carton_number(p jsonb, field text, label text, minimum numeric, maximum numeric)
RETURNS numeric LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE value text := btrim(coalesce(p->>field, ''));
BEGIN
 IF value !~ '^[0-9]{1,4}(\.[0-9]{1,2})?$' OR value::numeric < minimum OR value::numeric > maximum THEN
  RAISE EXCEPTION 'Enter % between % and %, with up to two decimals', label, minimum, maximum;
 END IF;
 RETURN value::numeric;
END $$;

-- Does this arrangement exist? Places every piece at a corner made by the walls or by earlier pieces.
-- pieces: [{"l","w","h","upright"}], padding included. True always means that a real arrangement was found.
-- False means none was found; a skilled packer may still manage a very tight one.
CREATE OR REPLACE FUNCTION public.mp_shipping_carton_fits(pieces jsonb, box_l numeric, box_w numeric, box_h numeric)
RETURNS boolean LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
 attempt integer; n integer := jsonb_array_length(pieces); k integer := 0; found boolean;
 pl float8[]; pw float8[]; ph float8[]; up boolean[];
 x float8[]; y float8[]; z float8[]; dl float8[]; dw float8[]; dh float8[];
 cx float8[]; cy float8[]; cz float8[];
 c record; o record; i integer; clear boolean; e constant float8 := 0.0001;
BEGIN
 IF n = 0 THEN RETURN false; END IF;
 IF (SELECT sum((v->>'l')::numeric * (v->>'w')::numeric * (v->>'h')::numeric) FROM jsonb_array_elements(pieces) v)
    > box_l * box_w * box_h THEN RETURN false; END IF;
 -- Large pieces first, by volume, then by longest side, then by height.
 FOR attempt IN 1..3 LOOP
  SELECT array_agg(a ORDER BY s DESC, t DESC), array_agg(b ORDER BY s DESC, t DESC),
         array_agg(d ORDER BY s DESC, t DESC), array_agg(u ORDER BY s DESC, t DESC)
   INTO pl, pw, ph, up
   FROM (SELECT (v->>'l')::float8 a, (v->>'w')::float8 b, (v->>'h')::float8 d, coalesce((v->>'upright')::boolean, false) u FROM jsonb_array_elements(pieces) v) q,
   LATERAL (SELECT CASE attempt WHEN 1 THEN a*b*d WHEN 2 THEN greatest(a,b,d) ELSE d END AS s, a*b*d AS t) r;
  x := '{}'; y := '{}'; z := '{}'; dl := '{}'; dw := '{}'; dh := '{}';
  cx := '{0}'; cy := '{0}'; cz := '{0}';
  FOR k IN 1..n LOOP
   found := false;
   <<corner>>
   FOR c IN SELECT DISTINCT a, b, d FROM unnest(cx, cy, cz) u(a, b, d) ORDER BY d, b, a LOOP
    FOR o IN SELECT DISTINCT l, w, h FROM (VALUES
       (pl[k], pw[k], ph[k], true), (pw[k], pl[k], ph[k], true),
       (pl[k], ph[k], pw[k], false), (ph[k], pl[k], pw[k], false),
       (pw[k], ph[k], pl[k], false), (ph[k], pw[k], pl[k], false)) v(l, w, h, standing)
      WHERE standing OR NOT up[k] ORDER BY h, l, w LOOP
     CONTINUE WHEN c.a + o.l > box_l + e OR c.b + o.w > box_w + e OR c.d + o.h > box_h + e;
     clear := c.d < e;
     IF NOT clear THEN
      -- The centre must rest on a piece below.
      FOR i IN 1..k-1 LOOP
       IF abs(z[i] + dh[i] - c.d) < e AND c.a + o.l/2 BETWEEN x[i] AND x[i] + dl[i]
          AND c.b + o.w/2 BETWEEN y[i] AND y[i] + dw[i] THEN clear := true; EXIT; END IF;
      END LOOP;
      CONTINUE WHEN NOT clear;
     END IF;
     FOR i IN 1..k-1 LOOP
      IF c.a + e < x[i] + dl[i] AND x[i] + e < c.a + o.l AND c.b + e < y[i] + dw[i] AND y[i] + e < c.b + o.w
         AND c.d + e < z[i] + dh[i] AND z[i] + e < c.d + o.h THEN clear := false; EXIT; END IF;
     END LOOP;
     CONTINUE WHEN NOT clear;
     x[k] := c.a; y[k] := c.b; z[k] := c.d; dl[k] := o.l; dw[k] := o.w; dh[k] := o.h;
     cx := cx || ARRAY[c.a + o.l, c.a, c.a, c.a + o.l, 0]; cy := cy || ARRAY[c.b, c.b + o.w, c.b, 0, c.b + o.w];
     cz := cz || ARRAY[c.d, c.d, c.d + o.h, c.d, c.d];
     found := true;
     EXIT corner;
    END LOOP;
   END LOOP;
   EXIT WHEN NOT found;
  END LOOP;
  IF found THEN RETURN true; END IF;
 END LOOP;
 RETURN false;
END $$;

-- The units of a box with their packed sizes, and the smallest stocked carton that holds them.
CREATE OR REPLACE FUNCTION public.mp_shipping_carton_suggestion(box uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE units jsonb; missing jsonb; pieces jsonb; c public.mp_shipping_cartons%ROWTYPE; stocked boolean := false;
BEGIN
 SELECT jsonb_agg(jsonb_build_object('item_id', g.item_id, 'item_name', g.item_name, 'package_size', g.package_size,
          'quantity', g.quantity, 'packed', CASE WHEN s.item_id IS NOT NULL THEN jsonb_build_object('length', s.length, 'width', s.width,
            'height', s.height, 'padding', s.padding, 'keep_upright', s.keep_upright) END)
          ORDER BY g.item_name, g.package_size)
  INTO units
  FROM (SELECT i.nocopk AS item_id, max(i.name) AS item_name, coalesce(btrim(d.value->>'size'), '') AS package_size, count(*) AS quantity
    FROM public.mp_shipping_box_units u
    JOIN public.mp_commerce_inventory_assignments a ON (a.provider,a.site_key,a.reference) = (u.provider,u.site_key,u.assignment_reference)
    CROSS JOIN LATERAL (SELECT public.mp_shipping_unit_display(a) AS value) d
    LEFT JOIN public.products pr ON a.kind = 'product' AND pr.nocopk = a.unit_id
    LEFT JOIN public.lots lo ON a.kind = 'lot' AND lo.nocopk = a.unit_id
    LEFT JOIN public.items i ON i.nocopk = coalesce(pr.item_id, lo.item_id)
    WHERE u.box_id = box GROUP BY 1, 3) g
  LEFT JOIN public.mp_shipping_packed_sizes s ON (s.item_id, s.package_size) = (g.item_id, g.package_size);
 IF units IS NULL THEN RETURN jsonb_build_object('reason', 'no_units', 'units', '[]'::jsonb); END IF;
 IF EXISTS (SELECT FROM jsonb_array_elements(units) v WHERE v->'packed' = 'null'::jsonb) THEN
  RETURN jsonb_build_object('reason', 'missing_sizes', 'units', units);
 END IF;
 IF (SELECT sum((v->>'quantity')::integer) FROM jsonb_array_elements(units) v) > 30 THEN
  RETURN jsonb_build_object('reason', 'too_many_units', 'units', units);
 END IF;
 SELECT jsonb_agg(jsonb_build_object('l', (q->>'length')::numeric + 2*(q->>'padding')::numeric, 'w', (q->>'width')::numeric + 2*(q->>'padding')::numeric,
   'h', (q->>'height')::numeric + 2*(q->>'padding')::numeric, 'upright', q->'keep_upright'))
  INTO pieces FROM jsonb_array_elements(units) v, LATERAL (SELECT v->'packed') p(q), generate_series(1, (v->>'quantity')::integer);
 FOR c IN SELECT * FROM public.mp_shipping_cartons WHERE active AND on_hand > 0
   ORDER BY outer_length * outer_width * outer_height, stock_code LOOP
  stocked := true;
  IF public.mp_shipping_carton_fits(pieces, c.inner_length, c.inner_width, c.inner_height) THEN
   RETURN jsonb_build_object('reason', 'fits', 'carton_id', c.id, 'units', units);
  END IF;
 END LOOP;
 RETURN jsonb_build_object('reason', CASE WHEN stocked THEN 'no_fit' ELSE 'no_stock' END, 'units', units);
END $$;

CREATE OR REPLACE FUNCTION public.mp_shipping_carton(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
 act text := coalesce(p->>'action', ''); who text := nullif(btrim(p->>'operator'), '');
 ref text := nullif(btrim(p->>'reference'), ''); why text := nullif(btrim(p->>'reason'), '');
 c public.mp_shipping_cartons%ROWTYPE; b public.mp_shipping_boxes%ROWTYPE;
 used public.mp_shipping_box_cartons%ROWTYPE; prior public.mp_shipping_carton_events%ROWTYPE;
 hint jsonb; packed text; item bigint; amount integer; balance integer; before jsonb;
BEGIN
 IF who IS NULL THEN RAISE EXCEPTION 'Authenticated operator required'; END IF;
 IF act = 'list' THEN
  IF nullif(p->>'id', '') IS NOT NULL THEN
   SELECT * INTO STRICT b FROM public.mp_shipping_boxes WHERE id = (p->>'id')::uuid AND site_key = p->>'site_key';
   hint := public.mp_shipping_carton_suggestion(b.id);
  END IF;
  RETURN jsonb_build_object('box_id', b.id, 'suggestion', hint,
   'confirmed', (SELECT to_jsonb(x) FROM public.mp_shipping_box_cartons x WHERE x.box_id = b.id),
   'cartons', (SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.active DESC, x.outer_length * x.outer_width * x.outer_height, x.stock_code), '[]')
     FROM public.mp_shipping_cartons x));
 END IF;
 -- The shipping lock, so a carton cannot change while postage for the same box is approved.
 PERFORM pg_advisory_xact_lock(520052);

 IF act = 'save' THEN
  c.stock_code := upper(btrim(coalesce(p->>'stock_code', '')));
  IF c.stock_code !~ '^[A-Z0-9][A-Z0-9._-]{0,39}$' THEN
   RAISE EXCEPTION 'Enter a stock code of letters, digits, dots, dashes or underscores'; END IF;
  c.inner_length := public.mp_shipping_carton_number(p, 'inner_length', 'the inside length', 0.5, 108);
  c.inner_width := public.mp_shipping_carton_number(p, 'inner_width', 'the inside width', 0.5, 108);
  c.inner_height := public.mp_shipping_carton_number(p, 'inner_height', 'the inside height', 0.5, 108);
  c.outer_length := public.mp_shipping_carton_number(p, 'outer_length', 'the outside length', 0.5, 108);
  c.outer_width := public.mp_shipping_carton_number(p, 'outer_width', 'the outside width', 0.5, 108);
  c.outer_height := public.mp_shipping_carton_number(p, 'outer_height', 'the outside height', 0.5, 108);
  c.empty_weight_oz := public.mp_shipping_carton_number(p, 'empty_weight_oz', 'the empty weight in ounces', 0.01, 1120);
  IF c.outer_length < c.inner_length OR c.outer_width < c.inner_width OR c.outer_height < c.inner_height THEN
   RAISE EXCEPTION 'Each outside measurement must be at least the inside measurement'; END IF;
  c.description := left(btrim(coalesce(p->>'description', '')), 120);
  c.active := coalesce((p->>'active')::boolean, true);
  IF nullif(p->>'carton_id', '') IS NULL THEN
   IF EXISTS (SELECT FROM public.mp_shipping_cartons WHERE stock_code = c.stock_code) THEN
    RAISE EXCEPTION 'Stock code % already exists. Select that carton to change it', c.stock_code; END IF;
   INSERT INTO public.mp_shipping_cartons(stock_code, description, inner_length, inner_width, inner_height,
     outer_length, outer_width, outer_height, empty_weight_oz, active, updated_by)
    VALUES (c.stock_code, c.description, c.inner_length, c.inner_width, c.inner_height,
     c.outer_length, c.outer_width, c.outer_height, c.empty_weight_oz, c.active, who) RETURNING * INTO c;
  ELSE
   SELECT to_jsonb(x) INTO STRICT before FROM public.mp_shipping_cartons x WHERE id = (p->>'carton_id')::uuid FOR UPDATE;
   IF before->>'version' IS DISTINCT FROM p->>'version' THEN
    RAISE EXCEPTION 'This carton changed in the meantime. Refresh and enter the change again'; END IF;
   IF before->>'stock_code' <> c.stock_code THEN
    RAISE EXCEPTION 'A stock code cannot be changed. Deactivate this carton and add a new one'; END IF;
   UPDATE public.mp_shipping_cartons x SET description = c.description, inner_length = c.inner_length, inner_width = c.inner_width,
     inner_height = c.inner_height, outer_length = c.outer_length, outer_width = c.outer_width, outer_height = c.outer_height,
     empty_weight_oz = c.empty_weight_oz, active = c.active, version = x.version + 1, updated_by = who, updated_at = now()
    WHERE id = (p->>'carton_id')::uuid RETURNING * INTO c;
  END IF;
  INSERT INTO public.mp_shipping_carton_events(action, carton_id, on_hand, operator, detail)
   VALUES ('save', c.id, c.on_hand, who, jsonb_build_object('before', before, 'after', to_jsonb(c)));
  RETURN jsonb_build_object('ok', true, 'carton_id', c.id);

 ELSIF act IN ('receive', 'count') THEN
  IF ref IS NULL OR length(ref) > 120 THEN RAISE EXCEPTION 'A reference for this entry is required'; END IF;
  IF coalesce(p->>'quantity', '') !~ '^[0-9]{1,6}$' OR (act = 'receive' AND (p->>'quantity')::integer = 0) THEN
   RAISE EXCEPTION 'Enter a whole number of cartons'; END IF;
  amount := (p->>'quantity')::integer;
  SELECT * INTO prior FROM public.mp_shipping_carton_events WHERE reference = ref;
  IF FOUND THEN
   IF (prior.action, prior.carton_id::text, prior.detail->>'entered') IS DISTINCT FROM (act, p->>'carton_id', amount::text) THEN
    RAISE EXCEPTION 'This entry was already saved with other values'; END IF;
   RETURN jsonb_build_object('ok', true, 'duplicate', true, 'carton_id', prior.carton_id);
  END IF;
  SELECT * INTO STRICT c FROM public.mp_shipping_cartons WHERE id = (p->>'carton_id')::uuid FOR UPDATE;
  IF act = 'count' THEN
   IF p->>'expected_on_hand' IS DISTINCT FROM c.on_hand::text THEN
    RAISE EXCEPTION 'The stock changed in the meantime. Refresh and count again'; END IF;
   IF why IS NULL THEN RAISE EXCEPTION 'Enter a reason for the count'; END IF;
   balance := amount;
  ELSE balance := c.on_hand + amount;
  END IF;
  UPDATE public.mp_shipping_cartons SET on_hand = balance WHERE id = c.id;
  INSERT INTO public.mp_shipping_carton_events(action, carton_id, quantity, on_hand, reference, operator, detail)
   VALUES (act, c.id, balance - c.on_hand, balance, ref, who, jsonb_build_object('entered', amount, 'reason', why));
  RETURN jsonb_build_object('ok', true, 'carton_id', c.id, 'on_hand', balance);

 ELSIF act = 'packed_size' THEN
  -- The box proves that this item and size exist as the packer sees them.
  SELECT * INTO STRICT b FROM public.mp_shipping_boxes WHERE id = (p->>'id')::uuid AND site_key = p->>'site_key';
  item := (p->>'item_id')::bigint; packed := btrim(coalesce(p->>'package_size', ''));
  IF NOT EXISTS (SELECT FROM jsonb_array_elements(public.mp_shipping_carton_suggestion(b.id)->'units') v
    WHERE v->>'item_id' = item::text AND v->>'package_size' = packed) THEN
   RAISE EXCEPTION 'Choose a product of this box'; END IF;
  SELECT to_jsonb(s) INTO before FROM public.mp_shipping_packed_sizes s WHERE (item_id, package_size) = (item, packed) FOR UPDATE;
  INSERT INTO public.mp_shipping_packed_sizes AS s(item_id, package_size, length, width, height, padding, keep_upright, updated_by)
   VALUES (item, packed, public.mp_shipping_carton_number(p, 'length', 'the packed length', 0.01, 108),
    public.mp_shipping_carton_number(p, 'width', 'the packed width', 0.01, 108),
    public.mp_shipping_carton_number(p, 'height', 'the packed height', 0.01, 108),
    public.mp_shipping_carton_number(p, 'padding', 'the padding per side', 0, 12),
    coalesce((p->>'keep_upright')::boolean, false), who)
   ON CONFLICT (item_id, package_size) DO UPDATE SET length = excluded.length, width = excluded.width, height = excluded.height,
    padding = excluded.padding, keep_upright = excluded.keep_upright, updated_by = excluded.updated_by, updated_at = now();
  INSERT INTO public.mp_shipping_carton_events(action, operator, detail)
   SELECT 'packed_size', who, jsonb_build_object('before', before, 'after', to_jsonb(s))
   FROM public.mp_shipping_packed_sizes s WHERE (item_id, package_size) = (item, packed);
  RETURN jsonb_build_object('ok', true);

 ELSIF act IN ('use', 'return') THEN
  SELECT * INTO STRICT b FROM public.mp_shipping_boxes WHERE id = (p->>'id')::uuid AND site_key = p->>'site_key' FOR UPDATE;
  SELECT * INTO used FROM public.mp_shipping_box_cartons WHERE box_id = b.id;
  IF act = 'use' AND used.carton_id::text = p->>'carton_id' OR act = 'return' AND used.box_id IS NULL THEN
   RETURN jsonb_build_object('ok', true, 'duplicate', true); END IF;
  -- A saved package, a quote and a label describe one carton. Reopening the package clears the quote.
  IF b.preparation <> 'draft' OR b.postage NOT IN ('none', 'cancelled', 'refunded') OR b.handover_at IS NOT NULL THEN
   RAISE EXCEPTION 'Reopen the package before changing its carton'; END IF;
  IF act = 'use' THEN
   SELECT * INTO c FROM public.mp_shipping_cartons WHERE id = nullif(p->>'carton_id', '')::uuid AND active FOR UPDATE;
   IF NOT FOUND THEN RAISE EXCEPTION 'Choose an active carton'; END IF;
  END IF;
  IF used.box_id IS NOT NULL THEN
   UPDATE public.mp_shipping_cartons SET on_hand = on_hand + 1 WHERE id = used.carton_id RETURNING on_hand INTO balance;
   INSERT INTO public.mp_shipping_carton_events(action, carton_id, box_id, quantity, on_hand, operator)
    VALUES ('return', used.carton_id, b.id, 1, balance, who);
   DELETE FROM public.mp_shipping_box_cartons WHERE box_id = b.id;
  END IF;
  IF act = 'use' THEN
   hint := public.mp_shipping_carton_suggestion(b.id);
   UPDATE public.mp_shipping_cartons SET on_hand = on_hand - 1 WHERE id = c.id RETURNING on_hand INTO balance;
   INSERT INTO public.mp_shipping_box_cartons(box_id, carton_id, suggested_carton_id, confirmed_by)
    VALUES (b.id, c.id, (hint->>'carton_id')::uuid, who);
   INSERT INTO public.mp_shipping_carton_events(action, carton_id, box_id, quantity, on_hand, operator, detail)
    VALUES ('use', c.id, b.id, -1, balance, who, jsonb_build_object('suggestion', hint->>'reason', 'suggested_carton_id', hint->>'carton_id'));
  END IF;
  RETURN jsonb_build_object('ok', true, 'on_hand', balance);
 END IF;
 RAISE EXCEPTION 'Unsupported carton action';
END $$;

REVOKE ALL ON FUNCTION public.mp_shipping_carton(jsonb), public.mp_shipping_carton_suggestion(uuid),
 public.mp_shipping_carton_fits(jsonb, numeric, numeric, numeric), public.mp_shipping_carton_events_immutable(),
 public.mp_shipping_carton_number(jsonb, text, text, numeric, numeric) FROM PUBLIC;
-- The roles that may prepare packages may also use cartons. New installations: operations/066_shipping_provision.sql.
DO $$ DECLARE r record; BEGIN
 FOR r IN SELECT DISTINCT g.rolname FROM pg_proc f, aclexplode(f.proacl) acl JOIN pg_roles g ON g.oid = acl.grantee
  WHERE f.oid = 'public.mp_shipping_action(jsonb)'::regprocedure AND acl.privilege_type = 'EXECUTE' AND acl.grantee <> f.proowner LOOP
  EXECUTE format('GRANT EXECUTE ON FUNCTION public.mp_shipping_carton(jsonb) TO %I', r.rolname);
 END LOOP;
END $$;
COMMIT;

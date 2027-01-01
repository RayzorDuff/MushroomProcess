-- US Letter packing slips for every sales channel (#181).
-- Facts of the order come from its sales channel, payment evidence from this database. Every revision of a
-- slip keeps its PDF. Nothing here can change an order, a payment, inventory, a shipment or postage.
BEGIN;
SET LOCAL lock_timeout = '10s';
DO $$ BEGIN
 IF to_regclass('public.mp_commerce_cash_deferrals') IS NULL OR to_regclass('public.mp_shipping_box_units') IS NULL
    OR to_regprocedure('public.mp_commerce_cash_received(text,text,text)') IS NULL THEN
  RAISE EXCEPTION 'Install migrations through 114 before 126';
 END IF;
END $$;

-- One row, written by mp_packing_slip_configure. Without it slips can be viewed and downloaded, not printed.
-- installation names the database server and database: a restored copy does not match, so it never prints.
CREATE TABLE IF NOT EXISTS public.mp_packing_slip_settings (
 only_row boolean PRIMARY KEY DEFAULT true CHECK (only_row),
 installation text NOT NULL, automatic boolean NOT NULL DEFAULT false,
 merchant text NOT NULL CHECK (btrim(merchant) <> ''), contact text[] NOT NULL DEFAULT '{}' CHECK (cardinality(contact) <= 5),
 timezone text NOT NULL DEFAULT 'America/Denver',
 logo_jpeg bytea CHECK (octet_length(logo_jpeg) <= 200000), logo_width integer, logo_height integer, logo_components integer,
 updated_at timestamptz NOT NULL DEFAULT now(),
 CHECK ((logo_jpeg IS NULL) = (logo_width IS NULL))
);
-- Orders whose current facts are wanted from the sales channel.
CREATE TABLE IF NOT EXISTS public.mp_packing_slip_requests (
 provider text NOT NULL, site_key text NOT NULL, external_order_id text NOT NULL,
 automatic boolean NOT NULL DEFAULT false, requested_by text NOT NULL, requested_at timestamptz NOT NULL DEFAULT now(),
 attempts integer NOT NULL DEFAULT 0, next_attempt_at timestamptz NOT NULL DEFAULT now(), last_error text,
 PRIMARY KEY (provider, site_key, external_order_id),
 FOREIGN KEY (provider, site_key, external_order_id) REFERENCES public.mp_commerce_orders(provider, site_key, external_order_id)
);
CREATE TABLE IF NOT EXISTS public.mp_packing_slips (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 provider text NOT NULL, site_key text NOT NULL, external_order_id text NOT NULL,
 box_id uuid REFERENCES public.mp_shipping_boxes(id), -- NULL: the whole order
 revision integer NOT NULL, content jsonb NOT NULL, content_sha256 text NOT NULL,
 pdf bytea NOT NULL, pdf_sha256 text NOT NULL CHECK (pdf_sha256 = encode(sha256(pdf), 'hex')),
 created_by text NOT NULL, created_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE NULLS NOT DISTINCT (provider, site_key, external_order_id, box_id, revision),
 FOREIGN KEY (provider, site_key, external_order_id) REFERENCES public.mp_commerce_orders(provider, site_key, external_order_id)
);
CREATE TABLE IF NOT EXISTS public.mp_packing_slip_jobs (
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 slip_id uuid NOT NULL REFERENCES public.mp_packing_slips(id),
 automatic_order text UNIQUE, -- provider/site/order of the one automatic copy; NULL for a requested copy
 reference text UNIQUE,
 state text NOT NULL DEFAULT 'queued' CHECK (state IN ('queued','printing','submitted','failed','confirmed','void')),
 requested_by text NOT NULL, reason text, token uuid, claimed_by text, claimed_at timestamptz, finished_at timestamptz,
 error text, created_at timestamptz NOT NULL DEFAULT now()
);
REVOKE ALL ON public.mp_packing_slip_settings, public.mp_packing_slip_requests, public.mp_packing_slips, public.mp_packing_slip_jobs FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.mp_packing_slips_immutable() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
 RAISE EXCEPTION 'A packing slip revision cannot be changed';
END $$;
DROP TRIGGER IF EXISTS mp_packing_slips_immutable ON public.mp_packing_slips;
CREATE TRIGGER mp_packing_slips_immutable BEFORE UPDATE ON public.mp_packing_slips
 FOR EACH ROW EXECUTE FUNCTION public.mp_packing_slips_immutable();

CREATE OR REPLACE FUNCTION public.mp_packing_slip_installation() RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
 SELECT (SELECT system_identifier::text FROM pg_control_system()) || '/' || current_database()
$$;

-- ---------- PDF (Helvetica, WinAnsi) ----------
CREATE OR REPLACE FUNCTION public.mp_pdf_width(line text, size numeric) RETURNS numeric
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
 SELECT coalesce(sum(CASE WHEN ascii(c) BETWEEN 32 AND 126 THEN (ARRAY[278,278,355,556,556,889,667,191,333,333,389,584,278,333,278,278,
   556,556,556,556,556,556,556,556,556,556,278,278,584,584,584,556,1015,667,667,722,722,667,611,778,722,278,500,667,556,833,722,778,
   667,778,722,667,611,722,667,944,667,667,611,278,278,278,469,556,333,556,556,500,556,556,278,556,556,222,222,500,222,833,556,556,
   556,556,333,500,278,556,500,722,500,500,500,334,260,334,584])[ascii(c) - 31] WHEN c IN ('·', '’', '‘') THEN 278 ELSE 722 END), 0) * size / 1000
 FROM regexp_split_to_table(line, '') c WHERE c <> ''
$$;
-- One text run. align: 0 starts at x, 1 ends at x. Characters that the font does not have print as "?".
CREATE OR REPLACE FUNCTION public.mp_pdf_text(x numeric, y numeric, size numeric, bold boolean, line text, align integer DEFAULT 0)
RETURNS text LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE c text; code integer; run text := '';
BEGIN
 line := coalesce(line, '');
 IF line = '' THEN RETURN ''; END IF;
 FOREACH c IN ARRAY regexp_split_to_array(line, '') LOOP
  code := coalesce((ARRAY[150,151,145,146,147,148,149,133,128])[strpos('–—‘’“”•…€', c)], ascii(c));
  run := run || CASE WHEN code BETWEEN 32 AND 126 AND code NOT IN (40, 41, 92) THEN chr(code)
   WHEN code BETWEEN 32 AND 255 AND code NOT BETWEEN 127 AND 127 THEN '\' || lpad((code/64*100 + code/8%8*10 + code%8)::text, 3, '0') ELSE '?' END;
 END LOOP;
 RETURN format(E'BT /F%s %s Tf %s %s Td (%s) Tj ET\n', CASE WHEN bold THEN 2 ELSE 1 END, size,
  round(x - CASE WHEN align = 1 THEN public.mp_pdf_width(line, size) * CASE WHEN bold AND line ~ '[A-Za-z]' THEN 1.06 ELSE 1 END ELSE 0 END, 2), round(y, 2), run);
END $$;
CREATE OR REPLACE FUNCTION public.mp_pdf_wrap(content text, size numeric, width numeric) RETURNS text[]
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE word text; line text := ''; lines text[] := '{}';
BEGIN
 FOREACH word IN ARRAY regexp_split_to_array(btrim(regexp_replace(coalesce(content, ''), '\s+', ' ', 'g')), ' ') LOOP
  IF line <> '' AND public.mp_pdf_width(line || ' ' || word, size) > width THEN lines := lines || line; line := ''; END IF;
  WHILE public.mp_pdf_width(word, size) > width LOOP
   FOR n IN REVERSE length(word) - 1 .. 1 LOOP
    IF n = 1 OR public.mp_pdf_width(left(word, n), size) <= width THEN lines := lines || left(word, n); word := substr(word, n + 1); EXIT; END IF;
   END LOOP;
  END LOOP;
  line := btrim(line || ' ' || word);
 END LOOP;
 RETURN lines || line;
END $$;
CREATE OR REPLACE FUNCTION public.mp_pdf_letter(pages text[], logo bytea, logo_w integer, logo_h integer, logo_c integer) RETURNS bytea
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE n integer := cardinality(pages); objects bytea[]; doc bytea := convert_to(E'%PDF-1.4\n', 'UTF8'); offsets integer[] := '{}'; i integer; stream bytea; xref integer;
BEGIN
 objects := ARRAY[convert_to('<< /Type /Catalog /Pages 2 0 R >>', 'UTF8'),
  convert_to(format('<< /Type /Pages /Count %s /Kids [%s] >>', n, (SELECT string_agg(format('%s 0 R', 4 + 2*g), ' ' ORDER BY g) FROM generate_series(1, n) g)), 'UTF8'),
  convert_to('<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>', 'UTF8'),
  convert_to('<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>', 'UTF8'),
  CASE WHEN logo IS NULL THEN convert_to('null', 'UTF8') ELSE convert_to(format(
   E'<< /Type /XObject /Subtype /Image /Width %s /Height %s /ColorSpace /%s /BitsPerComponent 8 /Filter /DCTDecode /Length %s >>\nstream\n',
   logo_w, logo_h, CASE logo_c WHEN 1 THEN 'DeviceGray' ELSE 'DeviceRGB' END, octet_length(logo)), 'UTF8') || logo || convert_to(E'\nendstream', 'UTF8') END];
 FOR i IN 1..n LOOP
  stream := convert_to(pages[i], 'UTF8');
  objects := objects || convert_to(format('<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R /F2 4 0 R >>%s >> /Contents %s 0 R >>',
    CASE WHEN logo IS NULL THEN '' ELSE ' /XObject << /L 5 0 R >>' END, 5 + 2*i), 'UTF8')
   || (convert_to(format(E'<< /Length %s >>\nstream\n', octet_length(stream)), 'UTF8') || stream || convert_to('endstream', 'UTF8'));
 END LOOP;
 FOR i IN 1..cardinality(objects) LOOP
  offsets := offsets || octet_length(doc);
  doc := doc || convert_to(format(E'%s 0 obj\n', i), 'UTF8') || objects[i] || convert_to(E'\nendobj\n', 'UTF8');
 END LOOP;
 xref := octet_length(doc);
 RETURN doc || convert_to(format(E'xref\n0 %s\n0000000000 65535 f \n', cardinality(objects) + 1)
  || (SELECT string_agg(lpad(o::text, 10, '0') || E' 00000 n \n', '' ORDER BY k) FROM unnest(offsets) WITH ORDINALITY u(o, k))
  || format(E'trailer\n<< /Size %s /Root 1 0 R >>\nstartxref\n%s\n%%%%EOF\n', cardinality(objects) + 1, xref), 'UTF8');
END $$;

-- ---------- Document ----------
CREATE OR REPLACE FUNCTION public.mp_packing_slip_render(d jsonb, revision integer) RETURNS bytea
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
 s public.mp_packing_slip_settings%ROWTYPE; pages text[] := '{}'; page text := ''; y numeric; top numeric; l jsonb; t text; i integer;
 boxed boolean := d->'box' <> 'null'::jsonb; names text[]; skus text[]; rows integer; heading text; facts jsonb := d->'facts';
 money_rows text[][]; scale numeric; columns text := '';
BEGIN
 SELECT * INTO s FROM public.mp_packing_slip_settings;
 heading := 'Order ' || (facts->>'order_number');
 -- Letterhead
 IF s.logo_jpeg IS NOT NULL THEN
  scale := least(200.0 / s.logo_width, 52.0 / s.logo_height);
  page := format(E'q %s 0 0 %s 45 %s cm /L Do Q\n', round(s.logo_width * scale, 2), round(s.logo_height * scale, 2), round(752 - s.logo_height * scale, 2));
 ELSIF s.merchant IS NOT NULL THEN page := public.mp_pdf_text(45, 732, 18, true, s.merchant);
 END IF;
 y := 742;
 IF s.merchant IS NOT NULL THEN
  page := page || public.mp_pdf_text(567, y, 10, true, s.merchant, 1); y := y - 13;
  FOREACH t IN ARRAY s.contact LOOP page := page || public.mp_pdf_text(567, y, 9, false, t, 1); y := y - 12; END LOOP;
 END IF;
 y := least(y, 690) - 12;
 page := page || public.mp_pdf_text(45, y, 20, true, 'Packing slip') || public.mp_pdf_text(567, y, 16, true, heading, 1);
 y := y - 16;
 FOREACH t IN ARRAY public.mp_pdf_wrap(CASE WHEN boxed THEN 'Contents of package ' || (d->'box'->>'reference')
   ELSE 'Order reference for picking and packing. It lists what was ordered, not what was packed.' END, 9.5, 522) LOOP
  page := page || public.mp_pdf_text(45, y, 9.5, false, t); y := y - 12;
 END LOOP;
 y := y - 10; top := y;
 -- Who and where
 page := page || public.mp_pdf_text(45, y, 9, true, CASE facts->>'method' WHEN 'pickup' THEN 'PICKUP BY' WHEN 'local_delivery' THEN 'DELIVER TO' ELSE 'SHIP TO' END);
 y := y - 14;
 FOR t IN SELECT w FROM (SELECT 0 AS k, facts->>'recipient' AS v UNION ALL SELECT ordinality, value FROM jsonb_array_elements_text(facts->'address') WITH ORDINALITY) a,
   LATERAL unnest(public.mp_pdf_wrap(v, 11, 260)) WITH ORDINALITY u(w, o) ORDER BY k, o LOOP
  page := page || public.mp_pdf_text(45, y, 11, false, t); y := y - 14;
 END LOOP;
 -- Dates, method and payment
 FOR l IN SELECT jsonb_build_object('k', k, 'v', w, 'first', o = 1) FROM (VALUES
    (1, 'Ordered', to_char((facts->>'ordered_at')::timestamptz AT TIME ZONE coalesce(s.timezone, 'UTC'), 'YYYY-MM-DD HH24:MI') || ' ' || coalesce(s.timezone, 'UTC')),
    (2, 'Paid', to_char((facts->>'paid_at')::timestamptz AT TIME ZONE coalesce(s.timezone, 'UTC'), 'YYYY-MM-DD HH24:MI') || ' ' || coalesce(s.timezone, 'UTC')),
    (3, 'Method', facts->>'method_title'), (4, 'Payment', CASE WHEN NOT boxed THEN d->'payment'->>'text' END)) v(n, k, v),
   LATERAL unnest(public.mp_pdf_wrap(v, 9.5, 180)) WITH ORDINALITY u(w, o) WHERE v IS NOT NULL ORDER BY n, o LOOP
  IF (l->>'first')::boolean THEN page := page || public.mp_pdf_text(335, top, 9.5, true, l->>'k'); END IF;
  page := page || public.mp_pdf_text(387, top, 9.5, false, l->>'v'); top := top - 13;
 END LOOP;
 y := least(y, top) - 12;
 columns := CASE WHEN boxed THEN
   public.mp_pdf_text(45, 0, 9, true, 'Item') || public.mp_pdf_text(300, 0, 9, true, 'SKU') || public.mp_pdf_text(425, 0, 9, true, 'Ordered', 1)
   || public.mp_pdf_text(480, 0, 9, true, 'This box', 1) || public.mp_pdf_text(522, 0, 9, true, 'Other', 1) || public.mp_pdf_text(567, 0, 9, true, 'To follow', 1)
  ELSE public.mp_pdf_text(45, 0, 9, true, 'Packed') || public.mp_pdf_text(115, 0, 9, true, 'Qty', 1) || public.mp_pdf_text(128, 0, 9, true, 'Item')
   || public.mp_pdf_text(355, 0, 9, true, 'SKU') || public.mp_pdf_text(500, 0, 9, true, 'Each', 1) || public.mp_pdf_text(567, 0, 9, true, 'Amount', 1) END;
 page := page || format(E'q 1 0 0 1 0 %s cm %s Q\n45 %s 522 0.8 re f\n', y, columns, y - 5); y := y - 19;
 -- Lines
 FOR l IN SELECT value FROM jsonb_array_elements(d->'lines') LOOP
  names := public.mp_pdf_wrap(l->>'name', 10, CASE WHEN boxed THEN 245 ELSE 217 END);
  skus := public.mp_pdf_wrap(coalesce(nullif(l->>'sku', ''), 'No SKU'), 8.5, CASE WHEN boxed THEN 85 ELSE 100 END);
  rows := greatest(cardinality(names), cardinality(skus));
  IF y - rows * 12 < 70 THEN
   pages := pages || page;
   page := public.mp_pdf_text(45, 742, 12, true, heading || ', continued') || format(E'q 1 0 0 1 0 718 cm %s Q\n45 713 522 0.8 re f\n', columns); y := 699;
  END IF;
  FOR i IN 1..cardinality(names) LOOP page := page || public.mp_pdf_text(CASE WHEN boxed THEN 45 ELSE 128 END, y - (i-1)*12, 10, false, names[i]); END LOOP;
  FOR i IN 1..cardinality(skus) LOOP page := page || public.mp_pdf_text(CASE WHEN boxed THEN 300 ELSE 355 END, y - (i-1)*12, 8.5, false, skus[i]); END LOOP;
  IF boxed THEN
   page := page || public.mp_pdf_text(425, y, 10, false, l->>'quantity', 1) || public.mp_pdf_text(480, y, 11, true, l->>'packed', 1)
    || public.mp_pdf_text(522, y, 10, false, l->>'elsewhere', 1) || public.mp_pdf_text(567, y, 10, false, l->>'outstanding', 1);
  ELSE
   page := page || format(E'0.8 w 47 %s 20 11 re S\n', y - 2) || public.mp_pdf_text(115, y, 11, true, l->>'quantity', 1)
    || public.mp_pdf_text(500, y, 10, false, l->>'each', 1) || public.mp_pdf_text(567, y, 10, false, l->>'subtotal', 1);
  END IF;
  y := y - rows * 12 - 3;
  page := page || format(E'0.75 g 45 %s 522 0.4 re f 0 g\n', y + 6); y := y - 9;
 END LOOP;
 -- Totals, or what is still to follow
 IF boxed THEN
  t := CASE WHEN (SELECT sum((v->>'outstanding')::integer) FROM jsonb_array_elements(d->'lines') v) > 0
   THEN 'This package does not complete the order. The items under "To follow" are not in a package yet.'
   WHEN (SELECT sum((v->>'elsewhere')::integer) FROM jsonb_array_elements(d->'lines') v) > 0
   THEN 'The items under "Other" are in another package of this order.' ELSE 'This package contains the complete order.' END;
  IF y < 90 THEN pages := pages || page; page := public.mp_pdf_text(45, 742, 12, true, heading || ', continued'); y := 715; END IF;
  page := page || public.mp_pdf_text(45, y - 8, 10, true, t);
 ELSE
  SELECT array_agg(ARRAY[k, v] ORDER BY n, o) INTO money_rows FROM (
   SELECT 1 n, 0::bigint o, 'Subtotal' k, facts->>'subtotal' v
   UNION ALL SELECT 2, ordinality, 'Discount ' || (value->>'label'), '-' || (value->>'amount') FROM jsonb_array_elements(facts->'discounts') WITH ORDINALITY
   UNION ALL SELECT 3, 0, 'Shipping', facts->>'shipping'
   UNION ALL SELECT 4, ordinality, value->>'label', value->>'amount' FROM jsonb_array_elements(facts->'fees') WITH ORDINALITY
   UNION ALL SELECT 5, 0, 'Tax', facts->>'tax' UNION ALL SELECT 6, 0, 'Total ' || (facts->>'currency'), facts->>'total'
   UNION ALL SELECT 7, 0, 'Paid', d->'payment'->>'paid' UNION ALL SELECT 8, 0, 'Balance due', d->'payment'->>'due') q WHERE v IS NOT NULL;
  IF y - array_length(money_rows, 1) * 14 < 60 THEN
   pages := pages || page; page := public.mp_pdf_text(45, 742, 12, true, heading || ', continued'); y := 715;
  END IF;
  y := y - 4;
  FOR i IN 1..array_length(money_rows, 1) LOOP
   page := page || public.mp_pdf_text(492, y, 10, money_rows[i][1] ~ '^(Total|Balance)', (public.mp_pdf_wrap(money_rows[i][1], 10, 300))[1], 1)
    || public.mp_pdf_text(567, y, 10, money_rows[i][1] ~ '^(Total|Balance)', money_rows[i][2], 1); y := y - 14;
  END LOOP;
 END IF;
 pages := pages || page;
 FOR i IN 1..cardinality(pages) LOOP
  pages[i] := pages[i] || public.mp_pdf_text(45, 36, 8, false, 'Not a tax invoice or payment receipt.')
   || public.mp_pdf_text(567, 36, 8, false, format('%s · revision %s · page %s of %s', heading, revision, i, cardinality(pages)), 1);
 END LOOP;
 RETURN public.mp_pdf_letter(pages, s.logo_jpeg, s.logo_width, s.logo_height, s.logo_components);
END $$;

-- Payment as proven in this database, never as claimed by the sales channel.
CREATE OR REPLACE FUNCTION public.mp_packing_slip_payment(o public.mp_commerce_orders) RETURNS jsonb
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE total numeric := (o.snapshot->>'total')::numeric; seen jsonb; due numeric;
BEGIN
 IF total = 0 THEN RETURN jsonb_build_object('text', 'No payment required', 'paid', NULL, 'due', NULL); END IF;
 SELECT evidence INTO seen FROM public.mp_commerce_payment_matches WHERE (provider, site_key, external_order_id) = (o.provider, o.site_key, o.external_order_id);
 IF seen->>'state' = 'captured' AND (seen->>'refunded_amount')::numeric = 0 AND (seen->>'captured_amount')::numeric = total THEN
  RETURN jsonb_build_object('text', 'Paid in full', 'paid', to_char(total, 'FM999999990.00'), 'due', '0.00'); END IF;
 SELECT amount_due INTO due FROM public.mp_commerce_cash_deferrals WHERE (provider, site_key, external_order_id) = (o.provider, o.site_key, o.external_order_id);
 IF public.mp_commerce_cash_received(o.provider, o.site_key, o.external_order_id) THEN
  RETURN jsonb_build_object('text', 'Cash received', 'paid', to_char(total, 'FM999999990.00'), 'due', '0.00'); END IF;
 IF due IS NOT NULL THEN RETURN jsonb_build_object('text', 'Cash due at handover', 'paid', '0.00', 'due', to_char(due, 'FM999999990.00')); END IF;
 RETURN jsonb_build_object('text', 'Payment not verified here', 'paid', NULL, 'due', NULL);
END $$;

-- Keeps the current revision when nothing changed.
CREATE OR REPLACE FUNCTION public.mp_packing_slip_save(o public.mp_commerce_orders, box uuid, facts jsonb, who text) RETURNS uuid
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE d jsonb; lines jsonb; last public.mp_packing_slips%ROWTYPE; digest text; slip uuid; document bytea; brand text;
BEGIN
 SELECT jsonb_agg(value || jsonb_build_object(
   'each', CASE WHEN mod((value->>'subtotal')::numeric * 100, (value->>'quantity')::numeric) = 0
     THEN to_char((value->>'subtotal')::numeric / (value->>'quantity')::numeric, 'FM999999990.00') END)
   || CASE WHEN box IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('packed', u.here, 'elsewhere', u.other,
     'outstanding', greatest((value->>'quantity')::bigint - u.here - u.other, 0)) END ORDER BY ordinality)
  INTO lines FROM jsonb_array_elements(facts->'lines') WITH ORDINALITY,
  LATERAL (SELECT count(*) FILTER (WHERE b.box_id = box) AS here, count(*) FILTER (WHERE b.box_id <> box) AS other
    FROM public.mp_commerce_inventory_assignments a JOIN public.mp_shipping_box_units b ON (b.provider, b.site_key, b.assignment_reference) = (a.provider, a.site_key, a.reference)
    WHERE (a.provider, a.site_key, a.external_order_id, a.line_id) = (o.provider, o.site_key, o.external_order_id, value->>'line_id')) u;
 d := jsonb_build_object('facts', facts - 'lines', 'lines', lines, 'payment', public.mp_packing_slip_payment(o),
  'box', (SELECT jsonb_build_object('id', x.id, 'reference', x.reference) FROM public.mp_shipping_boxes x WHERE x.id = box));
 SELECT encode(sha256(convert_to(to_jsonb(s)::text, 'UTF8')), 'hex') INTO brand
  FROM (SELECT merchant, contact, timezone, logo_jpeg FROM public.mp_packing_slip_settings) s;
 digest := encode(sha256(convert_to(d::text || coalesce(brand, ''), 'UTF8')), 'hex');
 SELECT * INTO last FROM public.mp_packing_slips WHERE (provider, site_key, external_order_id) = (o.provider, o.site_key, o.external_order_id)
  AND box_id IS NOT DISTINCT FROM box ORDER BY revision DESC LIMIT 1;
 IF last.content_sha256 = digest THEN RETURN last.id; END IF;
 document := public.mp_packing_slip_render(d, coalesce(last.revision, 0) + 1);
 INSERT INTO public.mp_packing_slips(provider, site_key, external_order_id, box_id, revision, content, content_sha256, pdf, pdf_sha256, created_by)
  VALUES (o.provider, o.site_key, o.external_order_id, box, coalesce(last.revision, 0) + 1, d, digest, document, encode(sha256(document), 'hex'), who) RETURNING id INTO slip;
 RETURN slip;
END $$;

CREATE OR REPLACE FUNCTION public.mp_packing_slip_open(o public.mp_commerce_orders) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
 SELECT o.status NOT IN ('cancelled', 'failed', 'refunded') AND coalesce(jsonb_array_length(o.snapshot->'refunds'), 0) = 0
$$;
CREATE OR REPLACE FUNCTION public.mp_packing_slip_printing() RETURNS boolean
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
 SELECT coalesce((SELECT installation = public.mp_packing_slip_installation() FROM public.mp_packing_slip_settings), false)
$$;

-- An order becomes ready once: when its reservation is confirmed, after payment, a zero balance or an approved
-- cash deferral. Orders that were ready before printing was switched on are never queued. Failing here must not stop admission.
CREATE OR REPLACE FUNCTION public.mp_packing_slip_order_ready() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
 BEGIN
  IF public.mp_packing_slip_printing() AND (SELECT automatic FROM public.mp_packing_slip_settings) AND public.mp_packing_slip_open(NEW) AND NOT NEW.fulfilled THEN
   INSERT INTO public.mp_packing_slip_requests(provider, site_key, external_order_id, automatic, requested_by)
    VALUES (NEW.provider, NEW.site_key, NEW.external_order_id, true, 'automatic')
    ON CONFLICT (provider, site_key, external_order_id) DO UPDATE SET automatic = true;
  END IF;
 EXCEPTION WHEN OTHERS THEN RAISE WARNING 'Packing slip request failed: %', SQLSTATE;
 END;
 RETURN NULL;
END $$;
DROP TRIGGER IF EXISTS mp_packing_slip_order_ready ON public.mp_commerce_orders;
CREATE TRIGGER mp_packing_slip_order_ready AFTER UPDATE OF reservation_confirmed ON public.mp_commerce_orders
 FOR EACH ROW WHEN (NEW.reservation_confirmed AND NOT OLD.reservation_confirmed) EXECUTE FUNCTION public.mp_packing_slip_order_ready();

-- ---------- n8n: read the order in its sales channel and store the facts ----------
CREATE OR REPLACE FUNCTION public.mp_packing_slip_worker(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE o public.mp_commerce_orders%ROWTYPE; r public.mp_packing_slip_requests%ROWTYPE; f jsonb := p->'facts'; slip uuid; bad text; money constant text := '^[0-9]{1,8}\.[0-9]{2}$';
BEGIN
 IF p->>'action' = 'pending' THEN
  RETURN (SELECT coalesce(jsonb_agg(jsonb_build_object('provider', q.provider, 'site_key', q.site_key, 'external_order_id', q.external_order_id)), '[]')
   FROM (SELECT * FROM public.mp_packing_slip_requests WHERE next_attempt_at <= now() AND attempts < 20 AND provider = p->>'provider' ORDER BY requested_at LIMIT 10) q);
 END IF;
 PERFORM pg_advisory_xact_lock(520052);
 SELECT * INTO r FROM public.mp_packing_slip_requests WHERE (provider, site_key, external_order_id) = (p->>'provider', p->>'site_key', p->>'external_order_id') FOR UPDATE;
 IF NOT FOUND THEN RETURN jsonb_build_object('ok', true, 'duplicate', true); END IF;
 IF p->>'action' = 'failed' THEN
  UPDATE public.mp_packing_slip_requests SET attempts = attempts + 1, last_error = left(coalesce(p->>'error', 'unknown'), 200),
    next_attempt_at = now() + make_interval(mins => least(60, (2 ^ least(attempts, 6))::integer))
   WHERE (provider, site_key, external_order_id) = (r.provider, r.site_key, r.external_order_id);
  RETURN jsonb_build_object('ok', true);
 END IF;
 IF p->>'action' IS DISTINCT FROM 'store' THEN RAISE EXCEPTION 'Unsupported packing slip action'; END IF;
 SELECT * INTO STRICT o FROM public.mp_commerce_orders WHERE (provider, site_key, external_order_id) = (r.provider, r.site_key, r.external_order_id) FOR UPDATE;
 -- The facts must describe exactly the admitted order, and their sums must be right.
 BEGIN
  bad := CASE
   WHEN (f - ARRAY['order_number','ordered_at','paid_at','currency','method','method_title','recipient','address','lines','discounts','fees','subtotal','shipping','tax','total']) <> '{}'::jsonb THEN 'unexpected_field'
   WHEN coalesce(btrim(f->>'order_number'), '') = '' OR coalesce(btrim(f->>'recipient'), '') = '' OR coalesce(f->>'method', '') NOT IN ('shipping','pickup','local_delivery') THEN 'incomplete'
   WHEN f->>'currency' IS DISTINCT FROM o.snapshot->>'currency' THEN 'currency_differs'
   WHEN NOT (f->>'subtotal' ~ money AND f->>'shipping' ~ money AND f->>'tax' ~ money AND f->>'total' ~ money) THEN 'invalid_amount'
   WHEN EXISTS (SELECT FROM jsonb_array_elements((f->'lines') || (f->'discounts') || (f->'fees')) v WHERE coalesce(v->>'subtotal', v->>'amount', '') !~ money) THEN 'invalid_amount'
   WHEN (f->>'total')::numeric <> (o.snapshot->>'total')::numeric THEN 'total_differs'
   WHEN (SELECT jsonb_object_agg(v->>'line_id', (v->>'quantity')::bigint) FROM jsonb_array_elements(f->'lines') v)
     IS DISTINCT FROM (SELECT jsonb_object_agg(v->>'line_id', (v->>'quantity')::bigint) FROM jsonb_array_elements(o.snapshot->'lines') v) THEN 'lines_differ'
   WHEN (SELECT sum((v->>'subtotal')::numeric) FROM jsonb_array_elements(f->'lines') v) <> (f->>'subtotal')::numeric
     OR (f->>'subtotal')::numeric - (SELECT coalesce(sum((v->>'amount')::numeric), 0) FROM jsonb_array_elements(f->'discounts') v) + (f->>'shipping')::numeric
      + (SELECT coalesce(sum((v->>'amount')::numeric), 0) FROM jsonb_array_elements(f->'fees') v) + (f->>'tax')::numeric <> (f->>'total')::numeric THEN 'sum_differs' END;
  IF bad IS NULL THEN PERFORM (f->>'ordered_at')::timestamptz, (f->>'paid_at')::timestamptz; END IF;
 EXCEPTION WHEN data_exception THEN bad := 'invalid_facts';
 END;
 IF bad IS NOT NULL THEN
  UPDATE public.mp_packing_slip_requests SET attempts = attempts + 1, last_error = bad, next_attempt_at = now() + interval '15 minutes'
   WHERE (provider, site_key, external_order_id) = (r.provider, r.site_key, r.external_order_id);
  RETURN jsonb_build_object('ok', false, 'error', bad);
 END IF;
 slip := public.mp_packing_slip_save(o, NULL, f, r.requested_by);
 IF r.automatic AND public.mp_packing_slip_open(o) AND NOT o.fulfilled AND public.mp_packing_slip_printing() THEN
  INSERT INTO public.mp_packing_slip_jobs(slip_id, automatic_order, requested_by) VALUES (slip, jsonb_build_array(o.provider, o.site_key, o.external_order_id)::text, 'automatic')
   ON CONFLICT (automatic_order) DO NOTHING;
 END IF;
 DELETE FROM public.mp_packing_slip_requests WHERE (provider, site_key, external_order_id) = (r.provider, r.site_key, r.external_order_id);
 RETURN jsonb_build_object('ok', true, 'slip_id', slip);
END $$;

-- ---------- Print daemon ----------
CREATE OR REPLACE FUNCTION public.mp_packing_slip_print(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE j public.mp_packing_slip_jobs%ROWTYPE; s public.mp_packing_slips%ROWTYPE; claim uuid;
BEGIN
 IF coalesce(p->>'daemon', '') = '' THEN RAISE EXCEPTION 'Daemon identity required'; END IF;
 PERFORM pg_advisory_xact_lock(520052);
 IF p->>'action' = 'claim' THEN
  IF NOT public.mp_packing_slip_printing() THEN RETURN '{}'; END IF;
  -- A cancelled or refunded order is not printed automatically any more.
  UPDATE public.mp_packing_slip_jobs q SET state = 'void', finished_at = now(), error = 'Order cancelled or refunded before printing'
   FROM public.mp_packing_slips x JOIN public.mp_commerce_orders o USING (provider, site_key, external_order_id)
   WHERE q.state = 'queued' AND q.automatic_order IS NOT NULL AND x.id = q.slip_id AND NOT public.mp_packing_slip_open(o);
  SELECT * INTO j FROM public.mp_packing_slip_jobs WHERE state = 'queued' ORDER BY id FOR UPDATE SKIP LOCKED LIMIT 1;
  IF NOT FOUND THEN RETURN '{}'; END IF;
  claim := gen_random_uuid();
  UPDATE public.mp_packing_slip_jobs SET state = 'printing', token = claim, claimed_by = p->>'daemon', claimed_at = now() WHERE id = j.id;
  SELECT * INTO STRICT s FROM public.mp_packing_slips WHERE id = j.slip_id;
  RETURN jsonb_build_object('job_id', j.id, 'token', claim, 'pdf_base64', encode(s.pdf, 'base64'), 'sha256', s.pdf_sha256);
 END IF;
 SELECT * INTO STRICT j FROM public.mp_packing_slip_jobs WHERE id = (p->>'job_id')::bigint AND token = (p->>'token')::uuid AND claimed_by = p->>'daemon' FOR UPDATE;
 IF p->>'action' IS DISTINCT FROM 'result' OR coalesce(p->>'result', '') NOT IN ('submitted', 'failed') THEN RAISE EXCEPTION 'Print result required'; END IF;
 IF j.state <> 'printing' THEN RETURN jsonb_build_object('ok', true, 'duplicate', true); END IF;
 UPDATE public.mp_packing_slip_jobs SET state = p->>'result', error = nullif(left(p->>'error', 500), ''), finished_at = now() WHERE id = j.id;
 RETURN jsonb_build_object('ok', true);
END $$;

-- ---------- Operator ----------
CREATE OR REPLACE FUNCTION public.mp_packing_slip(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE act text := coalesce(p->>'action', ''); who text := nullif(btrim(p->>'operator'), ''); why text := nullif(btrim(p->>'reason'), ''); ref text := nullif(btrim(p->>'reference'), '');
 o public.mp_commerce_orders%ROWTYPE; s public.mp_packing_slips%ROWTYPE; j public.mp_packing_slip_jobs%ROWTYPE; facts jsonb; slip uuid;
BEGIN
 IF who IS NULL THEN RAISE EXCEPTION 'Authenticated operator required'; END IF;
 IF act <> 'status' AND act <> 'pdf' THEN PERFORM pg_advisory_xact_lock(520052); END IF;
 SELECT * INTO o FROM public.mp_commerce_orders WHERE provider = coalesce(p->>'provider', 'woocommerce') AND site_key = p->>'site_key' AND external_order_id = p->>'external_order_id';
 IF NOT FOUND THEN
  IF act = 'status' THEN RETURN jsonb_build_object('slips', '[]'::jsonb, 'jobs', '[]'::jsonb, 'boxes', '[]'::jsonb); END IF;
  RAISE EXCEPTION 'This order has not been received yet';
 END IF;
 IF act = 'status' THEN
  RETURN jsonb_build_object('printing', public.mp_packing_slip_printing(), 'open', public.mp_packing_slip_open(o),
   'request', (SELECT jsonb_build_object('at', requested_at, 'error', last_error, 'stopped', attempts >= 20) FROM public.mp_packing_slip_requests WHERE (provider, site_key, external_order_id) = (o.provider, o.site_key, o.external_order_id)),
   'slips', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'box_id', x.box_id, 'box', b.reference, 'revision', x.revision, 'created_at', x.created_at) ORDER BY x.box_id NULLS FIRST, x.revision DESC), '[]')
     FROM public.mp_packing_slips x LEFT JOIN public.mp_shipping_boxes b ON b.id = x.box_id WHERE (x.provider, x.site_key, x.external_order_id) = (o.provider, o.site_key, o.external_order_id)),
   'boxes', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', b.id, 'reference', b.reference) ORDER BY b.created_at), '[]') FROM public.mp_shipping_boxes b
     WHERE (b.provider, b.site_key, b.external_order_id) = (o.provider, o.site_key, o.external_order_id) AND b.preparation <> 'cancelled' AND EXISTS (SELECT FROM public.mp_shipping_box_units u WHERE u.box_id = b.id)),
   'jobs', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', q.id, 'slip_id', q.slip_id, 'state', q.state, 'automatic', q.automatic_order IS NOT NULL, 'by', q.requested_by, 'at', q.created_at, 'claimed_at', q.claimed_at, 'error', q.error) ORDER BY q.id DESC), '[]')
     FROM public.mp_packing_slip_jobs q JOIN public.mp_packing_slips x ON x.id = q.slip_id WHERE (x.provider, x.site_key, x.external_order_id) = (o.provider, o.site_key, o.external_order_id)));
 ELSIF act = 'prepare' THEN
  INSERT INTO public.mp_packing_slip_requests(provider, site_key, external_order_id, requested_by) VALUES (o.provider, o.site_key, o.external_order_id, who)
   ON CONFLICT (provider, site_key, external_order_id) DO UPDATE SET attempts = 0, next_attempt_at = now(), last_error = NULL;
  RETURN jsonb_build_object('ok', true);
 ELSIF act = 'package' THEN
  SELECT content->'facts' || jsonb_build_object('lines', (SELECT jsonb_agg(v - 'each') FROM jsonb_array_elements(content->'lines') v)) INTO facts FROM public.mp_packing_slips
   WHERE (provider, site_key, external_order_id) = (o.provider, o.site_key, o.external_order_id) AND box_id IS NULL ORDER BY revision DESC LIMIT 1;
  IF NOT FOUND THEN RAISE EXCEPTION 'Prepare the packing slip of the order first'; END IF;
  IF NOT EXISTS (SELECT FROM public.mp_shipping_boxes b JOIN public.mp_shipping_box_units u ON u.box_id = b.id WHERE b.id = (p->>'box_id')::uuid AND b.preparation <> 'cancelled'
    AND (b.provider, b.site_key, b.external_order_id) = (o.provider, o.site_key, o.external_order_id)) THEN RAISE EXCEPTION 'Choose a package of this order that has units'; END IF;
  RETURN jsonb_build_object('ok', true, 'slip_id', public.mp_packing_slip_save(o, (p->>'box_id')::uuid, facts, who));
 ELSIF act IN ('confirm', 'recover') THEN
  SELECT q.* INTO j FROM public.mp_packing_slip_jobs q JOIN public.mp_packing_slips x ON x.id = q.slip_id
   WHERE q.id = (p->>'job_id')::bigint AND (x.provider, x.site_key, x.external_order_id) = (o.provider, o.site_key, o.external_order_id) FOR UPDATE OF q;
  IF NOT FOUND THEN RAISE EXCEPTION 'Choose a print of this order'; END IF;
  IF act = 'confirm' THEN
   IF j.state = 'confirmed' THEN RETURN jsonb_build_object('ok', true, 'duplicate', true); END IF;
   IF j.state NOT IN ('submitted', 'printing') THEN RAISE EXCEPTION 'Only a sent copy can be confirmed'; END IF;
   UPDATE public.mp_packing_slip_jobs SET state = 'confirmed', finished_at = now(), reason = concat_ws('; ', reason, 'confirmed by ' || who) WHERE id = j.id;
  ELSE
   IF j.state <> 'printing' OR j.claimed_at > now() - interval '2 minutes' THEN RAISE EXCEPTION 'Only a print without an answer for two minutes can be closed'; END IF;
   IF why IS NULL THEN RAISE EXCEPTION 'Enter what you found at the printer'; END IF;
   UPDATE public.mp_packing_slip_jobs SET state = 'failed', finished_at = now(), error = 'No answer from the printer service', reason = concat_ws('; ', reason, why || ' (' || who || ')') WHERE id = j.id;
  END IF;
  RETURN jsonb_build_object('ok', true);
 END IF;
 SELECT * INTO s FROM public.mp_packing_slips WHERE id = (p->>'slip_id')::uuid AND (provider, site_key, external_order_id) = (o.provider, o.site_key, o.external_order_id);
 IF NOT FOUND THEN RAISE EXCEPTION 'Choose a packing slip of this order'; END IF;
 IF act = 'pdf' THEN
  RETURN jsonb_build_object('pdf_base64', translate(encode(s.pdf, 'base64'), E'\n', ''), 'sha256', s.pdf_sha256,
   'name', regexp_replace('packing-slip-' || (s.content->'facts'->>'order_number') || coalesce('-' || (s.content->'box'->>'reference'), '') || '-r' || s.revision, '[^A-Za-z0-9._-]+', '-', 'g') || '.pdf');
 ELSIF act = 'print' THEN
  IF ref IS NULL THEN RAISE EXCEPTION 'A reference for this print is required'; END IF;
  SELECT * INTO j FROM public.mp_packing_slip_jobs WHERE reference = ref;
  IF FOUND THEN RETURN jsonb_build_object('ok', true, 'duplicate', true, 'job_id', j.id); END IF;
  IF NOT public.mp_packing_slip_printing() THEN RAISE EXCEPTION 'Printing is not set up on this installation. Open the PDF and print it from the browser'; END IF;
  IF EXISTS (SELECT FROM public.mp_packing_slip_jobs WHERE slip_id = s.id AND state IN ('queued', 'printing')) THEN RAISE EXCEPTION 'A copy of this packing slip is already waiting for the printer'; END IF;
  INSERT INTO public.mp_packing_slip_jobs(slip_id, reference, requested_by, reason) VALUES (s.id, ref, who, why) RETURNING * INTO j;
  RETURN jsonb_build_object('ok', true, 'job_id', j.id);
 END IF;
 RAISE EXCEPTION 'Unsupported packing slip action';
END $$;

-- Run by the database owner. Binds printing to this installation. logo_base64: a baseline gray or RGB JPEG.
CREATE OR REPLACE FUNCTION public.mp_packing_slip_configure(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE logo bytea := decode(nullif(p->>'logo_base64', ''), 'base64'); at integer := 2; marker integer; w integer; h integer; c integer;
BEGIN
 IF logo IS NOT NULL THEN
  IF substr(logo, 1, 2) <> '\xffd8'::bytea THEN RAISE EXCEPTION 'The logo must be a JPEG'; END IF;
  WHILE at + 9 < octet_length(logo) LOOP
   marker := get_byte(logo, at + 1);
   IF get_byte(logo, at) <> 255 THEN EXIT; END IF;
   IF marker IN (192, 193) THEN h := get_byte(logo, at+5)*256 + get_byte(logo, at+6); w := get_byte(logo, at+7)*256 + get_byte(logo, at+8); c := get_byte(logo, at+9); EXIT; END IF;
   at := at + 2 + get_byte(logo, at+2)*256 + get_byte(logo, at+3);
  END LOOP;
  IF coalesce(w, 0) = 0 OR coalesce(h, 0) = 0 OR c NOT IN (1, 3) THEN RAISE EXCEPTION 'The logo must be a baseline gray or RGB JPEG'; END IF;
 END IF;
 PERFORM now() AT TIME ZONE coalesce(p->>'timezone', 'America/Denver');
 INSERT INTO public.mp_packing_slip_settings AS x(installation, automatic, merchant, contact, timezone, logo_jpeg, logo_width, logo_height, logo_components)
  VALUES (public.mp_packing_slip_installation(), coalesce((p->>'automatic')::boolean, false), p->>'merchant',
   ARRAY(SELECT jsonb_array_elements_text(coalesce(p->'contact', '[]'))), coalesce(p->>'timezone', 'America/Denver'), logo, w, h, c)
  ON CONFLICT (only_row) DO UPDATE SET installation = excluded.installation, automatic = excluded.automatic, merchant = excluded.merchant, contact = excluded.contact,
   timezone = excluded.timezone, logo_jpeg = excluded.logo_jpeg, logo_width = excluded.logo_width, logo_height = excluded.logo_height, logo_components = excluded.logo_components, updated_at = now();
 RETURN (SELECT to_jsonb(x) - 'logo_jpeg' FROM public.mp_packing_slip_settings x);
END $$;

DO $$ DECLARE f regprocedure; r record; BEGIN
 FOR f IN SELECT oid::regprocedure FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND (proname LIKE 'mp\_packing\_slip%' OR proname LIKE 'mp\_pdf\_%') LOOP
  EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', f);
 END LOOP;
 -- Same roles as shipment preparation and its print service. New installations: operations/066_shipping_provision.sql.
 FOR r IN SELECT DISTINCT g.rolname, f2.proname FROM pg_proc f2, aclexplode(f2.proacl) acl JOIN pg_roles g ON g.oid = acl.grantee
  WHERE f2.oid IN ('public.mp_shipping_action(jsonb)'::regprocedure, 'public.mp_shipping_print(jsonb)'::regprocedure) AND acl.privilege_type = 'EXECUTE' AND acl.grantee <> f2.proowner LOOP
  IF r.proname = 'mp_shipping_action' THEN EXECUTE format('GRANT EXECUTE ON FUNCTION public.mp_packing_slip(jsonb) TO %I', r.rolname);
  ELSE EXECUTE format('GRANT EXECUTE ON FUNCTION public.mp_packing_slip_print(jsonb), public.mp_packing_slip_worker(jsonb) TO %I', r.rolname); END IF;
 END LOOP;
END $$;
COMMIT;

-- Private photo of a completed local delivery (#182). Storage only: nothing here completes a delivery or sends an email.
BEGIN;
SET LOCAL lock_timeout = '10s';
DO $$ BEGIN
 IF to_regclass('public.mp_shipping_boxes') IS NULL OR to_regclass('public.mp_shipping_audit') IS NULL
    OR to_regprocedure('public.mp_shipping_action(jsonb)') IS NULL THEN
  RAISE EXCEPTION 'Install migration 066 before 127';
 END IF;
END $$;

CREATE TABLE IF NOT EXISTS public.mp_delivery_photos (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 box_id uuid NOT NULL REFERENCES public.mp_shipping_boxes(id),
 reference text NOT NULL CHECK (length(reference) BETWEEN 8 AND 100),
 source_sha256 text NOT NULL, -- of the uploaded file, which is not kept
 jpeg bytea, sha256 text NOT NULL, width integer NOT NULL, height integer NOT NULL,
 send_to_customer boolean NOT NULL, customer_note text CHECK (length(customer_note) <= 200),
 uploaded_by text NOT NULL, uploaded_at timestamptz NOT NULL DEFAULT now(),
 removed_at timestamptz, delivered_at timestamptz, purged_at timestamptz,
 UNIQUE (box_id, reference),
 CHECK ((jpeg IS NULL) = (purged_at IS NOT NULL)), CHECK (jpeg IS NULL OR sha256 = encode(sha256(jpeg), 'hex')),
 CHECK (removed_at IS NULL OR delivered_at IS NULL)
);
CREATE UNIQUE INDEX IF NOT EXISTS mp_delivery_photos_one_current ON public.mp_delivery_photos(box_id) WHERE removed_at IS NULL;
REVOKE ALL ON public.mp_delivery_photos FROM PUBLIC;

-- Returns the same picture without metadata: EXIF, GPS, comments, embedded previews and anything after the picture.
-- Only the orientation is kept. The structure is checked here; decoding the pixels is the job of the upload workflow.
CREATE OR REPLACE FUNCTION public.mp_jpeg_clean(source bytea, OUT jpeg bytea, OUT width integer, OUT height integer)
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
 total integer := octet_length(source); at integer := 2; marker integer; size integer; segment bytea; picture bytea; ending integer;
 orientation integer := 1; tiff bytea; big boolean; entry integer; entries integer; i integer; kept bytea := ''; components integer;
BEGIN
 IF source IS NULL OR total < 100 OR substr(source, 1, 3) <> '\xffd8ff' THEN RAISE EXCEPTION 'The photo must be a JPEG'; END IF;
 LOOP
  IF at + 4 > total OR get_byte(source, at) <> 255 THEN RAISE EXCEPTION 'The photo is damaged'; END IF;
  marker := get_byte(source, at + 1);
  IF marker = 255 THEN at := at + 1; CONTINUE; END IF; -- fill byte
  size := get_byte(source, at + 2) * 256 + get_byte(source, at + 3);
  IF size < 2 OR at + 2 + size > total THEN RAISE EXCEPTION 'The photo is damaged'; END IF;
  segment := substr(source, at + 1, size + 2);
  IF marker IN (192, 193) THEN
   IF width IS NOT NULL OR size < 11 THEN RAISE EXCEPTION 'The photo is damaged'; END IF;
   height := get_byte(segment, 5) * 256 + get_byte(segment, 6); width := get_byte(segment, 7) * 256 + get_byte(segment, 8);
   components := get_byte(segment, 9);
   IF get_byte(segment, 4) <> 8 OR components NOT IN (1, 3) OR width NOT BETWEEN 1 AND 12000 OR height NOT BETWEEN 1 AND 12000 THEN
    RAISE EXCEPTION 'This kind or size of JPEG is not supported';
   END IF;
   kept := kept || segment;
  ELSIF marker IN (196, 219, 221) THEN kept := kept || segment; -- tables of the picture
  ELSIF marker = 238 AND size = 14 AND substr(segment, 5, 5) = 'Adobe'::bytea THEN kept := kept || segment; -- colour transform
  ELSIF marker = 225 AND substr(segment, 5, 6) = '\x457869660000' AND size >= 16 THEN
   tiff := substr(segment, 11); big := substr(tiff, 1, 2) = '\x4d4d';
   -- A damaged EXIF block only loses the orientation.
   IF octet_length(tiff) >= 10 THEN
    entry := CASE WHEN big THEN get_byte(tiff, 6) * 256 + get_byte(tiff, 7) ELSE get_byte(tiff, 5) * 256 + get_byte(tiff, 4) END;
    IF entry + 2 <= octet_length(tiff) THEN
     entries := CASE WHEN big THEN get_byte(tiff, entry) * 256 + get_byte(tiff, entry + 1) ELSE get_byte(tiff, entry + 1) * 256 + get_byte(tiff, entry) END;
     FOR i IN 0 .. least(entries, 200) - 1 LOOP
      EXIT WHEN entry + 2 + (i + 1) * 12 > octet_length(tiff);
      IF substr(tiff, entry + 3 + i * 12, 2) = (CASE WHEN big THEN '\x0112'::bytea ELSE '\x1201'::bytea END) THEN
       orientation := get_byte(tiff, entry + 2 + i * 12 + CASE WHEN big THEN 9 ELSE 8 END);
      END IF;
     END LOOP;
    END IF;
   END IF;
  ELSIF marker = 218 THEN
   IF width IS NULL THEN RAISE EXCEPTION 'The photo is damaged'; END IF;
   picture := substr(source, at + 1); -- scan header and picture data up to the first end marker
   ending := position('\xffd9'::bytea IN picture);
   IF ending < size + 2 THEN RAISE EXCEPTION 'The photo is incomplete'; END IF;
   picture := substr(picture, 1, ending + 1);
   -- Nothing that could carry text may follow the scan header.
   FOR i IN 224 .. 239 LOOP
    IF position(set_byte('\xff00'::bytea, 1, i) IN substr(picture, size + 3)) > 0 THEN RAISE EXCEPTION 'This kind or size of JPEG is not supported'; END IF;
   END LOOP;
   IF position('\xfffe'::bytea IN substr(picture, size + 3)) > 0 THEN RAISE EXCEPTION 'This kind or size of JPEG is not supported'; END IF;
   EXIT;
  ELSIF marker BETWEEN 224 AND 239 OR marker = 254 THEN NULL; -- other metadata is dropped
  ELSE RAISE EXCEPTION 'This kind or size of JPEG is not supported'; -- progressive, lossless, arithmetic
  END IF;
  at := at + 2 + size;
 END LOOP;
 jpeg := '\xffd8'::bytea || CASE WHEN orientation BETWEEN 2 AND 8 THEN
   '\xffe100224578696600004d4d002a00000008000101120003000000010000000000000000'::bytea ELSE ''::bytea END || kept || picture;
 IF orientation BETWEEN 2 AND 8 THEN jpeg := set_byte(jpeg, 31, orientation); END IF;
END $$;

CREATE OR REPLACE FUNCTION public.mp_delivery_photo(p jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
 act text := coalesce(p->>'action', ''); who text := nullif(btrim(p->>'operator'), '');
 b public.mp_shipping_boxes%ROWTYPE; photo public.mp_delivery_photos%ROWTYPE; source bytea; clean record;
BEGIN
 IF who IS NULL THEN RAISE EXCEPTION 'Authenticated operator required'; END IF;
 IF act NOT IN ('status', 'upload', 'remove', 'view') THEN RAISE EXCEPTION 'Unknown photo action'; END IF;
 -- The package and its order are both required, so a photo cannot reach or leave another order.
 SELECT * INTO b FROM public.mp_shipping_boxes WHERE id = (p->>'box_id')::uuid AND site_key = p->>'site_key'
  AND external_order_id = p->>'external_order_id' FOR UPDATE;
 IF b.id IS NULL THEN RAISE EXCEPTION 'This package does not belong to the selected order'; END IF;
 SELECT * INTO photo FROM public.mp_delivery_photos WHERE box_id = b.id AND removed_at IS NULL;

 IF act = 'upload' THEN
  IF length(coalesce(p->>'jpeg_base64', '')) NOT BETWEEN 1 AND 8400000 THEN RAISE EXCEPTION 'The photo must not be empty or larger than 6 MB'; END IF;
  BEGIN source := decode(p->>'jpeg_base64', 'base64');
  EXCEPTION WHEN invalid_parameter_value THEN RAISE EXCEPTION 'The photo was not received correctly. Try again.'; END;
  -- The same upload again after a lost answer, also when the delivery was completed in between.
  IF EXISTS (SELECT FROM public.mp_delivery_photos WHERE box_id = b.id AND reference = p->>'reference') THEN
   IF photo.reference IS DISTINCT FROM p->>'reference' OR photo.source_sha256 <> encode(sha256(source), 'hex') THEN
    RAISE EXCEPTION 'This upload was already used. Choose the photo again.';
   END IF;
  ELSE
   IF b.method <> 'local_delivery' THEN RAISE EXCEPTION 'A delivery photo is only for local delivery'; END IF;
   IF b.delivered_at IS NOT NULL THEN RAISE EXCEPTION 'This delivery is already completed. Its evidence cannot be changed.'; END IF;
   IF b.handover_at IS NULL THEN RAISE EXCEPTION 'Start the local delivery before adding a photo'; END IF;
   SELECT * INTO clean FROM public.mp_jpeg_clean(source);
   UPDATE public.mp_delivery_photos SET removed_at = now() WHERE id = photo.id;
   INSERT INTO public.mp_delivery_photos(box_id, reference, source_sha256, jpeg, sha256, width, height, send_to_customer, customer_note, uploaded_by)
    VALUES (b.id, coalesce(p->>'reference', ''), encode(sha256(source), 'hex'), clean.jpeg, encode(sha256(clean.jpeg), 'hex'), clean.width, clean.height,
     coalesce((p->>'send_to_customer')::boolean, false), nullif(btrim(p->>'customer_note'), ''), who) RETURNING * INTO photo;
   INSERT INTO public.mp_shipping_audit(box_id, action, operator, detail)
    VALUES (b.id, 'delivery_photo_upload', who, jsonb_build_object('photo_id', photo.id, 'sha256', photo.sha256, 'send_to_customer', photo.send_to_customer));
  END IF;
 ELSIF act = 'remove' THEN
  IF b.delivered_at IS NOT NULL THEN RAISE EXCEPTION 'This delivery is already completed. Its evidence cannot be changed.'; END IF;
  IF photo.id IS NOT NULL THEN
   IF photo.id::text IS DISTINCT FROM p->>'photo_id' THEN RAISE EXCEPTION 'The photo changed. Refresh and check it again.'; END IF;
   UPDATE public.mp_delivery_photos SET removed_at = now(), purged_at = now(), jpeg = NULL WHERE id = photo.id;
   INSERT INTO public.mp_shipping_audit(box_id, action, operator, detail) VALUES (b.id, 'delivery_photo_remove', who, jsonb_build_object('photo_id', photo.id));
   photo := NULL;
  END IF;
 ELSIF act = 'view' THEN
  IF photo.jpeg IS NULL THEN RAISE EXCEPTION 'There is no photo for this package'; END IF;
  INSERT INTO public.mp_shipping_audit(box_id, action, operator, detail) VALUES (b.id, 'delivery_photo_view', who, jsonb_build_object('photo_id', photo.id));
  RETURN jsonb_build_object('photo_id', photo.id, 'sha256', photo.sha256, 'jpeg_base64', replace(encode(photo.jpeg, 'base64'), E'\n', ''));
 END IF;
 RETURN jsonb_build_object('ok', true, 'photo', CASE WHEN photo.id IS NOT NULL THEN jsonb_build_object('id', photo.id, 'sha256', photo.sha256,
  'width', photo.width, 'height', photo.height, 'bytes', octet_length(photo.jpeg), 'send_to_customer', photo.send_to_customer,
  'customer_note', photo.customer_note, 'uploaded_by', photo.uploaded_by, 'uploaded_at', photo.uploaded_at,
  'final', photo.delivered_at IS NOT NULL, 'purged', photo.purged_at IS NOT NULL) END,
  'can_change', b.method = 'local_delivery' AND b.handover_at IS NOT NULL AND b.delivered_at IS NULL);
END $$;

-- Recording the delivery makes its photo part of the evidence. Without a photo nothing happens.
CREATE OR REPLACE FUNCTION public.mp_delivery_photo_bind() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
 UPDATE public.mp_delivery_photos SET delivered_at = NEW.delivered_at WHERE box_id = NEW.id AND removed_at IS NULL;
 RETURN NULL;
END $$;
DROP TRIGGER IF EXISTS mp_delivery_photo_bind ON public.mp_shipping_boxes;
CREATE TRIGGER mp_delivery_photo_bind AFTER UPDATE OF delivered_at ON public.mp_shipping_boxes
 FOR EACH ROW WHEN (OLD.delivered_at IS NULL AND NEW.delivered_at IS NOT NULL) EXECUTE FUNCTION public.mp_delivery_photo_bind();

CREATE OR REPLACE FUNCTION public.mp_delivery_photo_immutable() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
 IF TG_OP = 'DELETE' OR (to_jsonb(NEW) - '{jpeg,removed_at,delivered_at,purged_at}'::text[]) IS DISTINCT FROM (to_jsonb(OLD) - '{jpeg,removed_at,delivered_at,purged_at}'::text[])
    OR (NEW.jpeg IS DISTINCT FROM OLD.jpeg AND NEW.purged_at IS NULL) OR (OLD.delivered_at IS NOT NULL AND NEW.delivered_at IS DISTINCT FROM OLD.delivered_at) THEN
  RAISE EXCEPTION 'A delivery photo cannot be changed';
 END IF;
 RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS mp_delivery_photo_immutable ON public.mp_delivery_photos;
CREATE TRIGGER mp_delivery_photo_immutable BEFORE UPDATE OR DELETE ON public.mp_delivery_photos
 FOR EACH ROW EXECUTE FUNCTION public.mp_delivery_photo_immutable();

-- Owner only, and never run by itself: erase pictures older than this many days. Who, when and the hash remain.
CREATE OR REPLACE FUNCTION public.mp_delivery_photo_purge(keep_days integer) RETURNS bigint
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE erased bigint;
BEGIN
 IF keep_days IS NULL OR keep_days < 1 THEN RAISE EXCEPTION 'Keep photos for at least one day'; END IF;
 UPDATE public.mp_delivery_photos SET jpeg = NULL, purged_at = now()
  WHERE jpeg IS NOT NULL AND coalesce(removed_at, delivered_at) < now() - make_interval(days => keep_days);
 GET DIAGNOSTICS erased = ROW_COUNT;
 RETURN erased;
END $$;

DO $$
DECLARE r record;
BEGIN
 REVOKE ALL ON FUNCTION public.mp_jpeg_clean(bytea), public.mp_delivery_photo(jsonb), public.mp_delivery_photo_bind(),
  public.mp_delivery_photo_immutable(), public.mp_delivery_photo_purge(integer) FROM PUBLIC;
 -- Same roles as shipment preparation. New installations: operations/066_shipping_provision.sql.
 FOR r IN SELECT g.rolname FROM pg_proc f, aclexplode(f.proacl) acl JOIN pg_roles g ON g.oid = acl.grantee
  WHERE f.oid = 'public.mp_shipping_action(jsonb)'::regprocedure AND acl.privilege_type = 'EXECUTE' AND acl.grantee <> f.proowner LOOP
  EXECUTE format('GRANT EXECUTE ON FUNCTION public.mp_delivery_photo(jsonb) TO %I', r.rolname);
 END LOOP;
END $$;
COMMIT;

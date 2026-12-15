\set ON_ERROR_STOP on
-- Pass -v worker_login_profile=reviewed_direct_login on reviewed hosts where
-- mp_shipping_worker connects directly with LOGIN NOINHERIT. Defaults to nologin.
BEGIN READ ONLY;
\if :{?worker_login_profile}
SELECT set_config('mp.shipping_worker_login_profile', :'worker_login_profile', true);
\endif
\ir 066_shipping_verify_roles.inc
ROLLBACK;

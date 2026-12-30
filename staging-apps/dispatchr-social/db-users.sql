-- =============================================================================
-- dispatchr staging: the DML-only runtime logins dispatchr_app and dispatchr_worker
-- =============================================================================
-- Staging's copy of platform-infra terraform/environments/prod/
-- dispatchr-social-db-users.sql (SEC-024 / SEC-025). The web runs as
-- dispatchr_app and the worker and crons as dispatchr_worker: DML on every app
-- table now and later, no DDL, owns nothing, no BYPASSRLS, so row-level security
-- binds them (SEC-023). The RLS policies name dispatchr_worker, so the role
-- names must match prod. Staging differs only in being password logins on the
-- CNPG cluster `postgres`. Idempotent.
--
-- RUN as the superuser, naming the database and the role that owns its tables
-- (the user in the owner URL, Bitwarden "DATABASE_URL"):
--
--   ssh blacktalon sudo k3s kubectl -n default exec -i postgres-1 -c postgres -- \
--     psql -U postgres -v ON_ERROR_STOP=1 -v db=dispatchr_staging -v owner=dispatchr_staging \
--     < staging-apps/dispatchr-social/db-users.sql
--
-- Set each password over stdin (ALTER ROLE ... PASSWORD), never on a command
-- line, and put the URLs in Bitwarden DATABASE_URL_APP and DATABASE_URL_WORKER,
-- the items values.yaml maps.
--
-- PRECHECK, expect 0 rows (GRANT ... ON ALL TABLES skips objects the owner
-- does not own):
--   SELECT tablename, tableowner FROM pg_tables
--     WHERE schemaname = 'public' AND tableowner <> :'owner';
-- =============================================================================

SELECT NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'dispatchr_app') AS need_app,
       NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'dispatchr_worker') AS need_worker \gset
\if :need_app
  CREATE ROLE dispatchr_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS;
\endif
\if :need_worker
  CREATE ROLE dispatchr_worker LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS;
\endif

GRANT CONNECT ON DATABASE :"db" TO dispatchr_app, dispatchr_worker;
\connect :"db"
GRANT USAGE ON SCHEMA public TO dispatchr_app, dispatchr_worker;

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES    IN SCHEMA public TO dispatchr_app, dispatchr_worker;
GRANT USAGE, SELECT                  ON ALL SEQUENCES IN SCHEMA public TO dispatchr_app, dispatchr_worker;
REVOKE ALL ON TABLE public."_prisma_migrations" FROM dispatchr_app, dispatchr_worker;

-- Future migrations run as the owner, so their tables reach both roles.
ALTER DEFAULT PRIVILEGES FOR ROLE :"owner" IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO dispatchr_app, dispatchr_worker;
ALTER DEFAULT PRIVILEGES FOR ROLE :"owner" IN SCHEMA public
  GRANT USAGE, SELECT ON SEQUENCES TO dispatchr_app, dispatchr_worker;

REVOKE CREATE ON SCHEMA public FROM dispatchr_app, dispatchr_worker;
REVOKE CREATE, TEMPORARY ON DATABASE :"db" FROM dispatchr_app, dispatchr_worker;
GRANT CREATE ON SCHEMA public TO :"owner";
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT TEMPORARY ON DATABASE :"db" TO :"owner";
REVOKE TEMPORARY ON DATABASE :"db" FROM PUBLIC;

-- SEC-025: AuditLog is append-only for the runtime roles; they may null only
-- the PII columns. The hourly audit purge needs dispatchr.social #574.
REVOKE UPDATE, DELETE ON "AuditLog" FROM dispatchr_app, dispatchr_worker;
GRANT UPDATE ("ipAddress", "details") ON "AuditLog" TO dispatchr_app, dispatchr_worker;

-- --- Verification ------------------------------------------------------------
--   -- DML on every app table and nothing more: expect 0 rows.
--   SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
--   WHERE n.nspname = 'public' AND c.relkind IN ('r','p') AND c.relname NOT IN ('_prisma_migrations','AuditLog')
--     AND NOT (has_table_privilege('dispatchr_app', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
--              AND NOT has_table_privilege('dispatchr_app', c.oid, 'TRUNCATE'));
--   -- No DDL, no audit delete: expect f, f.
--   SELECT has_schema_privilege('dispatchr_app', 'public', 'CREATE'),
--          has_table_privilege('dispatchr_app', '"AuditLog"', 'DELETE');

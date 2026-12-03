-- =============================================================================
-- gatherbee staging: the worker's DML-only login, gatherbee_worker
-- =============================================================================
-- Staging's copy of platform-infra terraform/environments/prod/
-- gatherbee-worker-db-users.sql (SEC-024 `<app>_worker`): DML on every app
-- table now and on every table later migrations create, no DDL, no access to
-- Prisma's ledger, owns nothing. Staging differs only in being a password login
-- on the CNPG cluster `postgres` (no IAM auth on k3s). Idempotent except
-- CREATE ROLE (skip it on a re-run).
--
-- RUN as the superuser, naming the staging database and the role that owns its
-- tables (the user in the app's DATABASE_URL):
--
--   ssh blacktalon kubectl -n default exec -i postgres-1 -c postgres -- \
--     psql -U postgres -v ON_ERROR_STOP=1 -v db=<database> -v owner=<owner role> \
--     < staging-apps/gatherbee/worker-db-users.sql
--   ssh -t blacktalon kubectl -n default exec -it postgres-1 -c postgres -- \
--     psql -U postgres -c '\password gatherbee_worker'   # typed, never echoed
--
-- Then store the URL as a NEW item in Bitwarden "Staging - GatherBee":
-- WORKER_DATABASE_URL = the app's DATABASE_URL with this user and password,
-- and wire it (templates/worker.yaml): add it to externalSecrets.secrets and set
-- worker.databaseUrlSecretKey: WORKER_DATABASE_URL.
--
-- PRECHECK, expect 0 rows (an object the owner does not own is skipped by
-- GRANT ... ON ALL TABLES):
--   SELECT tablename, tableowner FROM pg_tables
--     WHERE schemaname = 'public' AND tableowner <> :'owner';
-- =============================================================================

CREATE ROLE gatherbee_worker LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT;

GRANT CONNECT ON DATABASE :"db" TO gatherbee_worker;
\connect :"db"
GRANT USAGE ON SCHEMA public TO gatherbee_worker;

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES    IN SCHEMA public TO gatherbee_worker;
GRANT USAGE, SELECT                  ON ALL SEQUENCES IN SCHEMA public TO gatherbee_worker;
REVOKE ALL ON TABLE public."_prisma_migrations" FROM gatherbee_worker;

-- Future migrations run as the owner, so their tables (e.g. PushDevice,
-- PushPreference) reach the worker without another grant.
ALTER DEFAULT PRIVILEGES FOR ROLE :"owner" IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO gatherbee_worker;
ALTER DEFAULT PRIVILEGES FOR ROLE :"owner" IN SCHEMA public
  GRANT USAGE, SELECT ON SEQUENCES TO gatherbee_worker;

REVOKE CREATE ON SCHEMA public FROM gatherbee_worker;
REVOKE CREATE, TEMPORARY ON DATABASE :"db" FROM gatherbee_worker;

-- PUBLIC grants TEMPORARY (and pre-15 schema CREATE) to every role, which would
-- undo the revokes above; the owner keeps both for migrations (prod #4585).
GRANT CREATE ON SCHEMA public TO :"owner";
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT TEMPORARY ON DATABASE :"db" TO :"owner";
REVOKE TEMPORARY ON DATABASE :"db" FROM PUBLIC;

-- --- Verification ------------------------------------------------------------
--   -- DML on every app table and nothing more: expect 0 rows.
--   SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
--   WHERE n.nspname = 'public' AND c.relkind IN ('r','p') AND c.relname <> '_prisma_migrations'
--     AND NOT (has_table_privilege('gatherbee_worker', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
--              AND NOT has_table_privilege('gatherbee_worker', c.oid, 'TRUNCATE'));
--   -- No DDL: expect f.
--   SELECT has_schema_privilege('gatherbee_worker', 'public', 'CREATE');
--   -- Default privileges name the worker: expect two rows (r, S).
--   SELECT defaclobjtype, defaclacl FROM pg_default_acl
--   WHERE pg_get_userbyid(defaclrole) = :'owner';

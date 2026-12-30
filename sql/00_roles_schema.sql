-- =============================================================================
-- 00_roles_schema.sql
-- Blood Bank & Hospital Distribution Platform
-- Purpose: Create the dedicated schema (outside public) and least-privilege roles.
-- Requirements: A4
-- Target: PostgreSQL 16+
-- =============================================================================

-- Dedicated schema isolating all project objects from the default public schema
CREATE SCHEMA IF NOT EXISTS bloodbank;

-- Prevent arbitrary database users from accessing objects in this schema
REVOKE ALL ON SCHEMA bloodbank FROM PUBLIC;

-- Create least-privilege group roles idempotently (NOLOGIN avoids hardcoded
-- passwords in version control; in production a DBA grants LOGIN with a secret
-- password or maps individual user accounts onto these group roles).
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'bloodbank_app') THEN
        CREATE ROLE bloodbank_app NOLOGIN;
    END IF;

    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'bloodbank_analyst') THEN
        CREATE ROLE bloodbank_analyst NOLOGIN;
    END IF;
END;
$$;

-- Allow both roles to resolve objects inside the bloodbank schema
GRANT USAGE ON SCHEMA bloodbank TO bloodbank_app;
GRANT USAGE ON SCHEMA bloodbank TO bloodbank_analyst;

-- Keep CREATE privilege restricted to the schema owner (no DDL for app/analyst)
REVOKE CREATE ON SCHEMA bloodbank FROM bloodbank_app;
REVOKE CREATE ON SCHEMA bloodbank FROM bloodbank_analyst;

-- Default search_path convenience when sessions switch to either role
ALTER ROLE bloodbank_app SET search_path = bloodbank, public;
ALTER ROLE bloodbank_analyst SET search_path = bloodbank, public;

COMMENT ON SCHEMA bloodbank IS
    'Dedicated schema for the Blood Bank & Hospital Distribution platform.';

-- Let the grafana read-only user read the per-project MPC tables
-- (mpclog_<kind>_<pid>, created by data-api's mpclog app) the same way it
-- reads datalog_* tables.
--
-- The function keeps its datalog name: the auto_grant_datalog_permissions
-- event trigger from 000001 refers to it, so replacing the body is enough.
CREATE OR REPLACE FUNCTION grant_permissions_on_datalog_tables()
RETURNS event_trigger AS $$
DECLARE
    obj record;
BEGIN
    -- Loop through all newly created tables
    FOR obj IN SELECT * FROM pg_event_trigger_ddl_commands()
    WHERE object_type = 'table'
    LOOP
        -- Check if table name starts with 'datalog_' or 'mpclog_'
        IF obj.object_identity LIKE 'public.datalog_%'
           OR obj.object_identity LIKE 'public.mpclog_%' THEN
            -- Grant SELECT permission to role
            EXECUTE format('GRANT SELECT ON TABLE %s TO grafana', obj.object_identity);
            RAISE NOTICE 'Granted SELECT on % to grafana', obj.object_identity;
        END IF;
    END LOOP;
END;
$$ LANGUAGE plpgsql;

-- The trigger only covers tables created from now on: grant SELECT on the
-- mpclog tables data-api has already created. `_` is escaped because it is a
-- LIKE wildcard.
DO $$
DECLARE
    t record;
BEGIN
    FOR t IN SELECT schemaname, tablename FROM pg_tables
             WHERE schemaname = 'public' AND tablename LIKE 'mpclog\_%'
    LOOP
        EXECUTE format('GRANT SELECT ON TABLE %I.%I TO grafana', t.schemaname, t.tablename);
        RAISE NOTICE 'Granted SELECT on %.% to grafana', t.schemaname, t.tablename;
    END LOOP;
END
$$;

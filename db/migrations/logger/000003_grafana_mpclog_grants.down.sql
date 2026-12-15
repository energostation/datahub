-- Reverse of 000003 up: restore the datalog-only auto-grant from 000001 and
-- revoke grafana's SELECT on every mpclog table, including ones granted by the
-- trigger after 000003 was applied.
CREATE OR REPLACE FUNCTION grant_permissions_on_datalog_tables()
RETURNS event_trigger AS $$
DECLARE
    obj record;
BEGIN
    -- Loop through all newly created tables
    FOR obj IN SELECT * FROM pg_event_trigger_ddl_commands()
    WHERE object_type = 'table'
    LOOP
        -- Check if table name starts with 'datalog_'
        IF obj.object_identity LIKE 'public.datalog_%' THEN
            -- Grant SELECT permission to role
            EXECUTE format('GRANT SELECT ON TABLE %s TO grafana', obj.object_identity);
            RAISE NOTICE 'Granted SELECT on % to grafana', obj.object_identity;
        END IF;
    END LOOP;
END;
$$ LANGUAGE plpgsql;

DO $$
DECLARE
    t record;
BEGIN
    FOR t IN SELECT schemaname, tablename FROM pg_tables
             WHERE schemaname = 'public' AND tablename LIKE 'mpclog\_%'
    LOOP
        EXECUTE format('REVOKE SELECT ON TABLE %I.%I FROM grafana', t.schemaname, t.tablename);
    END LOOP;
END
$$;

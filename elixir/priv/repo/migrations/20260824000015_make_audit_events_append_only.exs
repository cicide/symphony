defmodule SymphonyElixir.Repo.Migrations.MakeAuditEventsAppendOnly do
  use Ecto.Migration

  def up do
    execute("""
    CREATE FUNCTION public.symphony_reject_audit_event_mutation()
    RETURNS trigger
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, public
    AS $function$
    BEGIN
      RAISE EXCEPTION USING
        ERRCODE = '42501',
        MESSAGE = 'audit_events is append-only';
      RETURN NULL;
    END;
    $function$;
    """)

    execute("""
    CREATE TRIGGER audit_events_append_only_rows
    BEFORE UPDATE OR DELETE ON public.audit_events
    FOR EACH ROW EXECUTE FUNCTION public.symphony_reject_audit_event_mutation()
    """)

    execute("""
    CREATE TRIGGER audit_events_append_only_truncate
    BEFORE TRUNCATE ON public.audit_events
    FOR EACH STATEMENT EXECUTE FUNCTION public.symphony_reject_audit_event_mutation()
    """)
  end

  def down do
    execute("DROP TRIGGER IF EXISTS audit_events_append_only_truncate ON public.audit_events")
    execute("DROP TRIGGER IF EXISTS audit_events_append_only_rows ON public.audit_events")
    execute("DROP FUNCTION IF EXISTS public.symphony_reject_audit_event_mutation()")
  end
end

-- Return exactly one state for the installed migration.
WITH installed AS (
    SELECT num_nonnulls(to_regclass('public.v_reporting_lineage_edges'),
                        to_regclass('public.v_reporting_lineage_nodes'),
                        to_regprocedure('public.mp_reporting_lineage_node_type(text,text)'),
                        to_regprocedure('public.mp_reporting_lineage_graph(text,text,text,integer,integer,integer,boolean,boolean)')) AS parts,
           (SELECT count(*) FROM public.application_settings
              WHERE setting_key IN ('reporting.lineage_graph_max_depth',
                                    'reporting.lineage_graph_max_nodes',
                                    'reporting.lineage_graph_max_children')) AS settings
)
SELECT CASE
    WHEN to_regclass('public.v_reporting_lot_lineage') IS NULL
      OR to_regclass('public.application_settings') IS NULL THEN 'unknown'
    WHEN parts = 0 AND settings = 0 THEN 'pending'
    WHEN parts = 4 AND settings = 3 THEN 'applied'
    ELSE 'unknown'
END
FROM installed;

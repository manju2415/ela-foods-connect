-- Run BEFORE the Stage B migration: records every scenario's outcome.
\set ON_ERROR_STOP 1
CREATE TABLE public.t_baseline AS SELECT name, public.t_run_case(name) AS out FROM public.t_cases;
DO $$ BEGIN RAISE NOTICE 'baseline: % scenarios recorded', (SELECT count(*) FROM t_baseline); END $$;

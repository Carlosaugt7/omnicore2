-- Hotfix: Restaura chaves finOverdue e finExpenses em get_omnicore_metrics (evita tela branca em Financial.tsx)
-- + Adiciona fn_backfill_zenith_outbox para enviar histórico já pago ao Zenith.

BEGIN;

CREATE OR REPLACE FUNCTION public.get_omnicore_metrics(
  p_user_id uuid,
  p_today date DEFAULT (now() AT TIME ZONE 'America/Manaus')::date,
  p_month_start date DEFAULT date_trunc('month', (now() AT TIME ZONE 'America/Manaus'))::date
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_month_start_ts timestamptz := (p_month_start::timestamp AT TIME ZONE 'America/Manaus');
  v_next_month_ts timestamptz := ((p_month_start + interval '1 month')::timestamp AT TIME ZONE 'America/Manaus');
  v_prev_month_start_ts timestamptz := ((p_month_start - interval '1 month')::timestamp AT TIME ZONE 'America/Manaus');

  v_in_5_days date := (p_today + interval '5 days')::date;
  v_in_7_days date := (p_today + interval '7 days')::date;
  v_in_30_days date := (p_today + interval '30 days')::date;
  v_last_30_days timestamptz := ((p_today - interval '30 days')::timestamp AT TIME ZONE 'America/Manaus');

  v_gross_this_month numeric := 0;
  v_paid_expenses_this_month numeric := 0;
  v_gross_prev_month numeric := 0;
  v_paid_expenses_prev_month numeric := 0;
  v_total_expenses_month numeric := 0;

  v_to_renew_count bigint := 0;
  v_to_renew_value numeric := 0;
  v_overdue_count bigint := 0;
  v_overdue_value numeric := 0;
  v_active_count bigint := 0;
  v_next_revenue numeric := 0;
  v_fin_to_receive numeric := 0;
  v_paid_last_30 bigint := 0;
  v_renewal_rate integer := 0;
BEGIN
  IF current_user NOT IN ('postgres', 'supabase_admin') AND current_setting('role', true) <> 'service_role' THEN
    IF auth.uid() IS NULL THEN
      RAISE EXCEPTION 'Autenticação obrigatória';
    END IF;
    IF auth.uid() <> p_user_id AND NOT public.check_shared_access(auth.uid(), p_user_id) THEN
      RAISE EXCEPTION 'Acesso negado às métricas deste usuário';
    END IF;
  END IF;

  SELECT
    COALESCE(SUM(CASE WHEN status = 'pago' AND COALESCE(type, '') <> 'saida' AND paid_at >= v_month_start_ts AND paid_at < v_next_month_ts THEN value ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN status = 'pago' AND type = 'saida' AND paid_at >= v_month_start_ts AND paid_at < v_next_month_ts THEN value ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN status = 'pago' AND COALESCE(type, '') <> 'saida' AND paid_at >= v_prev_month_start_ts AND paid_at < v_month_start_ts THEN value ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN status = 'pago' AND type = 'saida' AND paid_at >= v_prev_month_start_ts AND paid_at < v_month_start_ts THEN value ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN type = 'saida' AND created_at >= v_month_start_ts AND created_at < v_next_month_ts THEN value ELSE 0 END), 0),
    COUNT(DISTINCT CASE WHEN status = 'pago' AND COALESCE(type, '') <> 'saida' AND paid_at >= v_last_30_days AND client_id IS NOT NULL THEN client_id END)
  INTO
    v_gross_this_month,
    v_paid_expenses_this_month,
    v_gross_prev_month,
    v_paid_expenses_prev_month,
    v_total_expenses_month,
    v_paid_last_30
  FROM public.transactions
  WHERE user_id = p_user_id;

  SELECT
    COUNT(*) FILTER (WHERE status = 'ativo' AND due_date IS NOT NULL AND due_date >= p_today AND due_date <= v_in_7_days),
    COALESCE(SUM(value) FILTER (WHERE status = 'ativo' AND due_date IS NOT NULL AND due_date >= p_today AND due_date <= v_in_7_days), 0),
    COUNT(*) FILTER (WHERE status <> 'cancelado' AND due_date IS NOT NULL AND due_date < p_today),
    COALESCE(SUM(value) FILTER (WHERE status <> 'cancelado' AND due_date IS NOT NULL AND due_date < p_today), 0),
    COUNT(*) FILTER (WHERE status = 'ativo'),
    COALESCE(SUM(value) FILTER (WHERE status = 'ativo' AND due_date IS NOT NULL AND due_date <= v_in_30_days), 0),
    COALESCE(SUM(value) FILTER (WHERE status = 'ativo' AND due_date IS NOT NULL AND due_date >= p_today AND due_date <= v_in_5_days), 0)
  INTO
    v_to_renew_count,
    v_to_renew_value,
    v_overdue_count,
    v_overdue_value,
    v_active_count,
    v_next_revenue,
    v_fin_to_receive
  FROM public.clients
  WHERE user_id = p_user_id;

  IF v_active_count > 0 THEN
    v_renewal_rate := ROUND((v_paid_last_30::numeric / v_active_count::numeric) * 100)::integer;
  END IF;

  RETURN jsonb_build_object(
    'revenueThisMonth', v_gross_this_month - v_paid_expenses_this_month,
    'grossRevenueThisMonth', v_gross_this_month,
    'paidExpensesThisMonth', v_paid_expenses_this_month,
    'revenuePrevMonth', v_gross_prev_month - v_paid_expenses_prev_month,
    'totalExpensesMonth', v_total_expenses_month,
    'toRenewCount', v_to_renew_count,
    'toRenewValue', v_to_renew_value,
    'overdueCount', v_overdue_count,
    'overdueValue', v_overdue_value,
    'activeCount', v_active_count,
    'nextRevenue', v_next_revenue,
    'finToReceive', v_fin_to_receive,
    'finOverdue', v_overdue_value,
    'finExpenses', v_total_expenses_month,
    'renewalRate', v_renewal_rate,
    'timezone', 'America/Manaus'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_omnicore_metrics(uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_omnicore_metrics(uuid, date, date) TO authenticated, service_role;

-- Backfill seguro para transações já pagas antes da criação do trigger de outbox
CREATE OR REPLACE FUNCTION public.fn_backfill_zenith_outbox(p_connection_id uuid)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_conn public.integration_connections;
  v_count integer := 0;
  v_row public.transactions;
BEGIN
  SELECT * INTO v_conn
  FROM public.integration_connections
  WHERE id = p_connection_id AND status = 'active' AND revoked_at IS NULL;

  IF v_conn.id IS NULL THEN
    RAISE EXCEPTION 'Conexão não encontrada ou inativa';
  END IF;

  IF current_user NOT IN ('postgres', 'supabase_admin')
     AND current_setting('role', true) <> 'service_role'
     AND auth.uid() IS DISTINCT FROM v_conn.owner_user_id THEN
    RAISE EXCEPTION 'Não autorizado';
  END IF;

  FOR v_row IN
    SELECT * FROM public.transactions
    WHERE user_id = v_conn.owner_user_id
      AND status = 'pago'
      AND paid_at IS NOT NULL
      AND value IS NOT NULL
      AND value > 0
      AND type IN ('entrada', 'renovacao', 'saida')
      AND NOT EXISTS (
        SELECT 1 FROM public.financial_outbox o
        WHERE o.connection_id = v_conn.id AND o.external_id = transactions.id
      )
    ORDER BY paid_at ASC, id ASC
  LOOP
    INSERT INTO public.financial_outbox (
      connection_id, owner_user_id, external_id, version, operation,
      tx_type, amount_cents, effective_date, description, source_status, payload
    ) VALUES (
      v_conn.id,
      v_conn.owner_user_id,
      v_row.id,
      1,
      'UPSERT',
      CASE WHEN v_row.type IN ('entrada', 'renovacao') THEN 'income' ELSE 'expense' END,
      round(v_row.value * 100)::bigint,
      (v_row.paid_at AT TIME ZONE 'America/Manaus')::date,
      COALESCE(NULLIF(trim(v_row.description), ''), NULLIF(trim(v_row.client_name), ''), 'OmniCore - ' || v_row.type),
      v_row.status,
      jsonb_build_object('backfill', true, 'source_type', v_row.type, 'plan', v_row.plan, 'due_date', v_row.due_date, 'paid_at', v_row.paid_at)
    ) ON CONFLICT (connection_id, external_id, version) DO NOTHING;
    v_count := v_count + 1;
  END LOOP;

  RETURN v_count;
END;
$$;

REVOKE ALL ON FUNCTION public.fn_backfill_zenith_outbox(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_backfill_zenith_outbox(uuid) TO authenticated, service_role;

COMMIT;

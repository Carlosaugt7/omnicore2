-- Migration: Security Hardening (get_omnicore_metrics) + Zenith Outbox (OmniCore2 P0/P1)
-- Executar em homologação após backup.

BEGIN;

-- 1. Corrigir funções SECURITY DEFINER com search_path fixo e revogar acesso anônimo
ALTER FUNCTION public.check_shared_access(uuid, uuid) SET search_path = public, pg_temp;
ALTER FUNCTION public.check_reseller_client_limit(uuid) SET search_path = public, pg_temp;
ALTER FUNCTION public.enforce_client_limit() SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.check_shared_access(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.check_shared_access(uuid, uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.check_reseller_client_limit(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.check_reseller_client_limit(uuid) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.enforce_client_limit() FROM PUBLIC, anon, authenticated;

-- Corrigir get_omnicore_metrics: bloquear auth.uid() IS NULL (exceto service_role),
-- usar timezone America/Manaus explícito e janelas semiabertas [início, fim exclusivo).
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
  IF current_setting('role', true) <> 'service_role' THEN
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
    'renewalRate', v_renewal_rate,
    'timezone', 'America/Manaus'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_omnicore_metrics(uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_omnicore_metrics(uuid, date, date) TO authenticated, service_role;

-- 2. Tabelas de integração OmniCore2 -> Zenith
CREATE TABLE IF NOT EXISTS public.integration_connections (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_user_id uuid NOT NULL,
  target_system text NOT NULL DEFAULT 'zenith',
  label text NOT NULL DEFAULT 'Zenith Corporativo',
  token_hash text NOT NULL UNIQUE,
  scopes text[] NOT NULL DEFAULT ARRAY['read:finance', 'ack:finance'],
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'revoked')),
  last_used_at timestamptz,
  revoked_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.financial_outbox (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  event_id uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
  connection_id uuid NOT NULL REFERENCES public.integration_connections(id) ON DELETE CASCADE,
  owner_user_id uuid NOT NULL,
  external_id uuid NOT NULL,
  version bigint NOT NULL,
  operation text NOT NULL CHECK (operation IN ('UPSERT', 'TOMBSTONE')),
  tx_type text CHECK (tx_type IN ('income', 'expense')),
  amount_cents bigint CHECK (amount_cents IS NULL OR amount_cents > 0),
  effective_date date,
  description text,
  source_status text,
  payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  occurred_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  acked_at timestamptz,
  CONSTRAINT uq_outbox_conn_ext_ver UNIQUE (connection_id, external_id, version)
);

CREATE INDEX IF NOT EXISTS idx_financial_outbox_unacked
  ON public.financial_outbox (connection_id, created_at ASC, id ASC)
  WHERE acked_at IS NULL;

CREATE TABLE IF NOT EXISTS public.integration_delivery (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  connection_id uuid NOT NULL REFERENCES public.integration_connections(id) ON DELETE CASCADE,
  event_id uuid NOT NULL,
  status text NOT NULL CHECK (status IN ('delivered', 'acked', 'failed')),
  details text,
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.integration_connections ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.financial_outbox ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.integration_delivery ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "integration_connections_owner" ON public.integration_connections;
CREATE POLICY "integration_connections_owner"
  ON public.integration_connections FOR ALL TO authenticated
  USING (owner_user_id = auth.uid())
  WITH CHECK (owner_user_id = auth.uid());

DROP POLICY IF EXISTS "financial_outbox_owner" ON public.financial_outbox;
CREATE POLICY "financial_outbox_owner"
  ON public.financial_outbox FOR SELECT TO authenticated
  USING (owner_user_id = auth.uid());

DROP POLICY IF EXISTS "integration_delivery_owner" ON public.integration_delivery;
CREATE POLICY "integration_delivery_owner"
  ON public.integration_delivery FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1 FROM public.integration_connections c
      WHERE c.id = integration_delivery.connection_id AND c.owner_user_id = auth.uid()
    )
  );

-- 3. Trigger transacional na tabela transactions para capturar INSERT/UPDATE/DELETE
CREATE OR REPLACE FUNCTION public.enqueue_financial_outbox()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_conn record;
  v_row public.transactions;
  v_op text;
  v_tx_type text;
  v_amount_cents bigint;
  v_effective_date date;
  v_next_ver bigint;
  v_was_paid boolean := false;
  v_is_paid boolean := false;
BEGIN
  IF TG_OP = 'DELETE' THEN
    v_row := OLD;
    v_op := 'TOMBSTONE';
  ELSE
    v_row := NEW;
    v_is_paid := (
      v_row.status = 'pago'
      AND v_row.paid_at IS NOT NULL
      AND v_row.value IS NOT NULL
      AND v_row.value > 0
      AND v_row.type IN ('entrada', 'renovacao', 'saida')
    );

    IF TG_OP = 'UPDATE' THEN
      v_was_paid := (
        OLD.status = 'pago'
        AND OLD.paid_at IS NOT NULL
        AND OLD.value IS NOT NULL
        AND OLD.value > 0
        AND OLD.type IN ('entrada', 'renovacao', 'saida')
      );
    END IF;

    IF v_is_paid THEN
      v_op := 'UPSERT';
      v_tx_type := CASE WHEN v_row.type IN ('entrada', 'renovacao') THEN 'income' ELSE 'expense' END;
      v_amount_cents := round(v_row.value * 100)::bigint;
      v_effective_date := (v_row.paid_at AT TIME ZONE 'America/Manaus')::date;
    ELSIF v_was_paid THEN
      -- Deixou de ser pago efetivado: emitir tombstone para estornar no Zenith
      v_op := 'TOMBSTONE';
    ELSE
      -- Previsão pendente ou tipo não mapeado: não exporta como caixa
      RETURN COALESCE(NEW, OLD);
    END IF;
  END IF;

  FOR v_conn IN
    SELECT id, owner_user_id
    FROM public.integration_connections
    WHERE owner_user_id = v_row.user_id
      AND target_system = 'zenith'
      AND status = 'active'
      AND revoked_at IS NULL
  LOOP
    SELECT COALESCE(MAX(version), 0) + 1 INTO v_next_ver
    FROM public.financial_outbox
    WHERE connection_id = v_conn.id AND external_id = v_row.id;

    INSERT INTO public.financial_outbox (
      connection_id, owner_user_id, external_id, version, operation,
      tx_type, amount_cents, effective_date, description, source_status, payload
    ) VALUES (
      v_conn.id,
      v_conn.owner_user_id,
      v_row.id,
      v_next_ver,
      v_op,
      v_tx_type,
      v_amount_cents,
      v_effective_date,
      COALESCE(NULLIF(trim(v_row.description), ''), NULLIF(trim(v_row.client_name), ''), 'OmniCore - ' || COALESCE(v_row.type, 'movimento')),
      v_row.status,
      jsonb_build_object(
        'source_type', v_row.type,
        'plan', v_row.plan,
        'due_date', v_row.due_date,
        'paid_at', v_row.paid_at
      )
    );
  END LOOP;

  RETURN COALESCE(NEW, OLD);
END;
$$;

REVOKE ALL ON FUNCTION public.enqueue_financial_outbox() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_transactions_financial_outbox ON public.transactions;
CREATE TRIGGER trg_transactions_financial_outbox
AFTER INSERT OR UPDATE OR DELETE ON public.transactions
FOR EACH ROW
EXECUTE FUNCTION public.enqueue_financial_outbox();

COMMIT;

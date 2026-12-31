const { createClient } = require('@supabase/supabase-js');
const { supabase: omniSupabase } = require('../lib/supabase');
const { logger } = require('../lib/logger');

let isRunning = false;
let zenithClient = null;

function getZenithClient() {
  const url = process.env.ZENITH_SUPABASE_URL;
  const key = process.env.ZENITH_SUPABASE_SERVICE_ROLE_KEY;
  if (!url || !key) return null;

  if (!zenithClient) {
    zenithClient = createClient(url, key, {
      auth: { autoRefreshToken: false, persistSession: false },
    });
  }
  return zenithClient;
}

/**
 * Worker agendado no VPS (a cada 5 min) para entregar eventos pendentes
 * da financial_outbox ao Zenith via RPC idempotente rpc_ingest_omnicore_event,
 * confirmando ACK somente após commit no destino.
 */
async function processZenithOutboxSync() {
  const zenith = getZenithClient();
  if (!zenith || isRunning) return;

  isRunning = true;
  try {
    const { data: connections, error: connErr } = await omniSupabase
      .from('integration_connections')
      .select('id')
      .eq('target_system', 'zenith')
      .eq('status', 'active')
      .is('revoked_at', null);

    if (connErr) {
      logger.error({ code: connErr.code }, 'zenith-sync: failed to read connections');
      return;
    }

    for (const conn of connections || []) {
      // Processa até 5 lotes de 100 eventos por ciclo (500 eventos/5min) para drenar backfill rápido
      for (let batch = 0; batch < 5; batch++) {
        const { data: events, error: outErr } = await omniSupabase
          .from('financial_outbox')
          .select('event_id, external_id, version, operation, tx_type, amount_cents, effective_date, description')
          .eq('connection_id', conn.id)
          .is('acked_at', null)
          .order('created_at', { ascending: true })
          .order('id', { ascending: true })
          .limit(100);

        if (outErr) {
          logger.error({ connectionId: conn.id, code: outErr.code }, 'zenith-sync: failed to fetch outbox');
          break;
        }

        if (!events || events.length === 0) break;

        const ackIds = [];
        let lastRpcError = null;

        for (const ev of events) {
          const { error: rpcErr } = await zenith.rpc('rpc_ingest_omnicore_event', {
            p_source_system: 'omnicore2',
            p_connection_id: conn.id,
            p_event_id: ev.event_id,
            p_external_id: ev.external_id,
            p_version: ev.version,
            p_operation: ev.operation,
            p_tx_type: ev.tx_type || null,
            p_amount_cents: ev.amount_cents || null,
            p_effective_date: ev.effective_date || null,
            p_description: ev.description || '',
          });

          if (rpcErr) {
            lastRpcError = rpcErr.message;
            break;
          }
          ackIds.push(ev.event_id);
        }

        if (ackIds.length > 0) {
          const nowIso = new Date().toISOString();
          await omniSupabase
            .from('financial_outbox')
            .update({ acked_at: nowIso })
            .eq('connection_id', conn.id)
            .in('event_id', ackIds)
            .is('acked_at', null);

          await omniSupabase.from('integration_delivery').insert(
            ackIds.map((eventId) => ({
              connection_id: conn.id,
              event_id: eventId,
              status: 'acked',
            }))
          );

          logger.info({ connectionId: conn.id, acked: ackIds.length }, 'zenith-sync: batch delivered and acked');
        }

        if (lastRpcError) {
          logger.warn({ connectionId: conn.id, reason: lastRpcError }, 'zenith-sync: batch paused on target error');
          break;
        }

        if (events.length < 100) break;
      }
    }
  } catch (err) {
    logger.error({ err: err.message }, 'zenith-sync: unexpected worker error');
  } finally {
    isRunning = false;
  }
}

module.exports = { processZenithOutboxSync };

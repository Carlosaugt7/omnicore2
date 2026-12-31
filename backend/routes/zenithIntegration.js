const crypto = require('crypto');
const express = require('express');
const rateLimit = require('express-rate-limit');
const { createClient } = require('@supabase/supabase-js');
const { logger } = require('../lib/logger');
const { processZenithOutboxSync } = require('../services/zenithSyncWorker');

const router = express.Router();

const supabaseAdmin = createClient(
  process.env.SUPABASE_URL,
  process.env.SUPABASE_SERVICE_KEY,
  { auth: { autoRefreshToken: false, persistSession: false } }
);

const integrationLimiter = rateLimit({
  windowMs: 60 * 1000,
  max: 60,
  standardHeaders: true,
  legacyHeaders: false,
  message: { error: 'Rate limit exceeded for integration API' },
});

router.use(integrationLimiter);

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function sha256Hex(value) {
  return crypto.createHash('sha256').update(value, 'utf8').digest('hex');
}

function safeHexEqual(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string' || a.length !== b.length) return false;
  return crypto.timingSafeEqual(Buffer.from(a, 'utf8'), Buffer.from(b, 'utf8'));
}

function requireIntegrationScope(requiredScope) {
  return async (req, res, next) => {
    try {
      const authHeader = req.headers.authorization || '';
      const token = authHeader.startsWith('Bearer ') ? authHeader.slice(7).trim() : '';
      if (!token) {
        return res.status(401).json({ error: 'Missing integration bearer token' });
      }

      const tokenHash = sha256Hex(token);
      const { data: conn, error } = await supabaseAdmin
        .from('integration_connections')
        .select('id, owner_user_id, target_system, token_hash, scopes, status, revoked_at')
        .eq('token_hash', tokenHash)
        .maybeSingle();

      if (error) {
        logger.error({ code: error.code }, 'integration auth query error');
        return res.status(503).json({ error: 'Service temporarily unavailable' });
      }

      if (!conn || !safeHexEqual(conn.token_hash, tokenHash) || conn.status !== 'active' || conn.revoked_at) {
        return res.status(401).json({ error: 'Invalid or revoked integration token' });
      }

      const scopes = Array.isArray(conn.scopes) ? conn.scopes : [];
      if (!scopes.includes(requiredScope)) {
        return res.status(403).json({ error: `Insufficient scope: requires ${requiredScope}` });
      }

      req.integrationConn = conn;
      await supabaseAdmin
        .from('integration_connections')
        .update({ last_used_at: new Date().toISOString() })
        .eq('id', conn.id);

      return next();
    } catch (err) {
      logger.error({ err: err.message }, 'integration auth unexpected error');
      return res.status(500).json({ error: 'Internal server error' });
    }
  };
}

/**
 * GET /api/v1/integrations/zenith/events?limit=100
 * Entrega eventos financeiros ainda não reconhecidos (acked_at IS NULL) da conexão autenticada.
 */
router.get('/events', requireIntegrationScope('read:finance'), async (req, res) => {
  const rawLimit = req.query.limit !== undefined ? Number(req.query.limit) : 100;
  if (!Number.isInteger(rawLimit) || rawLimit < 1 || rawLimit > 500) {
    return res.status(400).json({ error: 'Query parameter limit must be an integer between 1 and 500' });
  }

  const conn = req.integrationConn;
  const { data, error } = await supabaseAdmin
    .from('financial_outbox')
    .select('event_id, external_id, version, operation, tx_type, amount_cents, effective_date, description, source_status, occurred_at, created_at')
    .eq('connection_id', conn.id)
    .is('acked_at', null)
    .order('created_at', { ascending: true })
    .order('id', { ascending: true })
    .limit(rawLimit + 1);

  if (error) {
    logger.error({ connectionId: conn.id, code: error.code }, 'outbox fetch error');
    return res.status(503).json({ error: 'Unable to fetch outbox events' });
  }

  const rows = data || [];
  const hasMore = rows.length > rawLimit;
  const slice = hasMore ? rows.slice(0, rawLimit) : rows;

  const events = slice.map((row) => ({
    event_id: row.event_id,
    external_id: row.external_id,
    version: row.version,
    operation: row.operation,
    type: row.tx_type,
    amount_cents: row.amount_cents,
    currency: 'BRL',
    effective_date: row.effective_date,
    description: row.description,
    source_status: row.source_status,
    occurred_at: row.occurred_at,
  }));

  return res.json({
    connection_id: conn.id,
    events,
    has_more: hasMore,
  });
});

/**
 * POST /api/v1/integrations/zenith/ack
 * Confirma eventos específicos da conexão autenticada após commit no destino.
 */
router.post('/ack', requireIntegrationScope('ack:finance'), async (req, res) => {
  const eventIds = req.body?.event_ids;
  if (!Array.isArray(eventIds) || eventIds.length === 0 || eventIds.length > 500) {
    return res.status(400).json({ error: 'event_ids must be a non-empty array of up to 500 UUIDs' });
  }

  const uniqueIds = [...new Set(eventIds)];
  if (!uniqueIds.every((id) => typeof id === 'string' && UUID_RE.test(id))) {
    return res.status(400).json({ error: 'All event_ids must be valid UUIDs' });
  }

  const conn = req.integrationConn;
  const nowIso = new Date().toISOString();

  const { data: updated, error } = await supabaseAdmin
    .from('financial_outbox')
    .update({ acked_at: nowIso })
    .eq('connection_id', conn.id)
    .in('event_id', uniqueIds)
    .is('acked_at', null)
    .select('event_id');

  if (error) {
    logger.error({ connectionId: conn.id, code: error.code }, 'outbox ack error');
    return res.status(503).json({ error: 'Unable to acknowledge events' });
  }

  const ackedIds = (updated || []).map((r) => r.event_id);
  if (ackedIds.length > 0) {
    await supabaseAdmin.from('integration_delivery').insert(
      ackedIds.map((eventId) => ({
        connection_id: conn.id,
        event_id: eventId,
        status: 'acked',
      }))
    );
  }

  return res.json({
    connection_id: conn.id,
    acked_count: ackedIds.length,
    acked_event_ids: ackedIds,
  });
});

/**
 * POST /api/v1/integrations/zenith/trigger
 * Aciona o worker local do VPS sob demanda (sem expor dados financeiros nem segredos).
 */
router.post('/trigger', async (_req, res) => {
  if (!process.env.ZENITH_SUPABASE_URL || !process.env.ZENITH_SUPABASE_SERVICE_ROLE_KEY) {
    return res.status(503).json({
      status: 'not_configured',
      error: 'Defina ZENITH_SUPABASE_URL e ZENITH_SUPABASE_SERVICE_ROLE_KEY no ambiente do backend OmniCore2.',
    });
  }

  await processZenithOutboxSync();
  return res.json({ ok: true, triggered: true });
});

module.exports = router;

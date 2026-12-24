const { supabase } = require('../lib/supabase');
const { createEvolutionClient, formatPhone } = require('../lib/evolutionApi');
const { logger } = require('../lib/logger');

/**
 * Fetches the user settings row from Supabase.
 * @param {string} userId
 * @returns {Promise<object>} settings row
 */
async function getUserSettings(userId) {
  const { data, error } = await supabase
    .from('settings')
    .select('*')
    .eq('user_id', userId)
    .single();

  if (error || !data) throw new Error(`Settings not found for user ${userId}`);
  return data;
}

/**
 * Replaces template variables with actual client data.
 * @param {string} template
 * @param {object} client
 * @param {object} settings
 * @returns {string}
 */
function buildMessage(template, client, settings) {
  if (!template) return '';

  const dueDate = client.due_date && /^\d{4}-\d{2}-\d{2}$/.test(client.due_date)
    ? client.due_date.split('-').reverse().join('-')
    : (client.due_date || '');

  const value = client.value
    ? `R$ ${Number(client.value).toFixed(2).replace('.', ',')}`
    : '';

  return template
    .replace(/\{nome\}/gi, client.name || '')
    .replace(/\{plano\}/gi, client.plan || '')
    .replace(/\{valor\}/gi, value)
    .replace(/\{vencimento\}/gi, dueDate)
    .replace(/\{servidor\}/gi, client.server || '')
    .replace(/\{chavePix\}/gi, settings.pix_key || '');
}

/**
 * Sends a WhatsApp text message via Evolution API.
 * @param {object} settings - User settings with evolution credentials
 * @param {string} phone - Destination phone number (raw)
 * @param {string} text - Message text
 * @returns {Promise<object>} Evolution API response
 */
async function sendMessage(settings, phone, text) {
  const client = createEvolutionClient(
    settings.evolution_api_url,
    settings.evolution_api_key
  );

  const formattedPhone = formatPhone(phone);
  const number = `${formattedPhone}@s.whatsapp.net`;

  const { data } = await client.post(
    `/message/sendText/${settings.evolution_instance}`,
    { number, text }
  );

  return data;
}

/**
 * Sends a WhatsApp media message (image/document) via Evolution API.
 * @param {object} settings - User settings with evolution credentials
 * @param {string} phone - Destination phone number (raw)
 * @param {string} mediaUrl - Image URL or base64
 * @param {string} caption - Optional text caption
 * @returns {Promise<object>} Evolution API response
 */
async function sendMediaMessage(settings, phone, mediaUrl, caption = '') {
  const client = createEvolutionClient(
    settings.evolution_api_url,
    settings.evolution_api_key
  );

  const formattedPhone = formatPhone(phone);
  const number = `${formattedPhone}@s.whatsapp.net`;

  let media = mediaUrl;
  let mimetype = 'image/jpeg';
  let fileName = 'aviso_imagem.jpg';

  const dataUrlMatch = /^data:([^;]+);base64,(.+)$/s.exec(mediaUrl);
  if (dataUrlMatch) {
    mimetype = dataUrlMatch[1];
    media = dataUrlMatch[2];
    const ext = mimetype.split('/')[1]?.split('+')[0] || 'jpg';
    fileName = `aviso_imagem.${ext === 'jpeg' ? 'jpg' : ext}`;
  }

  const { data } = await client.post(
    `/message/sendMedia/${settings.evolution_instance}`,
    {
      number,
      media,
      mediatype: 'image',
      mimetype,
      caption: caption || '',
      fileName,
    }
  );

  return data;
}

/**
 * Saves a reminder log entry to Supabase.
 * @param {object} params
 */
async function saveReminderLog({
  userId,
  clientId,
  clientName,
  phone,
  templateType,
  status,
  messageId,
  errorMessage,
}) {
  const { error } = await supabase.from('reminder_logs').insert({
    user_id: userId,
    client_id: clientId,
    client_name: clientName,
    phone,
    template_type: templateType,
    status,
    message_id: messageId || null,
    error_message: errorMessage || null,
    sent_at: new Date().toISOString(),
  });

  if (error) logger.error({ clientId, error: error.message }, 'reminder_logs: insert error');
}

/**
 * Checks if a reminder was already sent today for a given client + template.
 * @param {string} clientId
 * @param {string} templateType
 * @returns {Promise<boolean>}
 */
async function alreadySentToday(clientId, templateType) {
  const d = new Date();
  const tzDateString = d.toLocaleString('en-US', { timeZone: 'America/Sao_Paulo' });
  const tzDate = new Date(tzDateString);
  const today = tzDate.toISOString().split('T')[0];

  const { data, error } = await supabase
    .from('reminder_logs')
    .select('id')
    .eq('client_id', clientId)
    .eq('template_type', templateType)
    .eq('status', 'success')
    .gte('sent_at', `${today}T00:00:00.000Z`)
    .lte('sent_at', `${today}T23:59:59.999Z`)
    .limit(1);

  if (error) return false;
  return data && data.length > 0;
}

module.exports = {
  getUserSettings,
  buildMessage,
  sendMessage,
  sendMediaMessage,
  saveReminderLog,
  alreadySentToday,
};

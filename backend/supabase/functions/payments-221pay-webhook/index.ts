// Notification 221 Pay des tontines Calebasse (compte Calebasse, distinct de celui d'AFP).
// Appelée par 221 Pay, sans session : signature HMAC vérifiée, puis le paiement est relu
// chez 221 Pay (la notification seule ne fait jamais foi). Le montant exact est contrôlé
// par svc_payment_confirm. Un paiement fait avec une clé de test (rien n'est débité)
// n'est jamais comptabilisé. Idempotente : une notification déjà traitée ne change rien.
import { admin, check, recordSecurityEvent } from '../_shared/db.ts';
import { AppError, clientIp, serve } from '../_shared/http.ts';
import {
  calebasse221PayApiKey,
  calebasse221PayWebhookSecret,
  get221PayPayment,
  is221PayTestKey,
  verify221PayWebhook,
} from '../_shared/221pay.ts';

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const RAILS = new Set(['sn_wave', 'sn_orange']);

interface WebhookEvent {
  type?: unknown;
  object_type?: unknown;
  object_id?: unknown;
  livemode?: unknown;
}

serve(async (req) => {
  const rawBody = await req.text();
  const secret = calebasse221PayWebhookSecret();
  if (
    !secret ||
    !(await verify221PayWebhook(
      rawBody,
      req.headers.get('X-221-Timestamp'),
      req.headers.get('X-221-Signature'),
      secret,
    ))
  ) {
    await recordSecurityEvent({
      kind: 'access_denied',
      severity: 'critical',
      detail: 'Notification de paiement 221PAY refusée : signature invalide',
      ip: clientIp(req),
    });
    throw new AppError('Notification refusée.', 'forbidden');
  }

  let event: WebhookEvent;
  try {
    event = JSON.parse(rawBody) as WebhookEvent;
  } catch {
    throw new AppError('Notification invalide.');
  }
  if (event.type === 'test.ping') return { ok: true };
  if (
    typeof event.type !== 'string' ||
    !event.type.startsWith('payment.') ||
    event.object_type !== 'payment' ||
    typeof event.object_id !== 'string'
  ) {
    return { ok: true, ignored: true };
  }

  const apiKey = calebasse221PayApiKey();
  if (!apiKey) throw new AppError('Clé API 221PAY absente.', 'conflict');
  const payment = await get221PayPayment(apiKey, event.object_id);
  const paymentId = payment.merchantReference;

  const ignore = async (detail: string) => {
    await recordSecurityEvent({
      kind: 'access_denied',
      severity: 'warning',
      detail: `Notification 221PAY ignorée : ${detail}`,
      ip: clientIp(req),
    });
    return { ok: true, ignored: true };
  };

  if (!UUID.test(paymentId)) return ignore('référence de paiement invalide');
  if (payment.currency !== 'XOF' || !RAILS.has(payment.rail)) {
    return ignore(`devise ou moyen inattendu (${paymentId})`);
  }
  if (typeof event.livemode !== 'boolean' || event.livemode !== payment.liveMode) {
    return ignore(`mode incohérent (${paymentId})`);
  }

  // Clé de test ou paiement de test : rien n'a été débité, le tour reste dû.
  if (!payment.liveMode || is221PayTestKey(apiKey)) {
    if (payment.status === 'confirmed' || payment.status === 'failed' || payment.status === 'expired') {
      check(await admin().rpc('svc_payment_fail', { p_payment: paymentId }));
    }
    return { ok: true, test: true };
  }

  if (event.type === 'payment.succeeded') {
    if (payment.status !== 'confirmed') {
      if (payment.status === 'failed' || payment.status === 'expired') {
        return ignore(`statut incohérent (${paymentId})`);
      }
      return { ok: true, pending: true };
    }
    // Montant exact (montant + frais de service) contrôlé par la base ; écart : litige ouvert.
    const result = check(
      await admin().rpc('svc_payment_confirm', {
        p_payment: paymentId,
        p_charged: payment.amount,
        p_provider_ref: payment.id,
        p_phone: payment.customerPhone ?? null,
      }),
    ) as string;
    if (result === 'mismatch' || result === 'not_found' || result === 'closed') {
      await recordSecurityEvent({
        kind: 'access_denied',
        severity: 'warning',
        detail: `Notification 221PAY non appliquée (${result}) pour le paiement ${paymentId}`,
        ip: clientIp(req),
      });
    }
    return { ok: true, result };
  }

  if (
    (event.type === 'payment.failed' && payment.status === 'failed') ||
    (event.type === 'payment.expired' && payment.status === 'expired')
  ) {
    // N'échoue que si c'est bien le dernier essai lancé pour ce paiement (même jeton) :
    // l'abandon d'un ancien essai ne doit pas annuler un nouvel essai en cours.
    check(
      await admin()
        .from('payments')
        .update({ status: 'failed' })
        .eq('id', paymentId)
        .eq('status', 'pending')
        .eq('provider_token', payment.id),
    );
  }
  return { ok: true };
});

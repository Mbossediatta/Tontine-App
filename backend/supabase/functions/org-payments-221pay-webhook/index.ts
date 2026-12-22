import { admin, check, recordSecurityEvent } from '../_shared/db.ts';
import { AppError, clientIp, serve } from '../_shared/http.ts';
import {
  get221PayPayment,
  org221PayApiKey,
  org221PayWebhookSecret,
  verify221PayWebhook,
} from '../_shared/221pay.ts';

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

interface WebhookEvent {
  id?: unknown;
  type?: unknown;
  object_type?: unknown;
  object_id?: unknown;
  livemode?: unknown;
}

interface OrgPaymentIntent {
  shortName: string;
  amount: number;
  serviceFee: number;
  status: string;
}

serve(async (req) => {
  const rawBody = await req.text();
  const secret = org221PayWebhookSecret('AFP');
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
      detail: 'Webhook 221PAY AFP refusé : signature invalide',
      ip: clientIp(req),
    });
    throw new AppError('Webhook refusé.', 'forbidden');
  }

  let event: WebhookEvent;
  try {
    event = JSON.parse(rawBody) as WebhookEvent;
  } catch {
    throw new AppError('Webhook invalide.');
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

  const apiKey = org221PayApiKey('AFP');
  if (!apiKey) throw new AppError('Clé API 221PAY AFP absente.', 'conflict');
  const payment = await get221PayPayment(apiKey, event.object_id);
  const expectedLiveMode = !apiKey.startsWith('sk_221_pay_test_');
  if (
    typeof event.livemode !== 'boolean' ||
    event.livemode !== payment.liveMode ||
    payment.liveMode !== expectedLiveMode
  ) {
    await recordSecurityEvent({
      kind: 'access_denied',
      severity: 'warning',
      detail: 'Webhook 221PAY AFP ignoré : mode incohérent',
      ip: clientIp(req),
    });
    return { ok: true, ignored: true };
  }

  const intentId = payment.merchantReference;
  if (!UUID.test(intentId)) {
    await recordSecurityEvent({
      kind: 'access_denied',
      severity: 'warning',
      detail: 'Webhook 221PAY AFP ignoré : référence interne invalide',
      ip: clientIp(req),
    });
    return { ok: true, ignored: true };
  }

  const intent = check(
    await admin().rpc('svc_org_payment_org', { p_intent: intentId }),
  ) as OrgPaymentIntent | null;
  if (!intent || intent.shortName.trim().toUpperCase() !== 'AFP') {
    await recordSecurityEvent({
      kind: 'access_denied',
      severity: 'warning',
      detail: 'Webhook 221PAY AFP ignoré : demande AFP introuvable',
      ip: clientIp(req),
    });
    return { ok: true, ignored: true };
  }

  const method = check(
    await admin()
      .from('org_payment_intents')
      .select('method')
      .eq('id', intentId)
      .maybeSingle(),
  ) as { method: 'wave' | 'orange_money' } | null;
  if (!method) {
    await recordSecurityEvent({
      kind: 'access_denied',
      severity: 'warning',
      detail: `Webhook 221PAY AFP ignoré : moyen de paiement introuvable (${intentId})`,
      ip: clientIp(req),
    });
    return { ok: true, ignored: true };
  }
  const expectedRail = method.method === 'wave' ? 'sn_wave' : 'sn_orange';
  const expectedAmount = intent.amount + intent.serviceFee;
  if (
    payment.merchantReference !== intentId ||
    payment.currency !== 'XOF' ||
    payment.amount !== expectedAmount ||
    payment.rail !== expectedRail
  ) {
    await recordSecurityEvent({
      kind: 'access_denied',
      severity: 'warning',
      detail: `Webhook 221PAY AFP non appliqué : montant ou moyen incohérent (${intentId})`,
      ip: clientIp(req),
    });
    return { ok: true, ignored: true };
  }

  if (event.type === 'payment.succeeded') {
    if (payment.status !== 'confirmed') {
      if (payment.status === 'failed' || payment.status === 'expired') {
        await recordSecurityEvent({
          kind: 'access_denied',
          severity: 'warning',
          detail: `Webhook 221PAY AFP ignoré : statut incohérent (${intentId})`,
          ip: clientIp(req),
        });
        return { ok: true, ignored: true };
      }
      return { ok: true, pending: true };
    }
    const result = check(
      await admin().rpc('svc_org_payment_confirm', {
        p_intent: intentId,
        p_charged: payment.amount,
        p_provider_ref: payment.id,
        p_phone: payment.customerPhone ?? null,
      }),
    ) as string;
    if (
      result === 'mismatch' ||
      result === 'not_found' ||
      result === 'closed'
    ) {
      await recordSecurityEvent({
        kind: 'access_denied',
        severity: 'warning',
        detail: `Webhook 221PAY AFP non appliqué (${result}) : ${intentId}`,
        ip: clientIp(req),
      });
    }
    return { ok: true, result };
  }

  if (
    (event.type === 'payment.failed' && payment.status === 'failed') ||
    (event.type === 'payment.expired' && payment.status === 'expired')
  ) {
    check(await admin().rpc('svc_org_payment_fail', { p_intent: intentId }));
  }
  return { ok: true };
});

// Un militant paie en ligne une caisse de son organisation. AFP utilise 221 Pay ; les
// autres organisations conservent PayTech. Les secrets restent côté serveur.
import { requireEnv } from '../_shared/crypto.ts';
import { admin, caller, check, checkBusiness } from '../_shared/db.ts';
import { AppError, readJson, serve, stringField } from '../_shared/http.ts';
import { isLocal } from '../_shared/orange-sms.ts';
import { orgPayTechKeys, payTechEnv, requestPayment, TARGET_PAYMENT } from '../_shared/paytech.ts';
import { create221PayPayment, org221PayApiKey } from '../_shared/221pay.ts';

interface Prepared {
  intentId: string;
  amount: number;
  serviceFee: number;
  total: number;
  fundName: string;
  structureName: string;
  shortName: string;
  slug: string;
  mode: string;
}

serve(async (req) => {
  const profile = await caller(req);
  const body = await readJson(req);
  // Une caisse (fundId) ou une contribution libre au fonds commun (target = common, slug).
  const common = body.target === 'common';
  const method = stringField(body, 'method');
  if (method !== 'wave' && method !== 'orange_money') {
    throw new AppError('Choisissez Wave ou Orange Money.');
  }
  const amount = Number(body.amount);
  if (!Number.isInteger(amount) || amount <= 0) throw new AppError('Montant invalide.');

  const prepared = checkBusiness(
    common
      ? await admin().rpc('svc_org_contribution_prepare', {
          p_user: profile.id,
          p_slug: stringField(body, 'slug'),
          p_amount: amount,
          p_method: method,
        })
      : await admin().rpc('svc_org_payment_prepare', {
          p_user: profile.id,
          p_fund: stringField(body, 'fundId'),
          p_amount: amount,
          p_method: method,
        }),
  ) as Prepared;
  const intent = encodeURIComponent(prepared.intentId);

  if (prepared.shortName.trim().toUpperCase() === 'AFP') {
    const apiKey = org221PayApiKey(prepared.shortName);
    if (!apiKey) {
      if (isLocal()) {
        return {
          intentId: prepared.intentId,
          checkoutUrl: `/paiement/simulation?intent=${intent}`,
        };
      }
      throw new AppError(
        'Le paiement 221PAY n’est pas encore activé pour AFP. Contactez un administrateur.',
        'conflict',
      );
    }

    const appUrl = (
      Deno.env.get('ORG_APP_URL')?.trim() || requireEnv('APP_URL')
    ).replace(/\/$/, '');
    const webhookUrl =
      Deno.env.get('PAY221_WEBHOOK_URL_AFP')?.trim() ||
      `${requireEnv('SUPABASE_URL').replace(/\/$/, '')}/functions/v1/org-payments-221pay-webhook`;
    let webhook: URL;
    try {
      webhook = new URL(webhookUrl);
    } catch {
      throw new AppError(
        'L’adresse du webhook 221PAY doit être une URL HTTPS.',
        'conflict',
      );
    }
    if (webhook.protocol !== 'https:') {
      throw new AppError(
        'L’adresse du webhook 221PAY doit être une URL HTTPS.',
        'conflict',
      );
    }
    const payment = await create221PayPayment({
      apiKey,
      amount: prepared.total,
      method,
      reference: prepared.intentId,
      returnUrl: `${appUrl}/paiement/retour?intent=${intent}`,
      customerPhone: profile.phone,
    });
    check(
      await admin().rpc('svc_org_payment_set_token', {
        p_intent: prepared.intentId,
        p_token: payment.id,
        p_test: !payment.liveMode,
      }),
    );
    return {
      intentId: prepared.intentId,
      checkoutUrl: payment.checkoutUrl,
      customerAmount: payment.customerAmount,
    };
  }

  const keys = orgPayTechKeys(prepared.shortName);

  if (!keys && isLocal()) {
    return {
      intentId: prepared.intentId,
      checkoutUrl: `/paiement/simulation?intent=${intent}`,
    };
  }

  const appUrl = (Deno.env.get('ORG_APP_URL') ?? requireEnv('APP_URL')).replace(/\/$/, '');
  const ipnUrl = Deno.env.get('ORG_PAYTECH_IPN_URL') ??
    `${requireEnv('SUPABASE_URL').replace(/\/$/, '')}/functions/v1/org-payments-ipn`;
  const label = `${prepared.shortName} – ${prepared.fundName} (${prepared.structureName})`.slice(0, 120);
  // Mode test : PayTech ne débite que 100 à 150 FCFA, le paiement ne sera donc jamais
  // comptabilisé (voir svc_org_payment_confirm).
  const env = payTechEnv(prepared.mode);
  const { token, redirectUrl } = await requestPayment(
    {
      itemName: label,
      itemPrice: prepared.total,
      refCommand: prepared.intentId,
      commandName: label,
      env,
      ipnUrl,
      successUrl: `${appUrl}/paiement/retour?intent=${intent}`,
      cancelUrl: `${appUrl}/paiement/retour?intent=${intent}&annule=1`,
      customField: { intent_id: prepared.intentId },
      targetPayment: TARGET_PAYMENT[method],
    },
    keys,
  );
  check(
    await admin().rpc('svc_org_payment_set_token', {
      p_intent: prepared.intentId,
      p_token: token,
      p_test: env === 'test',
    }),
  );
  return { intentId: prepared.intentId, checkoutUrl: redirectUrl };
});

// Le membre lance le paiement d'un tour : la ligne « pending » est préparée par la base
// (montant, frais de service en plus), puis 221 Pay (compte Calebasse, PAY221_API_KEY)
// renvoie l'adresse de sa page de paiement. Wave et Orange Money seulement : 221 Pay ne
// propose pas Free Money. Sans clé 221 Pay : PayTech s'il est configuré, sinon (en local
// seulement) page de paiement simulée de l'appli.
import { requireEnv } from '../_shared/crypto.ts';
import { admin, caller, check, checkBusiness } from '../_shared/db.ts';
import { AppError, readJson, serve, stringField, TOO_MANY } from '../_shared/http.ts';
import { payTechEnv, requestPayment, simulationAllowed, TARGET_PAYMENT } from '../_shared/paytech.ts';
import { calebasse221PayApiKey, create221PayPayment } from '../_shared/221pay.ts';

const ONLINE_METHODS = ['wave', 'orange_money'] as const;
type OnlineMethod = (typeof ONLINE_METHODS)[number];

interface Prepared {
  paymentId: string;
  amount: number;
  serviceFee: number;
  total: number;
  groupName: string;
  roundNumber: number;
  mode: string;
}

serve(async (req) => {
  const profile = await caller(req);
  const body = await readJson(req);
  // Une cotisation (roundId) ou le remboursement d'une dette (debtId).
  const debtId = typeof body.debtId === 'string' ? body.debtId : null;
  const roundId = debtId ? null : stringField(body, 'roundId');
  const method = stringField(body, 'method') as OnlineMethod;
  if (!ONLINE_METHODS.includes(method)) throw new AppError('Choisissez Wave ou Orange Money.');
  // Anti-abus : au plus 10 essais de paiement en ligne par personne et par heure.
  const { count: recent } = await admin()
    .from('payments')
    .select('id', { count: 'exact', head: true })
    .eq('user_id', profile.id)
    .neq('method', 'cash')
    .gte('created_at', new Date(Date.now() - 3_600_000).toISOString());
  if ((recent ?? 0) >= 10) throw TOO_MANY('Trop de tentatives de paiement. Réessayez dans une heure.');

  // Versement de quelques jours (ou périodes) du tour ; absent : tout le reste du tour.
  const periods = body.periods === undefined || body.periods === null ? null : Number(body.periods);
  if (periods !== null && (!Number.isInteger(periods) || periods < 1)) {
    throw new AppError('Nombre de jours invalide.');
  }

  const prepared = checkBusiness(
    debtId
      ? await admin().rpc('svc_debt_payment_prepare', {
          p_user: profile.id,
          p_debt: debtId,
          p_method: method,
        })
      : await admin().rpc('svc_payment_prepare', {
          p_user: profile.id,
          p_round: roundId,
          p_method: method,
          p_periods: periods,
        }),
  ) as Prepared;
  const payment = encodeURIComponent(prepared.paymentId);

  const apiKey = calebasse221PayApiKey();
  if (apiKey) {
    const appUrl = requireEnv('APP_URL').replace(/\/$/, '');
    const created = await create221PayPayment({
      apiKey,
      amount: prepared.total,
      method,
      reference: prepared.paymentId,
      // Un nouvel essai réutilise la même ligne de paiement : clé propre à chaque essai.
      idempotencyKey: `${prepared.paymentId}:${crypto.randomUUID()}`,
      // Une seule adresse de retour : l'écran affiche le statut réel du paiement.
      returnUrl: `${appUrl}/paiement/succes?payment=${payment}`,
      customerPhone: profile.phone,
    });
    check(
      await admin().rpc('svc_payment_set_token', {
        p_payment: prepared.paymentId,
        p_token: created.id,
      }),
    );
    return {
      paymentId: prepared.paymentId,
      checkoutUrl: created.checkoutUrl,
      customerAmount: created.customerAmount,
    };
  }

  if (await simulationAllowed()) {
    return { paymentId: prepared.paymentId, checkoutUrl: `/paiement/simulation?payment=${payment}` };
  }

  const appUrl = requireEnv('APP_URL').replace(/\/$/, '');
  // Adresse publique de payments-ipn (PayTech doit pouvoir l'appeler en HTTPS).
  const ipnUrl = Deno.env.get('PAYTECH_IPN_URL') ??
    `${requireEnv('SUPABASE_URL').replace(/\/$/, '')}/functions/v1/payments-ipn`;
  const label = `${debtId ? 'Remboursement' : 'Cotisation'} ${prepared.groupName} – tour ${prepared.roundNumber}`;
  const { token, redirectUrl } = await requestPayment({
    itemName: label,
    itemPrice: prepared.total,
    refCommand: prepared.paymentId,
    commandName: label,
    env: payTechEnv(prepared.mode),
    ipnUrl,
    successUrl: `${appUrl}/paiement/succes?payment=${payment}`,
    cancelUrl: `${appUrl}/paiement/echec?payment=${payment}`,
    customField: { payment_id: prepared.paymentId },
    targetPayment: TARGET_PAYMENT[method],
  });
  check(await admin().rpc('svc_payment_set_token', { p_payment: prepared.paymentId, p_token: token }));
  return { paymentId: prepared.paymentId, checkoutUrl: redirectUrl };
});

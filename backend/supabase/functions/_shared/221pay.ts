import { AppError } from './http.ts';
import { hmacHex, safeEqual } from './crypto.ts';

const API = 'https://apps.orvlabs.com/v1';

export type OrgOnlineMethod = 'wave' | 'orange_money';

export function org221PayApiKey(shortName: string): string | null {
  if (shortName.trim().toUpperCase() !== 'AFP') return null;
  return Deno.env.get('PAY221_API_KEY_AFP')?.trim() || null;
}

export function org221PayWebhookSecret(shortName: string): string | null {
  if (shortName.trim().toUpperCase() !== 'AFP') return null;
  return Deno.env.get('PAY221_WEBHOOK_SECRET_AFP')?.trim() || null;
}

/** Compte 221 Pay des tontines Calebasse : un projet 221 Pay distinct de celui d'AFP. */
export function calebasse221PayApiKey(): string | null {
  return Deno.env.get('PAY221_API_KEY')?.trim() || null;
}

export function calebasse221PayWebhookSecret(): string | null {
  return Deno.env.get('PAY221_WEBHOOK_SECRET')?.trim() || null;
}

/** Une clé sk_221_pay_test_… ne débite rien : ses paiements ne sont jamais comptabilisés. */
export function is221PayTestKey(apiKey: string): boolean {
  return apiKey.startsWith('sk_221_pay_test_');
}

export interface PaymentRequest {
  apiKey: string;
  /** Par défaut : la référence. À changer quand une même référence est payée à nouveau. */
  idempotencyKey?: string;
  amount: number;
  method: OrgOnlineMethod;
  reference: string;
  returnUrl: string;
  customerPhone: string | null;
}

export interface ProviderPayment {
  id: string;
  status: string;
  amount: number;
  currency: string;
  rail: string;
  merchantReference: string;
  checkoutUrl?: string;
  customerAmount?: number;
  liveMode: boolean;
  customerPhone?: string;
}

function parseAmount(value: unknown): number | null {
  if (typeof value !== 'string' || !/^[0-9]+$/.test(value)) return null;
  const amount = Number(value);
  return Number.isSafeInteger(amount) ? amount : null;
}

function objectValue(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === 'object' && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : null;
}

function validateReturnUrl(value: string): string {
  try {
    const url = new URL(value);
    if (url.protocol === 'https:') return url.toString().replace(/\/$/, '');
  } catch {
    // Report the same configuration error for malformed and non-HTTPS URLs.
  }
  throw new AppError(
    'L’adresse de retour du paiement doit être une URL HTTPS.',
    'conflict',
  );
}

export function expectedRail(method: OrgOnlineMethod): string {
  return method === 'wave' ? 'sn_wave' : 'sn_orange';
}

function normalizePhone(phone: string | null): string | undefined {
  if (!phone) return undefined;
  const normalized = phone.replace(/\s+/g, '');
  if (!/^(?:\+221)?7[0-9]{8}$/.test(normalized)) {
    throw new AppError('Le numéro de téléphone du compte est invalide : il faut un numéro sénégalais (7X XXX XX XX).');
  }
  return normalized.startsWith('+221') ? normalized : `+221${normalized}`;
}

async function providerRequest(
  apiKey: string,
  path: string,
  init?: RequestInit,
): Promise<Record<string, unknown>> {
  const headers = new Headers(init?.headers);
  headers.set('Authorization', `Bearer ${apiKey}`);
  headers.set('Accept', 'application/json');
  const response = await fetch(`${API}${path}`, {
    ...init,
    headers,
  });
  const body = objectValue(await response.json().catch(() => null));
  if (!response.ok || !body) {
    const error = objectValue(body?.error);
    console.error('221 Pay API refusée', response.status, error?.code ?? '');
    throw new AppError(
      'Le service de paiement 221PAY est indisponible. Réessayez dans quelques minutes.',
      'conflict',
    );
  }
  return body;
}

function providerPayment(
  body: Record<string, unknown>,
): ProviderPayment | null {
  const id = typeof body.id === 'string' ? body.id : '';
  const status = typeof body.status === 'string' ? body.status : '';
  const amount = parseAmount(body.amount);
  const currency = typeof body.currency === 'string' ? body.currency : '';
  const rail = typeof body.rail === 'string' ? body.rail : '';
  const merchantReference =
    typeof body.merchant_reference === 'string' ? body.merchant_reference : '';
  if (
    !id ||
    !status ||
    amount === null ||
    currency !== 'XOF' ||
    !rail ||
    !merchantReference ||
    typeof body.livemode !== 'boolean'
  ) {
    return null;
  }
  const customer = objectValue(body.customer);
  const customerPhone =
    typeof customer?.phone === 'string' ? customer.phone : undefined;
  return {
    id,
    status,
    amount,
    currency,
    rail,
    merchantReference,
    checkoutUrl:
      typeof body.checkout_url === 'string' ? body.checkout_url : undefined,
    customerAmount: parseAmount(body.customer_amount) ?? undefined,
    liveMode: body.livemode,
    customerPhone,
  };
}

export async function create221PayPayment(
  request: PaymentRequest,
): Promise<ProviderPayment & { checkoutUrl: string; customerAmount: number }> {
  const rail = expectedRail(request.method);
  const testKey = is221PayTestKey(request.apiKey);
  const customerPhone = testKey
    ? undefined
    : normalizePhone(request.customerPhone);
  if (!testKey && !customerPhone) {
    throw new AppError(
      'Un numéro de téléphone est requis pour un paiement 221PAY réel.',
    );
  }

  const body = await providerRequest(request.apiKey, '/payments', {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      'Idempotency-Key': request.idempotencyKey ?? request.reference,
    },
    body: JSON.stringify({
      amount: String(request.amount),
      currency: 'XOF',
      rail,
      merchant_reference: request.reference,
      return_url: validateReturnUrl(request.returnUrl),
      ...(customerPhone ? { customer_phone: customerPhone } : {}),
      fee_payer: 'customer',
    }),
  });
  const payment = providerPayment(body);
  const expectedLiveMode = !testKey;
  if (
    !payment ||
    payment.status !== 'pending' ||
    payment.amount !== request.amount ||
    payment.rail !== rail ||
    payment.merchantReference !== request.reference ||
    payment.liveMode !== expectedLiveMode ||
    payment.customerAmount === undefined ||
    payment.customerAmount < payment.amount
  ) {
    console.error('Réponse de création 221 Pay invalide');
    throw new AppError(
      '221PAY a renvoyé une réponse de paiement invalide. Réessayez ou contactez le support.',
      'conflict',
    );
  }
  let checkoutUrl: URL;
  try {
    checkoutUrl = new URL(payment.checkoutUrl ?? '');
  } catch {
    throw new AppError(
      '221PAY n’a pas fourni de lien de paiement valide.',
      'conflict',
    );
  }
  if (checkoutUrl.protocol !== 'https:') {
    throw new AppError(
      '221PAY n’a pas fourni de lien de paiement sécurisé.',
      'conflict',
    );
  }
  return {
    ...payment,
    checkoutUrl: checkoutUrl.toString(),
    customerAmount: payment.customerAmount,
  };
}

export async function get221PayPayment(
  apiKey: string,
  paymentId: string,
): Promise<ProviderPayment> {
  const body = await providerRequest(
    apiKey,
    `/payments/${encodeURIComponent(paymentId)}`,
  );
  const payment = providerPayment(body);
  if (!payment || payment.id !== paymentId) {
    console.error('Réponse de lecture 221 Pay invalide');
    throw new AppError(
      'Impossible de vérifier le paiement 221PAY.',
      'conflict',
    );
  }
  return payment;
}

export async function verify221PayWebhook(
  rawBody: string,
  timestamp: string | null,
  signature: string | null,
  secret: string,
  now: number = Date.now(),
): Promise<boolean> {
  if (!timestamp || !/^[0-9]+$/.test(timestamp) || !signature) return false;
  if (Math.abs(now / 1000 - Number(timestamp)) > 300) return false;
  const expected = `v1=${await hmacHex(secret, `${timestamp}.${rawBody}`)}`;
  return safeEqual(expected, signature);
}

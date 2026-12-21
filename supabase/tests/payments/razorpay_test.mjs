// Unit tests for supabase/functions/_shared/razorpay.ts (the payment checks
// the Edge Functions use). Run from the project folder:
//   node supabase/tests/payments/razorpay_test.mjs
// Needs Node 23.6+ (runs TypeScript files directly).
import { createHmac } from 'node:crypto';
import {
  modeFromKeyId, parseTipRupees, verifyCheckoutSignature, verifyWebhookSignature,
  classifyPayment, timingSafeEqualHex, basicAuthHeader,
} from '../../functions/_shared/razorpay.ts';

let pass = 0, fail = 0;
const ok = (name, cond) => { cond ? pass++ : fail++; console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}`); };

// Signatures computed independently with Node's own HMAC, as Razorpay does.
const secret = 'test_key_secret_123';
const sig = createHmac('sha256', secret).update('order_ABC|pay_XYZ').digest('hex');

ok('Test keys are recognised as Test Mode', modeFromKeyId('rzp_test_abc') === 'test');
ok('Live keys are recognised as Live Mode (and refused by the functions)', modeFromKeyId('rzp_live_abc') === 'live');
ok('Unknown keys are not accepted', modeFromKeyId('abc') === null && modeFromKeyId('') === null);

ok('Valid checkout signature is accepted', await verifyCheckoutSignature('order_ABC', 'pay_XYZ', sig, secret));
ok('Upper-case hex signature is accepted', await verifyCheckoutSignature('order_ABC', 'pay_XYZ', sig.toUpperCase(), secret));
ok('Signature for another payment is refused', !(await verifyCheckoutSignature('order_ABC', 'pay_OTHER', sig, secret)));
ok('Signature for another order is refused', !(await verifyCheckoutSignature('order_OTHER', 'pay_XYZ', sig, secret)));
ok('Signature made with another secret is refused',
   !(await verifyCheckoutSignature('order_ABC', 'pay_XYZ', createHmac('sha256', 'wrong').update('order_ABC|pay_XYZ').digest('hex'), secret)));
ok('Missing signature is refused', !(await verifyCheckoutSignature('order_ABC', 'pay_XYZ', '', secret)));
ok('A forged "success" from the app without a signature is refused', !(await verifyCheckoutSignature('order_ABC', 'pay_XYZ', 'success', secret)));

const body = JSON.stringify({ event: 'payment.captured', payload: { payment: { entity: { id: 'pay_1', amount: 2000 } } } });
const whSecret = 'webhook_secret_456';
const whSig = createHmac('sha256', whSecret).update(body).digest('hex');
ok('Valid webhook signature is accepted', await verifyWebhookSignature(body, whSig, whSecret));
ok('A modified webhook body is refused', !(await verifyWebhookSignature(body.replace('2000', '200000'), whSig, whSecret)));
ok('A webhook without signature is refused', !(await verifyWebhookSignature(body, null, whSecret)));

ok('Tip amounts: ₹10/20/30/50 and custom whole rupees up to ₹500 are accepted',
   [10, 20, 30, 50, 1, 500, '75'].every((v) => parseTipRupees(v) !== null));
ok('Tip amounts: 0, negative, above ₹500, decimals and text are refused',
   [0, -5, 501, 10.5, 'abc', '', null, undefined, NaN, Infinity].every((v) => parseTipRupees(v) === null));

const expected = { orderId: 'order_ABC', amountPaise: 2000 };
ok('Captured payment with matching order and amount is paid',
   classifyPayment({ id: 'p', order_id: 'order_ABC', amount: 2000, currency: 'INR', status: 'captured' }, expected).outcome === 'paid');
ok('Authorised payment is not yet paid',
   classifyPayment({ id: 'p', order_id: 'order_ABC', amount: 2000, status: 'authorized' }, expected).outcome === 'authorized');
ok('Failed payment is failed',
   classifyPayment({ id: 'p', order_id: 'order_ABC', amount: 2000, status: 'failed', error_description: 'declined' }, expected).outcome === 'failed');
ok('Created (unfinished) payment is pending',
   classifyPayment({ id: 'p', order_id: 'order_ABC', amount: 2000, status: 'created' }, expected).outcome === 'pending');
ok('A captured payment for a different amount is a mismatch, never paid',
   classifyPayment({ id: 'p', order_id: 'order_ABC', amount: 100, status: 'captured' }, expected).outcome === 'mismatch');
ok('A captured payment for another order is a mismatch, never paid',
   classifyPayment({ id: 'p', order_id: 'order_OTHER', amount: 2000, status: 'captured' }, expected).outcome === 'mismatch');
ok('Another currency is a mismatch',
   classifyPayment({ id: 'p', order_id: 'order_ABC', amount: 2000, currency: 'USD', status: 'captured' }, expected).outcome === 'mismatch');

ok('Constant-time compare handles unequal lengths', !timingSafeEqualHex('abc', 'abcd') && timingSafeEqualHex('abc', 'abc'));
ok('Basic auth header encodes key id and secret', basicAuthHeader('id', 'sec') === 'Basic ' + Buffer.from('id:sec').toString('base64'));

console.log(`\n${pass} passed, ${fail} failed`);
process.exitCode = fail ? 1 : 0;

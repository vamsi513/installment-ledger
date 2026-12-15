#!/usr/bin/env bash
# Start the production Compose topology, make one API payment, and prove its
# outbox event is applied once before and after restarting the publisher.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROJECT_NAME="installment-ledger-e2e-$(python3 -c 'import uuid; print(uuid.uuid4())')"
BASE_URL="http://127.0.0.1:8000"
COMPOSE=(docker compose --project-name "${PROJECT_NAME}" --file "${REPO_ROOT}/docker-compose.yml")

for command in docker curl python3; do
  if ! command -v "${command}" >/dev/null 2>&1; then
    echo "required command not found: ${command}" >&2
    exit 1
  fi
done
if ! docker compose version >/dev/null 2>&1; then
  echo "Docker Compose is not available" >&2
  exit 1
fi

cleanup() {
  status=$?
  trap - EXIT
  if (( status != 0 )); then
    echo "e2e check failed; Compose logs follow" >&2
    "${COMPOSE[@]}" ps >&2 || true
    "${COMPOSE[@]}" logs --no-color >&2 || true
  fi
  "${COMPOSE[@]}" down --volumes --remove-orphans >/dev/null 2>&1 || true
  exit "${status}"
}
trap cleanup EXIT

sql_scalar() {
  "${COMPOSE[@]}" exec -T postgres \
    psql -X -U ledger -d ledger -v ON_ERROR_STOP=1 -Atqc "$1"
}

wait_for_scalar() {
  local expected="$1"
  local query="$2"
  local description="$3"
  local actual=""
  for _ in $(seq 1 60); do
    actual="$(sql_scalar "${query}" 2>/dev/null || true)"
    if [[ "${actual}" == "${expected}" ]]; then
      return 0
    fi
    sleep 1
  done
  echo "timed out waiting for ${description}: expected '${expected}', got '${actual}'" >&2
  return 1
}

assert_scalar() {
  local expected="$1"
  local query="$2"
  local description="$3"
  local actual
  actual="$(sql_scalar "${query}")"
  if [[ "${actual}" != "${expected}" ]]; then
    echo "${description}: expected '${expected}', got '${actual}'" >&2
    return 1
  fi
}

echo "starting isolated Compose project ${PROJECT_NAME}"
"${COMPOSE[@]}" up --detach --build --wait

echo "creating a loan and payment through ${BASE_URL}"
loan_key="e2e-loan-$(python3 -c 'import uuid; print(uuid.uuid4())')"
loan_json="$(curl -fsS -X POST "${BASE_URL}/loans" \
  -H 'Content-Type: application/json' \
  -H "Idempotency-Key: ${loan_key}" \
  -d '{"principal_cents":120000,"apr_bps":0,"installment_count":4,"cadence":"monthly","start_date":"2030-01-15"}')"
loan_id="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' <<<"${loan_json}")"

payment_key="e2e-payment-$(python3 -c 'import uuid; print(uuid.uuid4())')"
payment_json="$(curl -fsS -X POST "${BASE_URL}/loans/${loan_id}/payments" \
  -H 'Content-Type: application/json' \
  -H "Idempotency-Key: ${payment_key}" \
  -d '{"amount_cents":20000}')"
transaction_id="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["transaction_id"])' \
  <<<"${payment_json}")"

event_query="SELECT event_id::text FROM outbox_events WHERE transaction_id = '${transaction_id}'::uuid"
wait_for_scalar "1" \
  "SELECT count(*) FROM outbox_events WHERE transaction_id = '${transaction_id}'::uuid" \
  "the payment outbox row"
event_id="$(sql_scalar "${event_query}")"

wait_for_scalar "1" \
  "SELECT count(*) FROM processed_events WHERE consumer = 'account-totals' AND event_id = '${event_id}'::uuid" \
  "consumer marker for payment event ${event_id}"
wait_for_scalar "1|true" \
  "SELECT attempts::text || '|' || (published_at IS NOT NULL)::text FROM outbox_events WHERE event_id = '${event_id}'::uuid" \
  "the payment event to be published exactly once"

payment_totals="SELECT debit_cents FROM account_totals WHERE account = 'cash'
  UNION ALL SELECT credit_cents FROM account_totals WHERE account = 'loan_receivable'"
assert_scalar $'20000\n20000' "${payment_totals}" "payment debit and credit"

echo "restarting publisher after event ${event_id} was processed"
"${COMPOSE[@]}" restart publisher
# A second disbursement proves both workers are processing new traffic.
# It changes neither cash debits nor loan receivable credits.
curl -fsS --max-time 15 -X POST "${BASE_URL}/loans" \
  -H 'Content-Type: application/json' -H "Idempotency-Key: probe-${loan_key}" \
  -d '{"principal_cents":10000,"apr_bps":0,"installment_count":4,"cadence":"monthly","start_date":"2030-01-15"}' >/dev/null
wait_for_scalar "130000" \
  "SELECT debit_cents FROM account_totals WHERE account = 'loan_receivable'" \
  "post-restart disbursement"

assert_scalar "1" \
  "SELECT count(*) FROM processed_events WHERE consumer = 'account-totals' AND event_id = '${event_id}'::uuid" \
  "consumer marker count changed after publisher restart"
assert_scalar "1|true" \
  "SELECT attempts::text || '|' || (published_at IS NOT NULL)::text FROM outbox_events WHERE event_id = '${event_id}'::uuid" \
  "publisher sent the event again after restart"
assert_scalar $'20000\n20000' "${payment_totals}" "payment totals after restart"
consumer_logs="$("${COMPOSE[@]}" logs --no-color consumer)"
if [[ "${consumer_logs}" == *"event ${event_id} already handled"* ]]; then
  echo "consumer received a duplicate for ${event_id}" >&2
  exit 1
fi

echo "PASS: payment event ${event_id} was published and applied exactly once across the publisher restart"

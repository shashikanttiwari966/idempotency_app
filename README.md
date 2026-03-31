# Rails 6.1.7 — Idempotent Background-Processing Service

A production-quality Rails 6.1.7 API service that accepts requests via REST, processes them asynchronously with Sidekiq, and **guarantees exactly-once processing** even in the face of duplicates, retries, crashes, and race conditions.

---

## Table of Contents

1. [Quick Start](#quick-start)
2. [Architecture](#architecture)
3. [API Reference](#api-reference)
4. [Design Decisions](#design-decisions)
5. [Edge Cases & How They Are Handled](#edge-cases--how-they-are-handled)
6. [Database Design](#database-design)
7. [Testing](#testing)

---

## Quick Start

### Prerequisites

- Ruby 3.1.4
- PostgreSQL 12+
- Redis 4+

### Setup

```bash
bundle install
cp .env.example .env          # set DATABASE_URL, REDIS_URL

rails db:create db:migrate

# Terminal 1 – Rails API server
rails s

# Terminal 2 – Sidekiq worker
bundle exec sidekiq

# Terminal 3 – optional: Sidekiq Web UI
# Add mount Sidekiq::Web => '/sidekiq' to routes.rb
```

### Quick smoke-test

```bash
KEY=$(uuidgen)

# Submit a payment request
curl -s -X POST http://localhost:3000/api/v1/requests \
  -H "Content-Type: application/json" \
  -H "Idempotency-Key: $KEY" \
  -d '{"request":{"request_type":"payment","payload":{"amount":99.99,"currency":"USD"}}}' | jq

# Replay the exact same request – notice no new job is enqueued
curl -s -X POST http://localhost:3000/api/v1/requests \
  -H "Content-Type: application/json" \
  -H "Idempotency-Key: $KEY" \
  -d '{"request":{"request_type":"payment","payload":{"amount":99.99,"currency":"USD"}}}' | jq

# Poll for status
ID=<id from first response>
curl -s http://localhost:3000/api/v1/requests/$ID | jq

# Cancel (only works while pending/processing)
curl -s -X DELETE http://localhost:3000/api/v1/requests/$ID/cancel | jq
```

### Postman collection path
```
idempotency_app/postman_collection.json
```

---

## Architecture

```
Client
  │
  │  POST /api/v1/requests  (Idempotency-Key header required)
  ▼
RequestsController
  │  1. Check for existing row by idempotency_key  → return early if found
  │  2. INSERT request row (unique index on idempotency_key)
  │  3. Enqueue ProcessRequestJob
  ▼
ProcessRequestJob  (Sidekiq worker)
  │  1. Acquire atomic DB lock  (UPDATE … WHERE status IN ('pending','failed'))
  │  2. Check cancellation
  │  3. Call RequestProcessorService
  │  4. Mark completed / failed
  │  5. Re-enqueue with exponential back-off if transient failure
  ▼
RequestProcessorService
     Dispatches to typed handler: payment | notification | report
```

### Components

| File | Role |
|---|---|
| `app/models/request.rb` | Core entity; status machine; atomic lock helpers |
| `app/controllers/api/v1/requests_controller.rb` | HTTP layer; idempotency check; duplicate guard |
| `app/jobs/process_request_job.rb` | Lock acquisition; dispatch; retry logic |
| `app/services/request_processor_service.rb` | Business logic per request_type |
| `app/jobs/stale_lock_cleanup_job.rb` | Periodic job to release locks from crashed workers |

---

## API Reference

### `POST /api/v1/requests`

**Headers**

| Header | Required | Description |
|---|---|---|
| `Content-Type` | ✅ | `application/json` |
| `Idempotency-Key` | ✅ | Client-generated UUID. Safe to retry with same key. |

**Body**

```json
{
  "request": {
    "request_type": "payment",
    "payload": { "amount": 99.99, "currency": "USD" },
    "max_attempts": 3
  }
}
```

`request_type` values: `payment` | `notification` | `report`

**Responses**

| Status | Meaning |
|---|---|
| `202 Accepted` | Created and enqueued |
| `202 Accepted` | Duplicate key – returns current state of the original request |
| `400 Bad Request` | Missing `Idempotency-Key` header or invalid params |
| `409 Conflict` | Race condition – two concurrent POSTs with the same key; the second one lost |

---

### `GET /api/v1/requests/:id`

Returns current state of a request.

**Responses:** `200 OK` | `404 Not Found`

---

### `DELETE /api/v1/requests/:id/cancel`

Attempts to cancel. Succeeds only if the request has not yet reached a terminal state (`completed` or `cancelled`).

**Responses:** `200 OK` | `422 Unprocessable Entity` | `404 Not Found`

---

### `GET /health`

Returns `{"status":"ok"}`. Used by load balancers and Kubernetes probes.

---

## Design Decisions

### Idempotency via `Idempotency-Key` header

The client generates a UUID before sending the request and includes it as `Idempotency-Key`. The server stores it with a `UNIQUE` database constraint. This means:

- A retry with the same key returns the current state of the original request immediately.
- A concurrent duplicate (race condition) loses at the DB level (`RecordNotUnique`) and gets a `409 Conflict`.
- No amount of retries can cause double-processing.

This is the same pattern used by Stripe and other payment APIs.

### Atomic lock via a single `UPDATE … WHERE`

The job does NOT use `SELECT … FOR UPDATE` (pessimistic lock). Instead it does:

```sql
UPDATE requests
SET    status = 'processing', locked_at = NOW(), locked_by = 'worker-id', attempt_count = attempt_count + 1
WHERE  id = $1
AND    status IN ('pending', 'failed')
AND    attempt_count < max_attempts
```

PostgreSQL guarantees atomicity for a single `UPDATE`. `rows_affected == 1` means *this* worker won the race; `rows_affected == 0` means another worker got there first. This approach:

- Avoids explicit advisory locks.
- Scales well (no `NOWAIT` lock contention).
- Increments `attempt_count` in the same atomic step.

### Retry strategy

Sidekiq's built-in retry is **disabled** (`sidekiq_options retry: false`). Instead the job itself decides to re-enqueue after failure with **exponential back-off + jitter**:

```
attempt 1 → wait ~5s
attempt 2 → wait ~15s
attempt 3 → wait ~35s  (then give up)
```

This prevents retry storms and means the job queue stays predictable.

### `NonRetriableError` for permanent failures

`RequestProcessorService` raises `NonRetriableError` for errors where retrying is pointless (unknown `request_type`, missing required payload fields). The job catches this class separately and marks the request `failed` without re-enqueuing.

### Stale lock detection

If a worker crashes mid-processing, its lock is never released. `StaleLockCleanupJob` runs every 5 minutes and resets any `processing` row whose `locked_at` is older than 10 minutes, then re-queues it.

### Cancellation safety

`cancel!` is guarded by a check against terminal states before any DB write. Even if a job is mid-flight when cancel is called, the job re-reads the record after acquiring the lock and aborts if it finds `cancelled`.

---

## Edge Cases & How They Are Handled

| Scenario | Handling |
|---|---|
| **Duplicate request (same key)** | Controller detects existing row and returns its current state. No job enqueued. |
| **Concurrent duplicates (race)** | The unique DB index rejects the second `INSERT`. Controller catches `RecordNotUnique` → `409 Conflict`. |
| **Transient downstream failure** | Job catches `StandardError`, marks `failed`, re-enqueues with back-off. |
| **Permanent downstream failure** | Processor raises `NonRetriableError` → job marks `failed`, no re-enqueue. |
| **Worker crash mid-processing** | Stale lock detected by `StaleLockCleanupJob`; row reset to `failed` and re-queued. |
| **User cancels while job is queued** | Job reads `cancelled?` after acquiring lock and returns without processing. |
| **Concurrent job attempts (two workers)** | Atomic `UPDATE … WHERE status IN ('pending','failed')` ensures only one wins. |
| **Retry creates a duplicate job** | Sidekiq retry is disabled. Only the job itself re-enqueues once, after failure. |
| **Attempts exhausted** | `retriable?` returns `false`; job logs the failure and stops. No infinite loops. |
| **Slow processing** | Lock timeout (`locked_at` threshold) handled by cleanup job. Long-running jobs should extend the lock periodically (future enhancement). |
| **Data corruption in payload** | Handler raises `NonRetriableError` at the validation step; request is permanently failed. |

---

## Database Design

```
requests
─────────────────────────────────────────────────────
id               uuid         PK  (not integer – avoids enumeration)
idempotency_key  varchar(255) NOT NULL  UNIQUE  ← core idempotency guarantee
status           varchar      NOT NULL  DEFAULT 'pending'
request_type     varchar      NOT NULL
payload          jsonb        NOT NULL  DEFAULT '{}'
result           jsonb        DEFAULT '{}'
error_message    text
attempt_count    integer      NOT NULL  DEFAULT 0
max_attempts     integer      NOT NULL  DEFAULT 3
locked_at        timestamp    (NULL when not held)
locked_by        varchar      (worker identifier)
completed_at     timestamp
cancelled_at     timestamp
created_at       timestamp
updated_at       timestamp

INDEXES
  requests_idempotency_key_idx  UNIQUE  (idempotency_key)
  requests_status_idx                   (status)
  requests_created_at_idx               (created_at)
  requests_locked_at_idx                (locked_at)  ← stale lock query
```

**Why `jsonb` for payload/result?**  
Flexible schema without migrations for new request types. Indexed for future query needs.

**Why UUID primary key?**  
Prevents sequential ID enumeration. Safe to expose in API responses.

---

## Testing

```bash
bundle exec rspec

# Individual suites
bundle exec rspec spec/requests/
bundle exec rspec spec/jobs/
bundle exec rspec spec/models/
bundle exec rspec spec/services/
```

A Postman collection is available at `docs/postman_collection.json`. Import it into Postman and set the `base_url` variable to `http://localhost:3000`.

---

## Environment Variables

| Variable | Default | Description |
|---|---|---|
| `DATABASE_URL` | — | PostgreSQL connection string |
| `REDIS_URL` | `redis://localhost:6379/0` | Redis for Sidekiq |
| `RAILS_ENV` | `development` | |
| `RAILS_LOG_LEVEL` | `debug` | |
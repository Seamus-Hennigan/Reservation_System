<?php
// Data access for the web client.
//
// The web app never decides a reservation (Milestone_1/01_architecture.md):
//   * a request or cancel becomes a message on the Redis stream fanfest:requests
//     (format: Milestone_1/03_message_contract.md), and processor/processor.py
//     lets PostgreSQL decide it;
//   * status is read from the database view v_web_request first, and only if
//     the database has no row yet from the Redis hash fanfest:pending:{key}.
declare(strict_types=1);

require_once __DIR__ . '/../db.php';
require_once __DIR__ . '/../redis.php';

const FF_STREAM           = 'fanfest:requests';
const FF_STREAM_MAXLEN    = 100000;
const FF_PENDING_TTL      = 7 * 24 * 3600;
const FF_MAX_PAYLOAD      = 4096;
const FF_TYPE_REQUEST     = 'reservation.requested';
const FF_TYPE_CANCEL      = 'reservation.cancel_requested';
const FF_UUID4_RE         = '/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/';
const FF_ATTENDEE_RE      = '/^(FAN|TST)-[0-9]{4}$/';

function ff_pending_key(string $requestKey): string
{
    return "fanfest:pending:{$requestKey}";
}

function ff_attendee_key(string $attendeeCode): string
{
    return "fanfest:attendee:{$attendeeCode}:pending";
}

/** One JSON log line (contract §3.6). Goes to the Apache error log in ./logs. */
function app_log(string $level, string $event, array $fields = []): void
{
    $line = [
        'ts'        => (new DateTimeImmutable('now', new DateTimeZone('UTC')))->format('Y-m-d\TH:i:s.v\Z'),
        'level'     => $level,
        'component' => 'web',
        'event'     => $event,
    ] + array_filter($fields, fn ($v) => $v !== null);
    error_log(json_encode($line, JSON_UNESCAPED_SLASHES));
}

/** Run a database read; on failure log it and return $fallback so the page still renders. */
function db_read(callable $fn, mixed $fallback): mixed
{
    try {
        return $fn(db());
    } catch (Throwable $ex) {
        app_log('error', 'db.unavailable', ['detail' => $ex->getMessage()]);
        return $fallback;
    }
}

/** Request IDs are shown as REQ-<n>; the database stores the number. */
function format_request_id(int|string $n): string
{
    return 'REQ-' . $n;
}

function parse_request_id(string $id): ?int
{
    return preg_match('/^REQ-([0-9]{1,18})$/i', trim($id), $m) ? (int) $m[1] : null;
}

/** Attendee codes are stored upper-case (FAN-0001). */
function normalize_attendee(string $attendeeId): string
{
    return strtoupper(trim($attendeeId));
}

function is_request_key(string $key): bool
{
    return (bool) preg_match(FF_UUID4_RE, $key);
}

function utc_now_ms(): string
{
    return (new DateTimeImmutable('now', new DateTimeZone('UTC')))->format('Y-m-d\TH:i:s.v\Z');
}

// ---------------------------------------------------------------------------
// Events
// ---------------------------------------------------------------------------

/**
 * All bookable events with live availability (test fixtures hidden).
 * Shape: [id, code, name, campus, capacity, confirmed, open]
 * Seats left is derived on the page as capacity - confirmed.
 */
function get_events(): array
{
    static $events = null;
    if ($events !== null) {
        return $events;
    }
    // The web role (fanfest_web) can read only v_event_availability and v_web_request.
    $rows = db_read(fn (PDO $db) => $db->query(
        "SELECT event_id AS id, event_code AS code, event_name AS name,
                campus_location AS campus, capacity, reserved_count AS confirmed,
                status <> 'CLOSED' AS open
           FROM v_event_availability
          WHERE dataset_kind <> 'TEST_FIXTURE'
          ORDER BY starts_at, event_id"
    )->fetchAll(), null);

    if ($rows === null) {
        return []; // don't cache a failure
    }
    foreach ($rows as &$r) {
        $r['id']        = (int) $r['id'];
        $r['capacity']  = (int) $r['capacity'];
        $r['confirmed'] = (int) $r['confirmed'];
        $r['open']      = (bool) $r['open'];
    }
    return $events = $rows;
}

function get_event(int $id): ?array
{
    foreach (get_events() as $event) {
        if ($event['id'] === $id) {
            return $event;
        }
    }
    return null;
}

function get_event_by_code(string $code): ?array
{
    foreach (get_events() as $event) {
        if ($event['code'] === $code) {
            return $event;
        }
    }
    return null;
}

// ---------------------------------------------------------------------------
// Requests
// Shape: [id, request_id, key, attendee_id, event_id, event_code, event_name,
//         campus, status, reason, created_at]
// status: pending | confirmed | rejected | cancellation_requested | cancelled | failed
// ---------------------------------------------------------------------------

/** A decided request (row from v_web_request). */
function request_row(array $r): array
{
    return [
        'id'          => format_request_id($r['request_id']),
        'request_id'  => (int) $r['request_id'],
        'key'         => $r['request_key'],
        'attendee_id' => $r['attendee_code'],
        'event_id'    => (int) $r['event_id'],
        'event_code'  => $r['event_code'],
        'event_name'  => $r['event_name'],
        'campus'      => $r['campus'],
        'status'      => $r['status'],
        'reason'      => $r['reason'],
        'created_at'  => date('Y-m-d H:i:s', strtotime($r['requested_at'])),
    ];
}

/** A request the database hasn't decided yet (pending hash in Redis). */
function pending_row(string $key, array $h): array
{
    $event  = get_event_by_code($h['event_code'] ?? '');
    $failed = ($h['status'] ?? '') === 'failed';
    return [
        'id'          => 'REF-' . strtoupper(substr($key, 0, 8)),
        'request_id'  => null,
        'key'         => $key,
        'attendee_id' => $h['attendee_code'] ?? '',
        'event_id'    => $event['id'] ?? 0,
        'event_code'  => $h['event_code'] ?? '',
        'event_name'  => $event['name'] ?? ($h['event_code'] ?? 'Unknown event'),
        'campus'      => $event['campus'] ?? '',
        'status'      => $failed ? 'failed' : 'pending',
        'reason'      => $failed ? failure_reason($h['error'] ?? '') : null,
        'created_at'  => date('Y-m-d H:i:s', strtotime($h['submitted_at'] ?? 'now')),
    ];
}

/** Text for a DLQ error code the processor put on a failed pending hash. */
function failure_reason(string $code): string
{
    return match ($code) {
        'unknown_reference' => 'Unknown attendee ID or event',
        'max_deliveries'    => 'The service could not process it in time',
        default             => 'The request could not be processed',
    };
}

/** Pending hash for a key, or null if Redis has none (or is unreachable). */
function redis_pending(string $key): ?array
{
    try {
        $h = redis_conn()->hGetAll(ff_pending_key($key));
    } catch (Throwable) {
        return null;
    }
    return is_array($h) && isset($h['status']) ? $h : null;
}

/**
 * Everything Redis holds for one attendee: undecided requests (by key) and
 * confirmed request ids with a cancel still queued. Drops stale set members.
 */
function redis_attendee_pending(string $attendeeCode): array
{
    $out = ['requests' => [], 'cancelling' => []];
    try {
        $r    = redis_conn();
        $keys = $r->sMembers(ff_attendee_key($attendeeCode)) ?: [];
        foreach ($keys as $key) {
            $h = $r->hGetAll(ff_pending_key($key));
            if (!$h || !isset($h['status'])) {
                $r->sRem(ff_attendee_key($attendeeCode), $key); // hash expired
                continue;
            }
            if (($h['type'] ?? '') === FF_TYPE_CANCEL) {
                if ($h['status'] === 'cancellation_requested') {
                    $out['cancelling'][(int) ($h['target_request_id'] ?? 0)] = true;
                }
            } else {
                $out['requests'][$key] = $h;
            }
        }
    } catch (Throwable) {
        // Queue down: show database rows only; the banner says why.
    }
    return $out;
}

/** A confirmed seat with a queued cancel shows as cancellation_requested. */
function apply_cancel_overlay(array $row, array $cancelling): array
{
    if ($row['status'] === 'confirmed' && isset($cancelling[$row['request_id']])) {
        $row['status'] = 'cancellation_requested';
    }
    return $row;
}

/** All requests for one attendee, newest first. The database row wins over Redis. */
function get_requests_for(string $attendeeId): array
{
    $code = normalize_attendee($attendeeId);
    $rows = db_read(function (PDO $db) use ($code) {
        $stmt = $db->prepare('SELECT * FROM v_web_request WHERE attendee_code = ?');
        $stmt->execute([$code]);
        return array_map('request_row', $stmt->fetchAll());
    }, []);

    $pending = redis_attendee_pending($code);
    $decided = array_flip(array_filter(array_column($rows, 'key')));
    $rows    = array_map(fn ($r) => apply_cancel_overlay($r, $pending['cancelling']), $rows);
    foreach ($pending['requests'] as $key => $h) {
        if (!isset($decided[$key])) {
            $rows[] = pending_row($key, $h);
        }
    }

    // Newest first: undecided requests (no id yet) on top, then by request id.
    // (Sorting by time would put the seed data, dated 2027, above new requests.)
    usort($rows, fn ($a, $b) => [$b['request_id'] ?? PHP_INT_MAX, $b['created_at']]
                              <=> [$a['request_id'] ?? PHP_INT_MAX, $a['created_at']]);
    return $rows;
}

/** One decided request by its REQ-<n> id. */
function get_request(string $requestId): ?array
{
    $n = parse_request_id($requestId);
    if ($n === null) {
        return null;
    }
    $row = db_read(function (PDO $db) use ($n) {
        $stmt = $db->prepare('SELECT * FROM v_web_request WHERE request_id = ?');
        $stmt->execute([$n]);
        return $stmt->fetch() ?: null;
    }, null);
    if ($row === null) {
        return null;
    }
    $row = request_row($row);
    return apply_cancel_overlay($row, redis_attendee_pending($row['attendee_id'])['cancelling']);
}

/** One request by its request_key: database first, then the Redis pending hash. */
function get_request_by_key(string $key): ?array
{
    if (!is_request_key($key)) {
        return null;
    }
    $row = db_read(function (PDO $db) use ($key) {
        $stmt = $db->prepare('SELECT * FROM v_web_request WHERE request_key = ?::uuid');
        $stmt->execute([$key]);
        return $stmt->fetch() ?: null;
    }, null);
    if ($row !== null) {
        $row = request_row($row);
        return apply_cancel_overlay($row, redis_attendee_pending($row['attendee_id'])['cancelling']);
    }

    $h = redis_pending($key);
    if ($h === null) {
        return null;
    }
    if (($h['type'] ?? '') === FF_TYPE_CANCEL) {
        // A cancel's own key: show the request it cancels.
        return get_request(format_request_id($h['target_request_id'] ?? '0'));
    }
    return pending_row($key, $h);
}

// ---------------------------------------------------------------------------
// Sign-in
// ---------------------------------------------------------------------------

/**
 * Check an email-or-attendee-ID and password with fanfest.attendee_sign_in().
 * The password hash never leaves PostgreSQL; the database only answers.
 * Returns ['outcome' => OK | INVALID | LOCKED | INACTIVE | UNAVAILABLE,
 *          'attendee' => ['attendee_code', 'first_name', 'last_name'] or null].
 */
function check_sign_in(string $login, string $password): array
{
    try {
        $stmt = db()->prepare('SELECT * FROM attendee_sign_in(?, ?)');
        $stmt->execute([$login, $password]);
        $row = $stmt->fetch() ?: ['outcome' => 'INVALID'];
    } catch (Throwable $ex) {
        app_log('error', 'db.unavailable', ['detail' => $ex->getMessage()]);
        return ['outcome' => 'UNAVAILABLE', 'attendee' => null];
    }
    return [
        'outcome'  => $row['outcome'],
        'attendee' => $row['outcome'] === 'OK' ? $row : null,
    ];
}

// ---------------------------------------------------------------------------
// Health
// ---------------------------------------------------------------------------

/**
 * Whether each component on the reservation path is reachable.
 * Shape: [name => bool]. Any false shows the warning banner.
 */
function get_system_status(): array
{
    static $status = null;
    if ($status !== null) {
        return $status;
    }

    try {
        db()->query('SELECT 1');
        $dbUp = true;
    } catch (Throwable) {
        $dbUp = false;
    }

    $queueUp = false;
    $processorUp = true; // unknown while the queue is down; only report the queue then
    try {
        $r = redis_conn();
        $queueUp = (bool) $r->ping();
        $processorUp = false;
        $it = null;
        do {
            $keys = $r->scan($it, 'fanfest:processor:heartbeat:*', 100);
            if ($keys) {
                $processorUp = true;
                break;
            }
        } while ($it > 0);
    } catch (Throwable) {
        $queueUp = false;
        $processorUp = true;
    }

    return $status = ['Database' => $dbUp, 'Queue' => $queueUp, 'Processor' => $processorUp];
}

// ---------------------------------------------------------------------------
// Producing messages
// ---------------------------------------------------------------------------

/** True if this key was already queued or decided, so a resubmit must not queue it again. */
function already_submitted(string $key): bool
{
    if (redis_pending($key) !== null) {
        return true;
    }
    return db_read(function (PDO $db) use ($key) {
        $stmt = $db->prepare('SELECT 1 FROM v_web_request WHERE request_key = ?::uuid');
        $stmt->execute([$key]);
        return (bool) $stmt->fetchColumn();
    }, false);
}

/**
 * XADD one message, then record it as pending for the status page and wallet.
 * Returns the stream id. Throws on any Redis failure.
 */
function enqueue(array $message, array $pending): string
{
    $payload = json_encode($message, JSON_UNESCAPED_SLASHES | JSON_THROW_ON_ERROR);
    if (strlen($payload) > FF_MAX_PAYLOAD) {
        throw new RuntimeException('payload larger than 4 KiB');
    }

    $r = redis_conn();
    $streamId = $r->xAdd(FF_STREAM, '*', ['payload' => $payload], FF_STREAM_MAXLEN, true);
    if (!is_string($streamId)) {
        throw new RuntimeException('XADD failed: ' . ($r->getLastError() ?? 'unknown error'));
    }

    $key = $message['request_key'];
    $set = ff_attendee_key($message['attendee_code']);
    $r->multi(Redis::PIPELINE)
      ->hMSet(ff_pending_key($key), $pending + ['stream_id' => $streamId])
      ->expire(ff_pending_key($key), FF_PENDING_TTL)
      ->sAdd($set, $key)
      ->expire($set, FF_PENDING_TTL)
      ->exec();

    return $streamId;
}

/** Common wrapper: validate, skip resubmits, enqueue, log. */
function produce(array $message, array $pending, string $unavailable): array
{
    $key = $message['request_key'];
    $log = [
        'request_key'       => $key,
        'type'              => $message['type'],
        'attendee_code'     => $message['attendee_code'],
        'event_code'        => $message['event_code'] ?? null,
        'target_request_id' => $message['target_request_id'] ?? null,
        'client_ip'         => $_SERVER['REMOTE_ADDR'] ?? null,
    ];

    if (already_submitted($key)) {
        app_log('info', 'request.received', $log + ['detail' => 'resubmit of a key already queued or decided']);
        return ['ok' => true, 'request_key' => $key, 'error' => null];
    }

    try {
        $streamId = enqueue($message, $pending);
    } catch (Throwable $ex) {
        app_log('error', 'request.enqueue_failed', $log + ['detail' => $ex->getMessage(), 'http_status' => 303]);
        return ['ok' => false, 'request_key' => null, 'error' => $unavailable];
    }

    app_log('info', 'request.enqueued', $log + ['stream_id' => $streamId, 'http_status' => 303]);
    return ['ok' => true, 'request_key' => $key, 'error' => null];
}

/**
 * Queue a reservation request.
 * Returns ['ok' => bool, 'request_key' => ?string, 'error' => ?string].
 * ok = true means it was queued: the status page shows Pending until the
 * processor decides it. Resubmitting the same $requestKey never queues twice.
 */
function submit_reservation(string $attendeeId, int $eventId, string $requestKey): array
{
    $code  = normalize_attendee($attendeeId);
    $event = get_event($eventId);
    if ($event === null) {
        return ['ok' => false, 'request_key' => null, 'error' => 'That event does not exist.'];
    }
    if (!preg_match(FF_ATTENDEE_RE, $code) || !is_request_key($requestKey)) {
        return ['ok' => false, 'request_key' => null, 'error' => 'The request was not valid. Nothing was saved.'];
    }

    $now = utc_now_ms();
    return produce(
        [
            'schema_version' => 1,
            'type'           => FF_TYPE_REQUEST,
            'request_key'    => $requestKey,
            'attendee_code'  => $code,
            'event_code'     => $event['code'],
            'channel'        => 'web',
            'submitted_at'   => $now,
            'producer'       => 'web',
        ],
        [
            'status'        => 'pending',
            'type'          => FF_TYPE_REQUEST,
            'attendee_code' => $code,
            'event_code'    => $event['code'],
            'submitted_at'  => $now,
        ],
        'The reservation service is unavailable. Nothing was saved.'
    );
}

/**
 * Queue a cancel for a confirmed reservation. Same return shape as above.
 * $requestKey is the cancel's own key, different from the request it cancels.
 */
function submit_cancellation(string $attendeeId, string $requestId, string $requestKey): array
{
    $request = get_request($requestId);
    $code    = normalize_attendee($attendeeId);
    if ($request === null || $request['status'] !== 'confirmed' || $request['attendee_id'] !== $code) {
        return ['ok' => false, 'request_key' => null, 'error' => 'Only a confirmed reservation can be cancelled.'];
    }
    if (!is_request_key($requestKey) || $requestKey === $request['key']) {
        return ['ok' => false, 'request_key' => null, 'error' => 'Something went wrong with the form. Please reload the page and try again.'];
    }

    $now = utc_now_ms();
    return produce(
        [
            'schema_version'    => 1,
            'type'              => FF_TYPE_CANCEL,
            'request_key'       => $requestKey,
            'attendee_code'     => $code,
            'target_request_id' => $request['request_id'],
            'channel'           => 'web',
            'submitted_at'      => $now,
            'producer'          => 'web',
        ],
        [
            'status'            => 'cancellation_requested',
            'type'              => FF_TYPE_CANCEL,
            'attendee_code'     => $code,
            'target_request_id' => (string) $request['request_id'],
            'submitted_at'      => $now,
        ],
        'The reservation service is unavailable. Nothing was changed.'
    );
}

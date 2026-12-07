<?php
// Data access for the web client. Backed by the fanfest schema (sql/01_schema.sql).
//
// Requests are decided synchronously by fanfest.request_reservation(), so a
// request is already confirmed or rejected by the time the page reloads; the
// 'pending' and 'cancellation_requested' statuses never come from the database.
declare(strict_types=1);

require_once __DIR__ . '/../db.php';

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

/**
 * All bookable events with live availability (test fixtures hidden).
 * Shape: [id, code, name, campus, capacity, confirmed, open]
 * Seats left is derived on the page as capacity - confirmed.
 */
function get_events(): array
{
    $rows = db()->query(
        "SELECT e.event_id AS id, e.event_code AS code, e.event_name AS name,
                l.location_name AS campus, e.capacity, e.reserved_count AS confirmed,
                e.registration_open AS open
           FROM event e
           JOIN campus_location l USING (location_id)
          WHERE e.dataset_kind <> 'TEST_FIXTURE'
          ORDER BY e.starts_at, e.event_id"
    )->fetchAll();

    foreach ($rows as &$r) {
        $r['id']        = (int) $r['id'];
        $r['capacity']  = (int) $r['capacity'];
        $r['confirmed'] = (int) $r['confirmed'];
        $r['open']      = (bool) $r['open'];
    }
    return $rows;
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

/** Map a v_web_request row to the shape the pages expect. */
function request_row(array $r): array
{
    return [
        'id'          => format_request_id($r['request_id']),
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

/**
 * Requests for one attendee, newest first.
 * Shape: [id, attendee_id, event_id, event_code, event_name, campus, status, reason, created_at]
 * status: confirmed | rejected | cancelled
 */
function get_requests_for(string $attendeeId): array
{
    $stmt = db()->prepare(
        'SELECT * FROM v_web_request WHERE attendee_code = ? ORDER BY request_id DESC'
    );
    $stmt->execute([normalize_attendee($attendeeId)]);
    return array_map('request_row', $stmt->fetchAll());
}

function get_request(string $requestId): ?array
{
    $n = parse_request_id($requestId);
    if ($n === null) {
        return null;
    }
    $stmt = db()->prepare('SELECT * FROM v_web_request WHERE request_id = ?');
    $stmt->execute([$n]);
    $row = $stmt->fetch();
    return $row ? request_row($row) : null;
}

/**
 * Whether each component on the reservation path is reachable.
 * Shape: [name => bool]. Any false shows the warning banner.
 */
function get_system_status(): array
{
    try {
        db()->query('SELECT 1');
        $up = true;
    } catch (Throwable) {
        $up = false;
    }
    return ['Database' => $up];
}

/**
 * Send a reservation request to the database.
 * Returns ['ok' => bool, 'request_id' => ?string, 'error' => ?string].
 * ok = true means the request was recorded (it may still be rejected; the
 * status page shows the outcome). $requestKey makes resubmits return the
 * original request instead of creating a new one.
 */
function submit_reservation(string $attendeeId, int $eventId, string $requestKey): array
{
    $event = get_event($eventId);
    if ($event === null) {
        return ['ok' => false, 'request_id' => null, 'error' => 'That event does not exist.'];
    }

    try {
        $stmt = db()->prepare('SELECT request_id FROM request_reservation(?, ?, ?, NULL, ?::uuid)');
        $stmt->execute([normalize_attendee($attendeeId), $event['code'], 'web', $requestKey]);
        $requestId = $stmt->fetchColumn();
    } catch (PDOException $ex) {
        if (($ex->errorInfo[0] ?? '') === 'P0002') { // no_data_found: unknown attendee or event code
            return ['ok' => false, 'request_id' => null, 'error' => 'We could not find that attendee ID. Nothing was saved.'];
        }
        error_log('submit_reservation: ' . $ex->getMessage());
        return ['ok' => false, 'request_id' => null, 'error' => 'The reservation service is unavailable. Nothing was saved.'];
    }

    return ['ok' => true, 'request_id' => format_request_id($requestId), 'error' => null];
}

/**
 * Cancel a confirmed reservation; the seat goes straight back to the event.
 * Same return shape as submit_reservation(). Cancelling twice is harmless.
 */
function submit_cancellation(string $attendeeId, string $requestId, string $requestKey): array
{
    $request = get_request($requestId);
    if ($request === null) {
        return ['ok' => false, 'request_id' => null, 'error' => 'That request does not exist.'];
    }

    try {
        $stmt = db()->prepare('SELECT cancel_reservation(?, ?)');
        $stmt->execute([$request['attendee_id'], $request['event_code']]);
    } catch (PDOException $ex) {
        error_log('submit_cancellation: ' . $ex->getMessage());
        return ['ok' => false, 'request_id' => null, 'error' => 'The reservation service is unavailable. Nothing was changed.'];
    }

    return ['ok' => true, 'request_id' => $request['id'], 'error' => null];
}

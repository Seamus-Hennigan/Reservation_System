<?php
// Data access for the web client.
//
// TODO(db): every function below returns SAMPLE DATA so the pages can be built
// before the schema exists. Replace each body with a query through db()
// (src/db.php) once the schema is ready; keep the return shapes the same and
// the pages won't need to change.
declare(strict_types=1);

require_once __DIR__ . '/../db.php';

/**
 * All events with live availability.
 * Shape: [id, code, name, campus, capacity, confirmed]
 * Seats left is derived on the page as capacity - confirmed.
 */
function get_events(): array
{
    return [
        ['id' => 1, 'code' => 'EVT-49', 'name' => '49ers Fan Watch Party',                          'campus' => 'North Campus', 'capacity' => 49, 'confirmed' => 37],
        ['id' => 2, 'code' => 'EVT-30', 'name' => 'Miami Heat Fan Watch Party',                     'campus' => 'South Campus', 'capacity' => 30, 'confirmed' => 29],
        ['id' => 3, 'code' => 'EVT-16', 'name' => 'WWE History Night: Ric Flair Career Discussion', 'campus' => 'North Campus', 'capacity' => 16, 'confirmed' => 16],
    ];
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

/**
 * Requests for one attendee, newest first.
 * Shape: [id, attendee_id, event_id, event_name, campus, status, reason, created_at]
 * status: pending | confirmed | rejected | cancellation_requested | cancelled
 */
function get_requests_for(string $attendeeId): array
{
    $sample = [
        ['id' => 'REQ-1043', 'attendee_id' => 'A-1007', 'event_id' => 2, 'event_name' => 'Miami Heat Fan Watch Party',                     'campus' => 'South Campus', 'status' => 'pending',                'reason' => null,         'created_at' => '2026-12-04 19:04:52'],
        ['id' => 'REQ-1042', 'attendee_id' => 'A-1007', 'event_id' => 1, 'event_name' => '49ers Fan Watch Party',                          'campus' => 'North Campus', 'status' => 'confirmed',              'reason' => null,         'created_at' => '2026-12-04 19:02:11'],
        ['id' => 'REQ-1039', 'attendee_id' => 'A-1007', 'event_id' => 3, 'event_name' => 'WWE History Night: Ric Flair Career Discussion', 'campus' => 'North Campus', 'status' => 'rejected',               'reason' => 'Event full', 'created_at' => '2026-12-04 18:55:30'],
        ['id' => 'REQ-1027', 'attendee_id' => 'A-1007', 'event_id' => 1, 'event_name' => '49ers Fan Watch Party',                          'campus' => 'North Campus', 'status' => 'cancellation_requested', 'reason' => null,         'created_at' => '2026-12-03 12:10:05'],
        ['id' => 'REQ-1019', 'attendee_id' => 'A-1007', 'event_id' => 2, 'event_name' => 'Miami Heat Fan Watch Party',                     'campus' => 'South Campus', 'status' => 'cancelled',              'reason' => null,         'created_at' => '2026-12-02 09:41:17'],
    ];
    return array_values(array_filter($sample, fn ($r) => $r['attendee_id'] === $attendeeId));
}

function get_request(string $requestId): ?array
{
    foreach (get_requests_for('A-1007') as $r) {
        if ($r['id'] === $requestId) {
            return $r;
        }
    }
    return null;
}

/**
 * Whether each component on the reservation path is reachable.
 * Shape: [name => bool]. Any false shows the warning banner.
 * TODO(db): check Redis with PING and the processor with a heartbeat key it refreshes.
 */
function get_system_status(): array
{
    return ['API' => true, 'Queue' => true, 'Processor' => true];
}

/**
 * Hand a reservation request to the backend.
 * Returns ['ok' => bool, 'request_id' => ?string, 'error' => ?string].
 * TODO(db): send to the API/queue with $requestKey as the idempotency key, so
 * resubmitting the same form never creates a second reservation.
 */
function submit_reservation(string $attendeeId, int $eventId, string $requestKey): array
{
    return ['ok' => false, 'request_id' => null, 'error' => 'The reservation service is not connected yet. Nothing was saved.'];
}

/** Ask the backend to cancel a confirmed reservation. Same return shape as above. */
function submit_cancellation(string $attendeeId, string $requestId, string $requestKey): array
{
    return ['ok' => false, 'request_id' => null, 'error' => 'The reservation service is not connected yet. Nothing was changed.'];
}

<?php
// POST handler for "Request a seat". Validates input, hands it to the backend,
// and redirects back (Post/Redirect/Get, so a browser refresh can't resubmit).
declare(strict_types=1);
require __DIR__ . '/includes/bootstrap.php';

if ($_SERVER['REQUEST_METHOD'] !== 'POST') {
    redirect('/');
}

$attendeeId = trim((string) ($_POST['attendee_id'] ?? ''));
$eventId    = filter_var($_POST['event_id'] ?? null, FILTER_VALIDATE_INT);
$requestKey = (string) ($_POST['request_key'] ?? '');
$old        = ['attendee_id' => $attendeeId, 'event_id' => $eventId ?: '', 'request_key' => $requestKey];

$error = null;
if (!csrf_check()) {
    $error = 'Your session expired. Please send the request again.';
    $old['request_key'] = '';
} elseif ($attendeeId === '' || !preg_match('/^[A-Za-z0-9-]{1,32}$/', $attendeeId)) {
    $error = 'Enter your attendee ID (letters, numbers and dashes only).';
} elseif ($eventId === false || get_event($eventId) === null) {
    $error = 'Choose an event from the list.';
} elseif (!preg_match('/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/', $requestKey)) {
    $error = 'Something went wrong with the form. Please reload the page and try again.';
    $old['request_key'] = '';
}

if ($error !== null) {
    flash('error', $error, $old);
    redirect('/#request');
}

$_SESSION['attendee'] = $attendeeId;
$result = submit_reservation($attendeeId, $eventId, $requestKey);

if (!$result['ok']) {
    // Keep the same request key so retrying is the same logical request.
    flash('error', $result['error'] ?? 'The request could not be sent. Nothing was saved.', $old);
    redirect('/#request');
}

flash('info', 'Request received. It is Pending until processed. Not a reservation yet.');
redirect('/status.php?id=' . urlencode((string) $result['request_id']));

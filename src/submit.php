<?php
// POST handler for "Request a seat". Validates input, hands it to the backend,
// and redirects back (Post/Redirect/Get, so a browser refresh can't resubmit).
// The attendee comes from the signed-in session, never from the form.
declare(strict_types=1);
require __DIR__ . '/includes/bootstrap.php';

if ($_SERVER['REQUEST_METHOD'] !== 'POST') {
    redirect('/');
}

$me = current_attendee();
if ($me === null) {
    flash('error', 'Please sign in to request a seat.');
    redirect(sign_in_url('/#request'));
}

$eventId    = filter_var($_POST['event_id'] ?? null, FILTER_VALIDATE_INT);
$requestKey = is_string($_POST['request_key'] ?? null) ? $_POST['request_key'] : '';
$old        = ['event_id' => $eventId ?: '', 'request_key' => $requestKey];

$error = null;
if (!csrf_check()) {
    $error = 'Your session expired. Please send the request again.';
    $old['request_key'] = '';
} elseif ($eventId === false || get_event($eventId) === null) {
    $error = 'Choose an event from the list.';
} elseif (!is_request_key($requestKey)) {
    $error = 'Something went wrong with the form. Please reload the page and try again.';
    $old['request_key'] = '';
}

if ($error !== null) {
    app_log('warn', 'request.invalid', [
        'request_key'   => $requestKey !== '' ? $requestKey : null,
        'type'          => 'reservation.requested',
        'attendee_code' => $me['code'],
        'detail'        => $error,
        'client_ip'     => $_SERVER['REMOTE_ADDR'] ?? null,
    ]);
    flash('error', $error, $old);
    redirect('/#request');
}

$result = submit_reservation($me['code'], $eventId, $requestKey);

if (!$result['ok']) {
    // Keep the same request key so retrying is the same logical request.
    flash('error', $result['error'] ?? 'The request could not be sent. Nothing was saved.', $old);
    redirect('/#request');
}

flash('info', 'Request received. It is Pending until processed. Not a reservation yet.');
redirect('/status.php?key=' . urlencode($result['request_key']));

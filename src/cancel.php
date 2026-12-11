<?php
// POST handler for "Cancel reservation". Only the signed-in attendee's own
// confirmed reservations can be cancelled.
declare(strict_types=1);
require __DIR__ . '/includes/bootstrap.php';

if ($_SERVER['REQUEST_METHOD'] !== 'POST') {
    redirect('/');
}

$me = current_attendee();
if ($me === null) {
    flash('error', 'Please sign in to cancel a reservation.');
    redirect(sign_in_url('/#wallet'));
}

$requestId  = is_string($_POST['request_id'] ?? null) ? $_POST['request_id'] : '';
$requestKey = is_string($_POST['request_key'] ?? null) ? $_POST['request_key'] : '';

$request = get_request($requestId);
if ($request === null || $request['attendee_id'] !== $me['code']) {
    flash('error', 'That request does not exist.');
    redirect('/#wallet');
}
$back = status_url($request);

if (!csrf_check()) {
    flash('error', 'Your session expired. Please try again.');
    redirect($back);
}
if ($request['status'] !== 'confirmed') {
    flash('error', 'Only a confirmed reservation can be cancelled.');
    redirect($back);
}

$result = submit_cancellation($me['code'], $requestId, $requestKey);
if (!$result['ok']) {
    flash('error', $result['error'] ?? 'The cancellation could not be sent. Nothing was changed.');
    redirect($back);
}

flash('info', 'Cancellation requested. Your seat is released once it is processed.');
redirect($back);

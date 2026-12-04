<?php
// POST handler for "Cancel reservation".
declare(strict_types=1);
require __DIR__ . '/includes/bootstrap.php';

if ($_SERVER['REQUEST_METHOD'] !== 'POST') {
    redirect('/');
}

$requestId  = (string) ($_POST['request_id'] ?? '');
$requestKey = (string) ($_POST['request_key'] ?? '');
$back       = '/status.php?id=' . urlencode($requestId);

if (!csrf_check()) {
    flash('error', 'Your session expired. Please try again.');
    redirect($back);
}

$request = get_request($requestId);
if ($request === null) {
    flash('error', 'That request does not exist.');
    redirect('/#wallet');
}
if ($request['status'] !== 'confirmed') {
    flash('error', 'Only a confirmed reservation can be cancelled.');
    redirect($back);
}

$result = submit_cancellation($request['attendee_id'], $requestId, $requestKey);
if (!$result['ok']) {
    flash('error', $result['error'] ?? 'The cancellation could not be sent. Nothing was changed.');
    redirect($back);
}

flash('info', 'Cancellation requested. Your seat is released once it is processed.');
redirect($back);

<?php
// POST handler for "Sign out" (POST + CSRF, so another site can't sign you out).
declare(strict_types=1);
require __DIR__ . '/includes/bootstrap.php';

if ($_SERVER['REQUEST_METHOD'] !== 'POST' || !csrf_check()) {
    redirect('/');
}

$me = current_attendee();
sign_out();
if ($me !== null) {
    app_log('info', 'auth.signed_out', ['attendee_code' => $me['code']]);
}
flash('info', 'You are signed out.');
redirect('/');

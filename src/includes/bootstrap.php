<?php
// Loaded at the top of every page: session, output escaping, CSRF and flash helpers.
declare(strict_types=1);

session_start([
    'cookie_httponly' => true,
    'cookie_samesite' => 'Lax',
]);

require __DIR__ . '/data.php';
require __DIR__ . '/layout.php';

/** Escape a value for HTML output. */
function e(mixed $value): string
{
    return htmlspecialchars((string) $value, ENT_QUOTES | ENT_SUBSTITUTE, 'UTF-8');
}

function csrf_token(): string
{
    if (empty($_SESSION['csrf'])) {
        $_SESSION['csrf'] = bin2hex(random_bytes(32));
    }
    return $_SESSION['csrf'];
}

function csrf_field(): string
{
    return '<input type="hidden" name="csrf" value="' . e(csrf_token()) . '">';
}

function csrf_check(): bool
{
    $sent = $_POST['csrf'] ?? '';
    return is_string($sent) && hash_equals(csrf_token(), $sent);
}

/** A fresh UUID v4, used as the client's idempotency key for one logical request. */
function new_request_key(): string
{
    $b = random_bytes(16);
    $b[6] = chr((ord($b[6]) & 0x0f) | 0x40);
    $b[8] = chr((ord($b[8]) & 0x3f) | 0x80);
    return vsprintf('%s%s-%s-%s-%s-%s%s%s', str_split(bin2hex($b), 4));
}

/** Store a one-time message (type: ok | error | info) shown on the next page load. */
function flash(string $type, string $message, array $old = []): void
{
    $_SESSION['flash'] = ['type' => $type, 'message' => $message, 'old' => $old];
}

function take_flash(): ?array
{
    $f = $_SESSION['flash'] ?? null;
    unset($_SESSION['flash']);
    return $f;
}

function redirect(string $to): never
{
    header('Location: ' . $to, true, 303);
    exit;
}

/** Display info for each status: label, CSS modifier, and what it means for the attendee. */
function status_info(string $status): array
{
    return match ($status) {
        'pending'                => ['Pending', 'pending', 'Saved but not processed yet. This is not a reservation.'],
        'confirmed'              => ['Confirmed', 'confirmed', 'Your seat is reserved.'],
        'rejected'               => ['Rejected', 'rejected', 'No seat was reserved.'],
        'cancellation_requested' => ['Cancel req.', 'cancelreq', 'Your seat is being released.'],
        'cancelled'              => ['Cancelled', 'cancelled', 'Seat returned to the event. History kept.'],
        default                  => ['Unknown', 'pending', 'Status unknown. Treat this as not reserved.'],
    };
}

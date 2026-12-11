<?php
// Loaded at the top of every page: session, output escaping, CSRF and flash helpers.
declare(strict_types=1);

session_start([
    'cookie_httponly' => true,
    'cookie_samesite' => 'Lax',
    'use_strict_mode' => true,   // ignore session ids the server didn't issue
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

// ---------------------------------------------------------------------------
// Sign-in
// ---------------------------------------------------------------------------

const SESSION_IDLE_SECONDS = 30 * 60;

/**
 * The signed-in attendee: ['code' => 'FAN-0001', 'first_name' => ..., 'last_name' => ...],
 * or null. Signs the attendee out after 30 minutes without a page load.
 */
function current_attendee(): ?array
{
    $me = $_SESSION['attendee'] ?? null;
    if (!is_array($me) || !isset($me['code'])) {
        return null;
    }
    if (time() - (int) ($_SESSION['seen'] ?? 0) > SESSION_IDLE_SECONDS) {
        sign_out();
        flash('info', 'You were signed out after 30 minutes without activity. Please sign in again.');
        return null;
    }
    $_SESSION['seen'] = time();
    return $me;
}

/** Start a signed-in session. A new session id stops session fixation. */
function sign_in_session(array $attendee): void
{
    session_regenerate_id(true);
    unset($_SESSION['csrf']);
    $_SESSION['attendee'] = [
        'code'       => $attendee['attendee_code'],
        'first_name' => $attendee['first_name'],
        'last_name'  => $attendee['last_name'],
    ];
    $_SESSION['seen'] = time();
}

function sign_out(): void
{
    $_SESSION = [];
    session_regenerate_id(true);
}

/** Only local paths ("/..."), never "//other-host" or a full URL. */
function safe_next(string $next): string
{
    return preg_match('#^/(?![/\\\\])[^\x00-\x1f\x7f]*$#', $next) ? $next : '/';
}

function sign_in_url(string $next = '/'): string
{
    return '/login.php?next=' . urlencode(safe_next($next));
}

/** The signed-in attendee, or redirect to the sign-in page (and back here afterwards). */
function require_attendee(): array
{
    $me = current_attendee();
    if ($me === null) {
        $here = $_SERVER['REQUEST_METHOD'] === 'GET' ? (string) ($_SERVER['REQUEST_URI'] ?? '/') : '/';
        redirect(sign_in_url($here));
    }
    return $me;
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
        'failed'                 => ['Failed', 'failed', 'Could not be processed. Nothing was reserved or changed. You can send it again.'],
        default                  => ['Unknown', 'pending', 'Status unknown. Treat this as not reserved.'],
    };
}

/** Link to one request: by request_key when it has one (works while pending), else by REQ-<n>. */
function status_url(array $request): string
{
    return $request['key']
        ? '/status.php?key=' . urlencode($request['key'])
        : '/status.php?id=' . urlencode($request['id']);
}

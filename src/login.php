<?php
// Sign-in page. The password is checked inside PostgreSQL by
// fanfest.attendee_sign_in(); this page never sees a password hash.
declare(strict_types=1);
require __DIR__ . '/includes/bootstrap.php';

$next = $_POST['next'] ?? $_GET['next'] ?? '/';
$next = safe_next(is_string($next) ? $next : '/');

if (current_attendee() !== null) {
    redirect($next);
}

$error = null;
$login = '';

if ($_SERVER['REQUEST_METHOD'] === 'POST') {
    $login    = is_string($_POST['login'] ?? null) ? trim($_POST['login']) : '';
    $password = is_string($_POST['password'] ?? null) ? $_POST['password'] : '';
    $log      = ['client_ip' => $_SERVER['REMOTE_ADDR'] ?? null];

    if (!csrf_check()) {
        $error = 'Your session expired. Please try again.';
    } elseif ($login === '' || $password === '') {
        $error = 'Enter your email or attendee ID, and your password.';
    } elseif (strlen($login) > 254 || strlen($password) > 200) {
        $error = 'That email or attendee ID and password don\'t match.';
    } else {
        $result = check_sign_in($login, $password);
        if ($result['outcome'] === 'OK') {
            sign_in_session($result['attendee']);
            app_log('info', 'auth.signed_in', $log + ['attendee_code' => $result['attendee']['attendee_code']]);
            flash('ok', 'Signed in as ' . $result['attendee']['first_name'] . ' ' . $result['attendee']['last_name'] . '.');
            redirect($next);
        }
        // Log the outcome only: never the password, and not the login (it may be an email).
        app_log('warn', 'auth.sign_in_failed', $log + ['outcome' => $result['outcome']]);
        $error = match ($result['outcome']) {
            'LOCKED'      => 'Too many wrong passwords. This account is locked for 15 minutes.',
            'INACTIVE'    => 'This account is inactive. Please contact the box office.',
            'UNAVAILABLE' => 'Sign-in is unavailable right now. Please try again in a moment.',
            default       => 'That email or attendee ID and password don\'t match.',
        };
    }
}

$flash = take_flash();
render_header('Sign in', 'signin');
?>
<div class="narrow auth">
  <h1 class="h1">Sign in</h1>
  <p class="muted">Sign in to request seats and see your tickets.</p>

  <?php if ($flash): ?>
    <p class="notice notice--<?= e($flash['type']) ?>" role="status"><?= e($flash['message']) ?></p>
  <?php endif; ?>
  <?php if ($error): ?>
    <p class="notice notice--error" role="alert"><?= e($error) ?></p>
  <?php endif; ?>

  <form method="post" action="/login.php" class="card form">
    <?= csrf_field() ?>
    <input type="hidden" name="next" value="<?= e($next) ?>">
    <label class="field">Email or attendee ID
      <input name="login" required maxlength="254" autocomplete="username" autocapitalize="none"
             spellcheck="false" value="<?= e($login) ?>"<?= $login === '' ? ' autofocus' : '' ?>>
    </label>
    <label class="field">Password
      <input type="password" name="password" required maxlength="200" autocomplete="current-password"<?= $login !== '' ? ' autofocus' : '' ?>>
    </label>
    <button type="submit" class="btn btn--lg">Sign in</button>
    <p class="muted small">After 5 wrong passwords in a row, the account is locked for 15 minutes.</p>
  </form>
</div>
<?php render_footer();
